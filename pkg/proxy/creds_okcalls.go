package proxy

// Креды TURN через гостевой вход в звонки Одноклассников.
//
// Зачем это нужно
// ---------------
// 02.12.2026 VK закрыл анонимный вход в звонки: api.vk.me
// (creds_vkcalls.go) и legacy api.vk.ru (creds.go, getTokenChain) отвечают
// 960/9005 «Call requires auth: anonymous calls are disabled». Оба наших
// анонимных пути упираются в это одинаково, сколько бы client_id мы ни
// перебирали.
//
// Живая альтернатива — гостевой вход в звонки ОК (ok.ru). Одноклассники и VK
// принадлежат одной группе и делят медиа-инфраструктуру: кредам из ОК отвечает
// тот же TURN-бэкенд (okcdn.ru), поэтому для нашего сервера и слоя RTP-obfs
// ничего не меняется — отличается только то, откуда взялась пара
// username/password.
//
// Аккаунт не нужен, капча не встречается, вход анонимный.
//
// Поток
// -----
//  1. GET  https://ok.ru/joincall/<token> — лендинг «Вас пригласили в звонок».
//     Забираем анонимные куки (JSESSIONID и др.); jar у клиента свой.
//  2. POST https://ok.ru/dk?cmd=VideoChatCall&...&st.cmd=anonymJoinCall — вход
//     гостем; в теле формы только st.call.anonymName=<случайное имя>.
//  3. В HTML-ответе есть атрибут data-conversation-by-link с JSON внутри:
//     iceServers[].username/credential — это и есть TURN-креды, urls — turn:-
//     адреса. JSON в HTML-escape, поэтому сначала html.UnescapeString.
//
// Почему именно так, а не через VK-API: ОК-приглашение полноценной ссылкой
// проходит только этим путём. VK-методы к ОК-звонку неприменимы, поэтому
// fallback на VK-пути отсюда НЕ делается — ошибка терминальна.
//
// Источник механизма: skywhyzer/turnplus-client, wdtt-go/creds_okcalls.go
// (GPL-3.0). Реализация переписана под наши типы и наш декодер тела.

import (
	"bytes"
	"compress/flate"
	"compress/zlib"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	neturl "net/url"
	"strings"
	"time"

	fhttp "github.com/bogdanfinn/fhttp"
	tls_client "github.com/bogdanfinn/tls-client"
	"github.com/bogdanfinn/tls-client/profiles"
	"golang.org/x/net/html"
)

const (
	// okJoinCallBaseURL — лендинг приглашения в звонок ОК.
	okJoinCallBaseURL = "https://ok.ru/joincall/"
	// okDkEndpoint — универсальный POST-эндпоинт ОК (cmd=VideoChatCall).
	okDkEndpoint = "https://ok.ru/dk"
	// okCallsPathSegment — путь лендинга гостевого приглашения.
	okCallsPathSegment = "/joincall/"
	// okCallsRequestTimeout — бюджет одного HTTP-запроса к ОК.
	okCallsRequestTimeout = 20 * time.Second
)

// okCallLink — разобранная ОК-ссылка-приглашение.
type okCallLink struct {
	// Canonical — канонический вид: https://ok.ru/joincall/<token>.
	Canonical string
	// Token — токен звонка, он же значение st.call.link.
	Token string
}

// parseOKCallLink разбирает ОК-ссылку-приглашение.
//
// Допускаются http:// и https://, любой регистр схемы/хоста/пути, хосты
// ok.ru, www.ok.ru, m.ok.ru, query и fragment (отбрасываются), лишние слэши.
// Ссылка без схемы (ok.ru/joincall/...) тоже принимается — так её удобнее
// вставлять из буфера.
//
// Возвращает false на любую строку, которая не является приглашением ОК. Это
// ВАЖНО: по этому предикату выбирается транспорт, и ошибка в нём отправила бы
// VK-хеш в ОК-путь (или наоборот), где он гарантированно не сработает.
func parseOKCallLink(raw string) (okCallLink, bool) {
	s := strings.Trim(strings.TrimSpace(raw), "<>\"'")
	if s == "" {
		return okCallLink{}, false
	}

	lower := strings.ToLower(s)
	// Схема — только http/https; без схемы считаем, что строка начинается с
	// хоста. Срез безопасен: в ветку http/https попадают только ASCII-строки,
	// где ToLower длину не меняет.
	if idx := strings.Index(lower, "://"); idx >= 0 {
		switch lower[:idx] {
		case "http", "https":
		default:
			return okCallLink{}, false
		}
		s = s[idx+3:]
	}

	hostEnd := strings.IndexAny(s, "/?#")
	if hostEnd < 0 {
		return okCallLink{}, false
	}
	// 🚨 hostEnd — БАЙТОВЫЙ индекс в `s`, поэтому и подстрока берётся из `s`,
	// а уже потом приводится к нижнему регистру. `strings.ToLower` для
	// не-ASCII хостов меняет длину, и `lower[:hostEnd]` отрезал бы по чужой
	// границе.
	host := strings.ToLower(s[:hostEnd])
	if idx := strings.LastIndexByte(host, '@'); idx >= 0 { // userinfo
		host = host[idx+1:]
	}
	if idx := strings.IndexByte(host, ':'); idx >= 0 { // порт
		host = host[:idx]
	}
	host = strings.TrimSuffix(host, ".")
	switch host {
	case "ok.ru", "www.ok.ru", "m.ok.ru":
	default:
		return okCallLink{}, false
	}

	rest := s[hostEnd:]
	if !strings.HasPrefix(strings.ToLower(rest), okCallsPathSegment) {
		return okCallLink{}, false
	}
	tokenRaw := rest[len(okCallsPathSegment):]
	// Токен — ровно один path-сегмент: обрезаем по /, ? и #.
	if idx := strings.IndexAny(tokenRaw, "/?#"); idx >= 0 {
		tokenRaw = tokenRaw[:idx]
	}
	token := strings.TrimSpace(tokenRaw)
	if !isValidOKCallToken(token) {
		return okCallLink{}, false
	}
	return okCallLink{Canonical: okJoinCallBaseURL + token, Token: token}, true
}

// isValidOKCallToken проверяет токен приглашения ОК: непустой URL-safe сегмент
// без пробелов и разделителей. Токены ОК — случайные base62/base64url-подобные
// строки, поэтому допускаем буквы, цифры и типичные url-safe символы.
//
// Длину ограничиваем снизу (4), чтобы не принять за приглашение случайный
// короткий сегмент пути; сверху — щедро, потому что точный формат токена не
// документирован и меняется.
func isValidOKCallToken(token string) bool {
	if len(token) < 4 || len(token) > 512 {
		return false
	}
	for _, r := range token {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '-' || r == '_' || r == '.' || r == '~' || r == '=':
		default:
			return false
		}
	}
	return true
}

// isOKCallLink сообщает, что приглашение — ПОЛНАЯ ОК-ссылка. Такая ссылка
// обслуживается только ОК-путём; VK-методы к ней неприменимы.
func isOKCallLink(raw string) bool {
	_, ok := parseOKCallLink(raw)
	return ok
}

// normalizeOKCallLink приводит ОК-ссылку к каноническому виду и возвращает
// токен. Канонический вид — то, что хранится в настройках и в кэше кредов:
// две ссылки с разными utm-метками должны дать один ключ кэша.
func normalizeOKCallLink(raw string) (canonical, token string, ok bool) {
	parsed, valid := parseOKCallLink(raw)
	if !valid {
		return "", "", false
	}
	return parsed.Canonical, parsed.Token, true
}

// ─── Разбор HTML-ответа ОК ───

// okCallIceServer — элемент iceServers из data-conversation-by-link.
type okCallIceServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username"`
	Credential string   `json:"credential"`
}

// okCallConversation — полезная часть JSON из data-conversation-by-link.
type okCallConversation struct {
	ConversationID string            `json:"conversationId"`
	Endpoint       string            `json:"endpoint"`
	ICEServers     []okCallIceServer `json:"iceServers"`
}

// extractHTMLAttrValue достаёт значение HTML-атрибута из сырой страницы.
//
// Поиск имени атрибута регистронезависимый, кавычки — двойные, одинарные или
// без кавычек. Возвращает значение в исходном (HTML-escaped) виде.
//
// 🚨 Почему вручную, а не парсером: страница ОК — это десятки килобайт
// разметки, а нужен один атрибут. Полный разбор html.Parse стоил бы памяти в
// расширении на каждый минт кредита, при этом дал бы ровно ту же строку.
func extractHTMLAttrValue(doc, attr string) (string, bool) {
	if doc == "" || attr == "" {
		return "", false
	}
	lower := strings.ToLower(doc)
	needle := strings.ToLower(attr) + "="
	idx := strings.Index(lower, needle)
	if idx < 0 {
		return "", false
	}
	// 🚨 Отсекаем совпадение внутри имени другого атрибута: ищем "data-x=",
	// но "my-data-x=" тоже содержит эту подстроку. Слева должен быть пробел,
	// кавычка, или это начало тега.
	if idx > 0 && !strings.ContainsRune(" \t\n\r\"'<", rune(doc[idx-1])) {
		return "", false
	}
	rest := doc[idx+len(needle):]
	i := 0
	for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t' || rest[i] == '\n' || rest[i] == '\r') {
		i++
	}
	if i >= len(rest) {
		return "", false
	}
	if quote := rest[i]; quote == '"' || quote == '\'' {
		start := i + 1
		if end := strings.IndexByte(rest[start:], quote); end >= 0 {
			return rest[start : start+end], true
		}
		return "", false
	}
	// Без кавычек: до пробела, '>' или '/'.
	start := i
	for i < len(rest) {
		c := rest[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '>' || c == '/' {
			break
		}
		i++
	}
	if i == start {
		return "", false
	}
	return rest[start:i], true
}

// decodeOKCallConversation раз-HTML-escape'ит и разбирает JSON из атрибута
// data-conversation-by-link.
//
// В HTML кавычки закодированы как &quot;, амперсанды в endpoint — как &amp;
// (подтверждено живым ответом ОК), поэтому UnescapeString обязателен: без него
// json.Unmarshal падает на первом же значении.
func decodeOKCallConversation(rawAttr string) (*okCallConversation, error) {
	rawAttr = strings.TrimSpace(rawAttr)
	if rawAttr == "" {
		return nil, fmt.Errorf("пустое значение data-conversation-by-link")
	}
	decoded := html.UnescapeString(rawAttr)
	var conv okCallConversation
	if err := json.Unmarshal([]byte(decoded), &conv); err != nil {
		return nil, fmt.Errorf("unmarshal conversation JSON: %w (raw: %s)", err, truncate(decoded, 200))
	}
	return &conv, nil
}

// okCallTurnCreds выбирает из iceServers первую пару с непустыми
// username/credential — это и есть TURN-креды ОК — и её turn:-адреса.
//
// Записи stun: (без кредов) для TURN Allocate непригодны, их пропускаем.
// Порядок iceServers не гарантирован, поэтому ищем, а не берём [0].
func okCallTurnCreds(conv *okCallConversation) (user, pass string, turnURLs []string, err error) {
	if conv == nil {
		return "", "", nil, fmt.Errorf("conversation пустая")
	}
	for idx := range conv.ICEServers {
		srv := &conv.ICEServers[idx]
		if srv.Username == "" || srv.Credential == "" {
			continue
		}
		for _, u := range srv.URLs {
			u = strings.TrimSpace(u)
			lower := strings.ToLower(u)
			if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
				turnURLs = append(turnURLs, u)
			}
		}
		if len(turnURLs) == 0 {
			// Креды есть, а turn:-схемы в urls нет — отдаём как есть,
			// turnURLsToAddresses разберётся с префиксами.
			for _, u := range srv.URLs {
				if u = strings.TrimSpace(u); u != "" {
					turnURLs = append(turnURLs, u)
				}
			}
		}
		return srv.Username, srv.Credential, turnURLs, nil
	}
	return "", "", nil, fmt.Errorf("в iceServers нет записи с username/credential")
}

// okTurnURLsToAddresses приводит turn_server.urls к виду host:port.
//
// Срезается и схема (turn:/turns:), и query-хвост (?transport=udp): наш
// dialer ждёт чистый host:port, а turn: с параметрами дал бы невалидный адрес.
// Порт НЕ подставляем — ОК всегда называет его сам, а выдуманный 3478 увёл бы
// аллокацию на чужой порт.
func okTurnURLsToAddresses(urls []string) []string {
	out := make([]string, 0, len(urls))
	for _, urlStr := range urls {
		clean := strings.Split(strings.TrimSpace(urlStr), "?")[0]
		address := strings.TrimPrefix(strings.TrimPrefix(clean, "turn:"), "turns:")
		if address != "" {
			out = append(out, address)
		}
	}
	return out
}

// okCallsUnique отбрасывает дубликаты адресов с сохранением порядка.
//
// Порядок важен: первым в Addresses идёт тот релей, который ОК назвал первым,
// и наш credpool раздаёт адреса слотом по кругу — дубликат съел бы слот.
func okCallsUnique(in []string) []string {
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, s := range in {
		if _, ok := seen[s]; ok {
			continue
		}
		seen[s] = struct{}{}
		out = append(out, s)
	}
	return out
}

// Маркеры видимой капчи в ответе ОК.
//
// Проверяются только когда в ответе нет data-conversation-by-link: в
// подтверждённом флоу капча не встречалась, но если появится — автосолва мы не
// делаем (у ОК нет ни PoW, ни нашего WebView-моста), и врём про «мёртвую
// ссылку» тоже нельзя: это другой диагноз и другое действие пользователя.
var okCallCaptchaMarkers = []string{
	`id="captcha"`, `id='captcha'`, `class="captcha`, `class='captcha`,
	"captcha_v2", "checkboxcaptcha", "h-captcha", "captcha-challenge",
	"captcha_sid", "captcha_img",
}

// okCallPageHasCaptcha сообщает, что ответ ОК похож на страницу с капчей.
func okCallPageHasCaptcha(page string) bool {
	lower := strings.ToLower(page)
	if !strings.Contains(lower, "captcha") {
		return false
	}
	for _, marker := range okCallCaptchaMarkers {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

// okCallPageEnded сообщает, что звонок завершён/закрыт (признаки в HTML).
func okCallPageEnded(page string) bool {
	lower := strings.ToLower(page)
	for _, marker := range []string{
		"звонок заверш", "call has ended", "call was ended", "call ended",
		"conversation has ended", "conversation ended",
	} {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

// ─── HTTP-обвязка ОК ───

// okCallsThenOKCallHeaders — те же заголовки навигации Chrome, что отправляет
// браузер на лендинг и на POST-форму.
func okCallsThenOKCallHeaders(ua string) map[string]string {
	return map[string]string{
		"User-Agent":                ua,
		"Accept":                    "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8",
		"Accept-Language":           "ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7",
		"Accept-Encoding":           "gzip, deflate, br, zstd",
		"sec-ch-ua":                 `"Google Chrome";v="146", "Chromium";v="146", "Not?A_Brand";v="24"`,
		"sec-ch-ua-mobile":          "?0",
		"sec-ch-ua-platform":        `"macOS"`,
		"Sec-Fetch-Dest":            "document",
		"Sec-Fetch-Mode":            "navigate",
		"Sec-Fetch-Site":            "none",
		"Sec-Fetch-User":            "?1",
		"Upgrade-Insecure-Requests": "1",
	}
}

// okCallsJoinHeaders — заголовки POST-формы анонимного входа: навигация
// same-origin с лендинга, поэтому Site меняется, а Origin/Referer появляются.
func okCallsJoinHeaders(ua, referer string) map[string]string {
	h := okCallsThenOKCallHeaders(ua)
	h["Content-Type"] = "application/x-www-form-urlencoded"
	h["Origin"] = "https://ok.ru"
	h["Referer"] = referer
	h["Sec-Fetch-Site"] = "same-origin"
	return h
}

// okCallsDecodeBody распаковывает тело ответа по Content-Encoding.
//
// 🚨 Нужно из-за особенности fhttp: он прозрачно распаковывает gzip только
// когда САМ добавил Accept-Encoding. Мы отправляем «родной» Chrome-овский
// список (gzip, deflate, br, zstd), и в этом случае тело приходит как есть, а
// ok.ru отдаёт HTML сжатым.
//
// Кодировки применяются в ОБРАТНОМ порядке списка (RFC 9110: encodings listed
// in the order applied, so decode in reverse). Каждый шаг переиспользует
// readDecompressedBody — один декодер на проект, чтобы br/zstd не появились в
// двух местах с разным поведением.
func okCallsDecodeBody(raw []byte, contentEncoding string) ([]byte, error) {
	encodings := strings.Split(contentEncoding, ",")
	body := raw
	for i := len(encodings) - 1; i >= 0; i-- {
		encoding := strings.ToLower(strings.TrimSpace(encodings[i]))
		if encoding == "" || encoding == "identity" {
			continue
		}
		// deflate в дикой природе встречается и как zlib-обёртка (RFC 7230),
		// и как raw flate. turnplus разбирает оба; readDecompressedBody
		// принимает flate, поэтому zlib пробуем здесь и откатываемся на него.
		if encoding == "deflate" {
			decoded, err := decodeDeflateEither(body)
			if err != nil {
				return nil, err
			}
			body = decoded
			continue
		}
		decoded, err := readDecompressedBody(bytes.NewReader(body), encoding)
		if err != nil {
			return nil, fmt.Errorf("%s decode: %w", encoding, err)
		}
		body = decoded
	}
	return body, nil
}

// decodeDeflateEither разбирает deflate как zlib, а при неудаче — как raw
// flate. Оба варианта существуют в природе; выбирать один нельзя.
func decodeDeflateEither(body []byte) ([]byte, error) {
	if zr, err := zlib.NewReader(bytes.NewReader(body)); err == nil {
		decoded, readErr := io.ReadAll(zr)
		closeErr := zr.Close()
		if readErr != nil {
			return nil, fmt.Errorf("deflate(zlib) decode: %w", readErr)
		}
		if closeErr != nil {
			return nil, fmt.Errorf("deflate(zlib) close: %w", closeErr)
		}
		return decoded, nil
	}
	fr := flate.NewReader(bytes.NewReader(body))
	decoded, readErr := io.ReadAll(fr)
	closeErr := fr.Close()
	if readErr != nil {
		return nil, fmt.Errorf("deflate(raw) decode: %w", readErr)
	}
	if closeErr != nil {
		return nil, fmt.Errorf("deflate(raw) close: %w", closeErr)
	}
	return decoded, nil
}

// okCallsHTTPResponse — тело и статус ответа ОК.
type okCallsHTTPResponse struct {
	Body   []byte
	Status int
}

// okCallsClient builds the HTTP client for the ОК flow.
//
// 🚨 СВОЙ cookie-jar на каждый вызов, и это не оптимизация, а требование
// протокола: шаг 2 работает только с куками, выданными шагом 1. Общий
// singleton-клиент со своим jar-ом дал бы чужую сессию — а по опыту VK-пути
// (creds.go: shared jar → одинаковый токен на все слоты) ещё и слил бы квоты
// всех слотов в одну.
func okCallsClient() (tls_client.HttpClient, error) {
	return tls_client.NewHttpClient(
		tls_client.NewNoopLogger(),
		tls_client.WithTimeoutSeconds(int(okCallsRequestTimeout/time.Second)),
		tls_client.WithClientProfile(profiles.Chrome_146),
		tls_client.WithCookieJar(tls_client.NewCookieJar()),
	)
}

// okCallsDo выполняет запрос к ОК и возвращает распакованное тело целиком.
func okCallsDo(
	ctx context.Context,
	client tls_client.HttpClient,
	step, method, reqURL, body string,
	headers map[string]string,
) (*okCallsHTTPResponse, error) {
	var reader io.Reader
	if body != "" {
		reader = strings.NewReader(body)
	}
	req, err := fhttp.NewRequestWithContext(ctx, method, reqURL, reader)
	if err != nil {
		return nil, fmt.Errorf("%s: create request: %w", step, err)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}

	httpResp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%s: request failed: %w", step, err)
	}
	defer func() {
		if closeErr := httpResp.Body.Close(); closeErr != nil {
			log.Printf("okcalls: %s: close response body: %s", step, closeErr)
		}
	}()

	raw, err := io.ReadAll(httpResp.Body)
	if err != nil {
		return nil, fmt.Errorf("%s: read response: %w", step, err)
	}
	decoded := raw
	if encoding := httpResp.Header.Get("Content-Encoding"); encoding != "" {
		decodedBody, decErr := okCallsDecodeBody(raw, encoding)
		if decErr != nil {
			// Не роняем запрос из-за распаковки: если транспорт всё-таки отдал
			// готовое тело, разбор ниже сработает на сыром варианте.
			log.Printf("okcalls: %s: распаковка Content-Encoding=%q не удалась: %v", step, encoding, decErr)
		} else {
			decoded = decodedBody
		}
	}
	return &okCallsHTTPResponse{Body: decoded, Status: httpResp.StatusCode}, nil
}

// okCallsJoinQuery собирает query для POST /dk анонимного входа в звонок ОК.
func okCallsJoinQuery(token string) neturl.Values {
	q := neturl.Values{}
	q.Set("cmd", "VideoChatCall")
	q.Set("st.call.link", token)
	q.Set("st.call.dir", "JOINING")
	q.Set("st.call.ft", "CALL_AUDIO")
	q.Set("st.cmd", "anonymJoinCall")
	q.Set("st.location", "landing_anonym")
	return q
}

// okCallsHTTPStatusError классифицирует HTTP-статус ответа ОК.
//
// 404/410 — приглашение недействительно: это факт о ССЫЛКЕ, а не о сети,
// поэтому CallUnavailableError (неповторяемо, пул помечает приглашение
// нерабочим). Остальные 4xx/5xx — сбой на пути, повторяемый.
func okCallsHTTPStatusError(step string, status int) error {
	switch {
	case status == 404 || status == 410:
		return &CallUnavailableError{
			Code:    status,
			Message: fmt.Sprintf("ОК: HTTP %d — ссылка приглашения недействительна", status),
		}
	case status >= 400:
		return fmt.Errorf("%s: HTTP %d", step, status)
	}
	return nil
}

// okCallsCredsFunc позволяет подменить ОК-флоу в тестах (по аналогии с
// getCredsFunc): сами тесты сеть не дёргают.
var okCallsCredsFunc = getVKCredsViaOKCallsPath

// getVKCredsViaOKCallsPath получает TURN-креды через гостевой вход в звонок ОК.
// link — ОК-ссылка в любом допустимом виде, нормализация выполняется здесь.
func getVKCredsViaOKCallsPath(link string) (*TURNCreds, error) {
	canonical, token, ok := normalizeOKCallLink(link)
	if !ok {
		return nil, &CallUnavailableError{Message: "некорректная ОК-ссылка ok.ru/joincall/<token>"}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*okCallsRequestTimeout)
	defer cancel()

	const step1 = "step1 landing"
	const step2 = "step2 anonymJoinCall"

	name := generateName()
	ua := GetSessionUserAgent()

	client, err := okCallsClient()
	if err != nil {
		return nil, fmt.Errorf("okcalls: create tls client: %w", err)
	}
	log.Printf("okcalls: identity — name: %s, link=%s", name, canonical)

	// Шаг 1: лендинг приглашения — получаем анонимные куки (JSESSIONID и др.).
	landing, err := okCallsDo(ctx, client, step1, "GET", canonical, "", okCallsThenOKCallHeaders(ua))
	if err != nil {
		return nil, fmt.Errorf("okcalls: %w", err)
	}
	if statusErr := okCallsHTTPStatusError(step1, landing.Status); statusErr != nil {
		return nil, statusErr
	}
	log.Printf("okcalls: step1 OK, landing %d bytes (HTTP %d)", len(landing.Body), landing.Status)

	// Шаг 2: анонимный вход в звонок через POST-форму.
	joinURL := okDkEndpoint + "?" + okCallsJoinQuery(token).Encode()
	form := neturl.Values{}
	form.Set("st.call.anonymName", name)
	page, err := okCallsDo(ctx, client, step2, "POST", joinURL, form.Encode(),
		okCallsJoinHeaders(ua, canonical))
	if err != nil {
		return nil, fmt.Errorf("okcalls: %w", err)
	}
	if statusErr := okCallsHTTPStatusError(step2, page.Status); statusErr != nil {
		return nil, statusErr
	}
	log.Printf("okcalls: step2 OK, call page %d bytes (HTTP %d)", len(page.Body), page.Status)

	htmlPage := string(page.Body)

	// Шаг 3: разбор data-conversation-by-link из страницы звонка.
	if attr, found := extractHTMLAttrValue(htmlPage, "data-conversation-by-link"); found {
		conv, convErr := decodeOKCallConversation(attr)
		if convErr != nil {
			return nil, fmt.Errorf("okcalls: %w", convErr)
		}
		user, pass, turnURLs, credsErr := okCallTurnCreds(conv)
		if credsErr != nil {
			return nil, fmt.Errorf("okcalls: %w (conversationId=%q)", credsErr, conv.ConversationID)
		}
		log.Printf("okcalls: TURN creds: username=%s, urls=%d", user, len(turnURLs))
		for i, u := range turnURLs {
			log.Printf("okcalls: turn_url[%d]=%s", i, u)
		}
		addrs := okCallsUnique(okTurnURLsToAddresses(turnURLs))
		if len(addrs) == 0 {
			return nil, fmt.Errorf("okcalls: turn urls пусты после разбора: %v", turnURLs)
		}
		log.Printf("okcalls: SUCCESS, TURN urls=%d, conversationId=%s", len(addrs), conv.ConversationID)
		return &TURNCreds{
			Username:  user,
			Password:  pass,
			Address:   addrs[0],
			Addresses: addrs,
		}, nil
	}

	// data-conversation-by-link нет: капча / завершённый звонок / мёртвая
	// ссылка. Три разных диагноза — три разных действия пользователя.
	if okCallPageHasCaptcha(htmlPage) {
		log.Printf("okcalls: в ответе ОК появилась капча (автосолв не делаем)")
		return nil, fmt.Errorf("captcha_required: ОК показал капчу на анонимном входе в звонок")
	}
	if okCallPageEnded(htmlPage) {
		log.Printf("okcalls: звонок завершён/закрыт (ссылка недействительна)")
		return nil, &CallUnavailableError{Message: "ОК: звонок завершён или ссылка недействительна"}
	}
	log.Printf("okcalls: в ответе нет data-conversation-by-link: %s", truncate(strings.TrimSpace(htmlPage), 200))
	return nil, &CallUnavailableError{
		Message: "ОК: в ответе нет data-conversation-by-link — звонок завершён или ссылка недействительна",
	}
}

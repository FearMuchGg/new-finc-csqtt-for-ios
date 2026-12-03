package proxy

// Креды TURN для ОК через ВХОД В АККАУНТ (cookie-сессия), не гостем.
//
// Зачем
// -----
// 03.12.2026 ОК закрыл гостевой вход в звонки — тот самый, что делал
// creds_okcalls.go через anonymJoinCall. Гость отвечает страницей без
// data-conversation-by-link («Звонок не найден»). Аккаунт — другой случай:
// у сессии есть право войти в звонок, и веб-клиент ОК делает это тем же
// публичным POST /dk, отличающимся командой.
//
// Реализация повторяет наш рабочий VK-аккаунт (creds_vkcookie.go): cookie
// живёт в Keychain (Swift), приходит сюда строкой Cookie и отправляется в
// запросах к ok.ru. Отличие — какой именно запрос входа выполнять: у ОК
// гостевой cmd=anonymJoinCall, аккаунтный — joinCall; набор команд здесь
// перебирается, потому что имя команды у ОК не документировано, а цена
// ошибки — отсутствие кредов при живом аккаунте.
//
// 🚨 Cookie НИКОГДА не логируется и не попадает в отчёт об ошибке: это
// полноценный доступ к аккаунту.

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/url"
	"strings"
	"sync/atomic"
)

// ErrOKCookieRejected — ОК не принял сессию: истекла, отозвана или неполная.
// Отличается от сетевой ошибки тем, что повтор той же куки бессмысленен, и
// пользователю нужно войти заново.
var ErrOKCookieRejected = errors.New("ok cookie rejected: expired/invalid (re-login required)")

var (
	okCookieAuthEnabled atomic.Bool
	okCookieHeaderStore atomic.Value // string
	okCookieFatal       atomic.Value // string
)

// SetOKCookieAuth включает/выключает аккаунтный путь ОК и задаёт Cookie.
//
// Вызывается из моста (wgSetOKCookieAuth) при каждом коннекте: расширение
// читает Keychain само, поэтому «пустая строка» здесь означает не «выключить»,
// а «сессии нет» — и такой коннект должен честно упасть с просьбой войти.
func SetOKCookieAuth(enabled bool, cookieHeader string) {
	okCookieAuthEnabled.Store(enabled)
	okCookieHeaderStore.Store(strings.TrimSpace(cookieHeader))
	okCookieFatal.Store("")
}

// OKCookieAuthEnabled — включён ли аккаунтный путь ОК (для диагностики).
func OKCookieAuthEnabled() bool { return okCookieAuthEnabled.Load() }

// OKCookieFatal сообщает, почему аккаунтный путь фатально отказал ("" — нет).
func OKCookieFatal() string {
	if v, ok := okCookieFatal.Load().(string); ok {
		return v
	}
	return ""
}

func okCookieHeader() string {
	if v, ok := okCookieHeaderStore.Load().(string); ok {
		return v
	}
	return ""
}

// setOKCookieFatal фиксирует причину отказа сессии для статистики расширения
// (Stats.AuthError): приложение покажет «войдите заново» вместо бесконечных
// повторов. Пустая строка очищает состояние.
func setOKCookieFatal(reason string) { okCookieFatal.Store(strings.TrimSpace(reason)) }

func clearOKCookieFatal() { okCookieFatal.Store("") }

// okCookieJoinCommands — команды входа, которые пробуются по очереди.
//
// Порядок: сначала документированный гостевой (он же может работать для
// сессии — многие эндпоинты ОК не различают гостя и аккаунт по имени команды),
// затем аккаунтный, затем вариант без команды: веб-клиент в некоторых
// состояниях отправляет только st.call.* и полагается на сессию.
var okCookieJoinCommands = []string{"anonymJoinCall", "joinCall", ""}

// okCookieCredsFunc позволяет подменить аккаунтный флоу в тестах.
var okCookieCredsFunc = okCookieSeedCred

// okCookieSeedCred получает TURN-креды, входя в звонок с cookie-сессией ОК.
//
// Схема запросов та же, что у гостевого пути (creds_okcalls.go): лендинг
// приглашения → POST на ok.ru/dk → data-conversation-by-link. Отличаются
// Cookie и команда входа.
func okCookieSeedCred(link string) (*TURNCreds, error) {
	canonical, token, ok := normalizeOKCallLink(link)
	if !ok {
		return nil, &CallUnavailableError{Message: "некорректная ОК-ссылка ok.ru/joincall/<token>"}
	}
	cookie := okCookieHeader()
	if cookie == "" {
		return nil, fmt.Errorf("ok cookie auth: сессии нет: %w", ErrOKCookieRejected)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 3*okCallsRequestTimeout)
	defer cancel()

	ua := GetSessionUserAgent()
	client, err := okCallsClient()
	if err != nil {
		return nil, fmt.Errorf("okcookie: create tls client: %w", err)
	}

	// Заголовки гостевого пути + Cookie. Остальное (UA, sec-ch-ua, язык)
	// оставляем как есть: ОК одинаково ждёт браузер и от гостя, и от аккаунта.
	landingHeaders := okCallsThenOKCallHeaders(ua)
	landingHeaders["Cookie"] = cookie

	log.Printf("okcookie: вход в звонок %s под аккаунтом (cookie %d байт, имена: %s)",
		shortOKLink(canonical), len(cookie), okCookieNames(cookie))

	// Шаг 1: лендинг. Именно здесь проявляется недействительная сессия: ОК
	// отвечает редиректом на страницу входа или ставит новую анонимную сессию.
	landing, err := okCallsDo(ctx, client, "okcookie landing", "GET", canonical, "", landingHeaders)
	if err != nil {
		return nil, fmt.Errorf("okcookie: %w", err)
	}
	if landing.Status == 401 || landing.Status == 403 {
		okCookieFatal.Store("ОК отклонил сессию (HTTP " + fmt.Sprint(landing.Status) + ")")
		return nil, fmt.Errorf("okcookie: HTTP %d: %w", landing.Status, ErrOKCookieRejected)
	}
	if statusErr := okCallsHTTPStatusError("okcookie landing", landing.Status); statusErr != nil {
		return nil, statusErr
	}
	// Признак страницы входа на ЛЕНДИНГЕ не проверяем: у ОК форма входа
	// присутствует в разметке и у страницы приглашения (модальное окно), так
	// что проверка давала ложный «войдите заново» ещё до звонка. Настоящий
	// диагноз даёт ответ на вход в звонок ниже.

	// Шаг 2: вход в звонок под сессией — перебором команд.
	var lastPage string
	for _, cmd := range okCookieJoinCommands {
		q := okCallsJoinQuery(token)
		if cmd == "" {
			q.Del("st.cmd")
		} else {
			q.Set("st.cmd", cmd)
		}
		joinURL := okDkEndpoint + "?" + q.Encode()
		form := url.Values{}
		form.Set("st.call.anonymName", generateName())
		headers := okCallsJoinHeaders(ua, canonical)
		headers["Cookie"] = cookie

		page, perr := okCallsDo(ctx, client, "okcookie join["+cmd+"]", "POST", joinURL, form.Encode(), headers)
		if perr != nil {
			return nil, fmt.Errorf("okcookie: %w", perr)
		}
		if page.Status == 401 || page.Status == 403 {
			okCookieFatal.Store("ОК отклонил сессию при входе в звонок")
			return nil, fmt.Errorf("okcookie: HTTP %d: %w", page.Status, ErrOKCookieRejected)
		}
		if statusErr := okCallsHTTPStatusError("okcookie join", page.Status); statusErr != nil {
			return nil, statusErr
		}
		html := string(page.Body)
		lastPage = html

		// 🚨 Сначала ищем ДАННЫЕ ЗВОНОКА и только потом диагностируем вход:
		// форма логина присутствует в разметке и у нормальной страницы ОК
		// (модальное окно), поэтому обратный порядок давал ложный «войдите
		// заново» на рабочем ответе — ровно то, что увидел пользователь.
		if attr, found := extractHTMLAttrValue(html, "data-conversation-by-link"); found {
			conv, convErr := decodeOKCallConversation(attr)
			if convErr != nil {
				return nil, fmt.Errorf("okcookie: %w", convErr)
			}
			user, pass, turnURLs, credsErr := okCallTurnCreds(conv)
			if credsErr != nil {
				return nil, fmt.Errorf("okcookie: %w (conversationId=%q)", credsErr, conv.ConversationID)
			}
			addrs := okCallsUnique(okTurnURLsToAddresses(turnURLs))
			if len(addrs) == 0 {
				return nil, fmt.Errorf("okcookie: turn urls пусты после разбора: %v", turnURLs)
			}
			log.Printf("okcookie: SUCCESS через %q, TURN urls=%d, conversationId=%s",
				cmd, len(addrs), conv.ConversationID)
			return &TURNCreds{
				Username:  user,
				Password:  pass,
				Address:   addrs[0],
				Addresses: addrs,
			}, nil
		}
		if okLoginPage(html) {
			okCookieFatal.Store("ОК просит войти заново")
			return nil, fmt.Errorf("okcookie: ОК показывает страницу входа: %w", ErrOKCookieRejected)
		}
		log.Printf("okcookie: команда %q не дала data-conversation-by-link", cmd)
	}

	// Ни одна команда не дала страницу звонка. Диагноз по телу последней:
	// завершённый звонок — факт о ссылке, всё остальное — про сессию.
	if okCallPageEnded(lastPage) {
		return nil, &CallUnavailableError{Message: "ОК: звонок завершён или ссылка недействительна"}
	}
	okCookieFatal.Store("ОК не пустил в звонок под сессией")
	return nil, fmt.Errorf("okcookie: вход под аккаунтом не дал кредов (страница %d байт: %s): %w",
		len(lastPage), truncate(strings.TrimSpace(lastPage), 160), ErrOKCookieRejected)
}

// okCookieNames перечисляет ИМЕНА cookie из заголовка — без значений.
//
// Зачем в логе: по именам видно, пришла ли авторизованная сессия ОК или
// анонимный набор. Сами значения — это доступ к аккаунту, и в vpn.log их быть
// не должно ни при каких условиях.
func okCookieNames(header string) string {
	parts := strings.Split(header, ";")
	names := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if i := strings.IndexByte(p, '='); i > 0 {
			names = append(names, p[:i])
		}
	}
	if len(names) == 0 {
		return "нет"
	}
	return strings.Join(names, ",")
}

// okLoginPage сообщает, что ответ ОК — страница входа, а не звонок.
//
// 🚨 Только характерные маркеры формы входа. Слово «login» само по себе
// встречается в любом HTML ok.ru (ссылки в шапке), и проверка по нему
// объявляла бы отказом любую нормальную страницу.
func okLoginPage(page string) bool {
	lower := strings.ToLower(page)
	markers := []string{
		`name="st.email"`,
		`name='st.email'`,
		`id="field_email"`,
		`id='field_email'`,
	}
	for _, m := range markers {
		if strings.Contains(lower, m) {
			return true
		}
	}
	return false
}
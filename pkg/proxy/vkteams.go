package proxy

// Автономный fallback VK Teams: добыча TURN-кредов без подписки и без VK-ссылки.
//
// 🎯 Зачем: в режиме TURNPLUS пул получает готовый набор из creds-pool.json.
// Когда набор исчерпан (или кончился срок), а новых взять неоткуда — VKLink и
// OKLinks пусты — пул раньше шёл минтить креды по пустой VK-ссылке, получал
// 9005 «anonymous calls are disabled» и останавливал туннель. Этот файл даёт
// третий путь: гостевая сессия VK Teams, из которой приходит готовый
// join_link и turn_server.
//
// 🔒 Инвариант: fallback НЕ вызывается, когда есть VK- или ОК-ссылки, и не
// подменяет их ошибки. Он только закрывает случай «добывать больше нечем».
//
// Источник поведения — android-open/wdtt-go/creds_vkteams_fallback.go
// (mintPayload): пять шагов, ровно тот же набор параметров.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
)

const (
	vkTeamsMyteamBase  = "https://u.myteam.vmailru.net"
	vkTeamsOKCDNBase   = "https://calls.okcdn.ru"
	vkTeamsAPIVersion  = "v149"
	vkTeamsAppKey      = "CIAPPDKGDIHBABABA"
	vkTeamsClientType  = "SDK_JS"
	vkTeamsClientVer   = "1.1"
	vkTeamsGuestScope  = "calls/probe"
	vkTeamsTeamCaps    = "094613584C7F11D18222444553540000,0946135C4C7F11D18222444553540000"
	vkTeamsSessTimeout = "2592000"
	vkTeamsGuestName   = "Гость"
	vkTeamsWIMKey      = "ic1zmlWFTdkiTnkL"
	vkTeamsTimeout     = 25 * time.Second
	// 🚨 UA и TLS-отпечаток должны быть парой. Android-клиент ходит через
	// BrowserTLS (bogdanfinn/tls-client, профиль Chrome) с Chrome-UA — иначе
	// DPI в сетях с фильтрацией видит «не-браузерный» ClientHello и рвёт
	// соединение (`read: connection reset by peer`) на первом же POST.
	vkTeamsUserAgent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 " +
		"(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

// vkTeamsHTTP — клиент с таймаутом, БРАУЗЕРНЫМ TLS и cookie jar.
//
// 🎯 Перенос из Android (`creds_vkteams_fallback.go`, `BrowserTLS: true`):
//   - транспорт — uTLS с Chrome-отпечатком. Обычный Go-TLS получает
//     `connection reset by peer` от DPI на первом POST к u.myteam.vmailru.net;
//   - cookie jar обязателен: сессия VK Teams держится на cookie между шагами
//     (guest → startSession → getAuthToken → …), без него второй шаг идёт
//     «с чистого листа» и падает.
func vkTeamsHTTP() *http.Client {
	jar, _ := cookiejar.New(nil)
	return &http.Client{
		Timeout:   vkTeamsTimeout,
		Transport: newChromeTransport(),
		Jar:       jar,
	}
}

// vkTeamsSetHeaders — набор заголовков из Android `vkTeamsBrowserHeaders`:
// без Origin/Referer/Sec-Fetch запрос выглядит не как браузерный, даже при
// верном TLS-отпечатке, и легко отличается фильтром.
//
// Accept-Encoding не ставим вручную: Go сам добавит gzip и распакует ответ.
func vkTeamsSetHeaders(req *http.Request, contentType string, extra map[string]string) {
	req.Header.Set("User-Agent", vkTeamsUserAgent)
	req.Header.Set("Accept", "*/*")
	req.Header.Set("Accept-Language", "ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7")
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	req.Header.Set("Origin", "https://myteam.mail.ru")
	req.Header.Set("Referer", "https://myteam.mail.ru/")
	req.Header.Set("sec-ch-ua", `"Chromium";v="131", "Not_A Brand";v="24", "Google Chrome";v="131"`)
	req.Header.Set("sec-ch-ua-mobile", "?0")
	req.Header.Set("sec-ch-ua-platform", `"Linux"`)
	req.Header.Set("Sec-Fetch-Dest", "empty")
	req.Header.Set("Sec-Fetch-Mode", "cors")
	req.Header.Set("Sec-Fetch-Site", "cross-site")
	for k, v := range extra {
		req.Header.Set(k, v)
	}
}

// fetchVKTeamsCreds проходит гостевой вход VK Teams и возвращает один набор
// TURN-кредов (username/password/адреса), пригодный для пула.
//
// markerPath — куда положить след попытки (пусто — не пишем). След пишется на
// ЛЮБОМ исходе: «ok» с адресами и сроком либо «fail» с причиной. Только так
// приложение может отличить «креды действительно пришли из VK Teams» от
// «fallback пробовали и не смогли».
func fetchVKTeamsCreds(ctx context.Context, markerPath string) (creds *TURNCreds, err error) {
	defer func() { writeVKTeamsOutcome(markerPath, creds, err) }()
	client := vkTeamsHTTP()
	now := time.Now()
	deviceID := uuid.NewString()

	// 1. Гостевая сессия VK Teams (аккаунт не нужен).
	guestBody, err := json.Marshal(map[string]any{
		"reqId": vkTeamsReqID(now),
		"params": map[string]any{
			"name":   vkTeamsGuestName,
			"scopes": []string{vkTeamsGuestScope},
		},
	})
	if err != nil {
		return nil, fmt.Errorf("vkteams: guest body: %w", err)
	}
	guest, err := vkTeamsPostJSON(ctx, client, vkTeamsMyteamBase+"/api/"+vkTeamsAPIVersion+"/rapi/auth/guest", guestBody, nil)
	if err != nil {
		return nil, err
	}
	token := vkTeamsDigString(guest, "results", "token")
	sn := vkTeamsDigString(guest, "results", "sn")
	if token == "" {
		return nil, fmt.Errorf("vkteams: нет гостевого токена в ответе")
	}

	// 2. WIM-сессия -> aimsid.
	form := url.Values{}
	form.Set("ts", strconv.FormatInt(now.Unix(), 10))
	form.Set("a", token)
	form.Set("userSn", sn)
	form.Set("k", vkTeamsWIMKey)
	form.Set("view", "online")
	form.Set("clientName", "webVKTeams")
	form.Set("language", "ru-RU")
	form.Set("deviceId", deviceID)
	form.Set("sessionTimeout", vkTeamsSessTimeout)
	form.Set("assertCaps", vkTeamsTeamCaps)
	form.Set("events", "myInfo,presence,webrtcMsg")
	sess, err := vkTeamsPostForm(ctx, client, vkTeamsMyteamBase+"/api/"+vkTeamsAPIVersion+"/wim/aim/startSession", form, nil)
	if err != nil {
		return nil, err
	}
	aimsid := vkTeamsDigString(sess, "response", "data", "aimsid")
	if aimsid == "" {
		return nil, fmt.Errorf("vkteams: нет aimsid в ответе")
	}

	// 3. Токен для звонков.
	callBody, err := json.Marshal(map[string]any{
		"reqId":  vkTeamsReqID(now),
		"aimsid": aimsid,
	})
	if err != nil {
		return nil, fmt.Errorf("vkteams: call body: %w", err)
	}
	call, err := vkTeamsPostJSON(ctx, client, vkTeamsMyteamBase+"/api/"+vkTeamsAPIVersion+"/rapi/okcalls/getAuthToken", callBody,
		map[string]string{"X-Teams-Aimsid": aimsid})
	if err != nil {
		return nil, err
	}
	callsToken := vkTeamsDigString(call, "results", "token")
	if callsToken == "" {
		return nil, fmt.Errorf("vkteams: нет токена звонков в ответе")
	}

	// 4. Анонимный вход в OK Calls -> session_key.
	sessionData, err := json.Marshal(map[string]any{
		"version":        3,
		"device_id":      deviceID,
		"client_version": vkTeamsClientVer,
		"client_type":    vkTeamsClientType,
		"auth_token":     callsToken,
	})
	if err != nil {
		return nil, fmt.Errorf("vkteams: session_data: %w", err)
	}
	loginForm := url.Values{}
	loginForm.Set("method", "auth.anonymLogin")
	loginForm.Set("application_key", vkTeamsAppKey)
	loginForm.Set("format", "JSON")
	loginForm.Set("session_data", string(sessionData))
	login, err := vkTeamsPostForm(ctx, client, vkTeamsOKCDNBase+"/fb.do", loginForm, nil)
	if err != nil {
		return nil, err
	}
	if apiErr := vkTeamsClassifyOKError(login); apiErr != nil {
		return nil, apiErr
	}
	sessionKey := vkTeamsDigString(login, "session_key")
	if sessionKey == "" {
		return nil, fmt.Errorf("vkteams: нет session_key в ответе")
	}

	// 5. Старт разговора -> join_link + готовые TURN-креды.
	startForm := url.Values{}
	startForm.Set("method", "vchat.startConversation")
	startForm.Set("application_key", vkTeamsAppKey)
	startForm.Set("format", "JSON")
	startForm.Set("session_key", sessionKey)
	startForm.Set("anonymToken", callsToken)
	startForm.Set("conversationId", uuid.NewString())
	startForm.Set("isVideo", "true")
	startForm.Set("protocolVersion", "6")
	startForm.Set("createJoinLink", "true")
	conv, err := vkTeamsPostForm(ctx, client, vkTeamsOKCDNBase+"/fb.do", startForm, nil)
	if err != nil {
		return nil, err
	}
	if apiErr := vkTeamsClassifyOKError(conv); apiErr != nil {
		return nil, apiErr
	}

	joinLink, _ := conv["join_link"].(string)
	// Хэш звонка — id после "join/"; он же нужен пулу как идентификатор.
	code := parseVKLinkID(joinLink)
	if code == "" {
		return nil, fmt.Errorf("vkteams: в ответе нет join_link")
	}
	user := vkTeamsDigString(conv, "turn_server", "username")
	pass := vkTeamsDigString(conv, "turn_server", "credential")
	urls := vkTeamsStringList(vkTeamsDig(conv, "turn_server", "urls"))
	if user == "" || pass == "" || len(urls) == 0 {
		return nil, fmt.Errorf("vkteams: неполный turn_server в ответе")
	}
	addrs := vkTeamsTurnAddresses(urls)
	if len(addrs) == 0 {
		return nil, fmt.Errorf("vkteams: адреса TURN пусты после разбора")
	}

	log.Printf("vkteams: fallback успешен, %d адрес(ов), кред до %s", len(addrs), expiryText(user))
	return &TURNCreds{
		Username:  user,
		Password:  pass,
		Address:   addrs[0],
		Addresses: addrs,
	}, nil
}

// vkTeamsTurnAddresses приводит адреса из ответа к виду host:port: пул ждёт
// именно его, а VK Teams отдаёт turn:/turns: с query-параметрами.
func vkTeamsTurnAddresses(urls []string) []string {
	out := make([]string, 0, len(urls))
	for _, raw := range urls {
		clean := raw
		if i := strings.IndexByte(clean, '?'); i >= 0 {
			clean = clean[:i]
		}
		clean = strings.TrimPrefix(clean, "turn:")
		clean = strings.TrimPrefix(clean, "turns:")
		if clean != "" {
			out = append(out, clean)
		}
	}
	return out
}

// CheckVKTeamsFallback — ручная проверка канала: один проход гостевой сессии.
//
// 🎯 Вызывается кнопкой в приложении: человек хочет убедиться, что VK Teams
// доступен в текущей сети, И чтобы добытые креды реально пошли в дело.
// Поэтому после успеха набор записывается в файлы пула (нативный и csqtt) —
// иначе кнопка лишь показывала бы маркер, а пул о кредах не знал.
//
// Возвращает: число адресов, признак «записано в пул», ошибку. В cookie-режиме
// (VK-аккаунт) запись НЕ делается: пул ждёт cookie-идентичность, а набор
// VK Teams анонимный, и файл был бы молча отброшен при чтении.
func CheckVKTeamsFallback(ctx context.Context, cachePath string) (int, bool, error) {
	creds, err := fetchVKTeamsCreds(ctx, vkTeamsMarkerPath(cachePath))
	if err != nil {
		return 0, false, err
	}
	mode := credCacheModeNow()
	if mode != credCacheModeAnon {
		annotateVKTeamsMark(vkTeamsMarkerPath(cachePath), false, mode)
		return len(creds.Addresses), false, nil
	}
	if err := writeVKTeamsPool(cachePath, creds, mode); err != nil {
		annotateVKTeamsMark(vkTeamsMarkerPath(cachePath), false, mode)
		return len(creds.Addresses), false, err
	}
	annotateVKTeamsMark(vkTeamsMarkerPath(cachePath), true, mode)
	return len(creds.Addresses), true, nil
}

// writeVKTeamsPool кладёт добытый набор в файлы пула.
//
// 🚨 Формат — тот же credCacheFile v2, что пишет сам пул: иначе loadFromDisk
// отбросит файл по версии. mode обязателен: при несовпадении пул игнорирует
// содержимое и перезаписывает файл своими слотами.
//
// Пишем в ДВА файла: нативный пул и csqtt-пул (у csqtt свой файл), иначе
// csqtt-сервер кредов не увидит. Атомарно (tmp + rename) и с правами 0600 —
// как saveToDisk, чтобы убийство процесса не оставило половину файла.
func writeVKTeamsPool(cachePath string, creds *TURNCreds, mode string) error {
	if cachePath == "" || creds == nil || len(creds.Addresses) == 0 {
		return nil
	}
	newEntries := make([]credCacheEntry, 0, len(creds.Addresses))
	for i, addr := range creds.Addresses {
		newEntries = append(newEntries, credCacheEntry{
			Slot:      i,
			Address:   addr,
			Addresses: creds.Addresses,
			Username:  creds.Username,
			Password:  creds.Password,
		})
	}
	now := time.Now().Unix()
	csqttPath := filepath.Join(filepath.Dir(cachePath), "creds-pool-csqtt.json")
	// 🚨 Не затираем живые креды: если в файлах пула есть неистёкшие записи
	// (например, набор подписки), fallback добавляет свои в свободные слоты,
	// а не заменяет файл целиком. Иначе ручной запрос в момент, когда минтер
	// просто недоступен, уничтожил бы рабочий набор.
	entries := newEntries
	keep := append(livePoolEntries(cachePath, mode, now), livePoolEntries(csqttPath, mode, now)...)
	if len(keep) > 0 {
		entries = mergePoolEntries(keep, newEntries)
	}
	file := credCacheFile{
		Version: credCacheVersion,
		SavedAt: now,
		Mode:    mode,
		Creds:   entries,
	}
	data, err := json.MarshalIndent(file, "", "  ")
	if err != nil {
		return fmt.Errorf("vkteams: сериализация пула: %w", err)
	}
	paths := []string{
		cachePath,
		csqttPath,
	}
	var firstErr error
	for _, path := range paths {
		tmp := path + ".tmp"
		_ = os.Remove(tmp)
		if err := os.WriteFile(tmp, data, 0o600); err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("vkteams: запись %s: %w", path, err)
			}
			continue
		}
		if err := os.Rename(tmp, path); err != nil {
			_ = os.Remove(tmp)
			if firstErr == nil {
				firstErr = fmt.Errorf("vkteams: переименование %s: %w", path, err)
			}
		}
	}
	return firstErr
}

// livePoolEntries — неистёкшие записи файла пула.
//
// 🎯 Нужны, чтобы fallback дополнял набор, а не заменял его: истёкшие креды
// подписки бесполезны, а живые — терять нельзя.
func livePoolEntries(path, mode string, now int64) []credCacheEntry {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var f credCacheFile
	if json.Unmarshal(data, &f) != nil {
		return nil
	}
	if f.Version != credCacheVersion {
		return nil
	}
	fileMode := f.Mode
	if fileMode == "" {
		fileMode = credCacheModeAnon
	}
	if fileMode != mode {
		return nil
	}
	out := make([]credCacheEntry, 0, len(f.Creds))
	for _, e := range f.Creds {
		if expiryUnix(e.Username) > now+60 {
			out = append(out, e)
		}
	}
	return out
}

// mergePoolEntries — живые записи сохраняют свои слоты, новые занимают
// свободные. Дубли по (username, address) отбрасываются: один набор VK Teams
// не должен лежать дважды.
func mergePoolEntries(keep, add []credCacheEntry) []credCacheEntry {
	used := make(map[int]bool, len(keep))
	seen := make(map[string]bool, len(keep))
	out := make([]credCacheEntry, 0, len(keep)+len(add))
	for _, e := range keep {
		used[e.Slot] = true
		seen[e.Username+"|"+e.Address] = true
		out = append(out, e)
	}
	next := 0
	for _, e := range add {
		key := e.Username + "|" + e.Address
		if seen[key] {
			continue
		}
		for used[next] {
			next++
		}
		e.Slot = next
		used[next] = true
		seen[key] = true
		out = append(out, e)
	}
	return out
}

// vkTeamsRecentMintWindow — сколько после успешного fallback новую гостевую
// сессию не открываем: набор уже в файлах пула, а лишний звонок тратит ресурс.
const vkTeamsRecentMintWindow = 5 * time.Minute

// recentlyMintedVKTeams — набор добыт менее 5 минут назад и ещё жив.
//
// 🎯 Автоматика не должна открывать новую сессию на каждый Connect, пока
// предыдущий набор годен: пул всё равно возьмёт креды из файла.
func recentlyMintedVKTeams(cachePath string) bool {
	path := vkTeamsMarkerPath(cachePath)
	if path == "" {
		return false
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var m vkTeamsFallbackMark
	if json.Unmarshal(data, &m) != nil {
		return false
	}
	now := time.Now()
	if m.Status != "ok" || m.ExpiresAt <= now.Unix() {
		return false
	}
	return now.Unix()-m.At < int64(vkTeamsRecentMintWindow.Seconds())
}

// annotateVKTeamsMark дописывает в маркер «применено ли» и в каком режиме:
// UI показывает это дословно, чтобы «получены» не путалось с «действуют».
func annotateVKTeamsMark(markerPath string, applied bool, mode string) {
	if markerPath == "" {
		return
	}
	data, err := os.ReadFile(markerPath)
	if err != nil {
		return
	}
	var mark vkTeamsFallbackMark
	if err := json.Unmarshal(data, &mark); err != nil {
		return
	}
	mark.Applied = &applied
	mark.Mode = mode
	out, err := json.Marshal(mark)
	if err != nil {
		return
	}
	tmp := markerPath + ".tmp"
	if err := os.WriteFile(tmp, out, 0o644); err != nil {
		return
	}
	if err := os.Rename(tmp, markerPath); err != nil {
		_ = os.Remove(tmp)
	}
}

// vkTeamsPostJSON — POST с JSON-телом; ошибка содержит HTTP-код, чтобы выше
// можно было отличить «подписка отозвана» от «сеть недоступна».
func vkTeamsPostJSON(ctx context.Context, client *http.Client, endpoint string, body []byte, hdr map[string]string) (map[string]any, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(string(body)))
	if err != nil {
		return nil, fmt.Errorf("vkteams: запрос: %w", err)
	}
	vkTeamsSetHeaders(req, "application/json", hdr)
	return vkTeamsDo(client, req)
}

// vkTeamsPostForm — POST с form-urlencoded.
func vkTeamsPostForm(ctx context.Context, client *http.Client, endpoint string, form url.Values, hdr map[string]string) (map[string]any, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, fmt.Errorf("vkteams: запрос: %w", err)
	}
	vkTeamsSetHeaders(req, "application/x-www-form-urlencoded", hdr)
	return vkTeamsDo(client, req)
}

func vkTeamsDo(client *http.Client, req *http.Request) (map[string]any, error) {
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("vkteams: %s: %w", req.URL.Host, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, fmt.Errorf("vkteams: чтение ответа: %w", err)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, fmt.Errorf("vkteams: %s ответил HTTP %d", req.URL.Host, resp.StatusCode)
	}
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		return nil, fmt.Errorf("vkteams: разбор ответа: %w", err)
	}
	return out, nil
}

// vkTeamsClassifyOKError превращает error в ответе OK Calls в ошибку с кодом:
// по нему вызывающий отличает «звонки отключены» от временного сбоя.
func vkTeamsClassifyOKError(resp map[string]any) error {
	raw, ok := resp["error"]
	if !ok || raw == nil {
		return nil
	}
	if m, ok := raw.(map[string]any); ok {
		code := intOf(m["error_code"])
		msg, _ := m["error_msg"].(string)
		if code != 0 || msg != "" {
			return fmt.Errorf("vkteams: OK error %d: %s", code, msg)
		}
	}
	return fmt.Errorf("vkteams: OK вернул ошибку")
}

func vkTeamsDig(m map[string]any, path ...string) any {
	var cur any = m
	for _, key := range path {
		obj, ok := cur.(map[string]any)
		if !ok {
			return nil
		}
		cur = obj[key]
	}
	return cur
}

func vkTeamsDigString(m map[string]any, path ...string) string {
	switch v := vkTeamsDig(m, path...).(type) {
	case string:
		return v
	case float64:
		return strconv.FormatInt(int64(v), 10)
	default:
		return ""
	}
}

func vkTeamsStringList(v any) []string {
	list, ok := v.([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(list))
	for _, item := range list {
		if s, ok := item.(string); ok && s != "" {
			out = append(out, s)
		}
	}
	return out
}

func intOf(v any) int {
	switch n := v.(type) {
	case float64:
		return int(n)
	case int:
		return n
	case string:
		if parsed, err := strconv.Atoi(n); err == nil {
			return parsed
		}
	}
	return 0
}

// vkTeamsReqID — идентификатор запроса вида "<unix>.<counter>".
func vkTeamsReqID(now time.Time) string {
	return fmt.Sprintf("%d.%06d", now.Unix(), now.Nanosecond()/1000)
}

// vkTeamsFallbackMark — след ПОПЫТКИ fallback на диске.
//
// 🎯 Приложение показывает точное состояние: «взялись» (ok, адреса, срок) или
// «не взялись» (fail, причина). Наличие файла само по себе ничего не значит —
// только поле status вместе с временем и сроком.
type vkTeamsFallbackMark struct {
	Status    string   `json:"status"`               // "ok" | "fail"
	At        int64    `json:"at"`                   // когда была попытка (unix)
	ExpiresAt int64    `json:"expires_at,omitempty"` // срок креда (unix), только ok
	Addresses []string `json:"addresses,omitempty"`  // нормализованные host:port, только ok
	Tool      string   `json:"tool"`                 // "vk-teams"
	Error     string   `json:"error,omitempty"`      // причина, только fail
	// Applied — попали ли креды в файл пула (иначе они только «получены»).
	Applied *bool `json:"applied,omitempty"`
	// Mode — режим кэша, в котором писали: "anon" | "cookie".
	Mode string `json:"mode,omitempty"`
}

// writeVKTeamsOutcome пишет маркер на любом исходе. Ошибка записи не влияет на
// работу: это диагностика.
func writeVKTeamsOutcome(path string, creds *TURNCreds, err error) {
	if path == "" {
		return
	}
	mark := vkTeamsFallbackMark{At: time.Now().Unix(), Tool: "vk-teams"}
	if err != nil {
		mark.Status = "fail"
		mark.Error = err.Error()
	} else if creds != nil && len(creds.Addresses) > 0 {
		mark.Status = "ok"
		mark.ExpiresAt = expiryUnix(creds.Username)
		mark.Addresses = creds.Addresses
	} else {
		mark.Status = "fail"
		mark.Error = "пустой набор кредов"
	}
	data, marshalErr := json.Marshal(mark)
	if marshalErr != nil {
		log.Printf("vkteams: маркер не сериализуется: %v", marshalErr)
		return
	}
	tmp := path + ".tmp"
	if writeErr := os.WriteFile(tmp, data, 0o644); writeErr != nil {
		log.Printf("vkteams: маркер не записан: %v", writeErr)
		return
	}
	if renameErr := os.Rename(tmp, path); renameErr != nil {
		log.Printf("vkteams: маркер не переименован: %v", renameErr)
	}
}

// vkTeamsMarkerPath — файл маркера рядом с файлом пула (общий App Group).
// Пустой cachePath означает «персистентность выключена» — тогда и маркера нет.
func vkTeamsMarkerPath(cachePath string) string {
	if cachePath == "" {
		return ""
	}
	return filepath.Join(filepath.Dir(cachePath), "vkteams-fallback.json")
}

// expiryUnix вытаскивает unix-срок из username "<exp>:<key>"; 0 — не разобрать.
func expiryUnix(username string) int64 {
	if i := strings.IndexByte(username, ':'); i > 0 {
		if exp, err := strconv.ParseInt(username[:i], 10, 64); err == nil {
			return exp
		}
	}
	return 0
}

// expiryText печатает срок из username "<unix_exp>:<key>" для лога; сами
// креды в лог не попадают.
func expiryText(username string) string {
	if i := strings.IndexByte(username, ':'); i > 0 {
		if exp, err := strconv.ParseInt(username[:i], 10, 64); err == nil {
			return time.Unix(exp, 0).Format("15:04")
		}
	}
	return "?"
}

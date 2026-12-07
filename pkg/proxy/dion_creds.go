package proxy

// DION как источник TURN-кредов.
//
// 🎯 Протокол публичного веб-клиента DION: найти комнату → зарегистрировать
// гостя → подписаться на signaling конференции → забрать `ice_servers` и
// использовать их `turn:`-эндпоинты. Это ИСТОЧНИК КРЕДОВ, а не видеотуннель.
//
// 🚨 Полная независимость от VK: ни аккаунта, ни капчи, ни кэша VK-кредов.
// Если комната недоступна, соединение обязано упасть с понятной ошибкой, а не
// молча уйти в VK-путь.

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

// DIONAutoLink — «создай временную комнату сам» (нужна авторизация создателя).
const DIONAutoLink = "dion:auto"

// IsDIONLink отвечает, похожа ли строка на ссылку DION вообще.
func IsDIONLink(link string) bool {
	u, err := url.Parse(strings.TrimSpace(link))
	return err == nil && (strings.EqualFold(u.Scheme, "dion") ||
		(strings.EqualFold(u.Scheme, "https") && strings.EqualFold(u.Hostname(), "dion.vc")))
}

// NormalizeDIONLink приводит ссылку к `dion://<room>`.
//
// 🚨 Чужой URL никогда не трактуется как комната DION: принимаются только
// `dion://event/<room>`, `dion://<room>` и `https://dion.vc/event/<room>`.
func NormalizeDIONLink(link string) (string, error) {
	link = strings.TrimSpace(link)
	if link == DIONAutoLink {
		return link, nil
	}
	room := link
	if strings.Contains(link, ":") || strings.Contains(link, "/") {
		u, err := url.Parse(link)
		if err != nil || u.User != nil || u.Port() != "" {
			return "", errors.New("DION: некорректная ссылка на комнату")
		}
		switch {
		case strings.EqualFold(u.Scheme, "dion") && strings.EqualFold(u.Host, "event") && strings.HasPrefix(u.Path, "/"):
			room = strings.TrimPrefix(u.Path, "/")
		case strings.EqualFold(u.Scheme, "dion") && u.Host != "" && u.Path == "":
			room = u.Host
		case strings.EqualFold(u.Scheme, "https") && strings.EqualFold(u.Host, "dion.vc") && strings.HasPrefix(u.Path, "/event/"):
			room = strings.TrimPrefix(u.Path, "/event/")
		default:
			return "", errors.New("DION: используйте https://dion.vc/event/<room> или dion://<room>")
		}
	}
	if len(room) == 0 || len(room) > 256 {
		return "", errors.New("DION: некорректный идентификатор комнаты")
	}
	for _, r := range room {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_') {
			return "", errors.New("DION: некорректный идентификатор комнаты")
		}
	}
	return "dion://" + room, nil
}

// GetDIONCreds — разовый запрос по РУЧНОЙ ссылке (совместимость и тесты).
//
// 🚨 Автоматический режим (`dion:auto`) сюда не ходит: там нужна
// DIONSession, чтобы все воркеры делили одну комнату и один дедлайн.
func GetDIONCreds(ctx context.Context, link string) (*TURNCreds, error) {
	if link == DIONAutoLink {
		return nil, errors.New("DION: автоматическому режиму нужна DIONSession")
	}
	canonical, err := NormalizeDIONLink(link)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	connector := newDIONConnector()
	defer connector.close()
	return fetchDIONCreds(ctx, strings.TrimPrefix(canonical, "dion://"), connector.client, connector.api, connector.web, connector.dialer)
}

type dionConnector struct {
	client        *http.Client
	api, web      string
	dialer        *websocket.Dialer
	close         func()
	creatorAccess func(context.Context) (string, error)
}

func newDIONConnector() *dionConnector {
	jar, _ := cookiejar.New(nil)
	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second, Control: dialControl}
	transport := &http.Transport{DialContext: dialer.DialContext, ForceAttemptHTTP2: true}
	c := &dionConnector{
		client: &http.Client{Transport: transport, Jar: jar, Timeout: 15 * time.Second},
		api:    "https://api.dion.vc",
		web:    "https://dion.vc",
		dialer: &websocket.Dialer{NetDialContext: dialer.DialContext, HandshakeTimeout: 10 * time.Second},
		close:  transport.CloseIdleConnections,
	}
	c.creatorAccess = func(ctx context.Context) (string, error) { return dionCreator.access(ctx, c.client, c.api) }
	return c
}

// dionHeaders — обязательные заголовки веб-клиента DION.
func dionHeaders(req *http.Request, token string) {
	req.Header.Set("Origin", "https://dion.vc")
	req.Header.Set("Referer", "https://dion.vc/")
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
	req.Header.Set("X-Request-Id", uuid.NewString())
	req.Header.Set("Accept", "application/json")
	for key, value := range map[string]string{
		"d-platform": "web", "d-browser-type": "Chrome", "d-browser-version": "131.0.0.0",
		"d-device-type": "desktop", "d-os": "Mac OS", "d-os-version": "10.15.7",
	} {
		req.Header.Set(key, value)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
}

func fetchDIONCreds(ctx context.Context, room string, client *http.Client, api, web string, dialer *websocket.Dialer) (*TURNCreds, error) {
	c := &dionConnector{client: client, api: api, web: web, dialer: dialer}
	resolved, err := c.manualRoom(ctx, room)
	if err != nil {
		return nil, err
	}
	return c.connectRoom(ctx, resolved)
}

// request — один вызов DION API с логированием стадии и без утечки токенов.
func (c *dionConnector) request(ctx context.Context, method, endpoint, token string, body any, out any) error {
	var payload []byte
	if body != nil {
		payload, _ = json.Marshal(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, bytes.NewReader(payload))
	if err != nil {
		return errors.New("DION: некорректный адрес API")
	}
	dionHeaders(req, token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	requestClient := c.client
	if token != "" {
		// 🚨 Только явный bearer гостя: cookie прошлой комнаты не должна
		// конкурировать с ним и ротировать чужую идентичность.
		copyClient := *c.client
		copyClient.Jar = nil
		requestClient = &copyClient
	}
	started := time.Now()
	log.Printf("DION API: %s %s%s", method, req.URL.Host, req.URL.EscapedPath())
	resp, err := requestClient.Do(req)
	if err != nil {
		log.Printf("DION API: %s failed after %dms", method, time.Since(started).Milliseconds())
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var dns *net.DNSError
		var network net.Error
		if errors.As(err, &dns) {
			return errors.New("DION: DNS-запрос не удался")
		}
		if errors.As(err, &network) && network.Timeout() {
			return errors.New("DION: запрос истёк по таймауту")
		}
		return errors.New("DION: сетевая ошибка запроса")
	}
	defer resp.Body.Close()
	log.Printf("DION API: %s HTTP %d (%dms)", method, resp.StatusCode, time.Since(started).Milliseconds())
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode == 401 || resp.StatusCode == 403 {
			return ErrDIONAuthorization
		}
		return fmt.Errorf("DION: API отклонил запрос (HTTP %d); проверьте авторизацию и права на комнату", resp.StatusCode)
	}
	if out == nil {
		_, err = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
		return err
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(out) != nil {
		return errors.New("DION: ответ API не разбирается")
	}
	return nil
}

func (c *dionConnector) manualRoom(ctx context.Context, room string) (*dionRoom, error) {
	if err := c.request(ctx, "GET", c.web+"/event/"+room, "", nil, nil); err != nil {
		return nil, err
	}
	var event struct {
		ID string `json:"id"`
	}
	if err := c.request(ctx, "GET", c.api+"/conference/v1/events/slug/"+room, "", nil, &event); err != nil {
		return nil, err
	}
	if event.ID == "" {
		return nil, errors.New("DION: комната не найдена")
	}
	var auth struct {
		AccessToken string `json:"access_token"`
	}
	if err := c.request(ctx, "POST", c.api+"/platform/v1/users/register/guest", "",
		map[string]string{"event_id": event.ID, "name": randomDIONName()}, &auth); err != nil {
		return nil, err
	}
	if auth.AccessToken == "" {
		return nil, errors.New("DION: не получен токен гостя")
	}
	return &dionRoom{id: event.ID, slug: room, token: auth.AccessToken}, nil
}

func randomDIONName() string { return "Guest_" + strings.ReplaceAll(uuid.NewString(), "-", "")[:12] }

const dionTokenSafetyMargin = time.Minute

// dionJWTExpiry читает стандартный claim `exp` (NumericDate) из JWT.
func dionJWTExpiry(token string) (time.Time, bool) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return time.Time{}, false
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return time.Time{}, false
	}
	var claims struct {
		Exp int64 `json:"exp"`
	}
	if json.Unmarshal(payload, &claims) != nil || claims.Exp <= 0 {
		return time.Time{}, false
	}
	return time.Unix(claims.Exp, 0).UTC(), true
}

// createRoom создаёт временную комнату от аккаунта-создателя и регистрирует
// в ней отдельного гостя (никогда не использует аккаунт создателя как гостя).
func (c *dionConnector) createRoom(ctx context.Context) (*dionRoom, error) {
	if c.creatorAccess == nil {
		return nil, ErrDIONAuthorization
	}
	creator, err := c.creatorAccess(ctx)
	if err != nil {
		return nil, err
	}
	var event struct {
		ID   string `json:"id"`
		Slug string `json:"slug"`
	}
	// 🚨 Создание комнаты НЕ повторяется после неоднозначной ошибки: комната
	// могла создаться на стороне сервиса, и второй запрос породил бы дубль.
	if err := c.request(ctx, "POST", c.api+"/conference/v1/events", creator,
		map[string]string{"type": "temporary"}, &event); err != nil {
		return nil, fmt.Errorf("DION: создание комнаты: %w", err)
	}
	if event.ID == "" {
		return nil, errors.New("DION: ответ создания комнаты без идентификатора")
	}
	name := randomDIONName()
	var guest struct {
		AccessToken string `json:"access_token"`
	}
	guestConnector := *c
	guestClient := *c.client
	guestClient.Jar = nil
	guestConnector.client = &guestClient
	if err := guestConnector.request(ctx, "POST", c.api+"/platform/v1/users/register/guest", "",
		map[string]string{"event_id": event.ID, "name": name}, &guest); err != nil {
		return nil, fmt.Errorf("DION: регистрация гостя: %w", err)
	}
	if guest.AccessToken == "" {
		return nil, errors.New("DION: не получен токен гостя")
	}
	if expiry, ok := dionJWTExpiry(guest.AccessToken); ok && !time.Now().UTC().Add(2*dionTokenSafetyMargin).Before(expiry) {
		return nil, errors.New("DION: токен гостя истекает слишком скоро; переподключитесь за новой идентичностью")
	}
	return &dionRoom{id: event.ID, slug: event.Slug, token: guest.AccessToken, name: name}, nil
}

// connectRoom подписывается на signaling и забирает ICE/TURN-эндпоинты.
func (c *dionConnector) connectRoom(ctx context.Context, room *dionRoom) (*TURNCreds, error) {
	session := uuid.NewString()
	var ticket struct {
		URL string `json:"url"`
	}
	if err := c.request(ctx, "POST", c.api+"/conference/v1/connect/wss", room.token,
		map[string]string{"session_id": session}, &ticket); err != nil {
		return nil, fmt.Errorf("DION: тикет signaling: %w", err)
	}
	wsURL, err := url.Parse(ticket.URL)
	// 🚨 SSRF-защита: боевой тикет обязан вести на wss://*.dion.vc. Локальный
	// http://127.0.0.1 разрешён только внутреннему тестовому коннектору.
	localTest := strings.HasPrefix(c.api, "http://127.0.0.1:")
	if err != nil || wsURL.User != nil || (!localTest && (wsURL.Scheme != "wss" || !(wsURL.Hostname() == "dion.vc" || strings.HasSuffix(wsURL.Hostname(), ".dion.vc")))) {
		return nil, errors.New("DION: неподдерживаемый адрес signaling")
	}
	q := wsURL.Query()
	q.Set("socket_version", "2.0")
	wsURL.RawQuery = q.Encode()
	header := http.Header{"Origin": {"https://dion.vc"}}
	conn, resp, err := c.dialer.DialContext(ctx, wsURL.String(), header)
	if resp != nil && err != nil {
		resp.Body.Close()
	}
	if err != nil {
		return nil, errors.New("DION: соединение signaling не установлено")
	}
	retained := false
	defer func() {
		if !retained {
			_ = conn.Close()
		}
	}()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	conn.SetReadLimit(1 << 20)
	deadline, _ := ctx.Deadline()
	conn.SetReadDeadline(deadline)
	conn.SetWriteDeadline(deadline)
	var frame struct {
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
		Error  json.RawMessage `json:"error"`
	}
	if conn.ReadJSON(&frame) != nil || frame.Method != "server:notify:main:connected" {
		return nil, errors.New("DION: handshake signaling не удался")
	}
	if conn.WriteJSON(map[string]any{
		"jsonrpc": "2.0",
		"method":  "client:main:request:subscribe:conference",
		"params": map[string]any{
			"event_id": room.id, "conf_user_session_id": session,
			"main_user_session_id": nil, "product_version": "6.14.0", "subscription_version": "2.0",
		},
	}) != nil {
		return nil, errors.New("DION: подписка на конференцию не отправлена")
	}
	for i := 0; i < 64; i++ {
		frame.Method, frame.Params, frame.Error = "", nil, nil
		if err := conn.ReadJSON(&frame); err != nil {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			return nil, errors.New("DION: конференция закрылась до получения кредов")
		}
		if len(frame.Error) > 0 && string(frame.Error) != "null" || frame.Method == "server:you_kicked" {
			return nil, errors.New("DION: конференция отказала гостю")
		}
		if frame.Method == "server:you_joined" {
			creds, err := dionTURNCreds(frame.Params)
			if err != nil {
				return nil, err
			}
			if room.ctx != nil {
				if !stop() {
					return nil, ctx.Err()
				}
				if ctx.Err() != nil || room.ctx.Err() != nil {
					return nil, context.Canceled
				}
				room.holdSignaling(conn)
				retained = true
			}
			return creds, nil
		}
	}
	return nil, errors.New("DION: креды TURN не получены")
}

// dionTURNCreds разбирает `ice_servers` в набор TURN-эндпоинтов.
//
// 🎯 Принимаются только `turn:` (STUN-only и `turns:` — явная ошибка):
// клиенту нужен релей с учётными данными, а не discovery.
func dionTURNCreds(raw json.RawMessage) (*TURNCreds, error) {
	var joined struct {
		Servers []struct {
			URLs       []string `json:"urls"`
			Username   string   `json:"username"`
			Credential string   `json:"credential"`
		} `json:"ice_servers"`
	}
	if json.Unmarshal(raw, &joined) != nil {
		return nil, errors.New("DION: ICE-конфигурация не разбирается")
	}
	var endpoints []TURNCreds
	type endpointKey struct{ address, username, password string }
	seen := make(map[endpointKey]int)
	for _, server := range joined.Servers {
		if server.Username == "" || server.Credential == "" {
			continue
		}
		// DION не объявляет TTL в ICE-записи. Ограничиваем локальное
		// переиспользование пятью минутами; при username с меткой времени —
		// ещё короче.
		refreshAfter := time.Now().Add(5 * time.Minute)
		if expiry, ok := parseCredExpiry(server.Username); ok && expiry.Add(-30*time.Second).Before(refreshAfter) {
			refreshAfter = expiry.Add(-30 * time.Second)
		}
		if !time.Now().Before(refreshAfter) {
			continue
		}
		for _, endpoint := range server.URLs {
			if !strings.HasPrefix(endpoint, "turn:") {
				continue
			}
			address, query, _ := strings.Cut(strings.TrimPrefix(endpoint, "turn:"), "?")
			params, err := url.ParseQuery(query)
			if err != nil {
				continue
			}
			transport := "udp" // RFC 7065: транспорт по умолчанию для turn: URI.
			explicitTransport := false
			if values, exists := params["transport"]; exists {
				if len(values) != 1 || (values[0] != "udp" && values[0] != "tcp") {
					continue
				}
				transport = values[0]
				explicitTransport = true
			}
			if strings.ContainsAny(address, "/@\r\n\t ") {
				continue
			}
			if _, _, err := net.SplitHostPort(address); err != nil {
				if strings.Contains(address, ":") {
					continue
				}
				address = net.JoinHostPort(address, "3478")
			}
			host, port, err := net.SplitHostPort(address)
			// 🎯 DION отдаёт пару эндпоинтов БЕЗ query: `:3478` — UDP, `:443` —
			// TCP. Без этого вывода TCP-режим дозванивался до UDP-порта и
			// получал `dial tcp :3478: i/o timeout`, хотя комната и креды есть.
			if err == nil && !explicitTransport && port == "443" {
				transport = "tcp"
			}
			n, portErr := strconv.Atoi(port)
			if err == nil && host != "" && portErr == nil && n > 0 && n <= 65535 {
				key := endpointKey{address, server.Username, server.Credential}
				if i, exists := seen[key]; exists {
					// Оба транспорта на одном эндпоинте: выбор оставляем профилю.
					if endpoints[i].Transport != transport {
						endpoints[i].Transport = ""
					}
					continue
				}
				seen[key] = len(endpoints)
				endpoints = append(endpoints, TURNCreds{
					Username: server.Username, Password: server.Credential,
					Address: address, Addresses: []string{address},
					Transport: transport, RefreshAfter: refreshAfter,
				})
			}
		}
	}
	if len(endpoints) > 0 {
		cred := endpoints[0]
		for _, endpoint := range endpoints[1:] {
			if endpoint.RefreshAfter.Before(cred.RefreshAfter) {
				cred.RefreshAfter = endpoint.RefreshAfter
			}
		}
		cred.dionEndpoints = endpoints
		log.Printf("DION: получено %d TURN-эндпоинт(ов); новые слоты пула раскладываются по релеям", len(endpoints))
		return &cred, nil
	}
	return nil, errors.New("DION: комната не дала поддерживаемый TURN-эндпоинт (нужен turn:; STUN-only и turns: не поддерживаются)")
}

package proxy

// Тесты ОК-транспорта (creds_okcalls.go).
//
// 🚨 Сеть здесь НЕ дёргается ни одним тестом: все данные синтетические по
// образцу подтверждённого живого ответа (TEST-NET адреса, тестовые креды).
// Это принципиально — тест, который ходит в ok.ru, падал бы на CI без сети и
// «зеленел» на машине разработчика, то есть врал бы в обе стороны.

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"errors"
	"strings"
	"testing"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

// okCallPageSample — фрагмент ответа ОК на anonymJoinCall: атрибут
// data-conversation-by-link с за-HTML-escaped JSON, ДВА iceServers (stun без
// кредов первым, turn с кредами вторым), & в endpoint.
const okCallPageSample = `<html><head></head><body>` +
	`<div class="conversation" data-conversation-by-link="{&quot;conversationId&quot;:&quot;conversation-777&quot;,` +
	`&quot;endpoint&quot;:&quot;wss://videowebrtc.okcdn.ru/ws2?joinConversationId=777&amp;sid=turn-sid&quot;,` +
	`&quot;iceServers&quot;:[` +
	`{&quot;urls&quot;:[&quot;stun:videostun.okcdn.ru:19302&quot;]},` +
	`{&quot;urls&quot;:[&quot;turn:192.0.2.88:19302?transport=udp&quot;,&quot;turn:198.51.100.135:19302?transport=udp&quot;],` +
	`&quot;username&quot;:&quot;1700000000:1000000000000000&quot;,&quot;credential&quot;:&quot;test-cred-1234&quot;}` +
	`]}"></div>` +
	`</body></html>`

func TestIsOKCallLink(t *testing.T) {
	valid := []string{
		"https://ok.ru/joincall/AbCdEf12",
		"http://ok.ru/joincall/AbCdEf12",
		"HTTPS://OK.RU/JoinCall/AbCdEf12",
		"https://m.ok.ru/joincall/AbCdEf12",
		"https://www.ok.ru/joincall/AbCdEf12",
		"ok.ru/joincall/AbCdEf12",
		"https://ok.ru/joincall/AbCdEf12?utm_source=x#frag",
		" https://ok.ru/joincall/AbCdEf12/ ",
		`"https://ok.ru/joincall/AbCdEf12"`,
	}
	for _, raw := range valid {
		if !isOKCallLink(raw) {
			t.Errorf("isOKCallLink(%q) = false, ожидалось true", raw)
		}
	}

	invalid := []string{
		"",
		"AbCdEf12345",
		"https://vk.com/call/join/AbCdEf12",
		"https://ok.ru/dk?cmd=VideoChatCall",
		"https://example.com/joincall/AbCdEf12",
		"https://ok.ru/joincall/",
		"https://ok.ru/joincall/ab",
		"ftp://ok.ru/joincall/AbCdEf12",
		"https://ok.ru/other/AbCdEf12",
		"https://ok.ru/joincall/Ab CdEf12",
	}
	for _, raw := range invalid {
		if isOKCallLink(raw) {
			t.Errorf("isOKCallLink(%q) = true, ожидалось false", raw)
		}
	}
}

func TestNormalizeOKCallLink(t *testing.T) {
	cases := []struct {
		raw       string
		canonical string
		token     string
	}{
		{raw: "https://ok.ru/joincall/AbCdEf12?utm=1#frag", canonical: "https://ok.ru/joincall/AbCdEf12", token: "AbCdEf12"},
		{raw: "HTTP://M.OK.RU/JoinCall/AbCdEf12///", canonical: "https://ok.ru/joincall/AbCdEf12", token: "AbCdEf12"},
		{raw: "ok.ru/joincall/tok-123_x.y", canonical: "https://ok.ru/joincall/tok-123_x.y", token: "tok-123_x.y"},
	}
	for _, tc := range cases {
		canonical, token, ok := normalizeOKCallLink(tc.raw)
		if !ok {
			t.Fatalf("normalizeOKCallLink(%q) = невалидно", tc.raw)
		}
		if canonical != tc.canonical || token != tc.token {
			t.Errorf("normalizeOKCallLink(%q) = (%q, %q), ожидалось (%q, %q)",
				tc.raw, canonical, token, tc.canonical, tc.token)
		}
	}

	if canonical, token, ok := normalizeOKCallLink("https://example.com/joincall/AbCdEf12"); ok || canonical != "" || token != "" {
		t.Fatalf("чужая ссылка нормализовалась: (%q, %q, %v)", canonical, token, ok)
	}
}

func TestExtractHTMLAttrValue(t *testing.T) {
	value, ok := extractHTMLAttrValue(okCallPageSample, "data-conversation-by-link")
	if !ok {
		t.Fatal("data-conversation-by-link не найден в HTML-фрагменте ОК")
	}
	// Значение обязано быть в ESCAPED виде: разэкранирование — дело
	// decodeOKCallConversation, и если бы здесь оно уже произошло, json.Unmarshal
	// ниже получил бы другой текст, чем реальный разбор.
	if !strings.Contains(value, "&quot;conversationId&quot;") {
		t.Fatalf("значение атрибута должно быть в escaped-виде, получено: %s", truncate(value, 200))
	}
	if !strings.Contains(value, "&amp;sid=turn-sid") {
		t.Fatalf("в значении атрибута потерян &: %s", truncate(value, 200))
	}

	// Одинарные кавычки.
	if got, ok := extractHTMLAttrValue(`<div data-conversation-by-link='{"a":"b"}'></div>`, "data-conversation-by-link"); !ok || got != `{"a":"b"}` {
		t.Fatalf("одинарные кавычки: (%q, %v)", got, ok)
	}

	// 🚨 Отсечение подстроки: имя другого атрибута, оканчивающееся на наше,
	// не должно давать ложное совпадение.
	if _, ok := extractHTMLAttrValue(`<div my-data-conversation-by-link="zavtra"></div>`, "data-conversation-by-link"); ok {
		t.Fatal("атрибут не должен находиться внутри имени другого атрибута")
	}

	// Атрибута нет — обычная страница.
	if _, ok := extractHTMLAttrValue(`<html><body>Введите код</body></html>`, "data-conversation-by-link"); ok {
		t.Fatal("атрибут не должен находиться в обычной странице")
	}
}

func TestDecodeOKCallConversationFromSampleFragment(t *testing.T) {
	attr, ok := extractHTMLAttrValue(okCallPageSample, "data-conversation-by-link")
	if !ok {
		t.Fatal("data-conversation-by-link не найден")
	}
	conv, err := decodeOKCallConversation(attr)
	if err != nil {
		t.Fatalf("decodeOKCallConversation: %v", err)
	}
	if conv.ConversationID != "conversation-777" {
		t.Errorf("conversationId = %q", conv.ConversationID)
	}
	// &amp; должен разэкранироваться в обычный & и JSON распарситься.
	wantEndpoint := "wss://videowebrtc.okcdn.ru/ws2?joinConversationId=777&sid=turn-sid"
	if conv.Endpoint != wantEndpoint {
		t.Errorf("endpoint = %q, ожидалось %q", conv.Endpoint, wantEndpoint)
	}
	if len(conv.ICEServers) != 2 {
		t.Fatalf("iceServers = %d, ожидалось 2", len(conv.ICEServers))
	}

	user, pass, turnURLs, err := okCallTurnCreds(conv)
	if err != nil {
		t.Fatalf("okCallTurnCreds: %v", err)
	}
	if user != "1700000000:1000000000000000" {
		t.Errorf("username = %q", user)
	}
	if pass != "test-cred-1234" {
		t.Errorf("credential = %q", pass)
	}
	// Схема и query сохраняются на этом шаге — их срезает okTurnURLsToAddresses.
	if len(turnURLs) != 2 || turnURLs[0] != "turn:192.0.2.88:19302?transport=udp" || turnURLs[1] != "turn:198.51.100.135:19302?transport=udp" {
		t.Fatalf("turnURLs = %v", turnURLs)
	}

	addrs := okCallsUnique(okTurnURLsToAddresses(turnURLs))
	wantAddrs := []string{"192.0.2.88:19302", "198.51.100.135:19302"}
	if len(addrs) != len(wantAddrs) {
		t.Fatalf("addrs = %v", addrs)
	}
	for i := range wantAddrs {
		if addrs[i] != wantAddrs[i] {
			t.Fatalf("addrs = %v, ожидалось %v", addrs, wantAddrs)
		}
	}

	// Креды есть, а turn:-адресов нет — обязанность caller'а решить, что с
	// этим делать; okCallTurnCreds НЕ должен выдумывать адрес.
	if _, _, urls, err := okCallTurnCreds(&okCallConversation{ICEServers: []okCallIceServer{{URLs: []string{"stun:videostun.okcdn.ru:19302"}}}}); err == nil {
		t.Fatalf("ожидалась ошибка: в iceServers нет username/credential (получено %v)", urls)
	}
}

func TestOKCallPageCaptchaAndEndedDetection(t *testing.T) {
	if okCallPageHasCaptcha(okCallPageSample) {
		t.Fatal("страница звонка не должна распознаваться как капча")
	}
	if !okCallPageHasCaptcha(`<div id="captcha">Введите код</div>`) {
		t.Fatal(`страница с id="captcha" должна распознаваться`)
	}
	if !okCallPageHasCaptcha(`<input name="captcha_sid" value="x">`) {
		t.Fatal("captcha_sid должен распознаваться")
	}
	// Слово без маркера — не капча: иначе текст ошибки «captcha» где-нибудь в
	// скрипте отправил бы пользователя решать несуществующую задачу.
	if okCallPageHasCaptcha(`<script>var captchaEnabled = false;</script>`) {
		t.Fatal("простое упоминание captcha не должно считаться страницей капчи")
	}

	if okCallPageEnded(okCallPageSample) {
		t.Fatal("страница звонка не должна распознаваться как завершённая")
	}
	if !okCallPageEnded(`<div>Звонок завершён</div>`) {
		t.Fatal("«Звонок завершён» должно распознаваться")
	}
	if !okCallPageEnded(`<div>The call has ended</div>`) {
		t.Fatal("«call has ended» должно распознаваться")
	}
}

func TestOKCallsDecodeBody(t *testing.T) {
	const plain = "звонок"

	gzipBuf := &bytes.Buffer{}
	gw := gzip.NewWriter(gzipBuf)
	if _, err := gw.Write([]byte(plain)); err != nil {
		t.Fatalf("gzip write: %v", err)
	}
	if err := gw.Close(); err != nil {
		t.Fatalf("gzip close: %v", err)
	}

	// deflate двумя вариантами: zlib-обёртка (RFC 7230) и raw flate.
	zlibBuf := &bytes.Buffer{}
	zw := zlib.NewWriter(zlibBuf)
	if _, err := zw.Write([]byte(plain)); err != nil {
		t.Fatalf("zlib write: %v", err)
	}
	if err := zw.Close(); err != nil {
		t.Fatalf("zlib close: %v", err)
	}
	rawBuf := &bytes.Buffer{}
	fw, err := flate.NewWriter(rawBuf, flate.DefaultCompression)
	if err != nil {
		t.Fatalf("flate writer: %v", err)
	}
	if _, err := fw.Write([]byte(plain)); err != nil {
		t.Fatalf("flate write: %v", err)
	}
	if err := fw.Close(); err != nil {
		t.Fatalf("flate close: %v", err)
	}

	brBuf := &bytes.Buffer{}
	bw := brotli.NewWriter(brBuf)
	if _, err := bw.Write([]byte(plain)); err != nil {
		t.Fatalf("brotli write: %v", err)
	}
	if err := bw.Close(); err != nil {
		t.Fatalf("brotli close: %v", err)
	}

	zstdBuf := &bytes.Buffer{}
	zsw, err := zstd.NewWriter(zstdBuf)
	if err != nil {
		t.Fatalf("zstd writer: %v", err)
	}
	if _, err := zsw.Write([]byte(plain)); err != nil {
		t.Fatalf("zstd write: %v", err)
	}
	if err := zsw.Close(); err != nil {
		t.Fatalf("zstd close: %v", err)
	}

	cases := []struct {
		name     string
		encoding string
		raw      []byte
	}{
		{name: "без сжатия", encoding: "", raw: []byte(plain)},
		{name: "identity", encoding: "identity", raw: []byte(plain)},
		{name: "gzip", encoding: "gzip", raw: gzipBuf.Bytes()},
		{name: "deflate(zlib)", encoding: "deflate", raw: zlibBuf.Bytes()},
		{name: "deflate(raw)", encoding: "deflate", raw: rawBuf.Bytes()},
		{name: "brotli", encoding: "br", raw: brBuf.Bytes()},
		{name: "zstd", encoding: "zstd", raw: zstdBuf.Bytes()},
		// Регистр и пробелы вокруг значения — из реальных заголовков.
		{name: "gzip в верхнем регистре", encoding: " GZIP ", raw: gzipBuf.Bytes()},
	}
	for _, tc := range cases {
		got, err := okCallsDecodeBody(tc.raw, tc.encoding)
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if string(got) != plain {
			t.Fatalf("%s: тело = %q", tc.name, string(got))
		}
	}

	// Неизвестная кодировка — ошибка, а не молчаливое «отдаём как есть»:
	// иначе разбор HTML ниже принял бы бинарный мусор за страницу.
	if _, err := okCallsDecodeBody([]byte(plain), "unknown-encoding"); err == nil {
		t.Fatal("неизвестный Content-Encoding должен давать ошибку")
	}
}

func TestOKCallsHTTPStatusError(t *testing.T) {
	for _, status := range []int{404, 410} {
		err := okCallsHTTPStatusError("step1 landing", status)
		var callErr *CallUnavailableError
		if !errors.As(err, &callErr) {
			t.Fatalf("HTTP %d должен давать CallUnavailableError, получено %v", status, err)
		}
		if callErr.Code != status {
			t.Errorf("HTTP %d: код = %d", status, callErr.Code)
		}
		// Фатальность для пула: GetVKCreds останавливается именно на этом типе
		// (см. ветку CallUnavailableError в creds.go), поэтому тип и есть
		// контракт «повторять бессмысленно».
		if !errors.As(err, &callErr) {
			t.Fatalf("HTTP %d должен давать CallUnavailableError", status)
		}
	}
	for _, status := range []int{200, 302} {
		if err := okCallsHTTPStatusError("step1 landing", status); err != nil {
			t.Fatalf("HTTP %d не должен быть ошибкой: %v", status, err)
		}
	}
	if err := okCallsHTTPStatusError("step2 anonymJoinCall", 500); err == nil {
		t.Fatal("HTTP 500 должен быть ошибкой")
	} else {
		var callErr *CallUnavailableError
		if errors.As(err, &callErr) {
			t.Fatal("HTTP 500 не должен быть фатальной ошибкой (это сетевой сбой)")
		}
	}
}

// TestParseVKLinkIDKeepsOKLinkWhole — единственное место, где вид ссылки
// решает, какой транспорт получит приглашение. Обрезка ОК-ссылки до последнего
// сегмента потеряла бы хост, и VK-путь молча ушёл бы в пустоту.
func TestParseVKLinkIDKeepsOKLinkWhole(t *testing.T) {
	if got := parseVKLinkID("https://ok.ru/joincall/AbCdEf12?utm=1"); got != "https://ok.ru/joincall/AbCdEf12" {
		t.Errorf("parseVKLinkID(ОК-ссылка) = %q", got)
	}
	// VK-ссылка и голый хеш — как раньше.
	if got := parseVKLinkID("https://vk.ru/call/join/hO-B7Xq?x=1"); got != "hO-B7Xq" {
		t.Errorf("parseVKLinkID(VK-ссылка) = %q", got)
	}
	if got := parseVKLinkID("abc123"); got != "abc123" {
		t.Errorf("parseVKLinkID(голый хеш) = %q", got)
	}
}

// TestGetVKCredsDispatchesOKLink — диспетчер: ОК-ссылка уходит в ОК-путь и
// НЕ трогает VK-ветки; ошибка ОК-пути не проваливается в VK-fallback.
func TestGetVKCredsDispatchesOKLink(t *testing.T) {
	prevOK := okCallsCredsFunc
	t.Cleanup(func() { okCallsCredsFunc = prevOK })

	const okLink = "https://ok.ru/joincall/AbCdEf12"
	calls := 0
	okCallsCredsFunc = func(link string) (*TURNCreds, error) {
		calls++
		if !isOKCallLink(link) {
			t.Fatalf("ОК-путь получил не ОК-ссылку: %q", link)
		}
		return &TURNCreds{
			Username:  "ok-user",
			Password:  "ok-pass",
			Address:   "192.0.2.88:19302",
			Addresses: []string{"192.0.2.88:19302"},
		}, nil
	}

	creds, err := GetVKCreds(okLink, nil, "", "", 0, 0, "", "")
	if err != nil {
		t.Fatalf("GetVKCreds(ОК-ссылка): %v", err)
	}
	if creds.Username != "ok-user" || creds.Password != "ok-pass" ||
		len(creds.Addresses) != 1 || creds.Addresses[0] != "192.0.2.88:19302" {
		t.Fatalf("GetVKCreds(ОК-ссылка) = %+v", creds)
	}
	if calls != 1 {
		t.Fatalf("ОК-путь вызван %d раз, ожидалось 1", calls)
	}

	// Ошибка ОК-пути терминальна: VK-fallback недопустим, даже когда для
	// ссылки вручную подложены креды.
	okCallsCredsFunc = func(string) (*TURNCreds, error) {
		return nil, &CallUnavailableError{Message: "ОК: звонок завершён"}
	}
	if _, err := GetVKCreds("https://ok.ru/joincall/DeadBeef01", nil, "", "", 0, 0, "", ""); err == nil {
		t.Fatal("ошибка ОК-пути не должна приводить к VK-fallback")
	} else {
		var callErr *CallUnavailableError
		if !errors.As(err, &callErr) {
			t.Fatalf("ожидался CallUnavailableError, получено: %v", err)
		}
	}
}

// TestOKCallPathRejectsInvalidLink — без сети: не-ОК ссылка отбраковывается
// как фатальная (CallUnavailableError), а не как сетевой сбой.
func TestOKCallPathRejectsInvalidLink(t *testing.T) {
	_, err := getVKCredsViaOKCallsPath("https://example.com/joincall/AbCdEf12")
	if err == nil {
		t.Fatal("ожидалась ошибка на чужой ссылке")
	}
	var callErr *CallUnavailableError
	if !errors.As(err, &callErr) {
		t.Fatalf("ожидался CallUnavailableError, получено: %v", err)
	}
}

func TestOKCallsUniqueKeepsOrder(t *testing.T) {
	got := okCallsUnique([]string{"a:1", "b:2", "a:1", "c:3", "b:2"})
	want := []string{"a:1", "b:2", "c:3"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("okCallsUnique = %v, ожидалось %v", got, want)
	}
}

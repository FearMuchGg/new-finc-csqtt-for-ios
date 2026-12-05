package proxy

// Тесты аккаунтного пути ОК (okcookie.go).
//
// Сеть не дёргается: аккаунтный флоу подменяется через okCookieCredsFunc.
// Проверяется развилка в GetVKCreds — что аккаунт выбирается, что отказ
// сессии терминален, а сетевая ошибка откатывается на гостевой путь.

import (
	"errors"
	"strings"
	"testing"
)

func TestOKCookieAuthState(t *testing.T) {
	t.Cleanup(func() { SetOKCookieAuth(false, "") })

	SetOKCookieAuth(true, " JSESSIONID=abc ")
	if !OKCookieAuthEnabled() {
		t.Fatal("состояние не включилось")
	}
	if got := okCookieHeader(); got != "JSESSIONID=abc" {
		t.Fatalf("cookie = %q, ожидалось обрезанное значение", got)
	}
	setOKCookieFatal("сессия истекла")
	if OKCookieFatal() == "" {
		t.Fatal("фатальное состояние не записалось")
	}
	clearOKCookieFatal()
	if OKCookieFatal() != "" {
		t.Fatal("фатальное состояние не очистилось")
	}
	SetOKCookieAuth(false, "")
	if OKCookieAuthEnabled() {
		t.Fatal("состояние не выключилось")
	}
}

func TestOKLoginPageMarkers(t *testing.T) {
	loginPages := []string{
		`<input type="text" name="st.email">`,
		`<input id="field_email">`,
	}
	for _, page := range loginPages {
		if !okLoginPage(page) {
			t.Fatalf("страница входа не распознана: %q", page)
		}
	}

	// 🚨 Заголовок «Вход в Одноклассники» встречается и в обычной разметке
	// (модальное окно, подвал), поэтому сам по себе признаком НЕ является.
	if okLoginPage(`<h1>Вход в Одноклассники</h1>`) {
		t.Fatal("текстовый заголовок не должен считаться формой входа")
	}

	// 🚨 Обычная страница звонка содержит слово «login» в ссылках шапки —
	// проверка по нему объявляла бы отказом любой рабочий ответ.
	callPage := `<html><body><a href="/login">войти</a>` +
		`<div data-conversation-by-link="{&quot;conversationId&quot;:&quot;x&quot;}"></div></body></html>`
	if okLoginPage(callPage) {
		t.Fatal("страница звонка ошибочно принята за форму входа")
	}
}

func TestOKCookieSeedWithoutSession(t *testing.T) {
	t.Cleanup(func() { SetOKCookieAuth(false, "") })
	SetOKCookieAuth(true, "")

	_, err := okCookieSeedCred("https://ok.ru/joincall/AbCdEf12")
	if !errors.Is(err, ErrOKCookieRejected) {
		t.Fatalf("ожидался ErrOKCookieRejected, получено: %v", err)
	}
}

func TestOKCookieSeedRejectsForeignLink(t *testing.T) {
	t.Cleanup(func() { SetOKCookieAuth(false, "") })
	SetOKCookieAuth(true, "JSESSIONID=abc")

	_, err := okCookieSeedCred("https://example.com/joincall/AbCdEf12")
	var callErr *CallUnavailableError
	if !errors.As(err, &callErr) {
		t.Fatalf("ожидался CallUnavailableError, получено: %v", err)
	}
}

// TestGetVKCredsPrefersOKAccount — при включённой сессии ОК-ссылка идёт в
// аккаунтный путь, гостевой не вызывается вовсе.
func TestGetVKCredsPrefersOKAccount(t *testing.T) {
	prevCookie := okCookieCredsFunc
	prevGuest := okCallsCredsFunc
	t.Cleanup(func() {
		okCookieCredsFunc = prevCookie
		okCallsCredsFunc = prevGuest
		SetOKCookieAuth(false, "")
	})
	SetOKCookieAuth(true, "JSESSIONID=abc")

	cookieCalls, guestCalls := 0, 0
	okCookieCredsFunc = func(link string) (*TURNCreds, error) {
		cookieCalls++
		if !isOKCallLink(link) {
			t.Fatalf("аккаунтный путь получил не ОК-ссылку: %q", link)
		}
		return &TURNCreds{Username: "acc", Password: "p", Address: "192.0.2.5:19302",
			Addresses: []string{"192.0.2.5:19302"}}, nil
	}
	okCallsCredsFunc = func(string) (*TURNCreds, error) {
		guestCalls++
		return &TURNCreds{Username: "guest", Address: "192.0.2.6:19302",
			Addresses: []string{"192.0.2.6:19302"}}, nil
	}

	creds, err := GetVKCreds("https://ok.ru/joincall/AbCdEf12", nil, "", "", 0, 0, "", "")
	if err != nil {
		t.Fatalf("GetVKCreds: %v", err)
	}
	if creds.Username != "acc" {
		t.Fatalf("креды = %+v, ожидались от аккаунта", creds)
	}
	if cookieCalls != 1 || guestCalls != 0 {
		t.Fatalf("вызовы: аккаунт=%d гость=%d, ожидалось 1/0", cookieCalls, guestCalls)
	}
}

// TestGetVKCredsOKCookieRejectionIsTerminal — отказ сессии не откатывается на
// гостя: повтор бессмысленен, пользователю нужно войти заново.
func TestGetVKCredsOKCookieRejectionIsTerminal(t *testing.T) {
	prevCookie := okCookieCredsFunc
	prevGuest := okCallsCredsFunc
	t.Cleanup(func() {
		okCookieCredsFunc = prevCookie
		okCallsCredsFunc = prevGuest
		SetOKCookieAuth(false, "")
	})
	SetOKCookieAuth(true, "JSESSIONID=abc")

	guestCalls := 0
	okCookieCredsFunc = func(string) (*TURNCreds, error) {
		return nil, fmtErrorRejected()
	}
	okCallsCredsFunc = func(string) (*TURNCreds, error) {
		guestCalls++
		return &TURNCreds{Address: "192.0.2.6:19302", Addresses: []string{"192.0.2.6:19302"}}, nil
	}

	_, err := GetVKCreds("https://ok.ru/joincall/AbCdEf12", nil, "", "", 0, 0, "", "")
	if !errors.Is(err, ErrOKCookieRejected) {
		t.Fatalf("ожидался ErrOKCookieRejected, получено: %v", err)
	}
	if guestCalls != 0 {
		t.Fatalf("гостевой путь вызван %d раз при отказе сессии", guestCalls)
	}
	if OKCookieFatal() == "" {
		t.Fatal("фатальное состояние не выставлено — приложение не покажет «войдите заново»")
	}
}

// TestGetVKCredsOKAccountFallsBackOnTransient — сетевая ошибка аккаунтного
// пути не должна оставлять пользователя без кредов: пробуем гостевой.
func TestGetVKCredsOKAccountFallsBackOnTransient(t *testing.T) {
	prevCookie := okCookieCredsFunc
	prevGuest := okCallsCredsFunc
	t.Cleanup(func() {
		okCookieCredsFunc = prevCookie
		okCallsCredsFunc = prevGuest
		SetOKCookieAuth(false, "")
	})
	SetOKCookieAuth(true, "JSESSIONID=abc")

	guestCalls := 0
	okCookieCredsFunc = func(string) (*TURNCreds, error) {
		return nil, errors.New("HTTP 500")
	}
	okCallsCredsFunc = func(string) (*TURNCreds, error) {
		guestCalls++
		return &TURNCreds{Username: "guest", Address: "192.0.2.6:19302",
			Addresses: []string{"192.0.2.6:19302"}}, nil
	}

	creds, err := GetVKCreds("https://ok.ru/joincall/AbCdEf12", nil, "", "", 0, 0, "", "")
	if err != nil {
		t.Fatalf("GetVKCreds: %v", err)
	}
	if creds.Username != "guest" || guestCalls != 1 {
		t.Fatalf("креды = %+v, вызовов гостя = %d, ожидался откат на гостя", creds, guestCalls)
	}
}

// TestGetVKCredsOKAccountOffUsesGuest — выключенный тумблер не трогает
// аккаунтный путь даже при живой сессии.
func TestGetVKCredsOKAccountOffUsesGuest(t *testing.T) {
	prevCookie := okCookieCredsFunc
	prevGuest := okCallsCredsFunc
	t.Cleanup(func() {
		okCookieCredsFunc = prevCookie
		okCallsCredsFunc = prevGuest
		SetOKCookieAuth(false, "")
	})
	SetOKCookieAuth(false, "JSESSIONID=abc")

	cookieCalls := 0
	okCookieCredsFunc = func(string) (*TURNCreds, error) {
		cookieCalls++
		return nil, errors.New("не должен вызываться")
	}
	okCallsCredsFunc = func(string) (*TURNCreds, error) {
		return &TURNCreds{Username: "guest", Address: "192.0.2.6:19302",
			Addresses: []string{"192.0.2.6:19302"}}, nil
	}

	if _, err := GetVKCreds("https://ok.ru/joincall/AbCdEf12", nil, "", "", 0, 0, "", ""); err != nil {
		t.Fatalf("GetVKCreds: %v", err)
	}
	if cookieCalls != 0 {
		t.Fatalf("аккаунтный путь вызван %d раз при выключенном тумблере", cookieCalls)
	}
}

func TestOKCredsFromTurnServer(t *testing.T) {
	resp := map[string]interface{}{
		"turn_server": map[string]interface{}{
			"username":   "1700000000:777",
			"credential": "pass-1",
			"urls":       []interface{}{"turn:192.0.2.10:19302?transport=udp", "turn:198.51.100.20:19302"},
		},
	}
	creds, err := okCredsFromTurnServer(resp)
	if err != nil {
		t.Fatalf("okCredsFromTurnServer: %v", err)
	}
	if creds.Username != "1700000000:777" || creds.Password != "pass-1" {
		t.Fatalf("креды = %+v", creds)
	}
	if len(creds.Addresses) != 2 || creds.Addresses[0] != "192.0.2.10:19302" {
		t.Fatalf("адреса = %v", creds.Addresses)
	}

	// Ошибки формата: без turn_server, без кредов, без urls.
	for name, bad := range map[string]map[string]interface{}{
		"без turn_server": {},
		"без кредов":      {"turn_server": map[string]interface{}{"urls": []interface{}{"turn:a:1"}}},
		"без urls":        {"turn_server": map[string]interface{}{"username": "u", "credential": "p"}},
	} {
		if _, err := okCredsFromTurnServer(bad); err == nil {
			t.Fatalf("%s: ожидалась ошибка", name)
		}
	}
}

func TestOKCallsAPIErrorClassification(t *testing.T) {
	// Авторизация → «войдите заново».
	authErr := okCallsAPIError(map[string]interface{}{
		"error": map[string]interface{}{"error_code": float64(4), "error_msg": "session key invalid"},
	})
	if !errors.Is(authErr, ErrOKCookieRejected) {
		t.Fatalf("ошибка авторизации не классифицирована как отказ сессии: %v", authErr)
	}

	// 🚨 Серверная ошибка НЕ должна требовать повторного входа: именно эта
	// путаница и давала ложный «re-login» на рабочей сессии.
	serverErr := okCallsAPIError(map[string]interface{}{
		"error": map[string]interface{}{"error_code": float64(10), "error_msg": "internal server error"},
	})
	if serverErr == nil {
		t.Fatal("серверная ошибка не распознана")
	}
	if errors.Is(serverErr, ErrOKCookieRejected) {
		t.Fatal("серверная ошибка ошибочно объявлена отказом сессии")
	}

	// Успешный ответ ошибки не даёт.
	if err := okCallsAPIError(map[string]interface{}{"session_key": "x"}); err != nil {
		t.Fatalf("успешный ответ дал ошибку: %v", err)
	}
}

func TestOKMapKeysHidesValues(t *testing.T) {
	got := okMapKeys(map[string]interface{}{"session_key": "SECRET", "uid": "1"})
	if strings.Contains(got, "SECRET") {
		t.Fatalf("значение попало в лог: %q", got)
	}
	if !strings.Contains(got, "session_key") || !strings.Contains(got, "uid") {
		t.Fatalf("ключи не перечислены: %q", got)
	}
}

// fmtErrorRejected оборачивает ErrOKCookieRejected так же, как это делает
// okCookieSeedCred (fmt.Errorf с %w) — проверяем, что errors.Is его видит.
func fmtErrorRejected() error {
	return &wrappedErr{msg: "okcookie: сессия отклонена", inner: ErrOKCookieRejected}
}

type wrappedErr struct {
	msg   string
	inner error
}

func (e *wrappedErr) Error() string {
	return e.msg + ": " + strings.TrimSpace(e.inner.Error())
}

func (e *wrappedErr) Unwrap() error { return e.inner }
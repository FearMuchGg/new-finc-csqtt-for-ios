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
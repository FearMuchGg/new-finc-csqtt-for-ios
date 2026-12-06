package proxy

// Тесты пула приглашений ОК (oklinkpool.go).
//
// Сеть не дёргается: fetch подменяется функцией. Проверяется именно
// ПОВЕДЕНИЕ распределения и выбывания — то, что нельзя увидеть на одном
// приглашении и что ломается тихо.

import (
	"errors"
	"strings"
	"testing"
)

func testLink(token string) string { return "https://ok.ru/joincall/" + token }

func TestNewOKLinkPoolNilForZeroOrOne(t *testing.T) {
	// 🎯 Одна ссылка — это прежний путь через linkID: пул не нужен, и nil
	// здесь позволяет вызывающему не ветвиться по размеру списка.
	if p := newOKLinkPool(nil); p != nil {
		t.Fatal("пустой список должен давать nil")
	}
	if p := newOKLinkPool([]string{testLink("AAAA1111")}); p != nil {
		t.Fatal("одна ссылка должна давать nil (прежний путь)")
	}
	if p := newOKLinkPool([]string{testLink("AAAA1111"), testLink("BBBB2222")}); p == nil {
		t.Fatal("две ссылки должны давать пул")
	}
}

func TestNewOKLinkPoolDropsInvalidAndDuplicates(t *testing.T) {
	p := newOKLinkPool([]string{
		testLink("AAAA1111"),
		"https://example.com/joincall/XXXX", // чужой хост
		testLink("AAAA1111"),                // дубль
		"мусор",
		testLink("BBBB2222"),
	})
	if p == nil {
		t.Fatal("ожидался пул: две валидные ссылки")
	}
	if got := p.size(); got != 2 {
		t.Fatalf("size = %d, ожидалось 2 (невалидные и дубли отброшены)", got)
	}
	if got := p.alive(); got != 2 {
		t.Fatalf("alive = %d, ожидалось 2", got)
	}
}

func TestOKLinkPoolPickIsStablePerSlot(t *testing.T) {
	p := newOKLinkPool([]string{testLink("AAAA1111"), testLink("BBBB2222"), testLink("CCCC3333")})
	if p == nil {
		t.Fatal("ожидался пул")
	}

	// 🎯 Слот закреплён за ссылкой по модулю: два вызова с одним слотом
	// обязаны дать одну ссылку, иначе квота одного звонка размазывалась бы
	// по чужим слотам, а предсказать место отказа стало бы нельзя.
	for slot := 0; slot < 9; slot++ {
		first, ok := p.pickForSlot(slot)
		if !ok {
			t.Fatalf("slot %d: живых ссылок нет", slot)
		}
		second, _ := p.pickForSlot(slot)
		if first != second {
			t.Fatalf("slot %d: выбор нестабилен (%q vs %q)", slot, first, second)
		}
		want := []string{testLink("AAAA1111"), testLink("BBBB2222"), testLink("CCCC3333")}[slot%3]
		if first != want {
			t.Fatalf("slot %d: выбрано %q, ожидалось %q", slot, first, want)
		}
	}

	// Отрицательный слот (в логах встречается conn -1) не должен паниковать
	// и обязан дать живую ссылку.
	if _, ok := p.pickForSlot(-1); !ok {
		t.Fatal("отрицательный слот должен получать ссылку")
	}
}

func TestOKLinkPoolMarkFailedAndNext(t *testing.T) {
	a, b, c := testLink("AAAA1111"), testLink("BBBB2222"), testLink("CCCC3333")
	p := newOKLinkPool([]string{a, b, c})

	next, ok := p.markFailedAndNext(b, "ОК: звонок завершён")
	if !ok {
		t.Fatal("ожидалась следующая живая ссылка")
	}
	// После b по кругу идёт c (а не a) — обход начинается со следующего за
	// выбывшим, чтобы переключение было предсказуемым.
	if next != c {
		t.Fatalf("next = %q, ожидалось %q", next, c)
	}
	if got := p.alive(); got != 2 {
		t.Fatalf("alive = %d, ожидалось 2", got)
	}

	// Идемпотентность: повторная пометка не считается новым отказом.
	if _, ok := p.markFailedAndNext(b, "снова"); !ok {
		t.Fatal("после повторной пометки должны остаться живые")
	}
	if got := p.alive(); got != 2 {
		t.Fatalf("повторная пометка изменила alive: %d", got)
	}

	// Выбывает и c — остаётся только a, и выбор слота обязан обойти мёртвых.
	if _, ok := p.markFailedAndNext(c, "конец"); !ok {
		t.Fatal("ожидалась a как последняя живая")
	}
	if link, ok := p.pickForSlot(1); !ok || link != a {
		// slot 1 предпочитает b, но b мёртв — должен достаться a.
		t.Fatalf("pickForSlot(1) = (%q, %v), ожидалось (%q, true)", link, ok, a)
	}

	// Последняя выбывает — пул исчерпан.
	if _, ok := p.markFailedAndNext(a, "всё"); ok {
		t.Fatal("исчерпанный пул не должен отдавать ссылку")
	}
	if _, ok := p.pickForSlot(0); ok {
		t.Fatal("исчерпанный пул не должен выбирать ссылку")
	}
	if got := p.alive(); got != 0 {
		t.Fatalf("alive = %d, ожидалось 0", got)
	}
}

func TestIsFatalInviteError(t *testing.T) {
	if !isFatalInviteError(&CallUnavailableError{Code: 404, Message: "недействительна"}) {
		t.Fatal("CallUnavailableError обязан быть фатальным для приглашения")
	}
	// Обёрнутая ошибка тоже: GetVKCreds оборачивает через %w.
	wrapped := errors.Join(errors.New("obёртка"), &CallUnavailableError{Message: "завершён"})
	if !isFatalInviteError(wrapped) {
		t.Fatal("обёрнутая CallUnavailableError обязана остаться фатальной")
	}
	// 🚨 Капча НЕ фатальна: ссылка жива, звонок идёт, капча может пройти сама.
	if isFatalInviteError(errors.New("captcha_required: ОК показал капчу")) {
		t.Fatal("капча не должна выбивать приглашение из пула")
	}
	// Квота/сеть лечатся временем, а не сменой ссылки.
	if isFatalInviteError(errors.New("HTTP 500")) {
		t.Fatal("сетевой сбой не должен выбивать приглашение")
	}
	if isFatalInviteError(nil) {
		t.Fatal("nil не фатален")
	}
}

func TestFetchWithInviteFailoverSwitchesOnFatal(t *testing.T) {
	a, b, c := testLink("AAAA1111"), testLink("BBBB2222"), testLink("CCCC3333")
	p := newOKLinkPool([]string{a, b, c})

	var tried []string
	got, err := fetchWithInviteFailover(p, 0, func(link string) (*TURNCreds, error) {
		tried = append(tried, link)
		if link == a {
			return nil, &CallUnavailableError{Message: "завершён"}
		}
		return &TURNCreds{Username: "u", Password: "p", Address: "192.0.2.1:19302",
			Addresses: []string{"192.0.2.1:19302"}}, nil
	})
	if err != nil {
		t.Fatalf("fetchWithInviteFailover: %v", err)
	}
	if got == nil || got.Address != "192.0.2.1:19302" {
		t.Fatalf("креды = %+v", got)
	}
	// Слот 0 закреплён за a, которая мертва — переключение на b, и запись b
	// идёт в конец: первая попытка была именно по a.
	if len(tried) != 2 || tried[0] != a || tried[1] != b {
		t.Fatalf("попытки = %v, ожидалось [a b]", tried)
	}
}

func TestFetchWithInviteFailoverKeepsLinkOnTransientError(t *testing.T) {
	a, b := testLink("AAAA1111"), testLink("BBBB2222")
	p := newOKLinkPool([]string{a, b})

	_, err := fetchWithInviteFailover(p, 0, func(string) (*TURNCreds, error) {
		return nil, errors.New("HTTP 500")
	})
	if err == nil {
		t.Fatal("ожидалась ошибка")
	}
	// 🎯 Сетевой сбой не выбивает ссылку: обе остаются живыми, следующий
	// вызов снова попробует ту же.
	if got := p.alive(); got != 2 {
		t.Fatalf("alive = %d, ожидалось 2 (ссылки не должны выбывать)", got)
	}
}

func TestFetchWithInviteFailoverExhausted(t *testing.T) {
	a, b := testLink("AAAA1111"), testLink("BBBB2222")
	p := newOKLinkPool([]string{a, b})

	_, err := fetchWithInviteFailover(p, 0, func(string) (*TURNCreds, error) {
		return nil, &CallUnavailableError{Message: "завершён"}
	})
	if err == nil {
		t.Fatal("ожидалась ошибка при исчерпании пула")
	}
	// Ошибка обязана называть причину от ОК, а не только «пул исчерпан»:
	// действие пользователя зависит от причины.
	if !strings.Contains(err.Error(), "завершён") {
		t.Fatalf("ошибка = %v, ожидалась причина «завершён»", err)
	}
	if got := p.alive(); got != 0 {
		t.Fatalf("alive = %d, ожидалось 0", got)
	}
}

func TestFetchWithInviteFailoverWithoutPool(t *testing.T) {
	// Контракт: без пула функция не изобретает поведение, а сообщает, что
	// приглашений нет. Вызывающий обязан проверить pool != nil заранее.
	if _, err := fetchWithInviteFailover(nil, 0, func(string) (*TURNCreds, error) {
		return &TURNCreds{}, nil
	}); !errors.Is(err, errOKInvitesExhausted) {
		t.Fatalf("err = %v, ожидалось errOKInvitesExhausted", err)
	}
}

func TestShortOKLinkHidesToken(t *testing.T) {
	got := shortOKLink(testLink("SECRETTOKEN123"))
	if strings.Contains(got, "SECRETTOKEN123") {
		t.Fatalf("полный токен попал в лог: %q", got)
	}
	if !strings.Contains(got, "ok.ru/joincall/") {
		t.Fatalf("ссылка должна остаться узнаваемой: %q", got)
	}
	// Невалидная строка не должна ничего раскрывать.
	if got := shortOKLink("мусор"); strings.Contains(got, "мусор") {
		t.Fatalf("невалидная строка попала в лог: %q", got)
	}
}

func TestSanitizeOKReason(t *testing.T) {
	got := sanitizeOKReason("строка|разделитель\nи перевод\r\nстроки")
	if strings.ContainsAny(got, "|\n\r") {
		t.Fatalf("причина содержит разделитель: %q", got)
	}
	if sanitizeOKReason("   ") == "" {
		t.Fatal("пустая причина должна заменяться текстом по умолчанию")
	}
	long := strings.Repeat("я", 500)
	if n := len(sanitizeOKReason(long)); n > 190 {
		t.Fatalf("длина = %d, ожидалось ограничение", n)
	}
}
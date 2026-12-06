package proxy

// Пул приглашений ОК: несколько ссылок на звонки, между которыми слоты
// распределяются, а мёртвые ссылки выбывают на время сессии.
//
// Зачем это нужно
// ---------------
// Одно приглашение ОК — это ОДИН звонок, а звонок даёт ограниченную квоту
// TURN-аллокаций (как и VK-хеш: ~10 мест). Пул на 30 соединений, у которого
// единственная ссылка, упирается в 486 «Allocation Quota Reached» и не может
// сделать ничего: взять квоту больше негде. N ссылок — это N независимых квот,
// и слоты раскладываются по ним так, чтобы каждая держала свою долю.
//
// Второе, зачем это нужно: приглашение живёт, пока идёт звонок. Звонок,
// завершённый организатором, перестаёт отдавать креды — и с одной ссылкой
// падает весь пул. С пулом ссылок выбывает одна запись, а сессия продолжается
// на остальных.
//
// Модель взята у skywhyzer/turnplus-client (GPL-3.0, wdtt-go/hash_pool.go):
// pickForGroup / markFailedAndNext с предпочтительным слотом и обходом живых
// по кругу. Различие в единице распределения — у них группа из 9 воркеров, у
// нас слот пула (10 соединений на слот), потому что наша CredPool адресует
// креды слотами, а не воркерами. Смысл тот же: у каждой ссылки свой набор
// держателей, и одна ссылка не обслуживает весь пул.
//
// 🚨 Состояние «ссылка мертва» живёт В ПАМЯТИ СЕССИИ. Оно не пишется на диск и
// не переживает перезапуск расширения: приглашение могли пересоздать, и
// навсегда запомненный отказ хуже, чем одна повторная попытка. Это же правило
// действует и у turnplus (failed — поле структуры, не файла).

import (
	"errors"
	"fmt"
	"log"
	"strings"
	"sync"
)

// errOKInvitesExhausted — все приглашения пула помечены нерабочими.
//
// Отдельный тип ошибки, чтобы вызывающий мог отличить «ссылки кончились»
// (действие пользователя: добавить новую) от «сеть отвалилась» (повтор).
var errOKInvitesExhausted = errors.New("okcalls: все приглашения ОК в пуле оказались нерабочими — добавьте новое в настройках")

// okLinkSlot — одно приглашение и его состояние в этой сессии.
type okLinkSlot struct {
	link   string // канонический вид https://ok.ru/joincall/<token>
	failed bool
	reason string
}

// okLinkPool — пул приглашений ОК на время одной сессии.
//
// nil-значение допустимо и означает «мультиссылочный режим не используется»:
// вызывающий тогда работает с единственным linkID, как раньше. Все методы
// проверяют это и не паникуют.
type okLinkPool struct {
	mu        sync.Mutex
	slots     []okLinkSlot
	exhausted bool
}

// newOKLinkPool строит пул из списка приглашений.
//
// 🚨 Возвращает nil для 0 или 1 ссылки, и это не оптимизация: с одной ссылкой
// вся логика переключения — мёртвый код, а nil позволяет вызывающему сохранить
// ровно прежнее поведение (и прежние логи) без ветвления по размеру.
//
// Невалидные строки отбрасываются молча: UI их уже показал валидатором, а
// пул, в отличие от него, не место для сообщений пользователю. Дубликаты
// склеиваются — две одинаковые ссылки дали бы одну и ту же квоту дважды.
func newOKLinkPool(links []string) *okLinkPool {
	seen := make(map[string]struct{}, len(links))
	slots := make([]okLinkSlot, 0, len(links))
	for _, raw := range links {
		canonical, _, ok := normalizeOKCallLink(raw)
		if !ok {
			continue
		}
		if _, dup := seen[canonical]; dup {
			continue
		}
		seen[canonical] = struct{}{}
		slots = append(slots, okLinkSlot{link: canonical})
	}
	if len(slots) <= 1 {
		return nil
	}
	log.Printf("okcalls: пул приглашений — %d ссылок", len(slots))
	return &okLinkPool{slots: slots}
}

// size — сколько приглашений в пуле (0 для nil).
func (p *okLinkPool) size() int {
	if p == nil {
		return 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.slots)
}

// alive сообщает, сколько приглашений ещё не помечено нерабочими.
func (p *okLinkPool) alive() int {
	if p == nil {
		return 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	n := 0
	for i := range p.slots {
		if !p.slots[i].failed {
			n++
		}
	}
	return n
}

// pickForSlot выбирает приглашение для слота: предпочтительное —
// slots[slot % len], при выбывании берётся следующее живое по кругу.
//
// 🎯 Привязка «слот → ссылка» по модулю, а не случайно: слот живёт долго и
// переезжает между соединениями, а квота расходуется на ССЫЛКУ. Случайный
// выбор размазывал бы одни слоты по нескольким квотам, а другие — в одну, и
// предсказать, где кончится место, стало бы нельзя.
func (p *okLinkPool) pickForSlot(slot int) (string, bool) {
	if p == nil || len(p.slots) == 0 {
		return "", false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	n := len(p.slots)
	pref := ((slot % n) + n) % n // slot бывает отрицательным (conn -1 в логах)
	if !p.slots[pref].failed {
		return p.slots[pref].link, true
	}
	for i := 0; i < n; i++ {
		idx := (pref + i) % n
		if !p.slots[idx].failed {
			return p.slots[idx].link, true
		}
	}
	return "", false
}

// markFailedAndNext помечает приглашение нерабочим и отдаёт следующее живое.
//
// Идемпотентно: повторная пометка уже выбывшей ссылки не считается новым
// отказом и не печатает вторую строку в лог (иначе один мёртвый звонок давал
// бы по строке на каждый слот, который на него наткнулся).
//
// Возвращает ("", false), когда живых не осталось, — вызывающий обязан
// прекратить попытки и показать пользователю errOKInvitesExhausted.
func (p *okLinkPool) markFailedAndNext(failedLink, reason string) (string, bool) {
	if p == nil {
		return "", false
	}
	p.mu.Lock()
	defer p.mu.Unlock()

	failedIdx := -1
	newlyFailed := false
	for i := range p.slots {
		if p.slots[i].link == failedLink {
			failedIdx = i
			if !p.slots[i].failed {
				p.slots[i].failed = true
				p.slots[i].reason = reason
				newlyFailed = true
			}
			break
		}
	}
	if newlyFailed {
		clean := sanitizeOKReason(reason)
		fmt.Printf("OKCALL_FAILED|%s|%s\n", shortOKLink(p.slots[failedIdx].link), clean)
		log.Printf("okcalls: приглашение %s помечено нерабочим: %s",
			shortOKLink(p.slots[failedIdx].link), clean)
	}

	n := len(p.slots)
	start := 0
	if failedIdx >= 0 {
		start = (failedIdx + 1) % n
	}
	for i := 0; i < n; i++ {
		idx := (start + i) % n
		if !p.slots[idx].failed {
			next := p.slots[idx].link
			if newlyFailed {
				fmt.Printf("OKCALL_SWITCHED|%s|%s\n",
					shortOKLink(p.slots[failedIdx].link), shortOKLink(next))
				log.Printf("okcalls: переключение на запасное приглашение: %s -> %s",
					shortOKLink(p.slots[failedIdx].link), shortOKLink(next))
			}
			return next, true
		}
	}

	if !p.exhausted {
		p.exhausted = true
		fmt.Printf("OKCALL_POOL_EXHAUSTED|%s\n", sanitizeOKReason(reason))
		log.Printf("okcalls: все приглашения в пуле нерабочие (%s)", sanitizeOKReason(reason))
	}
	return "", false
}

// isFatalInviteError сообщает, что ошибка относится к САМОМУ приглашению, а не
// к сети или квоте: повтор той же ссылки бессмысленен, нужна следующая.
//
// 🚨 Только CallUnavailableError. Капча (captcha_required) сюда НЕ входит:
// ссылка жива, звонок идёт, а капча — состояние на стороне ОК, которое может
// пройти само; выбывание ссылки из пула навсегда из-за неё было бы потерей
// рабочего приглашения. Квота (486) тоже не входит — квота вылечивается
// временем, а не сменой ссылки.
func isFatalInviteError(err error) bool {
	if err == nil {
		return false
	}
	var callErr *CallUnavailableError
	return errors.As(err, &callErr)
}

// fetchWithInviteFailover получает креды для слота, переключаясь на следующее
// живое приглашение при фатальной ошибке текущего.
//
// 🚨 ОДНА реализация на оба места (Proxy.fetchFreshCreds и
// CredPool.standardFetch). В этом проекте уже был случай, когда два
// независимых цикла получения кредов разошлись в поведении — именно поэтому
// фоллбэк вынесен сюда, а не скопирован.
//
// Цикл конечен: каждый шаг либо возвращает результат, либо помечает одно
// приглашение мёртвым, а живых конечное число.
func fetchWithInviteFailover(
	pool *okLinkPool,
	slot int,
	fetch func(link string) (*TURNCreds, error),
) (*TURNCreds, error) {
	link, ok := pool.pickForSlot(slot)
	if !ok {
		return nil, errOKInvitesExhausted
	}
	for {
		creds, err := fetch(link)
		if err == nil {
			return creds, nil
		}
		if !isFatalInviteError(err) {
			return nil, err
		}
		next, has := pool.markFailedAndNext(link, err.Error())
		if !has {
			// Отдаём исходную ошибку: она про конкретное приглашение и
			// содержит причину от ОК, тогда как «пул исчерпан» — лишь
			// следствие.
			return nil, fmt.Errorf("%w (пул приглашений исчерпан)", err)
		}
		link = next
	}
}

// shortOKLink — безопасное для лога имя приглашения: хост и первые символы
// токена, не сам токен. Приглашение — расходуемый секрет: полный токен в
// vpn.log означал бы, что любой, кто видит лог, может занять звонок.
func shortOKLink(link string) string {
	_, token, ok := normalizeOKCallLink(link)
	if !ok {
		return "ok.ru/joincall/…"
	}
	if len(token) > 6 {
		token = token[:6] + "…"
	}
	return "ok.ru/joincall/" + token
}

// sanitizeOKReason приводит причину отказа к одной безопасной строке для
// протокола меток: без переводов строк и разделителя '|', не длиннее 180.
func sanitizeOKReason(reason string) string {
	s := strings.TrimSpace(reason)
	s = strings.ReplaceAll(s, "|", "/")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.ReplaceAll(s, "\r", " ")
	if len(s) > 180 {
		s = s[:180] + "…"
	}
	if s == "" {
		return "приглашение недействительно"
	}
	return s
}
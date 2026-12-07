package proxy

// Общий POST через сессионный клиент с одним повтором на свежем соединении.
//
// 🎯 Раньше эта логика жила только внутри `vkCallsPost`. WorkSpace-фронт
// (creds_workspace.go) делает шесть запросов через тот же клиент и нуждается
// в том же правиле: сетевая ошибка на переиспользованном соединении — это
// почти всегда мёртвый пул, а не недоступный хост, поэтому один повтор на
// свежем клиенте спасает кред. Вторая неудача — настоящий вердикт сети.

import (
	"log"

	tls_client "github.com/bogdanfinn/tls-client"
)

// transportError — ошибка самого транспорта (сокет, таймер, обрыв), а не
// ответ сервиса. Нужна, чтобы отличить «сеть» от «VK так ответил».
type transportError struct{ err error }

func (e *transportError) Error() string { return e.err.Error() }
func (e *transportError) Unwrap() error { return e.err }

// sessionPost выполняет attempt на текущем сессионном клиенте; при сетевой
// ошибке один раз повторяет на свежем клиенте. tag называет фронт в логе.
func sessionPost(tag string, attempt func(tls_client.HttpClient) (map[string]interface{}, error)) (map[string]interface{}, error) {
	if GetSessionClient() == nil {
		return nil, errNoSessionClient(tag)
	}
	h := sessionClient.Load()
	resp, err := attempt(h.c)
	if err == nil {
		h.used.Store(true)
		return resp, nil
	}
	if !isNetworkClassError(err) {
		return resp, err // ответ VK доходит до вызывающего после одного запроса
	}
	if !h.used.Load() && sessionClient.Load() == h {
		// Клиент ещё не завершил ни одного запроса и остаётся текущим:
		// он дозвонился «с нуля» и получил вердикт сети. Второй дозвон
		// лишь удвоил бы ожидание перед откатом на другой путь.
		return resp, err
	}
	if sessionClient.Load() != h {
		log.Printf("%s: сетевая ошибка (%s) — клиент уже заменён сменой пути, повторяю на замене", tag, networkErrorKind(err))
	} else {
		log.Printf("%s: сетевая ошибка (%s) — обновляю сессионный клиент, повторяю на свежем соединении", tag, networkErrorKind(err))
	}
	fresh := rotateVKSessionClient(h, "network error on a pooled connection")
	if fresh == nil {
		return resp, err
	}
	// Что осталось в простое на старом клиенте — мёртвое соединение —
	// закрываем сразу, не дожидаясь 90-секундного таймера пула.
	defer func() { go h.c.CloseIdleConnections() }()
	resp, err = attempt(fresh.c)
	if err == nil {
		fresh.used.Store(true)
	}
	return resp, err
}

// errNoSessionClient — тот же текст, что был у vkCallsPost: вызывающий
// получает понятную причину, а не nil-панику.
func errNoSessionClient(tag string) error {
	return &transportError{err: noSessionClientError(tag)}
}

// noSessionClientError — отдельный тип, чтобы не тянуть fmt в горячий путь.
type noSessionClientError string

func (e noSessionClientError) Error() string { return string(e) + ": нет сессионного клиента" }

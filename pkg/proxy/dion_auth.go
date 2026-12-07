package proxy

// Авторизация создателя комнат DION.
//
// 🎯 Зачем это здесь, а не в Swift: токен нужен Go-рантайму ровно в одном
// месте — при создании временной комнаты (`createRoom`). Swift хранит запись
// в Keychain и передаёт её сюда; Go сам обновляет access-токен по refresh и
// возвращает новую пару через callback, чтобы Swift сохранил её обратно.
//
// 🚨 DION не связан с VK: отдельный источник, отдельная авторизация, никакого
// отката на VK-логин или капчу. Если комната недоступна — соединение падает
// с понятной ошибкой, а не «незаметно» уходит в VK.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode"
)

// ErrDIONAuthorization — пользователь не вошёл в DION (или refresh отклонён).
// UI показывает «Настройки → DION Authorization».
var ErrDIONAuthorization = errors.New("DION: войдите в DION (Настройки → DION Authorization)")

// DIONAuthorization — сохранённая сессия создателя комнат.
type DIONAuthorization struct {
	AuthorizationID  string  `json:"authorization_id"`
	AccessToken      string  `json:"access_token"`
	RefreshToken     string  `json:"refresh_token"`
	RefreshExpiresAt float64 `json:"refresh_expires_at,omitempty"`
}

// Valid проверяет форму записи: идентификатор, оба токена, срок refresh.
// Содержимое токенов не разбирается — только длина/управляющие символы.
func (a DIONAuthorization) Valid() bool {
	if a.AuthorizationID == "" || len(a.AuthorizationID) > 256 {
		return false
	}
	for _, token := range []string{a.AccessToken, a.RefreshToken} {
		if token == "" || len(token) > 65536 || strings.IndexFunc(token, unicode.IsControl) >= 0 {
			return false
		}
	}
	return a.RefreshExpiresAt <= 0 || a.RefreshExpiresAt > float64(time.Now().Unix())
}

type dionAuthorizationState struct {
	mu    sync.Mutex
	auth  DIONAuthorization
	save  func(DIONAuthorization) error
	dirty bool
}

var dionCreator dionAuthorizationState

// SetDIONAuthorization ставит сессию и callback её сохранения.
//
// 🚨 Повторный старт в том же процессе не должен восстанавливать уже
// потраченный refresh-токен: запись с другим authorization_id заменяет
// текущую целиком.
func SetDIONAuthorization(a DIONAuthorization, save func(DIONAuthorization) error) error {
	if !a.Valid() {
		return ErrDIONAuthorization
	}
	dionCreator.mu.Lock()
	defer dionCreator.mu.Unlock()
	if dionCreator.auth.AuthorizationID != a.AuthorizationID {
		dionCreator.auth = a
		dionCreator.dirty = false
	}
	dionCreator.save = save
	return nil
}

// ClearDIONAuthorization сбрасывает сессию (выход из DION или режим VK).
func ClearDIONAuthorization() {
	dionCreator.mu.Lock()
	defer dionCreator.mu.Unlock()
	dionCreator.auth = DIONAuthorization{}
	dionCreator.save = nil
	dionCreator.dirty = false
}

// access возвращает действующий access-токен, обновляя его при истечении.
//
// 🚨 Обновление сериализовано: DION инвалидирует предыдущий refresh-токен,
// поэтому два параллельных refresh гарантированно оставили бы один из них
// мёртвым.
func (s *dionAuthorizationState) access(ctx context.Context, client *http.Client, api string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if !s.auth.Valid() {
		return "", ErrDIONAuthorization
	}
	if s.dirty {
		if s.save == nil || s.save(s.auth) != nil {
			return "", errors.New("DION: не удалось сохранить обновлённую авторизацию")
		}
		s.dirty = false
	}
	if expiry, ok := dionJWTExpiry(s.auth.AccessToken); ok && time.Until(expiry) > 90*time.Second {
		return s.auth.AccessToken, nil
	}
	req, err := http.NewRequestWithContext(ctx, "POST", api+"/platform/v1/auth/refresh/web", bytes.NewReader(nil))
	if err != nil {
		return "", ErrDIONAuthorization
	}
	dionHeaders(req, "")
	req.AddCookie(&http.Cookie{Name: "vc-access-token", Value: s.auth.AccessToken})
	req.AddCookie(&http.Cookie{Name: "vc-refresh-token", Value: s.auth.RefreshToken})
	c := *client
	c.Jar = nil
	response, err := c.Do(req)
	if err != nil {
		return "", errors.New("DION: не удалось обновить сессию; проверьте сеть")
	}
	defer response.Body.Close()
	if response.StatusCode == 401 || response.StatusCode == 403 {
		return "", ErrDIONAuthorization
	}
	if response.StatusCode != 200 {
		return "", errors.New("DION: обновление сессии временно недоступно")
	}
	var tokens struct {
		AccessToken  string `json:"access_token"`
		RefreshToken string `json:"refresh_token"`
	}
	if json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&tokens) != nil || tokens.AccessToken == "" {
		return "", errors.New("DION: ответ обновления сессии не разбирается")
	}
	next := s.auth
	next.AccessToken = tokens.AccessToken
	if tokens.RefreshToken != "" {
		next.RefreshToken = tokens.RefreshToken
		next.RefreshExpiresAt = 0
	}
	for _, cookie := range response.Cookies() {
		if cookie.Name != "vc-refresh-token" {
			continue
		}
		next.RefreshToken = cookie.Value
		next.RefreshExpiresAt = 0
		if !cookie.Expires.IsZero() {
			next.RefreshExpiresAt = float64(cookie.Expires.Unix())
		} else if cookie.MaxAge > 0 {
			next.RefreshExpiresAt = float64(time.Now().Add(time.Duration(cookie.MaxAge) * time.Second).Unix())
		} else if cookie.MaxAge < 0 {
			return "", ErrDIONAuthorization
		}
	}
	if !next.Valid() {
		return "", ErrDIONAuthorization
	}
	// Новый токен сохраняем даже при ошибке записи: старый уже мог быть потрачен.
	s.auth = next
	s.dirty = true
	if s.save == nil || s.save(next) != nil {
		return "", errors.New("DION: не удалось сохранить обновлённую сессию; войдите заново")
	}
	s.dirty = false
	expiry, ok := dionJWTExpiry(next.AccessToken)
	if !ok || time.Until(expiry) <= 90*time.Second {
		return "", ErrDIONAuthorization
	}
	return next.AccessToken, nil
}

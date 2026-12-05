package proxy

import (
	"testing"
	"time"
)

// TestVKTeamsDig проверяет разбор вложенных ответов VK Teams/OK Calls: это
// единственное место, где формат ответа зашит в код, и ошибка здесь тихо
// ломает весь fallback.
func TestVKTeamsDig(t *testing.T) {
	m := map[string]any{
		"results": map[string]any{
			"token": "guest-token",
			"sn":    float64(42),
		},
		"turn_server": map[string]any{
			"username":   "1796383206:key",
			"credential": "secret",
			"urls":       []any{"turn:1.2.3.4:3478?transport=udp", "turns:5.6.7.8:5349"},
		},
	}

	if got := vkTeamsDigString(m, "results", "token"); got != "guest-token" {
		t.Fatalf("token = %q, ожидался guest-token", got)
	}
	// Число должно печататься как целое: sn приходит JSON-числом (float64).
	if got := vkTeamsDigString(m, "results", "sn"); got != "42" {
		t.Fatalf("sn = %q, ожидалось 42", got)
	}
	if got := vkTeamsDigString(m, "results", "missing"); got != "" {
		t.Fatalf("отсутствующий путь = %q, ожидалась пустая строка", got)
	}

	urls := vkTeamsStringList(vkTeamsDig(m, "turn_server", "urls"))
	if len(urls) != 2 {
		t.Fatalf("urls = %v, ожидалось 2 элемента", urls)
	}
}

// TestVKTeamsClassifyOKError: ошибка в теле OK Calls должна распознаваться как
// ошибка (по ней fallback прекращает попытки, а не висит в ретраях).
func TestVKTeamsClassifyOKError(t *testing.T) {
	if err := vkTeamsClassifyOKError(map[string]any{"session_key": "k"}); err != nil {
		t.Fatalf("успешный ответ распознан как ошибка: %v", err)
	}
	err := vkTeamsClassifyOKError(map[string]any{
		"error": map[string]any{
			"error_code": float64(9005),
			"error_msg":  "Call requires auth",
		},
	})
	if err == nil {
		t.Fatal("ошибка 9005 не распознана")
	}
}

// TestVKTeamsReqIDAndExpiry: reqId не пустой, а срок из username читается для
// лога — сами креды в лог не попадают.
func TestVKTeamsReqIDAndExpiry(t *testing.T) {
	now := time.Unix(1796383206, 123456000)
	if got := vkTeamsReqID(now); got == "" {
		t.Fatal("reqId пуст")
	}
	if got := expiryText("1796383206:key"); got == "?" {
		t.Fatal("срок из username не разобран")
	}
	if got := expiryText("no-colon"); got != "?" {
		t.Fatalf("битый username = %q, ожидалось ?", got)
	}
}

// TestVKTeamsTurnAddresses: адреса TURN приходят в формах turn:/turns: с query, а
// пул ждёт host:port — префиксы и параметры должны сниматься.
func TestVKTeamsTurnAddresses(t *testing.T) {
	addrs := vkTeamsTurnAddresses([]string{
		"turn:1.2.3.4:3478?transport=udp",
		"turns:5.6.7.8:5349",
		"",
	})
	if len(addrs) != 2 {
		t.Fatalf("адреса = %v, ожидалось 2", addrs)
	}
	if addrs[0] != "1.2.3.4:3478" || addrs[1] != "5.6.7.8:5349" {
		t.Fatalf("адреса = %v, ожидались host:port без префиксов", addrs)
	}
}

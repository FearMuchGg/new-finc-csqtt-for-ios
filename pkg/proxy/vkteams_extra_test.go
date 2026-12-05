package proxy

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestVKTeamsPoolMergeKeepsLive: fallback НЕ должен уничтожать живой набор
// подписки. Живые записи остаются в своих слотах, мёртвые отбрасываются,
// новые занимают свободные.
func TestVKTeamsPoolMergeKeepsLive(t *testing.T) {
	dir := t.TempDir()
	cachePath := filepath.Join(dir, "creds-pool.json")
	now := time.Now().Unix()
	seed := credCacheFile{
		Version: credCacheVersion,
		SavedAt: now,
		Mode:    credCacheModeAnon,
		Creds: []credCacheEntry{
			{Slot: 0, Address: "1.1.1.1:3478", Username: fmt.Sprintf("%d:live", now+3600), Password: "p1"},
			{Slot: 1, Address: "2.2.2.2:3478", Username: fmt.Sprintf("%d:dead", now-600), Password: "p2"},
		},
	}
	data, err := json.MarshalIndent(seed, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cachePath, data, 0o600); err != nil {
		t.Fatal(err)
	}
	creds := &TURNCreds{
		Username:  fmt.Sprintf("%d:vk", now+7200),
		Password:  "vkpass",
		Address:   "3.3.3.3:3478",
		Addresses: []string{"3.3.3.3:3478", "4.4.4.4:3478"},
	}
	if err := writeVKTeamsPool(cachePath, creds, credCacheModeAnon); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(cachePath)
	if err != nil {
		t.Fatal(err)
	}
	var got credCacheFile
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	// Живая запись подписки + две новые = 3; мёртвая отброшена.
	if len(got.Creds) != 3 {
		t.Fatalf("записей %d, ожидалось 3: %+v", len(got.Creds), got.Creds)
	}
	var liveKept, deadKept, vkCount int
	for _, e := range got.Creds {
		switch {
		case strings.HasSuffix(e.Username, ":live"):
			liveKept++
		case strings.HasSuffix(e.Username, ":dead"):
			deadKept++
		case strings.HasSuffix(e.Username, ":vk"):
			vkCount++
		}
	}
	if liveKept != 1 || deadKept != 0 || vkCount != 2 {
		t.Fatalf("live=%d dead=%d vk=%d", liveKept, deadKept, vkCount)
	}
}

// TestRecentlyMintedVKTeams: пока набор моложе окна и жив, автоматика новую
// сессию не открывает.
func TestRecentlyMintedVKTeams(t *testing.T) {
	dir := t.TempDir()
	cachePath := filepath.Join(dir, "creds-pool.json")
	now := time.Now().Unix()
	write := func(m vkTeamsFallbackMark) {
		data, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(vkTeamsMarkerPath(cachePath), data, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(vkTeamsFallbackMark{Status: "ok", At: now - 60, ExpiresAt: now + 3600})
	if !recentlyMintedVKTeams(cachePath) {
		t.Fatal("свежий живой набор должен блокировать новую сессию")
	}
	write(vkTeamsFallbackMark{Status: "ok", At: now - 600, ExpiresAt: now + 3600})
	if recentlyMintedVKTeams(cachePath) {
		t.Fatal("старый набор не должен блокировать")
	}
	write(vkTeamsFallbackMark{Status: "fail", At: now - 60, ExpiresAt: now + 3600})
	if recentlyMintedVKTeams(cachePath) {
		t.Fatal("неудачная попытка не должна блокировать")
	}
}

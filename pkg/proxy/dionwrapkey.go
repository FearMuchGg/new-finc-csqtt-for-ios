// SPDX-License-Identifier: MIT

package proxy

import (
	"crypto/cipher"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

const WrapKeyLen = 32

// Static scan errors: returned on the unauthenticated/forged packet path, which
// must not allocate (see rtp.go static error block comment).
var (
	errNotRTPPacketWire = errors.New("obfs: not an RTP packet")
	errNoMatchingKey    = errors.New("obfs: no matching key")
)

// DeriveDionWrapKey derives the 32-byte ChaCha20-Poly1305 AEAD key from a connection password.
// Uses the WDTT-WRAP-v1 domain separator for wire compatibility with TURNPLUS / WDTT clients.
func DeriveDionWrapKey(password string) ([]byte, error) {
	if password == "" {
		return nil, errors.New("obfs: empty password")
	}
	key := make([]byte, WrapKeyLen)
	reader := hkdf.New(
		sha256.New,
		[]byte(password),
		[]byte("WDTT-WRAP-v1"),
		[]byte("rtp-obfs/chacha20poly1305"),
	)
	if _, err := io.ReadFull(reader, key); err != nil {
		return nil, fmt.Errorf("obfs: derive wrap key: %w", err)
	}
	return key, nil
}

// WrapKeyID computes a stable non-secret 16-hex-char identifier for a password.
func WrapKeyID(password string) string {
	sum := sha256.Sum256([]byte("WDTT-WRAP-ID-v1\x00" + password))
	return hex.EncodeToString(sum[:8])
}

// ZeroBytes overwrites sensitive key material in memory.
func ZeroBytes(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

type wrapEntry struct {
	id   string
	key  []byte
	aead cipher.AEAD
}

// KeyStore maintains active derived WRAP keys and pre-built AEAD ciphers with lock-free reads.
type KeyStore struct {
	writeMu  sync.Mutex
	snapshot atomic.Pointer[[]wrapEntry]
}

// NewKeyStore creates an empty KeyStore.
func NewKeyStore() *KeyStore {
	ks := &KeyStore{}
	empty := make([]wrapEntry, 0)
	ks.snapshot.Store(&empty)
	return ks
}

// SyncPasswords atomically replaces the active key set with the provided passwords.
func (s *KeyStore) SyncPasswords(passwords []string) {
	seen := make(map[string]struct{}, len(passwords))
	next := make([]wrapEntry, 0, len(passwords))
	for _, p := range passwords {
		if p == "" {
			continue
		}
		if _, dup := seen[p]; dup {
			continue
		}
		seen[p] = struct{}{}
		key, err := DeriveDionWrapKey(p)
		if err != nil {
			continue
		}
		aead, err := chacha20poly1305.New(key)
		if err != nil {
			continue
		}
		next = append(next, wrapEntry{
			id:   "pass:" + WrapKeyID(p),
			key:  key,
			aead: aead,
		})
	}

	s.writeMu.Lock()
	s.snapshot.Swap(&next)
	s.writeMu.Unlock()
	// Do not call ZeroBytes on previous snapshot entries because lock-free readers
	// in KeyStore.Unwrap may still hold references to the prior slice.
}

// AddPassword adds a single password key if not already present.
func (s *KeyStore) AddPassword(password string) error {
	if password == "" {
		return errors.New("empty password")
	}
	key, err := DeriveDionWrapKey(password)
	if err != nil {
		return err
	}
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return err
	}
	id := "pass:" + WrapKeyID(password)

	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	cur := *s.snapshot.Load()
	for _, existing := range cur {
		if existing.id == id && subtle.ConstantTimeCompare(existing.key, key) == 1 {
			ZeroBytes(key)
			return nil
		}
	}
	next := make([]wrapEntry, len(cur)+1)
	copy(next, cur)
	next[len(cur)] = wrapEntry{id: id, key: key, aead: aead}
	s.snapshot.Store(&next)
	return nil
}

// RemovePassword removes a password key and evicts its AEAD cipher from cache.
func (s *KeyStore) RemovePassword(password string) {
	if password == "" {
		return
	}
	id := "pass:" + WrapKeyID(password)

	s.writeMu.Lock()
	cur := *s.snapshot.Load()
	next := make([]wrapEntry, 0, len(cur))
	for _, e := range cur {
		if e.id == id {
			continue
		}
		next = append(next, e)
	}
	s.snapshot.Store(&next)
	s.writeMu.Unlock()
	// Leave prior entry key slices intact for concurrent lock-free Unwrap readers until GC.
}

// Count returns the number of active keys.
func (s *KeyStore) Count() int {
	ptr := s.snapshot.Load()
	if ptr == nil {
		return 0
	}
	return len(*ptr)
}

// Unwrap attempts to authenticate and decrypt wire into dst using any active key (lock-free).
func (s *KeyStore) Unwrap(wire, dst []byte) ([]byte, string, int, error) {
	_, key, id, n, err := s.unwrapWithAEAD(wire, dst)
	return key, id, n, err
}

func (s *KeyStore) unwrapWithAEAD(wire, dst []byte) (cipher.AEAD, []byte, string, int, error) {
	if !IsRTPPacket(wire) {
		return nil, nil, "", 0, errNotRTPPacketWire
	}
	ptr := s.snapshot.Load()
	if ptr == nil || len(*ptr) == 0 {
		return nil, nil, "", 0, errNoMatchingKey
	}
	for _, entry := range *ptr {
		n, err := UnwrapPacketWithAEAD(entry.aead, wire, dst)
		if err == nil {
			keyCopy := make([]byte, len(entry.key))
			copy(keyCopy, entry.key)
			return entry.aead, keyCopy, entry.id, n, nil
		}
	}
	return nil, nil, "", 0, errNoMatchingKey
}



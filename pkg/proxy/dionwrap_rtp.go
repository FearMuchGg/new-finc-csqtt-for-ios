// SPDX-License-Identifier: MIT

package proxy

import (
	"crypto/cipher"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	mathrand "math/rand/v2"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

var noncePool = sync.Pool{
	New: func() any {
		return new([12]byte)
	},
}

// Static protocol errors. These are package-level sentinels on purpose: the
// invalid/forged-packet drop path (WrapPacketConn.ReadFrom) must stay allocation
// free under a garbage flood, and fmt.Errorf/errors.New per packet would put GC
// pressure on an attacker-controlled path.
var (
	errNilAEAD        = errors.New("obfs: nil AEAD")
	errNilConfig      = errors.New("obfs: nil DionWrapConfig")
	errEmptyPayload   = errors.New("obfs: empty payload")
	errPacketTooShort = errors.New("obfs: packet too short")
	errNotRTPv2       = errors.New("obfs: not RTP v2")
	errTruncatedExt   = errors.New("obfs: truncated RTP extension")
	errInvalidPadding = errors.New("obfs: invalid padding length")
	errNoPayload      = errors.New("obfs: no payload")
	errDstTooSmall    = errors.New("obfs: dst buffer too small")
	errAuthFailed     = errors.New("obfs: auth failed")
)

const (
	RTPHeaderLen     = 12
	rtpExtHeaderLen  = 24
	rtpExtMagic      = 0xBEDE
	replayWindowBits = 4096
)

// ReplayWindow provides O(1) per-session anti-replay protection over RTP (SSRC, Seq)
// using an RFC 6479-style 4096-packet sliding bitmask without heap allocations.
type ReplayWindow struct {
	mu          sync.Mutex
	bitmap      [replayWindowBits / 64]uint64
	ssrc        uint32
	highestSeq  uint64
	initialized bool
}

// Reset clears the replay window state in place (safe for concurrent reuse without copying the mutex).
func (w *ReplayWindow) Reset() {
	w.mu.Lock()
	w.bitmap = [replayWindowBits / 64]uint64{}
	w.ssrc = 0
	w.highestSeq = 0
	w.initialized = false
	w.mu.Unlock()
}

func (w *ReplayWindow) bitPos(seq uint64) (uint, uint64) {
	idx := uint(seq & (replayWindowBits - 1))
	return idx >> 6, uint64(1) << (idx & 63)
}

func (w *ReplayWindow) hasBit(seq uint64) bool {
	word, mask := w.bitPos(seq)
	return (w.bitmap[word] & mask) != 0
}

func (w *ReplayWindow) setBit(seq uint64) {
	word, mask := w.bitPos(seq)
	w.bitmap[word] |= mask
}

func (w *ReplayWindow) clearBit(seq uint64) {
	word, mask := w.bitPos(seq)
	w.bitmap[word] &^= mask
}

// Accept checks whether wire has a fresh, non-replayed RTP sequence number for the session SSRC.
// Callers must authenticate the packet via AEAD before calling Accept so forged headers cannot advance the window.
func (w *ReplayWindow) Accept(wire []byte) bool {
	if len(wire) < RTPHeaderLen {
		return false
	}
	seq := binary.BigEndian.Uint16(wire[2:4])
	ssrc := binary.BigEndian.Uint32(wire[8:12])

	w.mu.Lock()
	defer w.mu.Unlock()

	if !w.initialized {
		w.ssrc = ssrc
		w.highestSeq = uint64(seq)
		w.bitmap = [replayWindowBits / 64]uint64{}
		w.setBit(w.highestSeq)
		w.initialized = true
		return true
	}
	if w.ssrc != ssrc {
		return false
	}

	diff16 := seq - uint16(w.highestSeq)
	if diff16 == 0 {
		return false
	}

	if diff16 < 0x8000 {
		advance := uint64(diff16)
		if advance >= replayWindowBits {
			w.bitmap = [replayWindowBits / 64]uint64{}
		} else {
			for i := uint64(1); i <= advance; i++ {
				w.clearBit(w.highestSeq + i)
			}
		}
		w.highestSeq += advance
		w.setBit(w.highestSeq)
		return true
	}

	behind := uint64(uint16(w.highestSeq) - seq)
	if behind >= replayWindowBits {
		return false
	}
	targetSeq := w.highestSeq - behind
	if w.hasBit(targetSeq) {
		return false
	}
	w.setBit(targetSeq)
	return true
}

// DionWrapConfig configures outbound RTP obfuscation framing.
type DionWrapConfig struct {
	SSRC        uint32
	PayloadType uint8
	PaddingMax  int
	// UseExt enables the 24-byte RFC 8285 one-byte RTP header extension
	// (abs-send-time + transport-wide-cc), wall-clock RTP timestamps, and
	// sparse P=0 padding. Set automatically by WrapPacketConn when the client
	// sends X=1 packets; left false for legacy X=0 clients.
	UseExt bool
}

// NewConfig creates a randomized DionWrapConfig for "audio" (PT 111) or "video" (PT 96).
func NewConfig(mode string) (*DionWrapConfig, error) {
	var buf [4]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return nil, err
	}
	pt := uint8(111)
	pad := 24
	if strings.EqualFold(strings.TrimSpace(mode), "video") {
		pt = 96
		pad = 60
	}
	return &DionWrapConfig{
		SSRC:        binary.BigEndian.Uint32(buf[:]),
		PayloadType: pt,
		PaddingMax:  pad,
	}, nil
}

// State holds monotonic RTP sequence/timestamp counters and per-stream PRNG/AEAD state.
type State struct {
	mu                sync.Mutex
	initSeq           uint16
	initTs            uint32
	startTime         time.Time
	count             uint64
	lastSendNs        int64
	lastTs            uint32
	lastTsChangeCount uint64
	hasLastTs         bool
	twccSeq           uint16
	prng              *mathrand.ChaCha8
	cachedKey         [WrapKeyLen]byte
	cachedAEAD        cipher.AEAD
	hasCached         bool
}

// NewState initializes an Obfs State with random starting sequence, timestamp, and seeded PRNG.
func NewState() (*State, error) {
	var buf [8]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return nil, err
	}
	var seed [32]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, err
	}
	return &State{
		initSeq:   binary.BigEndian.Uint16(buf[0:2]),
		initTs:    binary.BigEndian.Uint32(buf[2:6]),
		twccSeq:   binary.BigEndian.Uint16(buf[6:8]),
		startTime: time.Now(),
		prng:      mathrand.NewChaCha8(seed),
	}, nil
}

func (s *State) ensurePRNGLocked() error {
	if s.startTime.IsZero() {
		s.startTime = time.Now()
	}
	if s.prng != nil {
		return nil
	}
	var seed [32]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return err
	}
	s.prng = mathrand.NewChaCha8(seed)
	return nil
}

func (s *State) cachedCipher(key []byte) (cipher.AEAD, error) {
	if len(key) != WrapKeyLen {
		return nil, fmt.Errorf("obfs: key must be %d bytes (got %d)", WrapKeyLen, len(key))
	}
	s.mu.Lock()
	if s.hasCached && subtleEqual32(s.cachedKey[:], key) {
		aead := s.cachedAEAD
		s.mu.Unlock()
		return aead, nil
	}
	s.mu.Unlock()

	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	copy(s.cachedKey[:], key)
	s.cachedAEAD = aead
	s.hasCached = true
	s.mu.Unlock()
	return aead, nil
}

func subtleEqual32(a, b []byte) bool {
	if len(a) != 32 || len(b) != 32 {
		return false
	}
	var diff byte
	for i := 0; i < 32; i++ {
		diff |= a[i] ^ b[i]
	}
	return diff == 0
}

// BuildNonce constructs the 12-byte AEAD nonce from RTP header fields.
func BuildNonce(ssrc uint32, seq uint16, ts uint32) [12]byte {
	var n [12]byte
	fillNonce(&n, ssrc, seq, ts)
	return n
}

func fillNonce(n *[12]byte, ssrc uint32, seq uint16, ts uint32) {
	binary.BigEndian.PutUint32(n[0:4], ssrc)
	binary.BigEndian.PutUint16(n[4:6], seq)
	n[6] = 0
	n[7] = 0
	binary.BigEndian.PutUint32(n[8:12], ts)
}

// HasExtHeader reports whether wire begins with a valid 24-byte RFC 8285
// one-byte RTP extension header (X=1, profile 0xBEDE, length 2 words).
func HasExtHeader(wire []byte) bool {
	return len(wire) >= rtpExtHeaderLen+1 &&
		wire[0]&0x10 != 0 &&
		binary.BigEndian.Uint16(wire[12:14]) == rtpExtMagic &&
		binary.BigEndian.Uint16(wire[14:16]) == 2
}

// IsRTPPacket checks whether wire starts with an RTP v2 header carrying PT 111 or 96.
func IsRTPPacket(wire []byte) bool {
	if len(wire) < RTPHeaderLen+1 {
		return false
	}
	if (wire[0] >> 6) != 2 {
		return false
	}
	pt := wire[1] & 0x7F
	return pt == 111 || pt == 96
}

// WrapPacket encrypts payload into an RTP-obfs packet. Reuses dst when its capacity allows.
func WrapPacket(key, payload []byte, cfg *DionWrapConfig, state *State, dst []byte) ([]byte, error) {
	aead, err := state.cachedCipher(key)
	if err != nil {
		return nil, fmt.Errorf("obfs: cipher init: %w", err)
	}
	return WrapPacketWithAEAD(aead, payload, cfg, state, dst)
}

const (
	rtpPadChanceThreshold = 38 // 38/256 ≈ 14.8% sparse P=1 on small packets when UseExt is enabled
	rtpLargePayloadPMTU   = 1100
)

// WrapPacketWithAEAD encrypts payload using a pre-initialized cipher.AEAD with zero heap allocations when dst has capacity.
// cfg is mandatory: it carries SSRC/PayloadType/PaddingMax used to build the RTP header. Passing nil is an error
// (previously it panicked on the unconditional cfg.SSRC/PayloadType dereference).
func WrapPacketWithAEAD(aead cipher.AEAD, payload []byte, cfg *DionWrapConfig, state *State, dst []byte) ([]byte, error) {
	if aead == nil {
		return nil, errNilAEAD
	}
	if cfg == nil {
		return nil, errNilConfig
	}
	if len(payload) == 0 {
		return nil, errEmptyPayload
	}

	effPadMax := cfg.PaddingMax
	if cfg.UseExt {
		if len(payload) >= rtpLargePayloadPMTU {
			effPadMax = 0
		}
	} else {
		// Smart PMTU cap: keep large mobile packets comfortably under 1380-1400B wire size.
		if len(payload) >= rtpLargePayloadPMTU && effPadMax > 4 {
			effPadMax = 4
		}
	}

	now := time.Now()
	nowNs := now.UnixNano()
	state.mu.Lock()
	if err := state.ensurePRNGLocked(); err != nil {
		state.mu.Unlock()
		return nil, fmt.Errorf("obfs: prng init: %w", err)
	}
	c := state.count
	state.count++
	seq := state.initSeq + uint16(c)

	var (
		ts      uint32
		marker  bool
		twccSeq uint16
	)
	if cfg.UseExt {
		elapsed := now.Sub(state.startTime)
		if elapsed < 0 {
			elapsed = 0
		}
		elapsedNs := elapsed.Nanoseconds()
		if cfg.PayloadType == 96 {
			frame := uint64(elapsedNs / int64(33333*time.Microsecond))
			ts = state.initTs + uint32(frame*3000)
		} else {
			frame := uint64(elapsedNs / int64(20*time.Millisecond))
			ts = state.initTs + uint32(frame*960)
		}
		newFrame := false
		if state.hasLastTs {
			if int32(ts-state.lastTs) < 0 {
				ts = state.lastTs
			}
			if ts == state.lastTs && c-state.lastTsChangeCount >= 32768 {
				ts = state.lastTs + 1
			}
			if ts != state.lastTs {
				newFrame = true
				state.lastTs = ts
				state.lastTsChangeCount = c
			}
		} else {
			state.lastTs = ts
			state.lastTsChangeCount = c
			state.hasLastTs = true
		}
		afterSilence := c == 0 || (state.lastSendNs > 0 && nowNs-state.lastSendNs > 100_000_000)
		marker = afterSilence || (cfg.PayloadType == 96 && newFrame)
		state.lastSendNs = nowNs
		twccSeq = state.twccSeq
		state.twccSeq++
	} else {
		marker = c == 0 || (state.lastSendNs > 0 && nowNs-state.lastSendNs > 100_000_000)
		state.lastSendNs = nowNs
		ts = state.initTs + uint32(c)*960 + uint32(c>>16)
	}

	padRand := 0
	var padSeed uint64
	if effPadMax > 0 {
		padSeed = state.prng.Uint64()
		if cfg.UseExt {
			if byte(padSeed) < rtpPadChanceThreshold {
				padRand = 1 + int((padSeed>>8)%uint64(effPadMax))
			}
		} else {
			padRand = int(padSeed % uint64(effPadMax+1))
		}
	}
	state.mu.Unlock()

	noncePtr := noncePool.Get().(*[12]byte)
	fillNonce(noncePtr, cfg.SSRC, seq, ts)

	padTotal := 0
	if padRand > 0 {
		padTotal = padRand + 1
	}
	headerLen := RTPHeaderLen
	if cfg.UseExt {
		headerLen = rtpExtHeaderLen
	}
	outLen := headerLen + len(payload) + chacha20poly1305.Overhead + padTotal

	out := dst
	if cap(out) < outLen {
		out = make([]byte, outLen)
	} else {
		out = out[:outLen]
	}

	out[0] = 0x80 // V=2, P=0, X=0
	if padTotal > 0 {
		out[0] |= 0x20 // P=1 when random padding is appended
	}
	if cfg.UseExt {
		out[0] |= 0x10 // X=1 RFC 8285 one-byte header extension
	}
	ptByte := cfg.PayloadType & 0x7F
	if marker {
		ptByte |= 0x80 // M=1 on first packet, video frame boundary, or after silence > 100ms
	}
	out[1] = ptByte
	binary.BigEndian.PutUint16(out[2:4], seq)
	binary.BigEndian.PutUint32(out[4:8], ts)
	binary.BigEndian.PutUint32(out[8:12], cfg.SSRC)

	if cfg.UseExt {
		// RFC 8285 one-byte extension: abs-send-time (ID=3, 3B) + transport-wide-cc (ID=5, 2B) + 1B pad.
		binary.BigEndian.PutUint16(out[12:14], rtpExtMagic)
		binary.BigEndian.PutUint16(out[14:16], 2)
		out[16] = 0x32
		sec := uint64(now.Unix())
		nsec := uint64(now.Nanosecond())
		ast := ((sec << 18) | ((nsec << 18) / 1_000_000_000)) & 0xFFFFFF
		out[17] = byte(ast >> 16)
		out[18] = byte(ast >> 8)
		out[19] = byte(ast)
		out[20] = 0x51
		binary.BigEndian.PutUint16(out[21:23], twccSeq)
		out[23] = 0x00
	}

	sealed := aead.Seal(out[headerLen:headerLen], noncePtr[:], payload, out[:headerLen])
	noncePool.Put(noncePtr)
	// RTP padding is appended AFTER aead.Seal: the random filler bytes and the
	// trailing padding-length byte are deliberately outside the AEAD seal (they
	// are neither encrypted nor authenticated), matching regular RTP padding.
	// T12 fuzz invariant: mutating any filler byte in wire[payloadEnd:len-1]
	// while keeping the last byte (padLen) unchanged must still decrypt; mutating
	// the last byte changes payloadEnd and therefore fails the AEAD tag.
	if padTotal > 0 {
		padStart := headerLen + len(sealed)
		fillFastRandom(out[padStart:padStart+padRand], padSeed^uint64(c))
		out[outLen-1] = byte(padTotal)
	}
	return out, nil
}

func fillFastRandom(dst []byte, seed uint64) {
	// SplitMix64 expansion from ChaCha8 seed: zero syscalls, zero mutex hold, zero allocs.
	x := seed + 0x9e3779b97f4a7c15
	for i := 0; i < len(dst); {
		x ^= x >> 30
		x *= 0xbf58476d1ce4e5b9
		x ^= x >> 27
		x *= 0x94d049bb133111eb
		x ^= x >> 31
		rem := len(dst) - i
		if rem >= 8 {
			binary.LittleEndian.PutUint64(dst[i:i+8], x)
			i += 8
		} else {
			for j := 0; j < rem; j++ {
				dst[i+j] = byte(x >> (8 * j))
			}
			break
		}
	}
}

// UnwrapPacket authenticates and decrypts an RTP-obfs packet into dst, returning plaintext length.
func UnwrapPacket(key, wire, dst []byte) (int, error) {
	if len(key) != WrapKeyLen {
		return 0, fmt.Errorf("obfs: key must be %d bytes (got %d)", WrapKeyLen, len(key))
	}
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		return 0, fmt.Errorf("obfs: cipher init: %w", err)
	}
	return UnwrapPacketWithAEAD(aead, wire, dst)
}

// UnwrapPacketWithAEAD authenticates and decrypts an RTP-obfs packet using a pre-initialized cipher.AEAD.
func UnwrapPacketWithAEAD(aead cipher.AEAD, wire, dst []byte) (int, error) {
	if aead == nil {
		return 0, errNilAEAD
	}
	if len(wire) < RTPHeaderLen+1 {
		return 0, errPacketTooShort
	}
	if (wire[0] >> 6) != 2 {
		return 0, errNotRTPv2
	}

	headerLen := RTPHeaderLen
	if wire[0]&0x10 != 0 {
		if len(wire) < rtpExtHeaderLen+1 {
			return 0, errTruncatedExt
		}
		if binary.BigEndian.Uint16(wire[12:14]) == rtpExtMagic && binary.BigEndian.Uint16(wire[14:16]) == 2 {
			headerLen = rtpExtHeaderLen
		}
	}

	seq := binary.BigEndian.Uint16(wire[2:4])
	ts := binary.BigEndian.Uint32(wire[4:8])
	ssrc := binary.BigEndian.Uint32(wire[8:12])

	payloadEnd := len(wire)
	if wire[0]&0x20 != 0 {
		// The trailing padding-length byte is outside the AEAD seal (RTP padding
		// is unauthenticated, see WrapPacketWithAEAD); it only changes framing,
		// so a forged value here is rejected by the AEAD tag below.
		padLen := int(wire[len(wire)-1])
		if padLen == 0 || padLen > payloadEnd-headerLen {
			return 0, errInvalidPadding
		}
		payloadEnd -= padLen
	}

	ciphertextLen := payloadEnd - headerLen
	if ciphertextLen <= chacha20poly1305.Overhead {
		return 0, errNoPayload
	}
	if ciphertextLen-chacha20poly1305.Overhead > len(dst) {
		return 0, errDstTooSmall
	}

	noncePtr := noncePool.Get().(*[12]byte)
	fillNonce(noncePtr, ssrc, seq, ts)
	plain, err := aead.Open(dst[:0], noncePtr[:], wire[headerLen:payloadEnd], wire[:headerLen])
	noncePool.Put(noncePtr)
	if err != nil {
		return 0, errAuthFailed
	}
	return len(plain), nil
}



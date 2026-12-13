// SPDX-License-Identifier: MIT

package proxy

// DION-WRAP transport: WDTT-WRAP-v1 (RTP obfuscation, ChaCha20-Poly1305)
// over VK/DION TURN, then a plain GETCONF for WireGuard auto-provisioning.
// No DTLS — DION cuts DTLS, so this is the transport used automatically when
// the DION credential source is selected. Wire-compatible with the turnplus
// server's GETCONF endpoint (the same WrapAProvision machinery).

import (
	"context"
	"fmt"
	"log"
	"net"
	"sync"
	"time"

	"github.com/cbeuw/connutil"
)

// dionWrapPacketConn wraps a base net.PacketConn with WDTT-WRAP-v1 obfuscation.
// WriteTo wraps; ReadFrom unwraps (invalid packets are dropped, never panic).
type dionWrapPacketConn struct {
	base  net.PacketConn
	raddr net.Addr
	key   []byte
	cfg   *DionWrapConfig
	state *State

	txMu    sync.Mutex
	rxMu    sync.Mutex
	txBuf   []byte
	rxBuf   []byte
}

func newDionWrapPacketConn(base net.PacketConn, raddr net.Addr, key []byte) (*dionWrapPacketConn, error) {
	if len(key) != WrapKeyLen {
		return nil, fmt.Errorf("dionwrap: key must be %d bytes (got %d)", WrapKeyLen, len(key))
	}
	cfg, err := NewConfig("audio")
	if err != nil {
		return nil, err
	}
	st, err := NewState()
	if err != nil {
		return nil, err
	}
	return &dionWrapPacketConn{
		base:  base,
		raddr: raddr,
		key:   key,
		cfg:   cfg,
		state: st,
		txBuf: make([]byte, 2048),
		rxBuf: make([]byte, 2048),
	}, nil
}

func (c *dionWrapPacketConn) WriteTo(payload []byte, addr net.Addr) (int, error) {
	c.txMu.Lock()
	defer c.txMu.Unlock()
	wire, err := WrapPacket(c.key, payload, c.cfg, c.state, c.txBuf)
	if err != nil {
		return 0, err
	}
	_, werr := c.base.WriteTo(wire, c.raddr)
	if werr != nil {
		return 0, werr
	}
	return len(payload), nil
}

func (c *dionWrapPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	c.rxMu.Lock()
	defer c.rxMu.Unlock()
	for {
		n, _, err := c.base.ReadFrom(c.rxBuf)
		if err != nil {
			return 0, c.raddr, err
		}
		m, uerr := UnwrapPacket(c.key, c.rxBuf[:n], p)
		if uerr != nil {
			continue // drop garbage silently
		}
		return m, c.raddr, nil
	}
}

func (c *dionWrapPacketConn) Close() error                       { return c.base.Close() }
func (c *dionWrapPacketConn) LocalAddr() net.Addr                { return c.base.LocalAddr() }
func (c *dionWrapPacketConn) SetDeadline(t time.Time) error      { return c.base.SetDeadline(t) }
func (c *dionWrapPacketConn) SetReadDeadline(t time.Time) error  { return c.base.SetReadDeadline(t) }
func (c *dionWrapPacketConn) SetWriteDeadline(t time.Time) error { return c.base.SetWriteDeadline(t) }

// dionWrapConn adapts a dionWrapPacketConn to a net.Conn against a fixed peer.
type dionWrapConn struct {
	pc   *dionWrapPacketConn
	raddr net.Addr
}

func (c *dionWrapConn) Read(p []byte) (int, error) {
	n, _, err := c.pc.ReadFrom(p)
	return n, err
}

func (c *dionWrapConn) Write(p []byte) (int, error) {
	return c.pc.WriteTo(p, c.raddr)
}

func (c *dionWrapConn) Close() error                       { return c.pc.Close() }
func (c *dionWrapConn) LocalAddr() net.Addr                { return c.pc.LocalAddr() }
func (c *dionWrapConn) RemoteAddr() net.Addr               { return c.raddr }
func (c *dionWrapConn) SetDeadline(t time.Time) error      { return c.pc.SetDeadline(t) }
func (c *dionWrapConn) SetReadDeadline(t time.Time) error  { return c.pc.SetReadDeadline(t) }
func (c *dionWrapConn) SetWriteDeadline(t time.Time) error { return c.pc.SetWriteDeadline(t) }

// runDionWrapSession is the DION-WRAP transport: WDTT-WRAP-v1 (no DTLS) over
// TURN, then GETCONF for WireGuard auto-provisioning.
func (p *Proxy) runDionWrapSession(sessCtx context.Context, linkID string, readyCh chan<- struct{}, signaled *bool, connIdx int) error {
	_ = linkID
	connCtx, connCancel := context.WithCancel(sessCtx)
	defer connCancel()

	conn1, conn2 := connutil.AsyncPacketPipe()
	defer conn1.Close()
	defer conn2.Close()

	turnAddr, creds, credSlot, sessGen, err := p.resolveTURNAddr(sessCtx, connIdx, false)
	if err != nil {
		return err
	}
	attempt := time.Now()
	currentSlot, currentCreds, currentAddr := credSlot, creds, turnAddr
	var leg relayLeg
	leg.gave.watch(connCancel, connIdx, p.config.UseUDP)
	defer func() { p.releaseLease(currentSlot, currentCreds, currentAddr, &leg.gave) }()

	turnDone, _ := p.goRunTURN(connCtx, &leg, turnAddr, creds, conn2, connIdx, credSlot, sessGen, connCancel)
	defer p.joinRelayLeg(&leg, connCancel, connIdx)

	// WDTT-WRAP-v1 obfuscation around the TURN-transport end of the pipe.
	password := p.config.DionWrapPassword
	if password == "" {
		password = p.config.WrapAPassword
	}
	key, err := DeriveDionWrapKey(password)
	if err != nil {
		return fmt.Errorf("DION-WRAP: derive key: %w", err)
	}
	wrapPC, err := newDionWrapPacketConn(conn1, p.peer, key)
	if err != nil {
		return fmt.Errorf("DION-WRAP: init: %w", err)
	}
	wrapConn := &dionWrapConn{pc: wrapPC, raddr: p.peer}

	dtlsStart := time.Now()
	prov, err := doGetconf(wrapConn, p.config.DeviceID, password)
	if err != nil {
		p.credPool.noteRelayFailure(connIdx, credSlot, creds, turnAddr, attempt, true)
		connCancel()
		select {
		case turnErr := <-turnDone:
			if turnErr != nil {
				if isQuotaError(turnErr) {
					p.credPool.markSaturated(credSlot, creds, turnAddr)
				} else if isAuthError(turnErr) {
					p.credPool.invalidateEntry(credSlot, creds)
				}
				return fmt.Errorf("DION-WRAP: getconf failed: %w (TURN: %v)", err, turnErr)
			}
		default:
		}
		return fmt.Errorf("DION-WRAP: getconf: %w", err)
	}
	p.storeWrapAProvision(prov)
	p.dtlsHSns.Store(int64(time.Since(dtlsStart)))
	p.activeConns.Add(1)
	p.totalConns.Add(1)
	defer p.activeConns.Add(-1)

	if readyCh != nil && !*signaled {
		select {
		case readyCh <- struct{}{}:
		default:
		}
	}
	*signaled = true
	p.signalBootstrapDone(nil)
	p.noteSessionUp(connIdx)
	p.relayCarriedPeer(sessCtx, connIdx, sessGen, turnAddr, attempt)
	log.Printf("proxy: [conn %d, cred %d] DION-WRAP+TURN session established", connIdx, credSlot)

	if connIdx >= 0 && connIdx < len(p.lastPongTimes) {
		p.lastPongTimes[connIdx].Store(time.Now().Unix())
	}

	var wg sync.WaitGroup
	wg.Add(2)

	// Keepalive (server idle timeout 90s).
	go func() {
		ticker := time.NewTicker(20 * time.Second)
		defer ticker.Stop()
		ka := []byte{0x00}
		for {
			select {
			case <-connCtx.Done():
				return
			case <-ticker.C:
				wrapConn.SetWriteDeadline(time.Now().Add(10 * time.Second))
				if _, werr := wrapConn.Write(ka); werr != nil {
					return
				}
			}
		}
	}()

	// Send: sendCh -> wrapConn
	go func() {
		defer wg.Done()
		defer connCancel()
		for {
			ticket := p.paceReserve(connIdx)
			select {
			case <-connCtx.Done():
				p.paceSettle(ticket, 0)
				return
			case item := <-p.sendCh:
				p.paceSettle(ticket, len(item.buf))
				wrapConn.SetWriteDeadline(time.Now().Add(30 * time.Second))
				if _, werr := wrapConn.Write(item.buf); werr != nil {
					log.Printf("proxy: [conn %d] DION-WRAP send: write error: %v", connIdx, werr)
					return
				}
			}
		}
	}()

	// Recv: wrapConn -> enqueueRecv
	go func() {
		defer wg.Done()
		buf := make([]byte, 65535)
		for {
			wrapConn.SetReadDeadline(time.Now().Add(30 * time.Second))
			n, rerr := wrapConn.Read(buf)
			if rerr != nil {
				if ctxErr := connCtx.Err(); ctxErr != nil {
					return
				}
				if ne, ok := rerr.(net.Error); ok && ne.Timeout() {
					lastRecv := p.lastRecvTime.Load()
					if lastRecv > 0 && time.Since(time.Unix(lastRecv, 0)) < 3*time.Minute {
						continue
					}
					log.Printf("proxy: [conn %d] DION-WRAP read timeout, tunnel stale, reconnecting", connIdx)
					return
				}
				log.Printf("proxy: [conn %d] DION-WRAP read error: %v", connIdx, rerr)
				return
			}
			if n <= 1 {
				continue // keepalive echo
			}
			p.lastRecvTime.Store(time.Now().Unix())
			pkt := recvPktPoolGet(n)
			copy(pkt, buf[:n])
			if !p.enqueueRecv(connCtx, pkt) {
				recvPktPoolPut(pkt)
				return
			}
		}
	}()

	wg.Wait()
	return nil
}


package main

import (
	"errors"
	"os"
	"sync"
	"sync/atomic"

	"github.com/tailscale/wireguard-go/tun"
	"tailscale.com/types/logger"
)

// dynamicTUN implements wireguard-go's tun.Device so UserspaceEngine can start
// immediately before VpnExtAbility creates the system TUN interface.
//
// Read-loop wakeups use a dedicated attachCond (completely separated from the
// Events() channel) so Read() and Events() consumers never race for the single
// EventUp signal. Close() synchronizes channel closure with eventMu so a
// concurrent Attach()/Close() never panics with send-on-closed-channel.
type dynamicTUN struct {
	mu         sync.RWMutex
	attachCond *sync.Cond
	inner      tun.Device
	mtu        atomic.Int32
	isClosed   bool
	eventMu    sync.Mutex
	events     chan tun.Event
	eventsDead bool
	closed     chan struct{}
	closeOnce  sync.Once
	attached   atomic.Bool
	logf       logger.Logf
}

func newDynamicTUN(logf logger.Logf, initialMTU int) *dynamicTUN {
	if initialMTU <= 0 {
		initialMTU = 1280
	}
	d := &dynamicTUN{
		events: make(chan tun.Event, 8),
		closed: make(chan struct{}),
		logf:   logf,
	}
	d.attachCond = sync.NewCond(&d.mu)
	d.mtu.Store(int32(initialMTU))
	return d
}

func (d *dynamicTUN) emitTunEvent(ev tun.Event) {
	d.eventMu.Lock()
	defer d.eventMu.Unlock()
	if d.eventsDead {
		return
	}
	select {
	case d.events <- ev:
	default:
	}
}

func (d *dynamicTUN) Attach(dev tun.Device, mtu int) {
	if mtu >= 576 && mtu <= 1500 {
		d.mtu.Store(int32(mtu))
	}
	d.mu.Lock()
	if d.isClosed {
		d.mu.Unlock()
		if dev != nil {
			_ = dev.Close()
		}
		return
	}
	old := d.inner
	d.inner = dev
	d.attached.Store(dev != nil)
	d.attachCond.Broadcast()
	d.mu.Unlock()

	if old != nil && old != dev {
		_ = old.Close()
	}
	if dev != nil {
		d.emitTunEvent(tun.EventUp)
	}
}

func (d *dynamicTUN) Detach() {
	d.mu.Lock()
	old := d.inner
	d.inner = nil
	d.attached.Store(false)
	d.attachCond.Broadcast()
	d.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
}

func (d *dynamicTUN) IsAttached() bool {
	return d.attached.Load()
}

func (d *dynamicTUN) innerStats() (bool, uint64, uint64, uint64, uint64, uint64, uint64, string) {
	d.mu.RLock()
	inner := d.inner
	d.mu.RUnlock()
	if s, ok := inner.(interface {
		statsSnapshot() (uint64, uint64, uint64, uint64, uint64, uint64, string)
	}); ok {
		rp, rb, re, wp, wb, we, le := s.statsSnapshot()
		return true, rp, rb, re, wp, wb, we, le
	}
	return false, 0, 0, 0, 0, 0, 0, ""
}

func (d *dynamicTUN) File() *os.File {
	d.mu.RLock()
	inner := d.inner
	d.mu.RUnlock()
	if inner != nil {
		return inner.File()
	}
	return nil
}

func (d *dynamicTUN) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	for {
		d.mu.Lock()
		for d.inner == nil && !d.isClosed {
			d.attachCond.Wait()
		}
		if d.isClosed {
			d.mu.Unlock()
			return 0, os.ErrClosed
		}
		inner := d.inner
		d.mu.Unlock()

		n, err := inner.Read(slab, packets)
		if err != nil {
			d.mu.RLock()
			closed := d.isClosed
			stillSame := d.inner == inner
			d.mu.RUnlock()
			if closed {
				return n, os.ErrClosed
			}
			if !stillSame {
				continue
			}
			return n, err
		}
		return n, nil
	}
}

func (d *dynamicTUN) Write(bufs [][]byte, offset int) (int, error) {
	d.mu.RLock()
	inner := d.inner
	d.mu.RUnlock()
	if inner == nil {
		return len(bufs), nil // drop cleanly while TUN is not attached
	}
	return inner.Write(bufs, offset)
}

func (d *dynamicTUN) MTU() (int, error) {
	return int(d.mtu.Load()), nil
}

func (d *dynamicTUN) Name() (string, error) {
	return "vpn-tun", nil
}

func (d *dynamicTUN) Events() <-chan tun.Event {
	return d.events
}

func (d *dynamicTUN) BatchSize() int {
	d.mu.RLock()
	inner := d.inner
	d.mu.RUnlock()
	if inner != nil {
		return inner.BatchSize()
	}
	return 1
}

func (d *dynamicTUN) Close() error {
	var err error
	d.closeOnce.Do(func() {
		d.mu.Lock()
		d.isClosed = true
		old := d.inner
		d.inner = nil
		d.attached.Store(false)
		d.attachCond.Broadcast()
		d.mu.Unlock()

		close(d.closed)

		d.eventMu.Lock()
		d.eventsDead = true
		close(d.events)
		d.eventMu.Unlock()

		if old != nil {
			err = old.Close()
		}
	})
	return err
}

var errInvalidTunFD = errors.New("invalid tun file descriptor")

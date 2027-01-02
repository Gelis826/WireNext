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
// When Attach(dupDev) is called with an owned duplicate FD wrapper, packets flow
// immediately without restarting wgengine or LocalBackend.
type dynamicTUN struct {
	mu      sync.RWMutex
	inner   tun.Device
	mtu     atomic.Int32
	events  chan tun.Event
	closed  chan struct{}
	closeOnce sync.Once
	attached atomic.Bool
	logf    logger.Logf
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
	d.mtu.Store(int32(initialMTU))
	return d
}

func (d *dynamicTUN) Attach(dev tun.Device, mtu int) {
	if mtu >= 576 && mtu <= 1500 {
		d.mtu.Store(int32(mtu))
	}
	d.mu.Lock()
	old := d.inner
	d.inner = dev
	d.attached.Store(dev != nil)
	d.mu.Unlock()
	if old != nil && old != dev {
		_ = old.Close()
	}
	if dev != nil {
		select {
		case <-d.closed:
			return
		case d.events <- tun.EventUp:
		default:
		}
	}
}

func (d *dynamicTUN) Detach() {
	d.mu.Lock()
	old := d.inner
	d.inner = nil
	d.attached.Store(false)
	d.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
}

func (d *dynamicTUN) IsAttached() bool {
	return d.attached.Load()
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
		d.mu.RLock()
		inner := d.inner
		d.mu.RUnlock()
		if inner == nil {
			select {
			case <-d.closed:
				return 0, os.ErrClosed
			case <-d.events:
				// Re-check inner on EventUp
				continue
			}
		}
		n, err := inner.Read(slab, packets)
		if err != nil {
			select {
			case <-d.closed:
				return n, os.ErrClosed
			default:
			}
			d.mu.RLock()
			stillSame := d.inner == inner
			d.mu.RUnlock()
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
		close(d.closed)
		d.mu.Lock()
		old := d.inner
		d.inner = nil
		d.attached.Store(false)
		d.mu.Unlock()
		if old != nil {
			err = old.Close()
		}
	})
	return err
}

var errInvalidTunFD = errors.New("invalid tun file descriptor")

//go:build linux

package main

import (
	"os"
	"sync"
	"sync/atomic"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
)

// rawFdTUN implements wireguard-go's tun.Device using pure non-blocking
// read/write calls on an OS-created L3 TUN descriptor (IFF_TUN | IFF_NO_PI).
// It issues ZERO ioctls (no TUNGETIFF, TUNSETOFFLOAD, SIOCGIFMTU) and opens
// ZERO auxiliary sockets, matching how WireGuard/OpenVPN/EasyTier/OpenConnect
// use HarmonyOS vpn-tun descriptors.
type rawFdTUN struct {
	file       *os.File
	name       string
	mtu        atomic.Int32
	events     chan tun.Event
	closeOnce  sync.Once
	closed     atomic.Bool
	loggedTx   atomic.Bool
	loggedRx   atomic.Bool
	loggedErrs atomic.Int32
}

func newRawFdTUN(fd int, name string, mtu int) (tun.Device, error) {
	if err := unix.SetNonblock(fd, true); err != nil {
		return nil, err
	}
	if name == "" {
		name = "vpn-tun"
	}
	if mtu < 576 || mtu > 1500 {
		mtu = 1280
	}
	t := &rawFdTUN{
		file:   os.NewFile(uintptr(fd), name),
		name:   name,
		events: make(chan tun.Event, 4),
	}
	t.mtu.Store(int32(mtu))
	t.events <- tun.EventUp
	return t, nil
}

func (t *rawFdTUN) File() *os.File {
	return t.file
}

func (t *rawFdTUN) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	if len(packets) == 0 {
		return 0, nil
	}
	start := tun.ReadPacketSpacing
	end := len(slab) - tun.ReadPacketSpacing
	if end <= start {
		start = 0
		end = len(slab)
	}
	n, err := t.file.Read(slab[start:end])
	if n > 0 {
		if t.loggedTx.CompareAndSwap(false, true) {
			emitLog(4, "[ts] rawFdTUN first TX packet read")
		}
		packets[0] = tun.ReadPacket{
			Offset: start,
			Size:   n,
		}
		return 1, err
	}
	if err != nil && !t.closed.Load() && err != os.ErrClosed && t.loggedErrs.Add(1) <= 3 {
		emitLog(5, SanitizeError("[ts] rawFdTUN read err: "+err.Error()))
	}
	return 0, err
}

func (t *rawFdTUN) Write(bufs [][]byte, offset int) (int, error) {
	written := 0
	for _, buf := range bufs {
		if offset >= len(buf) {
			written++
			continue
		}
		if _, err := t.file.Write(buf[offset:]); err != nil {
			if !t.closed.Load() && err != os.ErrClosed && t.loggedErrs.Add(1) <= 3 {
				emitLog(5, SanitizeError("[ts] rawFdTUN write err: "+err.Error()))
			}
			return written, err
		}
		if t.loggedRx.CompareAndSwap(false, true) {
			emitLog(4, "[ts] rawFdTUN first RX packet written")
		}
		written++
	}
	return written, nil
}

func (t *rawFdTUN) MTU() (int, error) {
	return int(t.mtu.Load()), nil
}

func (t *rawFdTUN) Name() (string, error) {
	return t.name, nil
}

func (t *rawFdTUN) Events() <-chan tun.Event {
	return t.events
}

func (t *rawFdTUN) BatchSize() int {
	return 1
}

func (t *rawFdTUN) Close() error {
	var err error
	t.closeOnce.Do(func() {
		t.closed.Store(true)
		close(t.events)
		if t.file != nil {
			err = t.file.Close()
		}
	})
	return err
}

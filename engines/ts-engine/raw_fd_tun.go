//go:build linux

package main

import (
	"errors"
	"fmt"
	"os"
	"sync"
	"sync/atomic"
	"syscall"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
)

// rawFdTUN implements wireguard-go's tun.Device using pure non-blocking
// read/write calls on an OS-created L3 TUN descriptor (IFF_TUN | IFF_NO_PI).
// It issues ZERO ioctls (no TUNGETIFF, TUNSETOFFLOAD, SIOCGIFMTU) and opens
// ZERO auxiliary sockets, matching how HarmonyOS vpn-tun descriptors work.
type rawFdTUN struct {
	file       *os.File
	rawFd      int // retained strictly for unix.Poll fallback; never call file.Fd()
	name       string
	mtu        atomic.Int32
	events     chan tun.Event
	closeOnce  sync.Once
	closed     atomic.Bool
	loggedTx   atomic.Bool
	loggedRx   atomic.Bool
	loggedErrs atomic.Int32

	readPkts   atomic.Uint64
	readBytes  atomic.Uint64
	readErrs   atomic.Uint64
	writePkts  atomic.Uint64
	writeBytes atomic.Uint64
	writeErrs  atomic.Uint64
	errMu      sync.Mutex
	lastErr    string
}

func newRawFdTUN(fd int, name string, mtu int) (tun.Device, error) {
	if err := unix.SetNonblock(fd, true); err != nil {
		return nil, err
	}
	if name == "" {
		name = "harmony-vpn-tun"
	}
	if mtu < 576 || mtu > tailscaleDefaultMTU {
		mtu = tailscaleDefaultMTU
	}
	t := &rawFdTUN{
		file:   os.NewFile(uintptr(fd), name),
		rawFd:  fd,
		name:   name,
		events: make(chan tun.Event, 4),
	}
	t.mtu.Store(int32(mtu))
	t.events <- tun.EventUp
	return t, nil
}

func (t *rawFdTUN) setLastErr(msg string) {
	safe := SanitizeError(msg)
	if len(safe) > 120 {
		safe = safe[:120]
	}
	t.errMu.Lock()
	t.lastErr = safe
	t.errMu.Unlock()
}

func (t *rawFdTUN) statsSnapshot() (uint64, uint64, uint64, uint64, uint64, uint64, string) {
	t.errMu.Lock()
	last := t.lastErr
	t.errMu.Unlock()
	return t.readPkts.Load(), t.readBytes.Load(), t.readErrs.Load(),
		t.writePkts.Load(), t.writeBytes.Load(), t.writeErrs.Load(), last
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
	for {
		n, err := t.file.Read(slab[start:end])
		if n > 0 {
			t.readPkts.Add(1)
			t.readBytes.Add(uint64(n))
			if t.loggedTx.CompareAndSwap(false, true) {
				emitLog(4, fmt.Sprintf("[ts] rawFdTUN first TX packet read (len=%d)", n))
			}
			packets[0] = tun.ReadPacket{
				Offset: start,
				Size:   n,
			}
			return 1, err
		}
		if errors.Is(err, syscall.EINTR) {
			if t.closed.Load() {
				return 0, os.ErrClosed
			}
			continue
		}
		if errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.EWOULDBLOCK) {
			if t.closed.Load() {
				return 0, os.ErrClosed
			}
			// Guard against 100% CPU busy-spin if the fd is not registered in Go's netpoller.
			pollFds := []unix.PollFd{{Fd: int32(t.rawFd), Events: unix.POLLIN | unix.POLLERR | unix.POLLHUP}}
			if _, perr := unix.Poll(pollFds, 50); perr != nil && !errors.Is(perr, syscall.EINTR) {
				if t.closed.Load() {
					return 0, os.ErrClosed
				}
				t.readErrs.Add(1)
				t.setLastErr("poll: " + perr.Error())
				return 0, perr
			}
			continue
		}
		if err != nil && !t.closed.Load() && err != os.ErrClosed {
			t.readErrs.Add(1)
			t.setLastErr("read: " + err.Error())
			if t.loggedErrs.Add(1) <= 3 {
				emitLog(5, SanitizeError("[ts] rawFdTUN read err: "+err.Error()))
			}
		}
		return 0, err
	}
}

func (t *rawFdTUN) Write(bufs [][]byte, offset int) (int, error) {
	written := 0
	for _, buf := range bufs {
		if offset >= len(buf) {
			written++
			continue
		}
		pkt := buf[offset:]
		if len(pkt) > tailscaleDefaultMTU && t.loggedErrs.Add(1) <= 5 {
			emitLog(5, fmt.Sprintf("[ts] rawFdTUN oversized RX packet len=%d (>mtu %d)", len(pkt), tailscaleDefaultMTU))
		}
		// Exactly one write per IP packet; never split or retry residual tail bytes.
		nw, err := t.file.Write(pkt)
		if err != nil {
			if !t.closed.Load() && err != os.ErrClosed {
				t.writeErrs.Add(1)
				t.setLastErr(fmt.Sprintf("write(len=%d): %s", len(pkt), err.Error()))
				if t.loggedErrs.Add(1) <= 5 {
					emitLog(5, SanitizeError(fmt.Sprintf("[ts] rawFdTUN write err (len=%d nw=%d): %s", len(pkt), nw, err.Error())))
				}
			}
			return written, err
		}
		if nw != len(pkt) {
			t.writeErrs.Add(1)
			t.setLastErr(fmt.Sprintf("short write(nw=%d len=%d)", nw, len(pkt)))
			if t.loggedErrs.Add(1) <= 5 {
				emitLog(5, fmt.Sprintf("[ts] rawFdTUN short write (nw=%d len=%d)", nw, len(pkt)))
			}
			written++
			continue
		}
		t.writePkts.Add(1)
		t.writeBytes.Add(uint64(nw))
		if t.loggedRx.CompareAndSwap(false, true) {
			emitLog(4, fmt.Sprintf("[ts] rawFdTUN first RX packet written (len=%d)", nw))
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

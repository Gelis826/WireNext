//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"testing"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
	"tailscale.com/wgengine/router"
)

func TestOhosRouterNonNilSlicesAndDualStack(t *testing.T) {
	var got tunSpecJSON
	var gotRaw []byte
	r := &ohosRouter{
		lastMTU: 1280,
		onTunSpec: func(spec tunSpecJSON) {
			got = spec
			gotRaw, _ = json.Marshal(spec)
		},
	}
	err := r.Set(&router.Config{
		LocalAddrs: []netip.Prefix{
			netip.MustParsePrefix("100.64.0.3/32"),
			netip.MustParsePrefix("fd7a:115c:a1e0::3/128"),
		},
		Routes: []netip.Prefix{
			netip.MustParsePrefix("100.100.100.100/32"),
			netip.MustParsePrefix("fd7a:115c:a1e0::53/128"),
			netip.MustParsePrefix("192.168.2.0/24"),
		},
	})
	if err != nil {
		t.Fatalf("ohosRouter.Set failed: %v", err)
	}
	if !got.AllowIPv4 || !got.AllowIPv6 {
		t.Fatalf("expected dual-stack flags true, got v4=%v v6=%v", got.AllowIPv4, got.AllowIPv6)
	}
	if len(got.Addresses) != 2 || len(got.Routes) != 3 {
		t.Fatalf("unexpected spec counts: addrs=%d routes=%d", len(got.Addresses), len(got.Routes))
	}
	if bytes.Contains(gotRaw, []byte(`"dnsAddresses":null`)) || bytes.Contains(gotRaw, []byte(`"searchDomains":null`)) {
		t.Fatalf("expected non-null empty arrays in JSON, got: %s", string(gotRaw))
	}
}

func TestRawFdTUNReadWriteWithoutIoctl(t *testing.T) {
	sv, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatalf("socketpair failed: %v", err)
	}
	defer unix.Close(sv[1])

	dev, err := newRawFdTUN(sv[0], "vpn-tun", 1280)
	if err != nil {
		unix.Close(sv[0])
		t.Fatalf("newRawFdTUN failed: %v", err)
	}
	defer dev.Close()

	if name, err := dev.Name(); err != nil || name != "vpn-tun" {
		t.Fatalf("unexpected name %q err=%v", name, err)
	}
	if mtu, err := dev.MTU(); err != nil || mtu != 1280 {
		t.Fatalf("unexpected mtu %d err=%v", mtu, err)
	}

	// Write path with offset
	payload := []byte("0123456789HELLO-TUN")
	n, err := dev.Write([][]byte{payload}, 10)
	if err != nil || n != 1 {
		t.Fatalf("Write failed: n=%d err=%v", n, err)
	}
	rxBuf := make([]byte, 64)
	rn, err := unix.Read(sv[1], rxBuf)
	if err != nil || string(rxBuf[:rn]) != "HELLO-TUN" {
		t.Fatalf("peer read mismatch: %q err=%v", string(rxBuf[:rn]), err)
	}

	// Read path preserving ReadPacketSpacing
	if _, err := unix.Write(sv[1], []byte("BACK-TO-TS")); err != nil {
		t.Fatalf("peer write failed: %v", err)
	}
	slab := make([]byte, 2048)
	pkts := make([]tun.ReadPacket, 1)
	cnt, err := dev.Read(slab, pkts)
	if err != nil || cnt != 1 {
		t.Fatalf("Read failed: cnt=%d err=%v", cnt, err)
	}
	if pkts[0].Offset != tun.ReadPacketSpacing {
		t.Fatalf("expected offset %d, got %d", tun.ReadPacketSpacing, pkts[0].Offset)
	}
	if got := string(slab[pkts[0].Offset : pkts[0].Offset+pkts[0].Size]); got != "BACK-TO-TS" {
		t.Fatalf("Read payload mismatch: %q", got)
	}
}

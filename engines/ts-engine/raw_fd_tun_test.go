//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"strings"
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
	if err := r.Flush(); err != nil {
		t.Fatalf("ohosRouter.Flush failed: %v", err)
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

func TestOhosRouterClampsMTUTo1280(t *testing.T) {
	for _, inMTU := range []int{0, 400, 1420, 1500} {
		var got int
		r := &ohosRouter{
			lastMTU: inMTU,
			onTunSpec: func(spec tunSpecJSON) {
				got = spec.MTU
			},
		}
		err := r.Set(&router.Config{
			LocalAddrs: []netip.Prefix{netip.MustParsePrefix("100.64.0.3/32")},
		})
		if err != nil {
			t.Fatalf("Set failed for mtu=%d: %v", inMTU, err)
		}
		if err := r.Flush(); err != nil {
			t.Fatalf("Flush failed for mtu=%d: %v", inMTU, err)
		}
		if got != tailscaleDefaultMTU {
			t.Fatalf("expected mtu clamped to %d for input %d, got %d", tailscaleDefaultMTU, inMTU, got)
		}
	}
}

func TestRawFdTUNLargePacket1280AndBurst(t *testing.T) {
	sv, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatalf("socketpair failed: %v", err)
	}
	defer unix.Close(sv[1])

	dev, err := newRawFdTUN(sv[0], "vpn-tun", 1500)
	if err != nil {
		unix.Close(sv[0])
		t.Fatalf("newRawFdTUN failed: %v", err)
	}
	defer dev.Close()

	if mtu, err := dev.MTU(); err != nil || mtu != tailscaleDefaultMTU {
		t.Fatalf("expected MTU %d, got %d err=%v", tailscaleDefaultMTU, mtu, err)
	}

	const offset = 32
	pkt := make([]byte, offset+tailscaleDefaultMTU)
	for i := 0; i < tailscaleDefaultMTU; i++ {
		pkt[offset+i] = byte(i * 7 % 251)
	}
	if n, err := dev.Write([][]byte{pkt}, offset); err != nil || n != 1 {
		t.Fatalf("Write 1280B failed: n=%d err=%v", n, err)
	}
	rxBuf := make([]byte, 2048)
	rn, err := unix.Read(sv[1], rxBuf)
	if err != nil || rn != tailscaleDefaultMTU || !bytes.Equal(rxBuf[:rn], pkt[offset:]) {
		t.Fatalf("1280B round-trip mismatch: rn=%d err=%v", rn, err)
	}

	// Burst 32 KB across 26 packets (1240 bytes each, matching IPv4 TCP MSS over MTU=1280)
	const total = 32 * 1024
	const chunk = 1240
	sent := 0
	for sent < total {
		sz := chunk
		if total-sent < sz {
			sz = total - sent
		}
		frame := make([]byte, sz)
		for i := range frame {
			frame[i] = byte((sent + i) % 253)
		}
		if _, err := unix.Write(sv[1], frame); err != nil {
			t.Fatalf("peer burst write failed at %d: %v", sent, err)
		}
		slab := make([]byte, 2048)
		pkts := make([]tun.ReadPacket, 1)
		cnt, err := dev.Read(slab, pkts)
		if err != nil || cnt != 1 || pkts[0].Size != sz {
			t.Fatalf("burst Read mismatch at %d: cnt=%d size=%d want=%d err=%v", sent, cnt, pkts[0].Size, sz, err)
		}
		if !bytes.Equal(slab[pkts[0].Offset:pkts[0].Offset+pkts[0].Size], frame) {
			t.Fatalf("burst payload corrupted at offset %d", sent)
		}
		sent += sz
	}

	raw := dev.(*rawFdTUN)
	rp, rb, re, wp, wb, we, le := raw.statsSnapshot()
	if wp != 1 || wb != tailscaleDefaultMTU || we != 0 {
		t.Fatalf("unexpected write counters: wp=%d wb=%d we=%d le=%q", wp, wb, we, le)
	}
	if rp == 0 || rb != total || re != 0 {
		t.Fatalf("unexpected read counters: rp=%d rb=%d re=%d le=%q", rp, rb, re, le)
	}
}

func TestNoteEngineLogAndBuildDiagNote(t *testing.T) {
	s := &tsSession{
		dynTun:      newDynamicTUN(func(string, ...any) {}, 1280),
		tunMode:     "raw_fd",
		protectMode: "processNet",
	}
	s.noteEngineLog("magicsock: derp-17 connected; connGen=1")
	s.noteEngineLog("magicsock: derp-17 does not know about peer [rcRA4], removing route")
	s.mu.Lock()
	derp := s.lastDerp
	warn := s.lastWarn
	s.mu.Unlock()
	if derp != "derp-17" {
		t.Fatalf("expected lastDerp=derp-17, got %q", derp)
	}
	if !strings.Contains(warn, "does not know about peer") {
		t.Fatalf("expected warn captured, got %q", warn)
	}
	note := s.buildDiagNote(StateConnected, "", warn, derp, s.tunMode, s.protectMode, []meshPeerJSON{
		{ConnType: "relay", TunnelProto: "derp:lax"},
	})
	for _, want := range []string{"tun=raw_fd", "protect=processNet", "homeDERP=derp-17", "conn=relay(derp:lax)", "warn="} {
		if !strings.Contains(note, want) {
			t.Fatalf("diagNote %q missing %q", note, want)
		}
	}
}

func TestOhosRouterMagicDNSLocalRoutesAndClear(t *testing.T) {
	var specs []tunSpecJSON
	clears := 0
	r := &ohosRouter{
		lastMTU: 1280,
		onTunSpec: func(spec tunSpecJSON) {
			specs = append(specs, spec)
		},
		onTunClear: func() {
			clears++
		},
	}
	err := r.Set(&router.Config{
		LocalAddrs:  []netip.Prefix{netip.MustParsePrefix("100.64.0.3/32")},
		Routes:      []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0")},
		LocalRoutes: []netip.Prefix{netip.MustParsePrefix("192.168.3.0/24")},
	})
	if err != nil {
		t.Fatalf("Set failed: %v", err)
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("Flush failed: %v", err)
	}
	if len(specs) != 1 {
		t.Fatalf("expected 1 spec, got %d", len(specs))
	}
	hasExcluded := false
	for _, rt := range specs[0].Routes {
		if rt.Address == "192.168.3.0" && rt.PrefixLength == 24 && rt.Excluded {
			hasExcluded = true
		}
	}
	if !hasExcluded {
		t.Fatalf("expected LocalRoutes mapped as excluded route, got %+v", specs[0].Routes)
	}

	// Pure DNS update defers until Flush() (ReconfigureVPN), then triggers a fresh tun_spec_ready.
	r.SetDNSConfig([]string{"100.100.100.100"}, []string{"tailnet.ts.net"})
	if len(specs) != 1 {
		t.Fatalf("expected SetDNSConfig alone not to emit before Flush, got %d specs", len(specs))
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("Flush after DNS update failed: %v", err)
	}
	if len(specs) != 2 || len(specs[1].DNSAddresses) != 1 || specs[1].DNSAddresses[0] != "100.100.100.100" {
		t.Fatalf("expected DNS update after Flush to re-emit spec, got %+v", specs)
	}
	if len(specs[1].SearchDomains) != 1 || specs[1].SearchDomains[0] != "tailnet.ts.net" {
		t.Fatalf("expected search domain propagated, got %+v", specs[1].SearchDomains)
	}

	// Empty LocalAddrs clears lastSpecKey and fires onTunClear
	if err := r.Set(&router.Config{}); err != nil {
		t.Fatalf("empty Set failed: %v", err)
	}
	if clears != 1 {
		t.Fatalf("expected 1 clear event, got %d", clears)
	}

	// Re-applying identical config after clear MUST emit again on Flush()
	if err := r.Set(&router.Config{
		LocalAddrs:  []netip.Prefix{netip.MustParsePrefix("100.64.0.3/32")},
		Routes:      []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0")},
		LocalRoutes: []netip.Prefix{netip.MustParsePrefix("192.168.3.0/24")},
	}); err != nil {
		t.Fatalf("re-apply Set failed: %v", err)
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("Flush after re-apply failed: %v", err)
	}
	if len(specs) != 3 {
		t.Fatalf("expected spec re-emitted after clear, got %d specs", len(specs))
	}
}

func TestOhosRouterOmitsLocalRoutesWithoutDefaultAndNeverExcludesLocalAddrs(t *testing.T) {
	var specs []tunSpecJSON
	r := &ohosRouter{
		lastMTU: 1280,
		onTunSpec: func(spec tunSpecJSON) {
			specs = append(specs, spec)
		},
	}
	// Non-exit-node config: LocalRoutes MUST be omitted.
	if err := r.Set(&router.Config{
		LocalAddrs: []netip.Prefix{
			netip.MustParsePrefix("100.64.0.3/32"),
			netip.MustParsePrefix("fd7a:115c:a1e0::3/128"),
		},
		Routes: []netip.Prefix{
			netip.MustParsePrefix("100.64.0.0/10"),
			netip.MustParsePrefix("192.168.2.0/24"),
		},
		LocalRoutes: []netip.Prefix{
			netip.MustParsePrefix("192.168.3.0/24"),
			netip.MustParsePrefix("100.64.0.3/32"),
		},
	}); err != nil {
		t.Fatalf("Set non-exit-node failed: %v", err)
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("Flush non-exit-node failed: %v", err)
	}
	if len(specs) != 1 {
		t.Fatalf("expected 1 spec, got %d", len(specs))
	}
	for _, rt := range specs[0].Routes {
		if rt.Excluded {
			t.Fatalf("expected no excluded routes without default route, got %+v", specs[0].Routes)
		}
	}

	// Exit-node IPv4 default route: allow LAN LocalRoute, reject overlapping LocalAddr,
	// and omit IPv6 LocalRoute since ::/0 is not routed.
	if err := r.Set(&router.Config{
		LocalAddrs: []netip.Prefix{
			netip.MustParsePrefix("100.64.0.3/32"),
			netip.MustParsePrefix("fd7a:115c:a1e0::3/128"),
		},
		Routes: []netip.Prefix{
			netip.MustParsePrefix("0.0.0.0/0"),
		},
		LocalRoutes: []netip.Prefix{
			netip.MustParsePrefix("192.168.3.0/24"),
			netip.MustParsePrefix("100.64.0.0/10"),
			netip.MustParsePrefix("fe80::/10"),
		},
	}); err != nil {
		t.Fatalf("Set exit-node failed: %v", err)
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("Flush exit-node failed: %v", err)
	}
	if len(specs) != 2 {
		t.Fatalf("expected 2 specs, got %d", len(specs))
	}
	var excl []string
	for _, rt := range specs[1].Routes {
		if rt.Excluded {
			excl = append(excl, rt.Address)
		}
	}
	if len(excl) != 1 || excl[0] != "192.168.3.0" {
		t.Fatalf("expected only 192.168.3.0 excluded, got %+v", specs[1].Routes)
	}
}

func TestOhosRouterReconfigureVPNMergesSingleEmission(t *testing.T) {
	var specs []tunSpecJSON
	r := &ohosRouter{
		lastMTU: 1280,
		onTunSpec: func(spec tunSpecJSON) {
			specs = append(specs, spec)
		},
	}
	if err := r.Set(&router.Config{
		LocalAddrs: []netip.Prefix{
			netip.MustParsePrefix("100.64.0.3/32"),
			netip.MustParsePrefix("fd7a:115c:a1e0::3/128"),
		},
		Routes: []netip.Prefix{
			netip.MustParsePrefix("100.100.100.100/32"),
			netip.MustParsePrefix("192.168.2.0/24"),
		},
	}); err != nil {
		t.Fatalf("Set failed: %v", err)
	}
	r.SetDNSConfig([]string{"100.100.100.100", "fd7a:115c:a1e0::53"}, []string{"wirenext.test"})
	if len(specs) != 0 {
		t.Fatalf("expected zero emissions before Flush(), got %d", len(specs))
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("first Flush failed: %v", err)
	}
	if err := r.Flush(); err != nil {
		t.Fatalf("second Flush failed: %v", err)
	}
	if len(specs) != 1 {
		t.Fatalf("expected exactly 1 merged emission (deduped), got %d", len(specs))
	}
	if len(specs[0].DNSAddresses) != 2 || len(specs[0].SearchDomains) != 1 {
		t.Fatalf("expected merged DNS + domain in single emission, got %+v", specs[0])
	}
}

func TestProvideTunFdDetachClosesDupFdAndAllowsReattach(t *testing.T) {
	sv1, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatalf("socketpair 1 failed: %v", err)
	}
	defer unix.Close(sv1[1])

	dev1, err := newRawFdTUN(sv1[0], "harmony-vpn-tun", 1280)
	if err != nil {
		_ = unix.Close(sv1[0])
		t.Fatalf("newRawFdTUN 1 failed: %v", err)
	}
	s := &tsSession{
		dynTun: newDynamicTUN(func(string, ...any) {}, 1280),
	}
	s.dynTun.Attach(dev1, 1280)
	if !s.dynTun.IsAttached() {
		t.Fatalf("expected dynTun attached")
	}

	// Detach via provideTunFd(-1): must succeed (0), not fail session, and close dup fd.
	if rc := s.provideTunFd(-1); rc != 0 {
		t.Fatalf("expected provideTunFd(-1) == 0, got %d", rc)
	}
	if s.failed.Load() {
		t.Fatalf("provideTunFd(-1) must not mark session failed")
	}
	if s.dynTun.IsAttached() {
		t.Fatalf("expected dynTun detached after provideTunFd(-1)")
	}
	if _, ferr := unix.FcntlInt(uintptr(sv1[0]), unix.F_GETFD, 0); ferr == nil {
		t.Fatalf("expected old TUN fd %d closed after detach", sv1[0])
	}

	// Reattach a fresh descriptor and confirm packet I/O works.
	sv2, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatalf("socketpair 2 failed: %v", err)
	}
	defer unix.Close(sv2[0])
	defer unix.Close(sv2[1])

	if rc := s.provideTunFd(sv2[0]); rc != 0 {
		t.Fatalf("expected provideTunFd(sv2[0]) == 0, got %d", rc)
	}
	if !s.dynTun.IsAttached() {
		t.Fatalf("expected dynTun reattached")
	}
	pkt := []byte("REATTACH-OK")
	if n, werr := s.dynTun.Write([][]byte{pkt}, 0); werr != nil || n != 1 {
		t.Fatalf("Write after reattach failed: n=%d err=%v", n, werr)
	}
	buf := make([]byte, 64)
	rn, rerr := unix.Read(sv2[1], buf)
	if rerr != nil || string(buf[:rn]) != "REATTACH-OK" {
		t.Fatalf("reattached read mismatch: %q err=%v", string(buf[:rn]), rerr)
	}
	_ = s.dynTun.Close()
}

func TestNoteEngineLogIgnoresWarmingUp(t *testing.T) {
	s := &tsSession{
		dynTun:      newDynamicTUN(func(string, ...any) {}, 1280),
		tunMode:     "raw_fd",
		protectMode: "processNet",
	}
	s.noteEngineLog("health(warnable=warming-up): error: Tailscale is starting. Please wait.")
	s.mu.Lock()
	warn := s.lastWarn
	s.mu.Unlock()
	if warn != "" {
		t.Fatalf("expected warming-up ignored as warn, got %q", warn)
	}
	s.noteEngineLog("health(warnable=no-derp-connection): error: Tailscale could not connect to the relay server")
	s.mu.Lock()
	warn = s.lastWarn
	s.mu.Unlock()
	if !strings.Contains(warn, "no-derp-connection") {
		t.Fatalf("expected real health warning recorded, got %q", warn)
	}
}

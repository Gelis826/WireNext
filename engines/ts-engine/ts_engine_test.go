package main

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/tailscale/wireguard-go/tun"
	"tailscale.com/ipn"
	"tailscale.com/net/netmon"
)

type fakeTunDevice struct {
	ready  chan struct{}
	closed chan struct{}
	events chan tun.Event
}

func newFakeTunDevice() *fakeTunDevice {
	return &fakeTunDevice{
		ready:  make(chan struct{}, 1),
		closed: make(chan struct{}),
		events: make(chan tun.Event, 2),
	}
}

func (f *fakeTunDevice) File() *os.File { return nil }
func (f *fakeTunDevice) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	select {
	case f.ready <- struct{}{}:
	default:
	}
	<-f.closed
	return 0, os.ErrClosed
}
func (f *fakeTunDevice) Write(bufs [][]byte, _ int) (int, error) { return len(bufs), nil }
func (f *fakeTunDevice) MTU() (int, error)                      { return 1280, nil }
func (f *fakeTunDevice) Name() (string, error)                  { return "fake0", nil }
func (f *fakeTunDevice) Events() <-chan tun.Event               { return f.events }
func (f *fakeTunDevice) BatchSize() int                         { return 1 }
func (f *fakeTunDevice) Close() error {
	select {
	case <-f.closed:
	default:
		close(f.closed)
	}
	return nil
}

func TestParseProfileSanitizesControlURLAndHidesAuthKey(t *testing.T) {
	raw := `{"controlUrl":"https://user:pass@hs.example.com:8443/register?token=secret123#frag","authKey":"tskey-auth-k123456-abcdef","acceptRoutes":true,"acceptDns":true,"hostname":"harmony-phone"}`
	cfg, summary, err := ParseProfile(raw)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.ControlURL != "https://hs.example.com:8443" {
		t.Fatalf("expected sanitized ControlURL, got %q", cfg.ControlURL)
	}
	if summary.ControlURL != "https://hs.example.com:8443" || summary.ControlHost != "hs.example.com:8443" {
		t.Fatalf("unexpected summary URL/host: %+v", summary)
	}
	if !summary.IsHeadscale || !summary.HasAuthKey {
		t.Fatalf("expected isHeadscale=true and hasAuthKey=true, got %+v", summary)
	}
	if strings.Contains(summary.ControlURL, "secret123") || strings.Contains(summary.ControlURL, "pass") {
		t.Fatalf("summary leaked credentials: %+v", summary)
	}
}

func TestParseProfileDefaultTailscale(t *testing.T) {
	_, summary, err := ParseProfile(`{"acceptDns":true}`)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if summary.IsHeadscale {
		t.Fatalf("expected default tailscale control plane")
	}
	if summary.ControlURL != defaultControlURL {
		t.Fatalf("got %q want %q", summary.ControlURL, defaultControlURL)
	}
}

func TestParseProfileRejectsBadScheme(t *testing.T) {
	if _, _, err := ParseProfile(`{"controlUrl":"ftp://evil.example.com"}`); err == nil {
		t.Fatal("expected scheme error")
	}
}

func TestSanitizeErrorScrubsSecrets(t *testing.T) {
	in := "auth failed tskey-auth-XYZ999 nodekey:abc123 privkey:def456 password=s3cr3t passcode:123456 otp=654321 cookie=webvpn123 Cookie: session=topsecret123 Authorization: Bearer eyJhbGciOiJIUzI1NiJ9 https://alice:pw@hs.example.com/api"
	out := SanitizeError(in)
	for _, leaked := range []string{"XYZ999", "abc123", "def456", "s3cr3t", "123456", "654321", "webvpn123", "topsecret123", "eyJhbGciOiJIUzI1NiJ9", "alice:pw"} {
		if strings.Contains(out, leaked) {
			t.Fatalf("SanitizeError leaked %q in %q", leaked, out)
		}
	}
}

func TestVaultStateStoreRoundTripAndMonotonicSeq(t *testing.T) {
	var seqs []uint64
	var lastSnap string
	store := NewVaultStateStore("", func(seq uint64, snap string) {
		seqs = append(seqs, seq)
		lastSnap = snap
	})
	key := ipn.StateKey("_machinekey")
	if err := store.WriteState(key, []byte("secret-v1")); err != nil {
		t.Fatalf("WriteState v1 failed: %v", err)
	}
	if err := store.WriteState(key, []byte("secret-v2")); err != nil {
		t.Fatalf("WriteState v2 failed: %v", err)
	}
	if len(seqs) != 2 || seqs[0] != 1 || seqs[1] != 2 {
		t.Fatalf("expected strictly monotonic seq [1 2], got %v", seqs)
	}
	if lastSnap == "" {
		t.Fatal("expected persistence snapshot callback")
	}
	reloaded := NewVaultStateStore(lastSnap, nil)
	got, err := reloaded.ReadState(key)
	if err != nil || string(got) != "secret-v2" {
		t.Fatalf("ReadState mismatch: %q err=%v", string(got), err)
	}
	if err := reloaded.WriteState(key, nil); err != nil {
		t.Fatalf("delete WriteState failed: %v", err)
	}
	if _, err := reloaded.ReadState(key); err != ipn.ErrStateNotExist {
		t.Fatalf("expected ErrStateNotExist after delete, got %v", err)
	}

	// Corrupt snapshot MUST return decode error instead of ErrStateNotExist
	corrupt := NewVaultStateStore("{bad-json", nil)
	if corrupt.LoadError() == nil {
		t.Fatal("expected non-nil LoadError for corrupt JSON")
	}
	if _, err := corrupt.ReadState(key); err == nil || err == ipn.ErrStateNotExist {
		t.Fatalf("expected real error for corrupt store, got %v", err)
	}
	if err := corrupt.WriteState(key, []byte("x")); err == nil {
		t.Fatal("expected WriteState refused on corrupt store")
	}
}

func TestDynamicTUNAttachDoesNotStealEventUp(t *testing.T) {
	d := newDynamicTUN(func(string, ...any) {}, 1280)
	readDone := make(chan error, 1)
	go func() {
		_, err := d.Read(make([]byte, 1500), make([]tun.ReadPacket, 1))
		readDone <- err
	}()
	time.Sleep(25 * time.Millisecond)

	fake := newFakeTunDevice()
	d.Attach(fake, 1280)

	// 1. Read loop MUST wake and call inner.Read()
	select {
	case <-fake.ready:
	case <-time.After(time.Second):
		t.Fatal("Read() did not wake up after Attach()")
	}

	// 2. Events() consumer MUST ALSO still receive tun.EventUp
	select {
	case ev, ok := <-d.Events():
		if !ok || ev != tun.EventUp {
			t.Fatalf("expected EventUp, got ev=%v ok=%v", ev, ok)
		}
	case <-time.After(time.Second):
		t.Fatal("Events() lost EventUp to Read() waiter")
	}

	// 3. Close must unblock Read cleanly and close Events() without panic
	if err := d.Close(); err != nil {
		t.Fatalf("Close failed: %v", err)
	}
	select {
	case err := <-readDone:
		if err != os.ErrClosed {
			t.Fatalf("expected os.ErrClosed from Read after Close, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("Read() did not exit after Close()")
	}
	// Idempotent Close & Attach after Close must never panic
	_ = d.Close()
	d.Attach(newFakeTunDevice(), 1280)
}

func TestMapBackendStateRequiresTunForConnected(t *testing.T) {
	if got := MapBackendState("Running", false); got != StateConnecting {
		t.Fatalf("Running without TUN must stay Connecting(2), got %d", got)
	}
	if got := MapBackendState("Running", true); got != StateConnected {
		t.Fatalf("Running with TUN must be Connected(3), got %d", got)
	}
	if got := MapBackendState("NeedsLogin", true); got != StateConnecting {
		t.Fatalf("NeedsLogin must be Connecting(2), got %d", got)
	}
	if got := MapBackendState("Stopped", false); got != StateDisconnected {
		t.Fatalf("Stopped must be Disconnected(0), got %d", got)
	}
}

func TestSafeInterfaceGetterAndStaticNetMonAvoidNetlink(t *testing.T) {
	registerSafeInterfaceGetter()
	ifaces, err := netmon.GetInterfaceList()
	if err != nil {
		t.Fatalf("GetInterfaceList must not fail without netlink: %v", err)
	}
	if len(ifaces) == 0 {
		t.Fatal("expected non-empty fallback interface list")
	}
	for _, itf := range ifaces {
		if itf.AltAddrs == nil {
			t.Fatalf("interface %q must set non-nil AltAddrs to prevent stdlib netlink fallback", itf.Name)
		}
		if _, err := itf.Addrs(); err != nil {
			t.Fatalf("interface %q Addrs() failed: %v", itf.Name, err)
		}
	}
	nm := netmon.NewStatic()
	if nm == nil || nm.InterfaceState() == nil {
		t.Fatal("netmon.NewStatic() must return non-nil monitor and state")
	}
	if _, _, err := netmon.LocalAddresses(); err != nil {
		t.Fatalf("LocalAddresses() must not fail without netlink: %v", err)
	}
	// Verify conversion helper marks non-loopback entries usable.
	converted := convertRawEntriesToNetmon([]rawIfaceEntry{
		{Name: "wlan0", Index: 5, MTU: 1500, Addrs: []string{"192.168.3.231/24", "fe80::1/64"}},
	})
	if !hasUsableNonLoopback(converted) {
		t.Fatal("expected wlan0 with IPv4/IPv6 to count as usable non-loopback")
	}
	if len(converted[0].AltAddrs) != 2 {
		t.Fatalf("expected 2 AltAddrs, got %d", len(converted[0].AltAddrs))
	}
	// Verify SetTailscaleInterfaceProps with non-zero ifIndex skips net.Interfaces().
	netmon.SetTailscaleInterfaceProps("vpn-tun", 1)
	if idx, err := netmon.TailscaleInterfaceIndex(); err != nil || idx != 1 {
		t.Fatalf("expected ts interface index 1, got %d err=%v", idx, err)
	}
}

func TestPhysicalIfaceHintAndPrefixClamping(t *testing.T) {
	defer setPhysicalIfaceHint(nil)

	// IPv4-mapped IPv6 and out-of-range prefixes MUST never yield nil Mask.
	for _, raw := range []string{"::ffff:192.168.3.231/120", "192.168.3.231/64", "2001:db8::1/200", "10.0.0.1"} {
		ipn := parseSafeIPNet(raw)
		if ipn == nil {
			t.Fatalf("expected non-nil IPNet for %q", raw)
		}
		if ipn.Mask == nil {
			t.Fatalf("expected non-nil Mask for %q", raw)
		}
		ones, bits := ipn.Mask.Size()
		if bits == 0 || ones > bits {
			t.Fatalf("invalid mask (%d/%d) for %q", ones, bits, raw)
		}
	}

	setPhysicalIfaceHint(&PhysicalIfaceOption{
		Name:    "wlan0",
		MTU:     1500,
		Addrs:   []string{"192.168.3.231/24", "::ffff:192.168.3.231/120"},
		Gateway: "192.168.3.1",
	})
	registerSafeInterfaceGetter()
	ifaces, err := netmon.GetInterfaceList()
	if err != nil {
		t.Fatalf("GetInterfaceList failed with hint: %v", err)
	}
	if !hasUsableNonLoopback(ifaces) {
		t.Fatalf("expected usable wlan0 from physicalIface hint, got %+v", ifaces)
	}
	found := false
	for _, itf := range ifaces {
		if itf.Name == "wlan0" {
			found = true
			if itf.AltAddrs == nil || len(itf.AltAddrs) != 2 {
				t.Fatalf("unexpected wlan0 AltAddrs: %+v", itf.AltAddrs)
			}
		}
	}
	if !found {
		t.Fatalf("wlan0 missing from interface list")
	}
}

func TestDefaultHostnameWhenEmpty(t *testing.T) {
	if got := resolveEffectiveHostname(""); got != "wirenext-harmony" {
		t.Fatalf("expected default hostname wirenext-harmony, got %q", got)
	}
	if got := resolveEffectiveHostname("   "); got != "wirenext-harmony" {
		t.Fatalf("expected default hostname wirenext-harmony for whitespace, got %q", got)
	}
	if got := resolveEffectiveHostname("mate-70"); got != "mate-70" {
		t.Fatalf("expected explicit hostname mate-70, got %q", got)
	}
}

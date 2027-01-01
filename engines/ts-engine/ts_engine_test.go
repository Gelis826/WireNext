package main

import (
	"strings"
	"testing"

	"tailscale.com/ipn"
)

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
	in := "auth failed tskey-auth-XYZ999 nodekey:abc123 privkey:def456 password=s3cr3t passcode:123456 otp=654321 cookie=webvpn123 Authorization: Bearer eyJhbGciOiJIUzI1NiJ9 https://alice:pw@hs.example.com/api"
	out := SanitizeError(in)
	for _, leaked := range []string{"XYZ999", "abc123", "def456", "s3cr3t", "123456", "654321", "webvpn123", "eyJhbGciOiJIUzI1NiJ9", "alice:pw"} {
		if strings.Contains(out, leaked) {
			t.Fatalf("SanitizeError leaked %q in %q", leaked, out)
		}
	}
}

func TestVaultStateStoreRoundTrip(t *testing.T) {
	var lastSnap string
	store := NewVaultStateStore("", func(snap string) { lastSnap = snap })
	key := ipn.StateKey("_machinekey")
	if err := store.WriteState(key, []byte("secret-bytes")); err != nil {
		t.Fatalf("WriteState failed: %v", err)
	}
	if lastSnap == "" {
		t.Fatal("expected persistence snapshot callback")
	}
	reloaded := NewVaultStateStore(lastSnap, nil)
	got, err := reloaded.ReadState(key)
	if err != nil || string(got) != "secret-bytes" {
		t.Fatalf("ReadState mismatch: %q err=%v", string(got), err)
	}
	if err := reloaded.WriteState(key, nil); err != nil {
		t.Fatalf("delete WriteState failed: %v", err)
	}
	if _, err := reloaded.ReadState(key); err != ipn.ErrStateNotExist {
		t.Fatalf("expected ErrStateNotExist after delete, got %v", err)
	}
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

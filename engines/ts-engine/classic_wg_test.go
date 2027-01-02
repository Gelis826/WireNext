package main

import (
	"net/netip"
	"testing"

	"tailscale.com/types/key"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/wgcfg"
)

type spyWGEngine struct {
	wgengine.Engine
	installed func(key.NodePublic) (wgcfg.PeerConfig, bool)
}

func (s *spyWGEngine) SetPeerConfigFunc(fn func(key.NodePublic) (wgcfg.PeerConfig, bool)) {
	s.installed = fn
}

func TestClassicWGEngineForcesHybridFalse(t *testing.T) {
	spy := &spyWGEngine{}
	wrapped := newClassicWGEngine(spy)
	wantPrefix := netip.MustParsePrefix("192.168.2.0/24")
	wrapped.SetPeerConfigFunc(func(key.NodePublic) (wgcfg.PeerConfig, bool) {
		return wgcfg.PeerConfig{
			AllowedIPs: []netip.Prefix{wantPrefix},
			Hybrid:     true,
		}, true
	})
	if spy.installed == nil {
		t.Fatal("expected SetPeerConfigFunc to delegate")
	}
	got, ok := spy.installed(key.NodePublic{})
	if !ok {
		t.Fatal("expected ok=true")
	}
	if got.Hybrid {
		t.Fatal("expected Hybrid=false for classic WireGuard interop")
	}
	if len(got.AllowedIPs) != 1 || got.AllowedIPs[0] != wantPrefix {
		t.Fatalf("expected AllowedIPs [%v], got %v", wantPrefix, got.AllowedIPs)
	}
}

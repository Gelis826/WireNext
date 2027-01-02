package main

import (
	"tailscale.com/types/key"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/wgcfg"
)

// classicWGEngine wraps wgengine.Engine so every peer uses classic WireGuard
// Noise_IKpsk2 handshakes (Hybrid = false). Tailscale v1.106+ defaults to
// post-quantum hybrid handshakes for peers with Cap >= 152, which breaks
// interoperability with Headscale v0.25.x + older Tailscale peers (e.g.
// v1.82.x) that silently drop hybrid handshake initiations (RxBytes=0,
// TxBytes=0, LastHandshake never completes).
type classicWGEngine struct {
	wgengine.Engine
}

// newClassicWGEngine wraps wgengine.Engine when forceClassic is true (self-hosted
// Headscale / custom control planes or explicit compatibility toggle) so peers
// use classic WireGuard Noise_IKpsk2 handshakes (Hybrid = false).
// For official controlplane.tailscale.com (forceClassic == false), inner is
// returned unmodified so upstream per-peer PQ capability negotiation is preserved.
func newClassicWGEngine(inner wgengine.Engine, forceClassic bool) wgengine.Engine {
	if inner == nil || !forceClassic {
		return inner
	}
	return &classicWGEngine{Engine: inner}
}

func (w *classicWGEngine) SetPeerConfigFunc(fn func(key.NodePublic) (wgcfg.PeerConfig, bool)) {
	if fn == nil {
		w.Engine.SetPeerConfigFunc(nil)
		return
	}
	w.Engine.SetPeerConfigFunc(func(k key.NodePublic) (wgcfg.PeerConfig, bool) {
		conf, ok := fn(k)
		if ok {
			conf.Hybrid = false
		}
		return conf, ok
	})
}

package main

import (
	"net"
	"net/netip"

	"tailscale.com/net/netmon"
)

type rawIfaceEntry struct {
	Name   string
	Index  int
	MTU    int
	Flags  net.Flags
	Addrs  []string // CIDR strings like "192.168.3.231/24"
	HWAddr []byte
}

func convertRawEntriesToNetmon(entries []rawIfaceEntry) []netmon.Interface {
	out := make([]netmon.Interface, 0, len(entries))
	for i, e := range entries {
		if e.Name == "" {
			continue
		}
		idx := e.Index
		if idx <= 0 {
			idx = i + 1
		}
		mtu := e.MTU
		if mtu <= 0 {
			mtu = 1500
		}
		flags := e.Flags
		if flags == 0 {
			flags = net.FlagUp | net.FlagRunning | net.FlagMulticast | net.FlagBroadcast
		}
		altAddrs := make([]net.Addr, 0, len(e.Addrs))
		for _, cidr := range e.Addrs {
			if p, err := netip.ParsePrefix(cidr); err == nil {
				addr := p.Addr().Unmap()
				bits := 32
				if addr.Is6() {
					bits = 128
				}
				altAddrs = append(altAddrs, &net.IPNet{
					IP:   addr.AsSlice(),
					Mask: net.CIDRMask(p.Bits(), bits),
				})
				continue
			}
			if a, err := netip.ParseAddr(cidr); err == nil {
				addr := a.Unmap()
				bits := 32
				if addr.Is6() {
					bits = 128
				}
				altAddrs = append(altAddrs, &net.IPNet{
					IP:   addr.AsSlice(),
					Mask: net.CIDRMask(bits, bits),
				})
			}
		}
		// AltAddrs MUST be non-nil so netmon.Interface.Addrs() NEVER falls back
		// to Go stdlib net.Interface.Addrs() (which invokes NETLINK_ROUTE).
		out = append(out, netmon.Interface{
			Interface: &net.Interface{
				Index:        idx,
				MTU:          mtu,
				Name:         e.Name,
				HardwareAddr: e.HWAddr,
				Flags:        flags,
			},
			AltAddrs: altAddrs,
		})
	}
	return out
}

func loopbackFallbackInterfaces() []netmon.Interface {
	return convertRawEntriesToNetmon([]rawIfaceEntry{
		{
			Name:  "lo",
			Index: 1,
			MTU:   65536,
			Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
			Addrs: []string{"127.0.0.1/8", "::1/128"},
		},
	})
}

func hasUsableNonLoopback(ifaces []netmon.Interface) bool {
	for _, itf := range ifaces {
		if itf.Interface == nil || itf.Flags&net.FlagLoopback != 0 {
			continue
		}
		if len(itf.AltAddrs) > 0 {
			return true
		}
	}
	return false
}

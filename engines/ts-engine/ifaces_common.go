package main

import (
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync/atomic"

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

var currentPhysicalIface atomic.Pointer[PhysicalIfaceOption]

func setPhysicalIfaceHint(opt *PhysicalIfaceOption) {
	if opt == nil || strings.TrimSpace(opt.Name) == "" {
		currentPhysicalIface.Store(nil)
		return
	}
	cp := &PhysicalIfaceOption{
		Name:    strings.TrimSpace(opt.Name),
		Index:   opt.Index,
		MTU:     opt.MTU,
		Addrs:   append([]string(nil), opt.Addrs...),
		Gateway: strings.TrimSpace(opt.Gateway),
	}
	currentPhysicalIface.Store(cp)
	applyPlatformDefaultRouteHints(cp.Name, cp.Gateway)
}

func parseSafeIPNet(raw string) *net.IPNet {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	if addrPart, bitsPart, hasSlash := strings.Cut(s, "/"); hasSlash {
		orig, err := netip.ParseAddr(strings.TrimSpace(addrPart))
		if err != nil {
			return nil
		}
		maskBits, err := strconv.Atoi(strings.TrimSpace(bitsPart))
		if err != nil {
			return nil
		}
		addr := orig.Unmap()
		maxBits := 32
		if orig.Is4In6() {
			maskBits -= 96
		} else if addr.Is6() {
			maxBits = 128
		}
		if maskBits < 0 {
			maskBits = 0
		} else if maskBits > maxBits {
			maskBits = maxBits
		}
		mask := net.CIDRMask(maskBits, maxBits)
		if mask == nil {
			mask = net.CIDRMask(maxBits, maxBits)
		}
		return &net.IPNet{
			IP:   addr.AsSlice(),
			Mask: mask,
		}
	}
	if a, err := netip.ParseAddr(s); err == nil {
		addr := a.Unmap()
		maxBits := 32
		if addr.Is6() {
			maxBits = 128
		}
		return &net.IPNet{
			IP:   addr.AsSlice(),
			Mask: net.CIDRMask(maxBits, maxBits),
		}
	}
	return nil
}

func convertRawEntriesToNetmon(entries []rawIfaceEntry) []netmon.Interface {
	out := make([]netmon.Interface, 0, len(entries))
	for i, e := range entries {
		name := strings.TrimSpace(e.Name)
		if name == "" {
			continue
		}
		idx := e.Index
		if idx <= 0 {
			idx = i + 1
		}
		mtu := e.MTU
		if mtu < 576 || mtu > 65535 {
			mtu = 1500
		}
		flags := e.Flags
		if flags == 0 {
			flags = net.FlagUp | net.FlagRunning | net.FlagMulticast | net.FlagBroadcast
		}
		altAddrs := make([]net.Addr, 0, len(e.Addrs))
		for _, cidr := range e.Addrs {
			if ipn := parseSafeIPNet(cidr); ipn != nil {
				altAddrs = append(altAddrs, ipn)
			}
		}
		// AltAddrs MUST be non-nil so netmon.Interface.Addrs() NEVER falls back
		// to Go stdlib net.Interface.Addrs() (which invokes NETLINK_ROUTE).
		out = append(out, netmon.Interface{
			Interface: &net.Interface{
				Index:        idx,
				MTU:          mtu,
				Name:         name,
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

func currentSafeInterfaces() ([]netmon.Interface, error) {
	hint := currentPhysicalIface.Load()
	if hint != nil && hint.Name != "" {
		idx := hint.Index
		if idx <= 0 {
			idx = 2
		}
		mtu := hint.MTU
		if mtu < 576 || mtu > 9000 {
			mtu = 1500
		}
		entries := []rawIfaceEntry{
			{
				Name:  "lo",
				Index: 1,
				MTU:   65536,
				Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
				Addrs: []string{"127.0.0.1/8", "::1/128"},
			},
			{
				Name:  hint.Name,
				Index: idx,
				MTU:   mtu,
				Flags: net.FlagUp | net.FlagRunning | net.FlagMulticast | net.FlagBroadcast,
				Addrs: hint.Addrs,
			},
		}
		converted := convertRawEntriesToNetmon(entries)
		if hasUsableNonLoopback(converted) {
			return converted, nil
		}
	}
	return loopbackFallbackInterfaces(), nil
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

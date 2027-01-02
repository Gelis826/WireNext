//go:build linux

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/tailscale/wireguard-go/tun"
	"golang.org/x/sys/unix"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/net/dns"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tsdial"
	"tailscale.com/tailcfg"
	"tailscale.com/tsd"
	"tailscale.com/types/logid"
	"tailscale.com/wgengine"
	"tailscale.com/wgengine/router"
)

type tunAddressJSON struct {
	Address      string `json:"address"`
	PrefixLength int    `json:"prefixLength"`
	IPv6         bool   `json:"ipv6"`
}

type tunRouteJSON struct {
	Address      string `json:"address"`
	PrefixLength int    `json:"prefixLength"`
	IPv6         bool   `json:"ipv6"`
	Excluded     bool   `json:"excluded"`
}

type tunSpecJSON struct {
	SessionName   string           `json:"sessionName"`
	Addresses     []tunAddressJSON `json:"addresses"`
	Routes        []tunRouteJSON   `json:"routes"`
	DNSAddresses  []string         `json:"dnsAddresses"`
	SearchDomains []string         `json:"searchDomains"`
	MTU           int              `json:"mtu"`
	AllowIPv4     bool             `json:"allowIpv4"`
	AllowIPv6     bool             `json:"allowIpv6"`
}

const tailscaleDefaultMTU = 1280

type ohosRouter struct {
	mu          sync.Mutex
	onTunSpec   func(spec tunSpecJSON)
	lastDNS     []string
	lastDomains []string
	lastMTU     int
	lastSpecKey string
}

func (r *ohosRouter) Up() error    { return nil }
func (r *ohosRouter) Close() error { return nil }

func (r *ohosRouter) SetDNSConfig(servers []string, domains []string) {
	r.mu.Lock()
	r.lastDNS = append([]string(nil), servers...)
	r.lastDomains = append([]string(nil), domains...)
	r.mu.Unlock()
}

func (r *ohosRouter) Set(cfg *router.Config) error {
	if cfg == nil || len(cfg.LocalAddrs) == 0 {
		return nil
	}
	r.mu.Lock()
	dnsServers := make([]string, len(r.lastDNS))
	copy(dnsServers, r.lastDNS)
	domains := make([]string, len(r.lastDomains))
	copy(domains, r.lastDomains)
	cb := r.onTunSpec
	mtu := r.lastMTU
	if mtu < 576 || mtu > tailscaleDefaultMTU {
		mtu = tailscaleDefaultMTU
	}
	spec := tunSpecJSON{
		SessionName:   "WireNext-TS",
		Addresses:     make([]tunAddressJSON, 0, len(cfg.LocalAddrs)),
		Routes:        make([]tunRouteJSON, 0, len(cfg.Routes)),
		DNSAddresses:  dnsServers,
		SearchDomains: domains,
		MTU:           mtu,
	}
	for _, p := range cfg.LocalAddrs {
		a := p.Addr()
		is6 := a.Is6()
		if is6 {
			spec.AllowIPv6 = true
		} else {
			spec.AllowIPv4 = true
		}
		spec.Addresses = append(spec.Addresses, tunAddressJSON{
			Address:      a.String(),
			PrefixLength: p.Bits(),
			IPv6:         is6,
		})
	}
	for _, rt := range cfg.Routes {
		is6 := rt.Addr().Is6()
		spec.Routes = append(spec.Routes, tunRouteJSON{
			Address:      rt.Addr().String(),
			PrefixLength: rt.Bits(),
			IPv6:         is6,
			Excluded:     false,
		})
	}
	raw, _ := json.Marshal(spec)
	key := string(raw)
	changed := key != r.lastSpecKey
	if changed {
		r.lastSpecKey = key
	}
	r.mu.Unlock()

	if changed && cb != nil {
		cb(spec)
	}
	return nil
}

func (r *ohosRouter) UpdateMagicsockPort(uint16, string) error { return nil }

type ohosDNSConfig struct {
	router *ohosRouter
}

func (d *ohosDNSConfig) SetDNS(cfg dns.OSConfig) error {
	servers := make([]string, 0, len(cfg.Nameservers))
	for _, ns := range cfg.Nameservers {
		servers = append(servers, ns.String())
	}
	domains := make([]string, 0, len(cfg.SearchDomains))
	for _, sd := range cfg.SearchDomains {
		domains = append(domains, sd.WithoutTrailingDot())
	}
	d.router.SetDNSConfig(servers, domains)
	return nil
}

func (d *ohosDNSConfig) SupportsSplitDNS() bool { return true }
func (d *ohosDNSConfig) GetBaseConfig() (dns.OSConfig, error) {
	return dns.OSConfig{}, nil
}
func (d *ohosDNSConfig) Close() error { return nil }

type meshPeerJSON struct {
	PeerID         uint64   `json:"peerId"`
	Hostname       string   `json:"hostname"`
	VirtualIP      string   `json:"virtualIp"`
	LatencyMs      float64  `json:"latencyMs"`
	ConnType       string   `json:"connType"`
	TunnelProto    string   `json:"tunnelProto"`
	RxBytes        uint64   `json:"rxBytes"`
	TxBytes        uint64   `json:"txBytes"`
	ProxyCidrs     []string `json:"proxyCidrs"`
	IsPublicServer bool     `json:"isPublicServer"`
}

type statsJSON struct {
	Protocol         int            `json:"protocol"`
	State            int            `json:"state"`
	StateName        string         `json:"stateName"`
	ErrorCode        int            `json:"errorCode"`
	ErrorMessage     string         `json:"errorMessage"`
	DiagNote         string         `json:"diagNote,omitempty"`
	RxBytes          uint64         `json:"rxBytes"`
	TxBytes          uint64         `json:"txBytes"`
	RxPackets        uint64         `json:"rxPackets"`
	TxPackets        uint64         `json:"txPackets"`
	RxDrops          uint64         `json:"rxDrops"`
	TxDrops          uint64         `json:"txDrops"`
	DecryptErrors    uint64         `json:"decryptErrors"`
	Handshakes       uint64         `json:"handshakes"`
	LastHandshakeSec int64          `json:"lastHandshakeSec"`
	ConnectedAtSec   int64          `json:"connectedAtSec"`
	UptimeSec        int64          `json:"uptimeSec"`
	PeerCount        int            `json:"peerCount"`
	EndpointResolved string         `json:"endpointResolved"`
	RttMs            float64        `json:"rttMs"`
	VirtualIP        string         `json:"virtualIp"`
	MeshPeers        []meshPeerJSON `json:"meshPeers"`
	ActiveTunnelID   string         `json:"activeTunnelId"`
}

type tsSession struct {
	handle    uint64
	cfg       ProfileConfig
	opts      SessionOptions
	sys       *tsd.System
	eng       wgengine.Engine
	lb        *ipnlocal.LocalBackend
	store     *VaultStateStore
	dynTun    *dynamicTUN
	ohRouter  *ohosRouter
	cancel    context.CancelFunc
	ctx       context.Context
	wg        sync.WaitGroup

	mu            sync.Mutex
	eventCb       func(handle uint64, eventType, payload string)
	lastState     int
	lastAuthURL   string
	lastError     string
	lastDiagNote  string
	connectedAt   int64
	stopping      atomic.Bool
	failed        atomic.Bool
	started       atomic.Bool
}

func initMemoryLimits() {
	debug.SetGCPercent(50)
	debug.SetMemoryLimit(48 << 20) // 48 MiB soft ceiling for VpnExtensionAbility
}

func newTSSession(handle uint64, cfg ProfileConfig, opts SessionOptions) (*tsSession, error) {
	initMemoryLimits()
	if opts.PhysicalNetID > 0 {
		physicalNetID.Store(opts.PhysicalNetID)
	}
	setPhysicalIfaceHint(opts.PhysicalIface)
	registerSafeInterfaceGetter()
	registerPlatformProtectFunc()
	// Pass non-zero ifIndex so SetTailscaleInterfaceProps never calls net.Interfaces().
	netmon.SetTailscaleInterfaceProps("vpn-tun", 1)

	ctx, cancel := context.WithCancel(context.Background())
	s := &tsSession{
		handle:    handle,
		cfg:       cfg,
		opts:      opts,
		ctx:       ctx,
		cancel:    cancel,
		lastState: StatePreparing,
	}

	logf := func(format string, args ...any) {
		msg := SanitizeError(fmt.Sprintf(format, args...))
		emitLog(3, msg)
	}

	emitLog(4, "[ts] step: netmon.NewStatic")
	sys := tsd.NewSystem()
	metrics := sys.UserMetricsRegistry()
	ht := sys.HealthTracker.Get()
	// Use static netmon + pure-Go RegisterInterfaceGetter so HarmonyOS SELinux
	// never denies AF_NETLINK / NETLINK_ROUTE (netlinkrib: permission denied).
	nm := netmon.NewStatic()
	sys.NetMon.Set(nm)

	store := NewVaultStateStore(opts.StateJSON, func(seq uint64, snap string) {
		s.emitEvent("state_persist", fmt.Sprintf(`{"seq":%d,"stateJson":%s}`, seq, quoteJSON(snap)))
	})
	sys.StateStore.Set(store)

	dialer := &tsdial.Dialer{Logf: logf}
	dialer.SetBus(sys.Bus.Get())
	dialer.SetNetMon(nm)
	sys.Dialer.Set(dialer)

	ohRouter := &ohosRouter{
		lastMTU: 1280,
		onTunSpec: func(spec tunSpecJSON) {
			routePreview := make([]string, 0, len(spec.Routes))
			for i, rt := range spec.Routes {
				if i >= 12 {
					routePreview = append(routePreview, "...")
					break
				}
				routePreview = append(routePreview, fmt.Sprintf("%s/%d", rt.Address, rt.PrefixLength))
			}
			emitLog(4, fmt.Sprintf("[ts] tun_spec_ready addrs=%d routes=%d [%s] dns=%d v4=%v v6=%v mtu=%d",
				len(spec.Addresses), len(spec.Routes), strings.Join(routePreview, ","),
				len(spec.DNSAddresses), spec.AllowIPv4, spec.AllowIPv6, spec.MTU))
			if raw, err := json.Marshal(spec); err == nil {
				payload := string(raw)
				// Dispatch asynchronously to avoid lock inversion with wgengine/LocalBackend.
				s.runSafe("onTunSpec", func() {
					s.emitEvent("tun_spec_ready", payload)
				})
			}
		},
	}
	dynTun := newDynamicTUN(logf, 1280)
	noopDNS, _ := dns.NewNoopManager()

	emitLog(4, "[ts] step: wgengine.NewUserspaceEngine")
	eng, err := wgengine.NewUserspaceEngine(logf, wgengine.Config{
		Tun:           dynTun,
		Router:        ohRouter,
		DNS:           noopDNS,
		NetMon:        nm,
		Dialer:        dialer,
		HealthTracker: ht,
		Metrics:       metrics,
		EventBus:      sys.Bus.Get(),
		SetSubsystem:  sys.Set,
	})
	if err != nil {
		cancel()
		return nil, err
	}
	eng = newClassicWGEngine(eng)
	sys.Engine.Set(eng)
	sys.Set(ohRouter)
	// Mandatory: without Wrapper.Start(), tstun never reads/writes packets.
	if w, ok := sys.Tun.GetOK(); ok {
		w.Start()
	}

	emitLog(4, "[ts] step: ipnlocal.NewLocalBackend")
	lb, err := ipnlocal.NewLocalBackend(logf, logid.PublicID{}, sys, 0)
	if err != nil {
		eng.Close()
		_ = dynTun.Close()
		cancel()
		return nil, err
	}

	s.sys = sys
	s.eng = eng
	s.lb = lb
	s.store = store
	s.dynTun = dynTun
	s.ohRouter = ohRouter
	return s, nil
}

func quoteJSON(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}

func (s *tsSession) setEventCb(cb func(handle uint64, eventType, payload string)) {
	s.mu.Lock()
	s.eventCb = cb
	s.mu.Unlock()
}

func (s *tsSession) recordPanic(where string, r any) {
	msg := SanitizeError(fmt.Sprintf("%s panic: %v", where, r))
	emitLog(6, msg)
	s.failed.Store(true)
	s.mu.Lock()
	s.lastError = msg
	s.lastState = StateFailed
	s.mu.Unlock()
	s.emitEvent("error", fmt.Sprintf(`{"message":%s}`, quoteJSON(msg)))
	s.emitEvent("state_changed", fmt.Sprintf(`{"state":%d,"backendState":"Failed"}`, StateFailed))
}

func (s *tsSession) runSafe(where string, fn func()) {
	go func() {
		defer func() {
			if r := recover(); r != nil {
				s.recordPanic(where, r)
			}
		}()
		fn()
	}()
}

func (s *tsSession) emitEvent(eventType, payload string) {
	defer func() { _ = recover() }()
	if s.stopping.Load() {
		return
	}
	s.mu.Lock()
	cb := s.eventCb
	s.mu.Unlock()
	if cb != nil {
		cb(s.handle, eventType, payload)
	}
}

func (s *tsSession) start() error {
	if s.started.Swap(true) {
		return nil
	}
	prefs := ipn.NewPrefs()
	prefs.WantRunning = true
	prefs.ControlURL = s.cfg.ControlURL
	prefs.RouteAll = s.cfg.AcceptRoutes
	prefs.CorpDNS = s.cfg.AcceptDNS
	prefs.Hostname = resolveEffectiveHostname(s.cfg.Hostname)
	if s.cfg.ExitNodeID != "" {
		prefs.ExitNodeID = tailcfgStableNodeID(s.cfg.ExitNodeID)
	} else if s.cfg.ExitNodeIP != "" {
		if ip, err := netip.ParseAddr(s.cfg.ExitNodeIP); err == nil {
			prefs.ExitNodeIP = ip
		}
	}

	authKey := s.cfg.AuthKey
	if authKey == "" {
		authKey = s.opts.AuthKey
	}
	err := s.lb.Start(ipn.Options{
		UpdatePrefs: prefs,
		AuthKey:     authKey,
	})
	if err != nil {
		s.failed.Store(true)
		safeErr := SanitizeError(err.Error())
		s.mu.Lock()
		s.lastError = safeErr
		s.lastState = StateFailed
		s.mu.Unlock()
		return fmt.Errorf("%s", safeErr)
	}

	// Trigger login whenever backend is in NeedsLogin (both AuthKey and interactive OAuth flows).
	if s.lb.State() == ipn.NeedsLogin {
		s.runSafe("StartLoginInteractive", func() {
			if loginErr := s.lb.StartLoginInteractive(s.ctx); loginErr != nil {
				emitLog(5, SanitizeError("StartLoginInteractive failed: "+loginErr.Error()))
			}
		})
	}

	s.wg.Add(1)
	go s.monitorLoop()
	return nil
}

func (s *tsSession) monitorLoop() {
	defer s.wg.Done()
	defer func() {
		if r := recover(); r != nil {
			s.recordPanic("monitorLoop", r)
		}
	}()
	ticker := time.NewTicker(800 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
			st := s.lb.StatusWithoutPeers()
			mapped := MapBackendState(st.BackendState, s.dynTun.IsAttached())

			s.mu.Lock()
			prevState := s.lastState
			prevURL := s.lastAuthURL
			s.lastState = mapped
			if mapped == StateConnected && s.connectedAt == 0 {
				s.connectedAt = time.Now().Unix()
			}
			authURL := strings.TrimSpace(st.AuthURL)
			if authURL != "" && authURL != prevURL {
				s.lastAuthURL = authURL
			}
			s.mu.Unlock()

			if authURL != "" && authURL != prevURL {
				s.emitEvent("auth_url_ready", fmt.Sprintf(`{"url":%s}`, quoteJSON(authURL)))
			}
			if mapped != prevState {
				s.emitEvent("state_changed", fmt.Sprintf(`{"state":%d,"backendState":%s}`, mapped, quoteJSON(st.BackendState)))
			}
		}
	}
}

func (s *tsSession) provideTunFd(tunFd int) int32 {
	if tunFd < 0 {
		s.failed.Store(true)
		return -1
	}
	// Mandatory F_DUPFD_CLOEXEC: wireguard-go NativeTun.Close() closes its FD.
	dupFd, err := unix.FcntlInt(uintptr(tunFd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		emitLog(6, SanitizeError("F_DUPFD_CLOEXEC failed: "+err.Error()))
		return -2
	}
	dev, _, err := tun.CreateUnmonitoredTUNFromFD(dupFd)
	tunMode := "native"
	if err != nil {
		// Note: CreateUnmonitoredTUNFromFD takes ownership of dupFd and closes it
		// on error, so dup a fresh descriptor from tunFd before building rawFdTUN.
		fallbackErr := SanitizeError(err.Error())
		emitLog(5, "[ts] CreateUnmonitoredTUNFromFD failed ("+fallbackErr+"), falling back to rawFdTUN")
		fallbackFd, fdupErr := unix.FcntlInt(uintptr(tunFd), unix.F_DUPFD_CLOEXEC, 0)
		if fdupErr != nil {
			emitLog(6, SanitizeError("rawFdTUN F_DUPFD_CLOEXEC failed: "+fdupErr.Error()))
			return -2
		}
		rawDev, rawErr := newRawFdTUN(fallbackFd, "vpn-tun", 1280)
		if rawErr != nil {
			_ = unix.Close(fallbackFd)
			emitLog(6, SanitizeError("rawFdTUN fallback failed: "+rawErr.Error()))
			return -3
		}
		dev = rawDev
		tunMode = "raw_fd"
		s.mu.Lock()
		s.lastDiagNote = "ts-engine TUN raw_fd fallback (" + fallbackErr + ")"
		s.mu.Unlock()
	}
	emitLog(4, "[ts] provideTunFd ok mode="+tunMode)
	s.dynTun.Attach(dev, 1280)
	s.runSafe("provideTunFd.syncState", func() {
		if s.stopping.Load() || s.lb == nil {
			return
		}
		st := s.lb.StatusWithoutPeers()
		mapped := MapBackendState(st.BackendState, true)
		s.mu.Lock()
		prev := s.lastState
		s.lastState = mapped
		if mapped == StateConnected && s.connectedAt == 0 {
			s.connectedAt = time.Now().Unix()
		}
		s.mu.Unlock()
		if mapped != prev {
			s.emitEvent("state_changed", fmt.Sprintf(`{"state":%d,"backendState":%s}`, mapped, quoteJSON(st.BackendState)))
		}
	})
	return 0
}

func (s *tsSession) reconnect() int32 {
	if s.stopping.Load() || s.sys == nil {
		return -1
	}
	registerSafeInterfaceGetter()
	if s.eng != nil {
		s.runSafe("reconnect.RequestStatus", func() {
			s.eng.RequestStatus()
		})
	}
	return 0
}

func (s *tsSession) getStats() statsJSON {
	st := s.lb.Status()
	var rxTotal, txTotal uint64
	var lastHS int64
	peers := make([]meshPeerJSON, 0, len(st.Peer))
	var peerIdx uint64 = 1
	for _, ps := range st.Peer {
		rxTotal += uint64(ps.RxBytes)
		txTotal += uint64(ps.TxBytes)
		if !ps.LastHandshake.IsZero() && ps.LastHandshake.Unix() > lastHS {
			lastHS = ps.LastHandshake.Unix()
		}
		vip := ""
		if len(ps.TailscaleIPs) > 0 {
			vip = ps.TailscaleIPs[0].String()
		}
		connType := "relay"
		proto := "derp"
		if ps.CurAddr != "" {
			connType = "p2p"
			proto = "direct"
		} else if ps.Relay != "" {
			proto = "derp:" + ps.Relay
		}
		cidrs := make([]string, 0)
		if ps.PrimaryRoutes != nil {
			for _, r := range ps.PrimaryRoutes.AsSlice() {
				cidrs = append(cidrs, r.String())
			}
		}
		peers = append(peers, meshPeerJSON{
			PeerID:         peerIdx,
			Hostname:       ps.HostName,
			VirtualIP:      vip,
			LatencyMs:      -1,
			ConnType:       connType,
			TunnelProto:    proto,
			RxBytes:        uint64(ps.RxBytes),
			TxBytes:        uint64(ps.TxBytes),
			ProxyCidrs:     cidrs,
			IsPublicServer: ps.ExitNodeOption,
		})
		peerIdx++
	}
	vipSelf := ""
	if len(st.TailscaleIPs) > 0 {
		vipSelf = st.TailscaleIPs[0].String()
	}
	mapped := MapBackendState(st.BackendState, s.dynTun.IsAttached())
	if s.failed.Load() {
		mapped = StateFailed
	}

	s.mu.Lock()
	errMsg := s.lastError
	diagNote := s.lastDiagNote
	connAt := s.connectedAt
	s.mu.Unlock()
	var uptime int64
	if mapped == StateConnected && connAt > 0 {
		uptime = time.Now().Unix() - connAt
		if uptime < 0 {
			uptime = 0
		}
	}

	return statsJSON{
		Protocol:         4,
		State:            mapped,
		StateName:        stateName(mapped),
		ErrorCode:        0,
		ErrorMessage:     errMsg,
		DiagNote:         diagNote,
		RxBytes:          rxTotal,
		TxBytes:          txTotal,
		LastHandshakeSec: lastHS,
		ConnectedAtSec:   connAt,
		UptimeSec:        uptime,
		PeerCount:        len(peers),
		EndpointResolved: s.cfg.ControlURL,
		RttMs:            -1,
		VirtualIP:        vipSelf,
		MeshPeers:        peers,
	}
}

func (s *tsSession) stop() {
	if s.stopping.Swap(true) {
		return
	}
	s.cancel()
	s.wg.Wait()
	if s.lb != nil {
		s.lb.Shutdown()
	}
	if s.eng != nil {
		s.eng.Close()
	}
	if s.dynTun != nil {
		_ = s.dynTun.Close()
	}
	debug.FreeOSMemory()
}

func stateName(st int) string {
	switch st {
	case StatePreparing:
		return "preparing"
	case StateConnecting:
		return "connecting"
	case StateConnected:
		return "connected"
	case StateReconnecting:
		return "reconnecting"
	case StateStopping:
		return "stopping"
	case StateFailed:
		return "failed"
	default:
		return "disconnected"
	}
}

func tailcfgStableNodeID(raw string) tailcfg.StableNodeID {
	return tailcfg.StableNodeID(raw)
}

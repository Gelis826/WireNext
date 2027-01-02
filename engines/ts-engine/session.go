//go:build linux

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"runtime"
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

var memLimitOnce sync.Once

type ohosRouter struct {
	mu           sync.Mutex
	onTunSpec    func(spec tunSpecJSON)
	onTunClear   func()
	lastCfg      *router.Config
	lastDNS      []string
	lastDomains  []string
	lastMTU      int
	lastSpecKey  string
}

func (r *ohosRouter) Up() error    { return nil }
func (r *ohosRouter) Close() error { return nil }

func (r *ohosRouter) SetDNSConfig(servers []string, domains []string) {
	// Store DNS snapshot only; wgengine.Config.ReconfigureVPN calls Flush()
	// once after both Router.Set() and DNS.Set() finish so HarmonyOS creates
	// the TUN interface exactly once with merged routes + MagicDNS.
	r.mu.Lock()
	r.lastDNS = append([]string(nil), servers...)
	r.lastDomains = append([]string(nil), domains...)
	r.mu.Unlock()
}

func (r *ohosRouter) Flush() error {
	r.mu.Lock()
	cfg := r.lastCfg
	if cfg == nil || len(cfg.LocalAddrs) == 0 {
		r.mu.Unlock()
		return nil
	}
	spec, changed, cb := r.buildAndDiffLocked(cfg)
	r.mu.Unlock()
	if changed && cb != nil {
		cb(spec)
	}
	return nil
}

func (r *ohosRouter) buildAndDiffLocked(cfg *router.Config) (tunSpecJSON, bool, func(tunSpecJSON)) {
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
		Routes:        make([]tunRouteJSON, 0, len(cfg.Routes)+len(cfg.LocalRoutes)),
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
	hasDefaultV4 := false
	hasDefaultV6 := false
	for _, rt := range cfg.Routes {
		is6 := rt.Addr().Is6()
		if rt.Bits() == 0 {
			if is6 {
				hasDefaultV6 = true
			} else {
				hasDefaultV4 = true
			}
		}
		spec.Routes = append(spec.Routes, tunRouteJSON{
			Address:      rt.Addr().String(),
			PrefixLength: rt.Bits(),
			IPv6:         is6,
			Excluded:     false,
		})
	}
	// Only emit LocalRoutes (isExcludedRoute: true) when that address family has a
	// default route (0.0.0.0/0 or ::/0 / ExitNode). Never exclude any LocalAddr
	// prefix, which causes HarmonyOS NetworkVpnManager.create() to fail with 2200003.
	for _, lr := range cfg.LocalRoutes {
		is6 := lr.Addr().Is6()
		if (is6 && !hasDefaultV6) || (!is6 && !hasDefaultV4) {
			continue
		}
		overlapsLocal := false
		for _, la := range cfg.LocalAddrs {
			if la.Addr().Is6() == is6 && lr.Overlaps(la) {
				overlapsLocal = true
				break
			}
		}
		if overlapsLocal {
			continue
		}
		spec.Routes = append(spec.Routes, tunRouteJSON{
			Address:      lr.Addr().String(),
			PrefixLength: lr.Bits(),
			IPv6:         is6,
			Excluded:     true,
		})
	}
	raw, _ := json.Marshal(spec)
	key := string(raw)
	changed := key != r.lastSpecKey
	if changed {
		r.lastSpecKey = key
	}
	return spec, changed, cb
}

func (r *ohosRouter) Set(cfg *router.Config) error {
	if cfg == nil || len(cfg.LocalAddrs) == 0 {
		r.mu.Lock()
		hadSpec := r.lastSpecKey != "" || r.lastCfg != nil
		r.lastCfg = nil
		r.lastSpecKey = ""
		clearCb := r.onTunClear
		r.mu.Unlock()
		if hadSpec && clearCb != nil {
			clearCb()
		}
		return nil
	}
	r.mu.Lock()
	r.lastCfg = cfg.Clone()
	r.mu.Unlock()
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

// HarmonyOS VpnConfig applies dnsAddresses globally on the VPN interface.
func (d *ohosDNSConfig) SupportsSplitDNS() bool { return false }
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
	lastWarn      string
	lastDerp      string
	tunMode       string
	protectMode   string
	connectedAt   int64
	stopping      atomic.Bool
	failed        atomic.Bool
	started       atomic.Bool
}

func truncateDiag(s string, maxLen int) string {
	s = strings.TrimSpace(SanitizeError(s))
	if len(s) > maxLen {
		return s[:maxLen]
	}
	return s
}

func (s *tsSession) noteEngineLog(msg string) {
	if msg == "" {
		return
	}
	if strings.Contains(msg, "derp-") && strings.Contains(msg, "connected") {
		if idx := strings.Index(msg, "derp-"); idx >= 0 {
			end := idx + 5
			for end < len(msg) && msg[end] >= '0' && msg[end] <= '9' {
				end++
			}
			if end > idx+5 {
				s.mu.Lock()
				s.lastDerp = msg[idx:end]
				s.mu.Unlock()
			}
		}
		emitLog(4, msg)
		return
	}
	if strings.Contains(msg, "derp.Recv(") ||
		strings.Contains(msg, "does not know about peer") ||
		strings.Contains(msg, "health(warnable=") ||
		strings.Contains(msg, "OH_NetConn_BindSocket") ||
		strings.Contains(msg, "rawFdTUN") ||
		strings.Contains(msg, "endpoints changed:") ||
		strings.Contains(msg, "ReSTUN(") {
		isHealthOk := strings.Contains(msg, "health(") && strings.HasSuffix(strings.TrimSpace(msg), ": ok")
		isWarmingUp := strings.Contains(msg, "health(warnable=warming-up)")
		isWarn := !isHealthOk && !isWarmingUp && (strings.Contains(msg, "derp.Recv(") ||
			strings.Contains(msg, "does not know about peer") ||
			strings.Contains(msg, "err") ||
			strings.Contains(msg, "fail") ||
			strings.Contains(msg, "warnable="))
		if isWarn {
			s.mu.Lock()
			s.lastWarn = truncateDiag(msg, 140)
			s.mu.Unlock()
			emitLog(5, msg)
		} else {
			emitLog(4, msg)
		}
	}
}

func initMemoryLimits() {
	memLimitOnce.Do(func() {
		debug.SetGCPercent(50)
		debug.SetMemoryLimit(48 << 20) // 48 MiB soft ceiling for VpnExtensionAbility
	})
}

func newTSSession(handle uint64, cfg ProfileConfig, opts SessionOptions) (*tsSession, error) {
	initMemoryLimits()
	if opts.PhysicalNetID > 0 {
		physicalNetID.Store(opts.PhysicalNetID)
	}
	setPhysicalIfaceHint(opts.PhysicalIface)
	registerSafeInterfaceGetter()
	configurePlatformNetProtection(opts.ProcessProtected)
	protectMode := "bindSocket"
	if opts.ProcessProtected {
		protectMode = "processNet"
	} else if opts.PhysicalNetID > 0 {
		protectMode = fmt.Sprintf("bindSocket(netId=%d)", opts.PhysicalNetID)
	}
	// Pass non-zero ifIndex so SetTailscaleInterfaceProps never calls net.Interfaces().
	netmon.SetTailscaleInterfaceProps("vpn-tun", 1)

	ctx, cancel := context.WithCancel(context.Background())
	s := &tsSession{
		handle:      handle,
		cfg:         cfg,
		opts:        opts,
		ctx:         ctx,
		cancel:      cancel,
		lastState:   StatePreparing,
		protectMode: protectMode,
	}

	logf := func(format string, args ...any) {
		msg := SanitizeError(fmt.Sprintf(format, args...))
		s.noteEngineLog(msg)
		emitLog(3, msg)
	}

	emitLog(4, fmt.Sprintf("[ts] step: netmon.NewStatic protect=%s", protectMode))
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
		lastMTU: tailscaleDefaultMTU,
		onTunSpec: func(spec tunSpecJSON) {
			routePreview := make([]string, 0, len(spec.Routes))
			for i, rt := range spec.Routes {
				if i >= 12 {
					routePreview = append(routePreview, "...")
					break
				}
				prefix := ""
				if rt.Excluded {
					prefix = "!"
				}
				routePreview = append(routePreview, fmt.Sprintf("%s%s/%d", prefix, rt.Address, rt.PrefixLength))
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
		onTunClear: func() {
			emitLog(4, "[ts] router cleared LocalAddrs, emitting tun_teardown")
			s.runSafe("onTunClear", func() {
				s.emitEvent("tun_teardown", "{}")
			})
		},
	}
	dynTun := newDynamicTUN(logf, tailscaleDefaultMTU)
	dnsCfg := &ohosDNSConfig{router: ohRouter}

	emitLog(4, "[ts] step: wgengine.NewUserspaceEngine")
	eng, err := wgengine.NewUserspaceEngine(logf, wgengine.Config{
		Tun:            dynTun,
		Router:         ohRouter,
		DNS:            dnsCfg,
		ReconfigureVPN: ohRouter.Flush,
		NetMon:         nm,
		Dialer:         dialer,
		HealthTracker:  ht,
		Metrics:        metrics,
		EventBus:       sys.Bus.Get(),
		SetSubsystem:   sys.Set,
	})
	if err != nil {
		cancel()
		return nil, err
	}
	forceClassic := isCustomControlURL(cfg.ControlURL) || cfg.ClassicWireGuard
	if forceClassic {
		emitLog(4, "[ts] classic WireGuard handshake mode enabled (custom/headscale control plane)")
	}
	eng = newClassicWGEngine(eng, forceClassic)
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
			if mapped == StateConnected {
				if s.connectedAt == 0 {
					s.connectedAt = time.Now().Unix()
				}
				// Clear lastAuthURL once Running so future re-auth always notifies UI.
				s.lastAuthURL = ""
			}
			authURL := strings.TrimSpace(st.AuthURL)
			if mapped != StateConnected && authURL != "" && authURL != prevURL {
				s.lastAuthURL = authURL
			}
			s.mu.Unlock()

			if mapped != StateConnected && authURL != "" && authURL != prevURL {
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
		// Detach semantics: close our dup(oldTunFd) cleanly without failing the
		// session so HarmonyOS releases the old vpn-tun before recreating it.
		if s.dynTun != nil {
			s.dynTun.Detach()
		}
		emitLog(4, "[ts] provideTunFd detached current TUN fd")
		return 0
	}
	// Mandatory F_DUPFD_CLOEXEC: wireguard-go NativeTun.Close() closes its FD.
	dupFd, err := unix.FcntlInt(uintptr(tunFd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		emitLog(6, SanitizeError("F_DUPFD_CLOEXEC failed: "+err.Error()))
		return -2
	}
	var dev tun.Device
	tunMode := "native"
	// On HarmonyOS (GOOS=android) or when explicitly forced, skip TUNGETIFF ioctl
	// (always denied by SELinux) and go straight to non-blocking rawFdTUN.
	if runtime.GOOS == "android" || os.Getenv("TS_FORCE_RAW_FD") == "1" {
		rawDev, rawErr := newRawFdTUN(dupFd, "harmony-vpn-tun", tailscaleDefaultMTU)
		if rawErr != nil {
			_ = unix.Close(dupFd)
			emitLog(6, SanitizeError("rawFdTUN init failed: "+rawErr.Error()))
			return -3
		}
		dev = rawDev
		tunMode = "raw_fd"
	} else {
		var createErr error
		dev, _, createErr = tun.CreateUnmonitoredTUNFromFD(dupFd)
		if createErr != nil {
			// Note: CreateUnmonitoredTUNFromFD takes ownership of dupFd and closes it
			// on error, so dup a fresh descriptor from tunFd before building rawFdTUN.
			fallbackErr := SanitizeError(createErr.Error())
			emitLog(5, "[ts] CreateUnmonitoredTUNFromFD failed ("+fallbackErr+"), falling back to rawFdTUN")
			fallbackFd, fdupErr := unix.FcntlInt(uintptr(tunFd), unix.F_DUPFD_CLOEXEC, 0)
			if fdupErr != nil {
				emitLog(6, SanitizeError("rawFdTUN F_DUPFD_CLOEXEC failed: "+fdupErr.Error()))
				return -2
			}
			rawDev, rawErr := newRawFdTUN(fallbackFd, "harmony-vpn-tun", tailscaleDefaultMTU)
			if rawErr != nil {
				_ = unix.Close(fallbackFd)
				emitLog(6, SanitizeError("rawFdTUN fallback failed: "+rawErr.Error()))
				return -3
			}
			dev = rawDev
			tunMode = "raw_fd"
			s.mu.Lock()
			s.lastWarn = truncateDiag("TUN raw_fd fallback ("+fallbackErr+")", 140)
			s.mu.Unlock()
		}
	}
	s.mu.Lock()
	s.tunMode = tunMode
	s.mu.Unlock()
	emitLog(4, "[ts] provideTunFd ok mode="+tunMode+" protect="+s.protectMode)
	s.dynTun.Attach(dev, tailscaleDefaultMTU)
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
	s.runSafe("reconnect", func() {
		if s.stopping.Load() {
			return
		}
		if nm, ok := s.sys.NetMon.GetOK(); ok && nm != nil {
			nm.InjectEvent()
		}
		if ms, ok := s.sys.MagicSock.GetOK(); ok && ms != nil {
			ms.Rebind()
			ms.ReSTUN("ohos-net-change")
		}
		if s.eng != nil {
			s.eng.RequestStatus()
		}
		emitLog(4, fmt.Sprintf("[ts] reconnect triggered (netId=%d protect=%s)", physicalNetID.Load(), s.protectMode))
	})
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
	lastDiag := s.lastDiagNote
	lastWarn := s.lastWarn
	lastDerp := s.lastDerp
	tunMode := s.tunMode
	protectMode := s.protectMode
	connAt := s.connectedAt
	s.mu.Unlock()
	diagNote := s.buildDiagNote(mapped, lastDiag, lastWarn, lastDerp, tunMode, protectMode, peers)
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

func (s *tsSession) buildDiagNote(
	mapped int,
	baseDiag, lastWarn, lastDerp, tunMode, protectMode string,
	peers []meshPeerJSON,
) string {
	parts := make([]string, 0, 6)
	if baseDiag != "" {
		parts = append(parts, baseDiag)
	}
	if tunMode != "" {
		hasCounters, rp, rb, re, wp, wb, we, le := s.dynTun.innerStats()
		if hasCounters && (mapped != StateConnected || re > 0 || we > 0) {
			parts = append(parts, fmt.Sprintf("tun=%s(rx=%d/%dB tx=%d/%dB re=%d we=%d)",
				tunMode, wp, wb, rp, rb, re, we))
			if le != "" {
				parts = append(parts, "tunErr="+le)
			}
		} else {
			parts = append(parts, "tun="+tunMode)
		}
	}
	if protectMode != "" {
		parts = append(parts, "protect="+protectMode)
	}
	if lastDerp != "" {
		parts = append(parts, "homeDERP="+lastDerp)
	}
	if len(peers) > 0 {
		parts = append(parts, fmt.Sprintf("conn=%s(%s)", peers[0].ConnType, peers[0].TunnelProto))
	}
	if lastWarn != "" {
		parts = append(parts, "warn="+lastWarn)
	}
	return strings.Join(parts, " ")
}

func (s *tsSession) stop() {
	if s.stopping.Swap(true) {
		return
	}
	if s.dynTun != nil {
		if hasCounters, rp, rb, re, wp, wb, we, le := s.dynTun.innerStats(); hasCounters {
			s.mu.Lock()
			derp := s.lastDerp
			warn := s.lastWarn
			s.mu.Unlock()
			emitLog(4, fmt.Sprintf("[ts] stopping tun(rx=%d/%dB tx=%d/%dB re=%d we=%d lastErr=%q) derp=%s warn=%q",
				wp, wb, rp, rb, re, we, le, derp, warn))
		}
	}
	s.cancel()
	// Close dynTun FIRST so any blocked Read/Write exits immediately before shutdown.
	if s.dynTun != nil {
		_ = s.dynTun.Close()
	}
	s.wg.Wait()
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer func() { _ = recover() }()
		if s.lb != nil {
			s.lb.Shutdown()
		}
		if s.eng != nil {
			s.eng.Close()
		}
	}()
	select {
	case <-done:
	case <-time.After(4 * time.Second):
		emitLog(5, "[ts] stop() timed out after 4s waiting for LocalBackend/Engine shutdown")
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

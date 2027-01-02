package main

import (
	"encoding/json"
	"errors"
	"net/url"
	"regexp"
	"strings"
)

const (
	defaultControlURL     = "https://controlplane.tailscale.com"
	defaultDeviceHostname = "wirenext-harmony"
)

func resolveEffectiveHostname(configured string) string {
	h := strings.TrimSpace(configured)
	if h == "" {
		return defaultDeviceHostname
	}
	return h
}

const (
	StateDisconnected = 0
	StatePreparing    = 1
	StateConnecting   = 2
	StateConnected    = 3
	StateReconnecting = 4
	StateStopping     = 5
	StateFailed       = 6
)

// ProfileConfig is the full decrypted configuration consumed by ts-engine.
// Secret fields (AuthKey) MUST never be echoed in ProfileSummary or logs.
type ProfileConfig struct {
	ControlURL       string `json:"controlUrl"`
	AuthKey          string `json:"authKey,omitempty"`
	AcceptRoutes     bool   `json:"acceptRoutes"`
	AcceptDNS        bool   `json:"acceptDns"`
	ExitNodeID       string `json:"exitNodeId,omitempty"`
	ExitNodeIP       string `json:"exitNodeIp,omitempty"`
	Hostname         string `json:"hostname,omitempty"`
	ClassicWireGuard bool   `json:"classicWireGuard,omitempty"`
}

// isCustomControlURL reports whether controlURL points to a self-hosted
// Headscale / custom server rather than official Tailscale controlplane.
func isCustomControlURL(controlURL string) bool {
	_, host, err := SanitizeControlURL(controlURL)
	if err != nil {
		return false
	}
	return !strings.EqualFold(host, "controlplane.tailscale.com") &&
		!strings.EqualFold(host, "login.tailscale.com")
}

// ProfileSummary contains only non-secret metadata safe for profiles.json.
type ProfileSummary struct {
	ControlURL   string `json:"controlUrl"`
	ControlHost  string `json:"controlHost"`
	IsHeadscale  bool   `json:"isHeadscale"`
	HasAuthKey   bool   `json:"hasAuthKey"`
	AcceptRoutes bool   `json:"acceptRoutes"`
	AcceptDNS    bool   `json:"acceptDns"`
	ExitNodeID   string `json:"exitNodeId,omitempty"`
	ExitNodeIP   string `json:"exitNodeIp,omitempty"`
	Hostname     string `json:"hostname,omitempty"`
}

// PhysicalIfaceOption carries physical interface metadata queried in managed
// ArkTS via @kit.NetworkKit (connection.getConnectionProperties) so ts-engine
// never needs Cgo NetConn struct calls, ioctls, or /sys/class/net reads.
type PhysicalIfaceOption struct {
	Name    string   `json:"name"`
	Index   int      `json:"index,omitempty"`
	MTU     int      `json:"mtu,omitempty"`
	Addrs   []string `json:"addrs,omitempty"`
	Gateway string   `json:"gateway,omitempty"`
}

// SessionOptions carries runtime hints and decrypted SecretVault state JSON.
type SessionOptions struct {
	PhysicalNetID    int32                `json:"physicalNetId"`
	ProcessProtected bool                 `json:"processProtected,omitempty"`
	PhysicalIface    *PhysicalIfaceOption `json:"physicalIface,omitempty"`
	StateJSON        string               `json:"stateJson,omitempty"`
	AuthKey          string               `json:"authKey,omitempty"`
}

// SanitizeControlURL strips userinfo, path, query, and fragment so only
// scheme://host[:port] ever enters plaintext metadata or logs.
func SanitizeControlURL(raw string) (string, string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return defaultControlURL, "controlplane.tailscale.com", nil
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", "", errors.New("控制服务器地址格式无效")
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return "", "", errors.New("控制服务器地址仅支持 http 或 https 协议")
	}
	if u.Host == "" {
		return "", "", errors.New("控制服务器地址缺少主机名")
	}
	sanitized := scheme + "://" + u.Host
	return sanitized, u.Host, nil
}

// ParseProfile parses a JSON profile (or key=value text) into a validated
// ProfileConfig and redacted ProfileSummary.
func ParseProfile(raw string) (ProfileConfig, ProfileSummary, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ProfileConfig{}, ProfileSummary{}, errors.New("配置内容为空")
	}
	var cfg ProfileConfig
	if strings.HasPrefix(trimmed, "{") {
		if err := json.Unmarshal([]byte(trimmed), &cfg); err != nil {
			return ProfileConfig{}, ProfileSummary{}, errors.New("Tailscale 配置 JSON 解析失败")
		}
	} else {
		cfg = parseKVProfile(trimmed)
	}

	safeURL, host, err := SanitizeControlURL(cfg.ControlURL)
	if err != nil {
		return ProfileConfig{}, ProfileSummary{}, err
	}
	cfg.ControlURL = safeURL
	cfg.AuthKey = strings.TrimSpace(cfg.AuthKey)
	cfg.Hostname = strings.TrimSpace(cfg.Hostname)
	cfg.ExitNodeID = strings.TrimSpace(cfg.ExitNodeID)
	cfg.ExitNodeIP = strings.TrimSpace(cfg.ExitNodeIP)

	isHeadscale := isCustomControlURL(safeURL)

	summary := ProfileSummary{
		ControlURL:   safeURL,
		ControlHost:  host,
		IsHeadscale:  isHeadscale,
		HasAuthKey:   cfg.AuthKey != "",
		AcceptRoutes: cfg.AcceptRoutes,
		AcceptDNS:    cfg.AcceptDNS,
		ExitNodeID:   cfg.ExitNodeID,
		ExitNodeIP:   cfg.ExitNodeIP,
		Hostname:     cfg.Hostname,
	}
	return cfg, summary, nil
}

func parseKVProfile(text string) ProfileConfig {
	cfg := ProfileConfig{AcceptDNS: true}
	for _, line := range strings.Split(text, "\n") {
		t := strings.TrimSpace(line)
		if t == "" || strings.HasPrefix(t, "#") {
			continue
		}
		k, v, ok := strings.Cut(t, "=")
		if !ok {
			continue
		}
		key := strings.ToLower(strings.TrimSpace(k))
		val := strings.TrimSpace(v)
		switch key {
		case "controlurl", "control_url", "server", "login_server":
			cfg.ControlURL = val
		case "authkey", "auth_key":
			cfg.AuthKey = val
		case "acceptroutes", "accept_routes":
			cfg.AcceptRoutes = isTruthy(val)
		case "acceptdns", "accept_dns", "magicdns":
			cfg.AcceptDNS = isTruthy(val)
		case "exitnodeid", "exit_node_id":
			cfg.ExitNodeID = val
		case "exitnodeip", "exit_node_ip":
			cfg.ExitNodeIP = val
		case "hostname":
			cfg.Hostname = val
		}
	}
	return cfg
}

func isTruthy(v string) bool {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

var (
	reTsKey    = regexp.MustCompile(`(?i)tskey-[a-z0-9_-]+`)
	reNodeKey  = regexp.MustCompile(`(?i)(nodekey|privkey|mkey|discokey):[a-z0-9+/=_-]+`)
	reKVSecret = regexp.MustCompile(`(?i)\b(authkey|auth_key|password|passcode|otp|cookie|webvpn|token|secret)\s*([=:])\s*[^\s;,&"'\}]+`)
	reBearer   = regexp.MustCompile(`(?i)bearer\s+[a-z0-9._~+/=-]+`)
	reURLAuth  = regexp.MustCompile(`(https?://)[^/@\s]+@`)
)

// SanitizeError scrubs credentials, auth keys, node keys, cookies, and URL
// userinfo before any string crosses logs, events, or RPC replies.
func SanitizeError(raw string) string {
	s := reTsKey.ReplaceAllString(raw, "tskey-***")
	s = reNodeKey.ReplaceAllString(s, "$1:***")
	s = reBearer.ReplaceAllString(s, "Bearer ***")
	s = reKVSecret.ReplaceAllString(s, "$1$2***")
	s = reURLAuth.ReplaceAllString(s, "$1***@")
	return s
}

// MapBackendState converts Tailscale's BackendState string into WireNext TunnelState,
// strictly refusing to report Connected before an OS TUN descriptor is attached.
func MapBackendState(backendState string, tunAttached bool) int {
	switch backendState {
	case "Running":
		if tunAttached {
			return StateConnected
		}
		return StateConnecting
	case "NeedsLogin", "Starting", "NeedsMachineAuth":
		return StateConnecting
	case "NoState":
		return StatePreparing
	case "Stopped":
		return StateDisconnected
	default:
		return StateConnecting
	}
}

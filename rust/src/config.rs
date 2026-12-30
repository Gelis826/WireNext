use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use ip_network::IpNetwork;
use rand_core::OsRng;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fmt;
use std::net::IpAddr;
use std::str::FromStr;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::{Zeroize, Zeroizing};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigError {
    pub line: Option<usize>,
    pub message: String,
}

impl ConfigError {
    pub fn new(line: Option<usize>, message: impl Into<String>) -> Self {
        Self {
            line,
            message: message.into(),
        }
    }
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.line {
            Some(line) => write!(f, "第 {} 行：{}", line, self.message),
            None => write!(f, "{}", self.message),
        }
    }
}

impl std::error::Error for ConfigError {}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedEndpoint {
    pub raw: String,
    pub host: String,
    pub port: u16,
}

#[derive(Clone)]
pub struct ParsedPeer {
    pub public_key: [u8; 32],
    pub public_key_b64: String,
    pub preshared_key: Option<Zeroizing<[u8; 32]>>,
    pub allowed_ips: Vec<IpNetwork>,
    pub endpoint: Option<ParsedEndpoint>,
    /// Strictly faithful to config: None means disabled (0 or absent).
    pub persistent_keepalive: Option<u16>,
}

impl Drop for ParsedPeer {
    fn drop(&mut self) {
        if let Some(ref mut psk) = self.preshared_key {
            psk.zeroize();
        }
    }
}

#[derive(Clone)]
pub struct ParsedConfig {
    pub private_key: Zeroizing<[u8; 32]>,
    pub addresses: Vec<IpNetwork>,
    pub dns: Vec<IpAddr>,
    /// None when omitted in .conf — parser never invents implicit defaults.
    pub mtu: Option<u16>,
    pub peers: Vec<ParsedPeer>,
}

impl Drop for ParsedConfig {
    fn drop(&mut self) {
        self.private_key.zeroize();
    }
}

/// Safe metadata summary without PrivateKey or PresharedKey (safe for UI/logs/IPC).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PeerSummary {
    pub public_key: String,
    pub has_preshared_key: bool,
    pub allowed_ips: Vec<String>,
    pub endpoint: Option<String>,
    pub endpoint_host: Option<String>,
    pub endpoint_port: Option<u16>,
    pub persistent_keepalive: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConfigSummary {
    pub public_key: String,
    pub addresses: Vec<String>,
    pub dns: Vec<String>,
    pub mtu: Option<u16>,
    pub peers: Vec<PeerSummary>,
}

impl ParsedConfig {
    pub fn to_summary(&self) -> ConfigSummary {
        let secret = StaticSecret::from(*self.private_key);
        let pub_key = PublicKey::from(&secret);
        let pub_b64 = B64.encode(pub_key.as_bytes());
        ConfigSummary {
            public_key: pub_b64,
            addresses: self.addresses.iter().map(|n| n.to_string()).collect(),
            dns: self.dns.iter().map(|ip| ip.to_string()).collect(),
            mtu: self.mtu,
            peers: self
                .peers
                .iter()
                .map(|p| PeerSummary {
                    public_key: p.public_key_b64.clone(),
                    has_preshared_key: p.preshared_key.is_some(),
                    allowed_ips: p.allowed_ips.iter().map(|n| n.to_string()).collect(),
                    endpoint: p.endpoint.as_ref().map(|e| e.raw.clone()),
                    endpoint_host: p.endpoint.as_ref().map(|e| e.host.clone()),
                    endpoint_port: p.endpoint.as_ref().map(|e| e.port),
                    persistent_keepalive: p.persistent_keepalive,
                })
                .collect(),
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyPair {
    pub private_key: String,
    pub public_key: String,
}

pub fn generate_keypair() -> KeyPair {
    let secret = StaticSecret::random_from_rng(OsRng);
    let public = PublicKey::from(&secret);
    let priv_b64 = B64.encode(secret.to_bytes());
    let pub_b64 = B64.encode(public.as_bytes());
    KeyPair {
        private_key: priv_b64,
        public_key: pub_b64,
    }
}

pub fn derive_public_key_b64(private_key_b64: &str) -> Result<String, ConfigError> {
    let raw = decode_key_32(private_key_b64.trim(), None, "PrivateKey")?;
    let secret = StaticSecret::from(*raw);
    let public = PublicKey::from(&secret);
    Ok(B64.encode(public.as_bytes()))
}

pub fn decode_key_32(
    value: &str,
    line: Option<usize>,
    field_name: &str,
) -> Result<Zeroizing<[u8; 32]>, ConfigError> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(ConfigError::new(line, format!("{} 不能为空", field_name)));
    }
    if trimmed.len() != 44 {
        return Err(ConfigError::new(
            line,
            format!("{} 必须是合法的 44 字符 Base64 密钥", field_name),
        ));
    }
    let decoded = B64
        .decode(trimmed)
        .map_err(|_| ConfigError::new(line, format!("{} Base64 格式无效", field_name)))?;
    if decoded.len() != 32 {
        return Err(ConfigError::new(
            line,
            format!("{} 解码后长度必须为 32 字节", field_name),
        ));
    }
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&decoded);
    // Re-encode to reject non-canonical trailing bits
    if B64.encode(*key) != trimmed {
        return Err(ConfigError::new(
            line,
            format!("{} 包含非规范 Base64 填充位", field_name),
        ));
    }
    Ok(key)
}

pub fn parse_cidr(value: &str, line: Option<usize>, field_name: &str) -> Result<IpNetwork, ConfigError> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(ConfigError::new(line, format!("{} 不能为空", field_name)));
    }
    let network = if trimmed.contains('/') {
        IpNetwork::from_str(trimmed)
    } else {
        let ip = IpAddr::from_str(trimmed).map_err(|_| {
            ConfigError::new(line, format!("{} 地址格式无效: {}", field_name, trimmed))
        })?;
        match ip {
            IpAddr::V4(v4) => Ok(IpNetwork::from(v4)),
            IpAddr::V6(v6) => Ok(IpNetwork::from(v6)),
        }
    }
    .map_err(|_| ConfigError::new(line, format!("{} CIDR 格式无效: {}", field_name, trimmed)))?;
    Ok(network)
}

/// Normalize a host IP into a network CIDR using host mask (preserving Interface /prefix semantics).
fn parse_interface_address(value: &str, line: usize) -> Result<IpNetwork, ConfigError> {
    let trimmed = value.trim();
    if !trimmed.contains('/') {
        return Err(ConfigError::new(
            Some(line),
            format!("Address 必须包含子网掩码前缀（如 /24 或 /32）: {}", trimmed),
        ));
    }
    let mut parts = trimmed.split('/');
    let ip_str = parts.next().unwrap_or("").trim();
    let prefix_str = parts.next().unwrap_or("").trim();
    if parts.next().is_some() {
        return Err(ConfigError::new(
            Some(line),
            format!("Address 格式无效: {}", trimmed),
        ));
    }
    let ip = IpAddr::from_str(ip_str)
        .map_err(|_| ConfigError::new(Some(line), format!("Address IP 无效: {}", ip_str)))?;
    let prefix: u8 = prefix_str
        .parse()
        .map_err(|_| ConfigError::new(Some(line), format!("Address 前缀长度无效: {}", prefix_str)))?;
    IpNetwork::new_truncate(ip, prefix)
        .map_err(|_| ConfigError::new(Some(line), format!("Address 前缀超出范围: {}", trimmed)))
}

/// Parse an Interface Address preserving the exact host IP and prefix length.
pub fn parse_interface_addr_exact(value: &str) -> Option<(IpAddr, u8)> {
    let (ip_str, prefix_str) = value.trim().split_once('/')?;
    let ip = IpAddr::from_str(ip_str.trim()).ok()?;
    let prefix: u8 = prefix_str.trim().parse().ok()?;
    let max_prefix = if ip.is_ipv4() { 32 } else { 128 };
    if prefix > max_prefix {
        return None;
    }
    Some((ip, prefix))
}

pub fn parse_endpoint(value: &str, line: usize) -> Result<ParsedEndpoint, ConfigError> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(ConfigError::new(Some(line), "Endpoint 不能为空"));
    }
    let (host, port_str) = if let Some(rest) = trimmed.strip_prefix('[') {
        let end = rest
            .find(']')
            .ok_or_else(|| ConfigError::new(Some(line), "IPv6 Endpoint 缺少右括号 ']'"))?;
        let host = &rest[..end];
        let after = &rest[end + 1..];
        let port_str = after
            .strip_prefix(':')
            .ok_or_else(|| ConfigError::new(Some(line), "Endpoint 缺少端口"))?;
        (host, port_str)
    } else {
        let (host, port_str) = trimmed
            .rsplit_once(':')
            .ok_or_else(|| ConfigError::new(Some(line), "Endpoint 必须为 host:port 格式"))?;
        if host.contains(':') {
            return Err(ConfigError::new(
                Some(line),
                "IPv6 Endpoint 必须使用 [addr]:port 格式",
            ));
        }
        (host, port_str)
    };

    let host = host.trim();
    if host.is_empty() {
        return Err(ConfigError::new(Some(line), "Endpoint 主机名不能为空"));
    }
    let port: u16 = port_str
        .trim()
        .parse()
        .map_err(|_| ConfigError::new(Some(line), format!("Endpoint 端口无效: {}", port_str)))?;
    if port == 0 {
        return Err(ConfigError::new(Some(line), "Endpoint 端口必须在 1..=65535"));
    }
    Ok(ParsedEndpoint {
        raw: trimmed.to_string(),
        host: host.to_string(),
        port,
    })
}

fn strip_comment(line: &str) -> &str {
    let trimmed = line.trim_start();
    if trimmed.starts_with('#') || trimmed.starts_with(';') {
        return "";
    }
    let bytes = line.as_bytes();
    for i in 1..bytes.len() {
        if (bytes[i] == b'#' || bytes[i] == b';') && bytes[i - 1].is_ascii_whitespace() {
            return &line[..i];
        }
    }
    line
}

#[derive(Default)]
struct InterfaceBuilder {
    private_key: Option<Zeroizing<[u8; 32]>>,
    addresses: Vec<IpNetwork>,
    dns: Vec<IpAddr>,
    mtu: Option<u16>,
    seen_keys: HashSet<String>,
}

#[derive(Default)]
struct PeerBuilder {
    public_key: Option<(Zeroizing<[u8; 32]>, String)>,
    preshared_key: Option<Zeroizing<[u8; 32]>>,
    allowed_ips: Vec<IpNetwork>,
    endpoint: Option<ParsedEndpoint>,
    persistent_keepalive: Option<u16>,
    seen_keys: HashSet<String>,
    start_line: usize,
}

impl PeerBuilder {
    fn build(self) -> Result<ParsedPeer, ConfigError> {
        let (pub_key, pub_b64) = self
            .public_key
            .ok_or_else(|| ConfigError::new(Some(self.start_line), "[Peer] 缺少必填项 PublicKey"))?;
        if self.allowed_ips.is_empty() {
            return Err(ConfigError::new(
                Some(self.start_line),
                "[Peer] 缺少必填项 AllowedIPs",
            ));
        }
        let mut raw_pub = [0u8; 32];
        raw_pub.copy_from_slice(&*pub_key);
        Ok(ParsedPeer {
            public_key: raw_pub,
            public_key_b64: pub_b64,
            preshared_key: self.preshared_key,
            allowed_ips: self.allowed_ips,
            endpoint: self.endpoint,
            persistent_keepalive: self.persistent_keepalive,
        })
    }
}

enum Section {
    None,
    Interface,
    Peer,
}

/// Parse and strictly validate a WireGuard `.conf` document.
/// Does NOT synthesize implicit defaults for missing optional or required fields.
pub fn parse_config(input: &str) -> Result<ParsedConfig, ConfigError> {
    let mut section = Section::None;
    let mut seen_interface = false;
    let mut iface = InterfaceBuilder::default();
    let mut cur_peer: Option<PeerBuilder> = None;
    let mut peers: Vec<ParsedPeer> = Vec::new();
    let mut seen_peer_pubs: HashSet<[u8; 32]> = HashSet::new();

    for (idx, raw_line) in input.lines().enumerate() {
        let line_no = idx + 1;
        // Strip UTF-8 BOM on line 1
        let raw_line = if idx == 0 {
            raw_line.trim_start_matches('\u{feff}')
        } else {
            raw_line
        };
        let line = strip_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }

        if line.starts_with('[') && line.ends_with(']') {
            let name = line[1..line.len() - 1].trim();
            if let Some(pb) = cur_peer.take() {
                let peer = pb.build()?;
                if !seen_peer_pubs.insert(peer.public_key) {
                    return Err(ConfigError::new(
                        Some(line_no),
                        "存在重复的 Peer PublicKey",
                    ));
                }
                peers.push(peer);
            }
            if name.eq_ignore_ascii_case("Interface") {
                if seen_interface {
                    return Err(ConfigError::new(
                        Some(line_no),
                        "配置中只能包含一个 [Interface] 段",
                    ));
                }
                seen_interface = true;
                section = Section::Interface;
            } else if name.eq_ignore_ascii_case("Peer") {
                cur_peer = Some(PeerBuilder {
                    start_line: line_no,
                    ..Default::default()
                });
                section = Section::Peer;
            } else {
                return Err(ConfigError::new(
                    Some(line_no),
                    format!("不支持的配置段: [{}]", name),
                ));
            }
            continue;
        }

        let (key, val) = line
            .split_once('=')
            .ok_or_else(|| ConfigError::new(Some(line_no), "配置项必须为 key = value 格式"))?;
        let key = key.trim();
        let val = val.trim();
        let key_lower = key.to_ascii_lowercase();

        match section {
            Section::None => {
                return Err(ConfigError::new(
                    Some(line_no),
                    "配置项必须位于 [Interface] 或 [Peer] 段内",
                ));
            }
            Section::Interface => {
                if !iface.seen_keys.insert(key_lower.clone()) {
                    return Err(ConfigError::new(
                        Some(line_no),
                        format!("[Interface] 重复配置项: {}", key),
                    ));
                }
                match key_lower.as_str() {
                    "privatekey" => {
                        iface.private_key = Some(decode_key_32(val, Some(line_no), "PrivateKey")?);
                    }
                    "address" => {
                        if val.is_empty() {
                            return Err(ConfigError::new(Some(line_no), "Address 不能为空"));
                        }
                        for part in val.split(',') {
                            iface.addresses.push(parse_interface_address(part, line_no)?);
                        }
                    }
                    "dns" => {
                        if val.is_empty() {
                            return Err(ConfigError::new(Some(line_no), "DNS 不能为空"));
                        }
                        for part in val.split(',') {
                            let ip_str = part.trim();
                            let ip = IpAddr::from_str(ip_str).map_err(|_| {
                                ConfigError::new(
                                    Some(line_no),
                                    format!("DNS IP 地址无效: {}", ip_str),
                                )
                            })?;
                            iface.dns.push(ip);
                        }
                    }
                    "mtu" => {
                        let mtu: u16 = val.parse().map_err(|_| {
                            ConfigError::new(Some(line_no), format!("MTU 数值无效: {}", val))
                        })?;
                        if !(576..=1500).contains(&mtu) {
                            return Err(ConfigError::new(
                                Some(line_no),
                                "MTU 必须在 576..=1500 范围内",
                            ));
                        }
                        iface.mtu = Some(mtu);
                    }
                    _ => {
                        return Err(ConfigError::new(
                            Some(line_no),
                            format!("[Interface] 不支持的配置项: {}", key),
                        ));
                    }
                }
            }
            Section::Peer => {
                let pb = cur_peer.as_mut().unwrap();
                if !pb.seen_keys.insert(key_lower.clone()) {
                    return Err(ConfigError::new(
                        Some(line_no),
                        format!("[Peer] 重复配置项: {}", key),
                    ));
                }
                match key_lower.as_str() {
                    "publickey" => {
                        let decoded = decode_key_32(val, Some(line_no), "PublicKey")?;
                        pb.public_key = Some((decoded, val.to_string()));
                    }
                    "presharedkey" => {
                        pb.preshared_key = Some(decode_key_32(val, Some(line_no), "PresharedKey")?);
                    }
                    "allowedips" => {
                        if val.is_empty() {
                            return Err(ConfigError::new(Some(line_no), "AllowedIPs 不能为空"));
                        }
                        for part in val.split(',') {
                            pb.allowed_ips
                                .push(parse_cidr(part, Some(line_no), "AllowedIPs")?);
                        }
                    }
                    "endpoint" => {
                        pb.endpoint = Some(parse_endpoint(val, line_no)?);
                    }
                    "persistentkeepalive" => {
                        let secs: u16 = val.parse().map_err(|_| {
                            ConfigError::new(
                                Some(line_no),
                                format!("PersistentKeepalive 数值无效: {}", val),
                            )
                        })?;
                        // Strictly honor config: 0 means disabled.
                        pb.persistent_keepalive = if secs == 0 { None } else { Some(secs) };
                    }
                    _ => {
                        return Err(ConfigError::new(
                            Some(line_no),
                            format!("[Peer] 不支持的配置项: {}", key),
                        ));
                    }
                }
            }
        }
    }

    if let Some(pb) = cur_peer.take() {
        let peer = pb.build()?;
        if !seen_peer_pubs.insert(peer.public_key) {
            return Err(ConfigError::new(None, "存在重复的 Peer PublicKey"));
        }
        peers.push(peer);
    }

    if !seen_interface {
        return Err(ConfigError::new(None, "配置缺少 [Interface] 段"));
    }
    let private_key = iface
        .private_key
        .ok_or_else(|| ConfigError::new(None, "[Interface] 缺少必填项 PrivateKey"))?;
    if iface.addresses.is_empty() {
        return Err(ConfigError::new(None, "[Interface] 缺少必填项 Address"));
    }
    if peers.is_empty() {
        return Err(ConfigError::new(None, "配置至少需要一个 [Peer] 段"));
    }

    Ok(ParsedConfig {
        private_key,
        addresses: iface.addresses,
        dns: iface.dns,
        mtu: iface.mtu,
        peers,
    })
}

/// Also extract raw interface address strings (preserving host IP, not network address)
/// so ArkTS can configure VpnConfig.addresses cleanly.
pub fn extract_raw_interface_addresses(input: &str) -> Vec<String> {
    let mut in_iface = false;
    let mut out = Vec::new();
    for (idx, raw_line) in input.lines().enumerate() {
        let raw_line = if idx == 0 {
            raw_line.trim_start_matches('\u{feff}')
        } else {
            raw_line
        };
        let line = strip_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            in_iface = line[1..line.len() - 1].trim().eq_ignore_ascii_case("Interface");
            continue;
        }
        if !in_iface {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            if k.trim().eq_ignore_ascii_case("Address") {
                for part in v.split(',') {
                    let s = part.trim();
                    if parse_interface_addr_exact(s).is_some() {
                        out.push(s.to_string());
                    }
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_conf(extra_peer: &str) -> String {
        let client = generate_keypair();
        let peer = generate_keypair();
        let psk = B64.encode([7u8; 32]);
        format!(
            "# test config\n\
            [Interface]\n\
            PrivateKey = {}\n\
            Address = 10.9.0.3/24\n\
            DNS = 223.5.5.5, 114.114.114.114\n\
            \n\
            [Peer]\n\
            PublicKey = {}\n\
            PresharedKey = {}\n\
            AllowedIPs = 192.168.0.0/16\n\
            Endpoint = example.com:51820\n\
            {}\n",
            client.private_key, peer.public_key, psk, extra_peer
        )
    }

    #[test]
    fn parse_valid_config_with_psk_and_no_implicit_keepalive() {
        let text = sample_conf("");
        let cfg = parse_config(&text).unwrap();
        assert_eq!(cfg.mtu, None);
        assert_eq!(cfg.dns.len(), 2);
        assert_eq!(cfg.peers.len(), 1);
        assert!(cfg.peers[0].preshared_key.is_some());
        assert_eq!(cfg.peers[0].persistent_keepalive, None);
        assert_eq!(cfg.peers[0].endpoint.as_ref().unwrap().port, 51820);

        let raw_addrs = extract_raw_interface_addresses(&text);
        assert_eq!(raw_addrs, vec!["10.9.0.3/24"]);
    }

    #[test]
    fn persistent_keepalive_zero_is_disabled() {
        let text = sample_conf("PersistentKeepalive = 0");
        let cfg = parse_config(&text).unwrap();
        assert_eq!(cfg.peers[0].persistent_keepalive, None);

        let text2 = sample_conf("PersistentKeepalive = 25");
        let cfg2 = parse_config(&text2).unwrap();
        assert_eq!(cfg2.peers[0].persistent_keepalive, Some(25));
    }

    #[test]
    fn rejects_missing_required_fields_explicitly() {
        let k = generate_keypair();
        assert!(parse_config("[Peer]\nPublicKey = x\n").is_err());
        assert!(parse_config(&format!(
            "[Interface]\nPrivateKey = {}\n[Peer]\nPublicKey = {}\nAllowedIPs = 0.0.0.0/0\n",
            k.private_key, k.public_key
        ))
        .is_err());
        assert!(parse_config(&format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.0.0.2/24\n",
            k.private_key
        ))
        .is_err());
    }

    #[test]
    fn rejects_invalid_base64_and_endpoints_and_mtu() {
        let k = generate_keypair();
        let bad_mtu = format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.0.0.2/24\nMTU = 2000\n[Peer]\nPublicKey = {}\nAllowedIPs = 0.0.0.0/0\n",
            k.private_key, k.public_key
        );
        assert!(parse_config(&bad_mtu).is_err());

        let bad_ep = format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.0.0.2/24\n[Peer]\nPublicKey = {}\nAllowedIPs = 0.0.0.0/0\nEndpoint = 1.2.3.4:0\n",
            k.private_key, k.public_key
        );
        assert!(parse_config(&bad_ep).is_err());

        let v6_ep = format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.0.0.2/24\n[Peer]\nPublicKey = {}\nAllowedIPs = 0.0.0.0/0\nEndpoint = [2001:db8::1]:51820\n",
            k.private_key, k.public_key
        );
        let parsed = parse_config(&v6_ep).unwrap();
        assert_eq!(parsed.peers[0].endpoint.as_ref().unwrap().host, "2001:db8::1");
    }

    #[test]
    fn summary_excludes_secrets() {
        let text = sample_conf("PersistentKeepalive = 15");
        let cfg = parse_config(&text).unwrap();
        let summary_json = serde_json::to_string(&cfg.to_summary()).unwrap();
        assert!(!summary_json.contains("privateKey"));
        assert!(!summary_json.contains("presharedKey\""));
        assert!(summary_json.contains("hasPresharedKey"));
    }

    #[test]
    fn multi_peer_config_supported() {
        let c = generate_keypair();
        let p1 = generate_keypair();
        let p2 = generate_keypair();
        let text = format!(
            "[Interface]\nPrivateKey = {}\nAddress = 10.9.0.2/24\n\
            [Peer]\nPublicKey = {}\nAllowedIPs = 192.168.0.0/16\nEndpoint = 1.1.1.1:51820\n\
            [Peer]\nPublicKey = {}\nAllowedIPs = 10.20.0.0/16\nEndpoint = 2.2.2.2:51820\n",
            c.private_key, p1.public_key, p2.public_key
        );
        let cfg = parse_config(&text).unwrap();
        assert_eq!(cfg.peers.len(), 2);
    }

    #[test]
    fn keypair_derives_matching_public_key() {
        let kp = generate_keypair();
        let derived = derive_public_key_b64(&kp.private_key).unwrap();
        assert_eq!(derived, kp.public_key);
    }
}

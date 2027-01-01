use serde::{Deserialize, Serialize};
use zeroize::Zeroize;

/// User-supplied EasyTier profile payload (encrypted at rest via HUKS).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EasyTierProfileInput {
    #[serde(default)]
    pub network_name: String,
    #[serde(default)]
    pub network_secret: String,
    #[serde(default)]
    pub peer_urls: Vec<String>,
    /// Empty or `dhcp: true` enables DHCP IPv4 assignment.
    #[serde(default)]
    pub virtual_ipv4: String,
    #[serde(default = "default_prefix_len")]
    pub network_length: u8,
    #[serde(default = "default_true")]
    pub dhcp: bool,
    #[serde(default)]
    pub hostname: String,
    /// Optional remote subnet routes (proxy CIDRs) to advertise or access.
    #[serde(default)]
    pub proxy_cidrs: Vec<String>,
    /// Optional manual routes to install into local TUN.
    #[serde(default)]
    pub routes: Vec<String>,
    #[serde(default)]
    pub enable_encryption: Option<bool>,
    #[serde(default)]
    pub latency_first: Option<bool>,
    #[serde(default)]
    pub mtu: Option<u16>,
    #[serde(default)]
    pub physical_net_id: i32,
}

impl Drop for EasyTierProfileInput {
    fn drop(&mut self) {
        self.network_secret.zeroize();
    }
}

fn default_prefix_len() -> u8 {
    24
}

fn default_true() -> bool {
    true
}

/// Safe, secret-free summary stored in `profiles.json`.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct EasyTierSummary {
    pub network_name: String,
    pub has_secret: bool,
    pub dhcp: bool,
    pub virtual_ipv4: String,
    pub network_length: u8,
    pub peer_urls: Vec<String>,
    pub peer_count: usize,
    pub hostname: String,
    pub proxy_cidrs: Vec<String>,
    pub routes: Vec<String>,
    pub mtu: u16,
}

/// Mesh peer info exposed in `UnifiedStats`.
#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MeshPeerInfo {
    pub peer_id: u64,
    pub hostname: String,
    pub virtual_ip: String,
    pub latency_ms: i64,
    /// `"p2p"` for direct connections, `"relay"` for multi-hop/relayed routes.
    pub conn_type: String,
    pub tunnel_proto: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub proxy_cidrs: Vec<String>,
    pub is_public_server: bool,
}

/// Parse either JSON (`EasyTierProfileInput`) or raw EasyTier TOML into a safe summary + normalized TOML.
pub fn parse_easytier_input(raw: &str) -> Result<(EasyTierSummary, String), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("EasyTier 配置内容为空".to_string());
    }

    if trimmed.starts_with('{') {
        let input: EasyTierProfileInput =
            serde_json::from_str(trimmed).map_err(|e| format!("EasyTier JSON 配置无效: {e}"))?;
        let summary = summarize_input(&input)?;
        let toml = build_toml_from_input(&input)?;
        return Ok((summary, toml));
    }

    // Minimal TOML summary extraction for imported `.toml` configs
    let summary = parse_toml_summary(trimmed)?;
    Ok((summary, trimmed.to_string()))
}

pub fn summarize_input(input: &EasyTierProfileInput) -> Result<EasyTierSummary, String> {
    let network_name = input.network_name.trim().to_string();
    if network_name.is_empty() {
        return Err("请输入 EasyTier 网络名称（network_name）".to_string());
    }

    let peer_urls: Vec<String> = input
        .peer_urls
        .iter()
        .map(|u| u.trim().to_string())
        .filter(|u| !u.is_empty())
        .collect();

    for url in &peer_urls {
        if !url.contains("://") {
            return Err(format!("节点地址缺少协议头（如 tcp:// 或 udp://）: {url}"));
        }
    }

    let ipv4 = input.virtual_ipv4.trim().to_string();
    let dhcp = input.dhcp || ipv4.is_empty();
    let net_len = if input.network_length == 0 || input.network_length > 32 {
        24
    } else {
        input.network_length
    };
    if !dhcp && !is_valid_ipv4(&ipv4) {
        return Err(format!("无效的虚拟 IPv4 地址: {ipv4}"));
    }

    let mtu = input.mtu.unwrap_or(1380).clamp(576, 1500);

    Ok(EasyTierSummary {
        network_name,
        has_secret: !input.network_secret.is_empty(),
        dhcp,
        virtual_ipv4: if dhcp { String::new() } else { ipv4 },
        network_length: net_len,
        peer_count: peer_urls.len(),
        peer_urls,
        hostname: input.hostname.trim().to_string(),
        proxy_cidrs: input
            .proxy_cidrs
            .iter()
            .map(|c| c.trim().to_string())
            .filter(|c| !c.is_empty())
            .collect(),
        routes: input
            .routes
            .iter()
            .map(|r| r.trim().to_string())
            .filter(|r| !r.is_empty())
            .collect(),
        mtu,
    })
}

pub fn build_toml_from_input(input: &EasyTierProfileInput) -> Result<String, String> {
    let summary = summarize_input(input)?;
    let mut lines: Vec<String> = Vec::new();
    if !summary.hostname.is_empty() {
        lines.push(format!("hostname = \"{}\"", escape_toml(&summary.hostname)));
    }
    if summary.dhcp {
        lines.push("dhcp = true".to_string());
    } else {
        lines.push(format!(
            "ipv4 = \"{}/{}\"",
            summary.virtual_ipv4, summary.network_length
        ));
    }
    lines.push("listeners = []".to_string());
    lines.push(String::new());
    lines.push("[network_identity]".to_string());
    lines.push(format!(
        "network_name = \"{}\"",
        escape_toml(&summary.network_name)
    ));
    if !input.network_secret.is_empty() {
        lines.push(format!(
            "network_secret = \"{}\"",
            escape_toml(&input.network_secret)
        ));
    }
    for url in &summary.peer_urls {
        lines.push(String::new());
        lines.push("[[peer]]".to_string());
        lines.push(format!("uri = \"{}\"", escape_toml(url)));
    }
    for cidr in &summary.proxy_cidrs {
        lines.push(String::new());
        lines.push("[[proxy_network]]".to_string());
        lines.push(format!("cidr = \"{}\"", escape_toml(cidr)));
    }
    lines.push(String::new());
    lines.push("[flags]".to_string());
    lines.push(format!("mtu = {}", summary.mtu));
    if let Some(enc) = input.enable_encryption {
        lines.push(format!("enable_encryption = {enc}"));
    }
    if let Some(lf) = input.latency_first {
        lines.push(format!("latency_first = {lf}"));
    }
    if !summary.routes.is_empty() {
        let arr: Vec<String> = summary
            .routes
            .iter()
            .map(|r| format!("\"{}\"", escape_toml(r)))
            .collect();
        lines.push(format!("manual_routes = [{}]", arr.join(", ")));
    }
    Ok(lines.join("\n") + "\n")
}

fn parse_toml_summary(toml_text: &str) -> Result<EasyTierSummary, String> {
    let mut summary = EasyTierSummary {
        dhcp: true,
        network_length: 24,
        mtu: 1380,
        ..Default::default()
    };
    let mut section = String::new();
    for raw_line in toml_text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            section = line.trim_matches(|c| c == '[' || c == ']').trim().to_ascii_lowercase();
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        let key = k.trim().to_ascii_lowercase();
        let val = v.trim().trim_matches('"').trim_matches('\'');
        match (section.as_str(), key.as_str()) {
            ("network_identity", "network_name") => summary.network_name = val.to_string(),
            ("network_identity", "network_secret") => summary.has_secret = !val.is_empty(),
            ("", "hostname") => summary.hostname = val.to_string(),
            ("", "dhcp") => summary.dhcp = val.eq_ignore_ascii_case("true"),
            ("", "ipv4") => {
                if let Some((ip, len)) = val.split_once('/') {
                    summary.virtual_ipv4 = ip.trim().to_string();
                    summary.network_length = len.trim().parse::<u8>().unwrap_or(24);
                } else {
                    summary.virtual_ipv4 = val.to_string();
                }
                summary.dhcp = false;
            }
            ("peer", "uri") if !val.is_empty() => summary.peer_urls.push(val.to_string()),
            ("proxy_network", "cidr") if !val.is_empty() => summary.proxy_cidrs.push(val.to_string()),
            ("flags", "mtu") => {
                if let Ok(m) = val.parse::<u16>() {
                    summary.mtu = m.clamp(576, 1500);
                }
            }
            _ => {}
        }
    }
    if summary.network_name.is_empty() {
        return Err("TOML 配置中缺少 [network_identity] network_name".to_string());
    }
    summary.peer_count = summary.peer_urls.len();
    Ok(summary)
}

fn escape_toml(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"")
}

fn is_valid_ipv4(ip: &str) -> bool {
    let parts: Vec<&str> = ip.split('.').collect();
    if parts.len() != 4 {
        return false;
    }
    parts.iter().all(|p| !p.is_empty() && p.parse::<u8>().is_ok())
}

/// Convert raw peer fields into unified `MeshPeerInfo` (also unit-testable on host).
pub fn classify_conn_type(cost: i32, has_direct_conn: bool) -> String {
    if has_direct_conn || cost <= 1 {
        "p2p".to_string()
    } else {
        "relay".to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_toml_and_redacts_secret_in_summary() {
        let json = r#"{
            "networkName": "home-nas",
            "networkSecret": "super-secret-value",
            "peerUrls": ["tcp://public.example.com:11010"],
            "dhcp": true,
            "hostname": "harmony-mate",
            "proxyCidrs": ["192.168.10.0/24"]
        }"#;
        let (summary, toml) = parse_easytier_input(json).expect("valid easytier json");
        assert_eq!(summary.network_name, "home-nas");
        assert!(summary.has_secret);
        assert!(summary.dhcp);
        assert_eq!(summary.peer_count, 1);
        assert_eq!(summary.mtu, 1380);
        let summary_json = serde_json::to_string(&summary).unwrap();
        assert!(!summary_json.contains("super-secret-value"));
        assert!(toml.contains("network_name = \"home-nas\""));
        assert!(toml.contains("network_secret = \"super-secret-value\""));
        assert!(toml.contains("[[peer]]"));
    }

    #[test]
    fn parses_raw_toml_profile() {
        let toml = r#"
hostname = "office-pc"
ipv4 = "10.144.144.5/24"

[network_identity]
network_name = "corp-mesh"
network_secret = "s3cr3t"

[[peer]]
uri = "udp://relay.example.com:11010"
"#;
        let (summary, _) = parse_easytier_input(toml).expect("valid toml");
        assert_eq!(summary.network_name, "corp-mesh");
        assert!(summary.has_secret);
        assert!(!summary.dhcp);
        assert_eq!(summary.virtual_ipv4, "10.144.144.5");
        assert_eq!(summary.network_length, 24);
        assert_eq!(summary.peer_count, 1);
    }

    #[test]
    fn rejects_invalid_peer_url_and_ipv4() {
        let bad_url = r#"{"networkName":"a","peerUrls":["public.example.com:11010"]}"#;
        assert!(parse_easytier_input(bad_url).is_err());

        let bad_ip = r#"{"networkName":"a","dhcp":false,"virtualIpv4":"999.1.1.1"}"#;
        assert!(parse_easytier_input(bad_ip).is_err());
    }

    #[test]
    fn classifies_p2p_vs_relay() {
        assert_eq!(classify_conn_type(1, false), "p2p");
        assert_eq!(classify_conn_type(2, true), "p2p");
        assert_eq!(classify_conn_type(2, false), "relay");
    }
}

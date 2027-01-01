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

/// Sanitize a peer URI so only `scheme://host[:port]` is retained in plaintext summaries.
/// Strips any embedded userinfo (`user:pass@`), path, query (`?token=...`), and fragment (`#...`).
pub fn sanitize_peer_uri(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let Some((scheme, rest)) = trimmed.split_once("://") else {
        return Err("节点地址缺少协议头（如 tcp:// 或 udp://）".to_string());
    };
    let scheme_lc = scheme.trim().to_ascii_lowercase();
    if scheme_lc.is_empty()
        || !scheme_lc
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '-' || c == '.')
    {
        return Err("节点地址协议头无效".to_string());
    }

    // Strip path, query, and fragment first.
    let authority_end = rest
        .find(|c| c == '/' || c == '?' || c == '#')
        .unwrap_or(rest.len());
    let authority = &rest[..authority_end];

    // Strip userinfo (everything up to and including the last '@').
    let host_port = match authority.rsplit_once('@') {
        Some((_, hp)) => hp,
        None => authority,
    }
    .trim();

    if host_port.is_empty() {
        return Err("节点地址缺少主机名".to_string());
    }

    // Validate host[:port], supporting bracketed IPv6 literals like `[::1]:11010`.
    let clean_host_port = if let Some(after_open) = host_port.strip_prefix('[') {
        let Some((v6_host, after_close)) = after_open.split_once(']') else {
            return Err("节点 IPv6 地址格式无效".to_string());
        };
        if v6_host.trim().is_empty() {
            return Err("节点 IPv6 地址为空".to_string());
        }
        if after_close.is_empty() {
            format!("[{}]", v6_host.trim())
        } else if let Some(port_str) = after_close.strip_prefix(':') {
            let port: u16 = port_str
                .parse()
                .map_err(|_| "节点端口无效".to_string())?;
            format!("[{}]:{}", v6_host.trim(), port)
        } else {
            return Err("节点地址格式无效".to_string());
        }
    } else if let Some((host, port_str)) = host_port.rsplit_once(':') {
        if host.trim().is_empty() {
            return Err("节点地址缺少主机名".to_string());
        }
        let port: u16 = port_str
            .parse()
            .map_err(|_| "节点端口无效".to_string())?;
        format!("{}:{}", host.trim(), port)
    } else {
        host_port.to_string()
    };

    Ok(format!("{scheme_lc}://{clean_host_port}"))
}

/// Convert a byte offset inside `text` to 1-based `(line, column)`.
fn byte_offset_to_line_col(text: &str, offset: usize) -> (usize, usize) {
    let clamped = offset.min(text.len());
    let prefix = &text[..clamped];
    let mut line = 1usize;
    let mut col = 1usize;
    for ch in prefix.chars() {
        if ch == '\n' {
            line += 1;
            col = 1;
        } else if ch != '\r' {
            col += 1;
        }
    }
    (line, col)
}

/// Format a TOML syntax error strictly with line/column only (never echoing source lines).
pub fn format_toml_error(raw: &str, byte_offset: Option<usize>) -> String {
    match byte_offset {
        Some(pos) => {
            let (line, col) = byte_offset_to_line_col(raw, pos);
            format!("TOML 语法错误（第 {line} 行第 {col} 列）")
        }
        None => "TOML 语法错误".to_string(),
    }
}

/// Strictly parse full TOML text without leaking any source lines or secret values.
pub fn validate_toml_strict(toml_text: &str) -> Result<toml::Table, String> {
    toml::from_str::<toml::Table>(toml_text)
        .map_err(|e| format_toml_error(toml_text, e.span().map(|s| s.start)))
}

/// Parse either JSON (`EasyTierProfileInput`) or raw EasyTier TOML into a safe summary + normalized TOML.
pub fn parse_easytier_input(raw: &str) -> Result<(EasyTierSummary, String), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("EasyTier 配置内容为空".to_string());
    }

    if trimmed.starts_with('{') {
        let input: EasyTierProfileInput = serde_json::from_str(trimmed).map_err(|e| {
            format!(
                "EasyTier JSON 配置无效（第 {} 行第 {} 列）",
                e.line(),
                e.column()
            )
        })?;
        let summary = summarize_input(&input)?;
        let toml = build_toml_from_input(&input)?;
        return Ok((summary, toml));
    }

    // Strictly parse & validate full TOML before extracting secret-free summary.
    let summary = parse_toml_summary(trimmed)?;
    Ok((summary, trimmed.to_string()))
}

pub fn summarize_input(input: &EasyTierProfileInput) -> Result<EasyTierSummary, String> {
    let network_name = input.network_name.trim().to_string();
    if network_name.is_empty() {
        return Err("请输入 EasyTier 网络名称（network_name）".to_string());
    }

    let raw_peer_urls: Vec<String> = input
        .peer_urls
        .iter()
        .map(|u| u.trim().to_string())
        .filter(|u| !u.is_empty())
        .collect();

    let mut sanitized_peer_urls: Vec<String> = Vec::with_capacity(raw_peer_urls.len());
    for url in &raw_peer_urls {
        sanitized_peer_urls.push(sanitize_peer_uri(url)?);
    }

    let ipv4 = input.virtual_ipv4.trim().to_string();
    let dhcp = input.dhcp || ipv4.is_empty();
    let net_len = if input.network_length == 0 || input.network_length > 32 {
        24
    } else {
        input.network_length
    };
    if !dhcp && !is_valid_ipv4(&ipv4) {
        return Err("无效的虚拟 IPv4 地址".to_string());
    }

    let mtu = input.mtu.unwrap_or(1380).clamp(576, 1500);

    Ok(EasyTierSummary {
        network_name,
        has_secret: !input.network_secret.is_empty(),
        dhcp,
        virtual_ipv4: if dhcp { String::new() } else { ipv4 },
        network_length: net_len,
        peer_count: sanitized_peer_urls.len(),
        peer_urls: sanitized_peer_urls,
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
    let raw_peer_urls: Vec<String> = input
        .peer_urls
        .iter()
        .map(|u| u.trim().to_string())
        .filter(|u| !u.is_empty())
        .collect();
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
    // Preserve full original peer URIs inside the encrypted TOML only.
    for url in &raw_peer_urls {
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
    let table = validate_toml_strict(toml_text)?;
    let mut summary = EasyTierSummary {
        dhcp: true,
        network_length: 24,
        mtu: 1380,
        ..Default::default()
    };

    if let Some(ni) = table.get("network_identity").and_then(|v| v.as_table()) {
        if let Some(name) = ni.get("network_name").and_then(|v| v.as_str()) {
            summary.network_name = name.trim().to_string();
        }
        if let Some(secret) = ni.get("network_secret") {
            match secret.as_str() {
                Some(s) => summary.has_secret = !s.is_empty(),
                None => return Err("TOML 配置中 network_secret 必须是字符串".to_string()),
            }
        }
    }

    if let Some(hostname) = table.get("hostname").and_then(|v| v.as_str()) {
        summary.hostname = hostname.trim().to_string();
    }
    if let Some(dhcp) = table.get("dhcp").and_then(|v| v.as_bool()) {
        summary.dhcp = dhcp;
    }
    if let Some(ipv4_raw) = table.get("ipv4").and_then(|v| v.as_str()) {
        let trimmed = ipv4_raw.trim();
        if !trimmed.is_empty() {
            let (ip, len) = match trimmed.split_once('/') {
                Some((i, l)) => {
                    let prefix = l
                        .trim()
                        .parse::<u8>()
                        .map_err(|_| "TOML 配置中 ipv4 前缀长度无效".to_string())?;
                    if prefix == 0 || prefix > 32 {
                        return Err("TOML 配置中 ipv4 前缀长度无效".to_string());
                    }
                    (i.trim(), prefix)
                }
                None => (trimmed, 24u8),
            };
            if !is_valid_ipv4(ip) {
                return Err("TOML 配置中 ipv4 地址无效".to_string());
            }
            summary.virtual_ipv4 = ip.to_string();
            summary.network_length = len;
            summary.dhcp = false;
        }
    }

    if let Some(peers) = table.get("peer").and_then(|v| v.as_array()) {
        for peer in peers {
            if let Some(uri) = peer.get("uri").and_then(|v| v.as_str()) {
                let t = uri.trim();
                if !t.is_empty() {
                    summary.peer_urls.push(sanitize_peer_uri(t)?);
                }
            }
        }
    }

    if let Some(proxies) = table.get("proxy_network").and_then(|v| v.as_array()) {
        for p in proxies {
            if let Some(cidr) = p.get("cidr").and_then(|v| v.as_str()) {
                let t = cidr.trim();
                if !t.is_empty() {
                    summary.proxy_cidrs.push(t.to_string());
                }
            }
        }
    }

    if let Some(flags) = table.get("flags").and_then(|v| v.as_table()) {
        if let Some(mtu_val) = flags.get("mtu").and_then(|v| v.as_integer()) {
            let clamped = mtu_val.clamp(576, 1500) as u16;
            summary.mtu = clamped;
        }
        if let Some(routes) = flags.get("manual_routes").and_then(|v| v.as_array()) {
            for r in routes {
                if let Some(rs) = r.as_str() {
                    let t = rs.trim();
                    if !t.is_empty() {
                        summary.routes.push(t.to_string());
                    }
                }
            }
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

    #[test]
    fn sanitizes_peer_uri_userinfo_query_fragment() {
        assert_eq!(
            sanitize_peer_uri("tcp://admin:s3cr3t@relay.example.com:11010/path?token=abc#frag")
                .unwrap(),
            "tcp://relay.example.com:11010"
        );
        assert_eq!(
            sanitize_peer_uri("wss://user:pw@[2001:db8::1]:11011?k=v").unwrap(),
            "wss://[2001:db8::1]:11011"
        );
        assert_eq!(
            sanitize_peer_uri("udp://relay.example.com").unwrap(),
            "udp://relay.example.com"
        );
        assert!(sanitize_peer_uri("user:pass@relay.example.com:11010").is_err());

        let json = r#"{
            "networkName": "home-nas",
            "networkSecret": "sec",
            "peerUrls": ["tcp://alice:pw999@peer.example.com:11010?token=tok888#x"]
        }"#;
        let (summary, toml) = parse_easytier_input(json).expect("valid json");
        assert_eq!(summary.peer_urls, vec!["tcp://peer.example.com:11010"]);
        let summary_json = serde_json::to_string(&summary).unwrap();
        assert!(!summary_json.contains("pw999"));
        assert!(!summary_json.contains("tok888"));
        // Full URI stays preserved inside encrypted TOML payload only.
        assert!(toml.contains("alice:pw999@peer.example.com:11010?token=tok888#x"));

        let raw_toml = r#"
[network_identity]
network_name = "corp"
network_secret = "sec"
[[peer]]
uri = "tcp://bob:hidden@gw.example.com:11010?token=secret_tok"
"#;
        let (toml_summary, _) = parse_easytier_input(raw_toml).expect("valid toml");
        assert_eq!(toml_summary.peer_urls, vec!["tcp://gw.example.com:11010"]);
        let tj = serde_json::to_string(&toml_summary).unwrap();
        assert!(!tj.contains("hidden"));
        assert!(!tj.contains("secret_tok"));
    }

    #[test]
    fn strict_toml_rejects_broken_secret_line_without_leaking_source() {
        let broken = "[network_identity]\nnetwork_name = \"corp\"\nnetwork_secret = \"MY_TOP_SECRET_123\n";
        let err = parse_easytier_input(broken).expect_err("must reject unclosed quote");
        assert!(err.contains("TOML 语法错误"), "unexpected err: {err}");
        assert!(err.contains("第 3 行"), "missing line number: {err}");
        assert!(!err.contains("MY_TOP_SECRET_123"), "leaked secret: {err}");
        assert!(!err.contains("network_secret"), "leaked key name: {err}");
    }

    #[test]
    fn json_syntax_error_does_not_leak_secret_value() {
        let bad_json = "{\"networkName\":\"a\",\"networkSecret\":\"LEAK_ME_999\"";
        let err = parse_easytier_input(bad_json).expect_err("must reject bad json");
        assert!(!err.contains("LEAK_ME_999"), "leaked secret: {err}");
        assert!(err.contains("EasyTier JSON 配置无效"), "unexpected err: {err}");
    }
}

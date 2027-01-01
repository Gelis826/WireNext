use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct OvpnRemote {
    pub host: String,
    pub port: u16,
    pub proto: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct OvpnSummary {
    pub remotes: Vec<OvpnRemote>,
    pub primary_host: String,
    pub primary_port: u16,
    pub primary_proto: String,
    pub has_ca: bool,
    pub has_cert: bool,
    pub has_key: bool,
    pub has_tls_auth: bool,
    pub has_tls_crypt: bool,
    pub has_tls_crypt_v2: bool,
    pub requires_auth: bool,
    pub is_tun: bool,
    pub cipher: String,
    pub auth_digest: String,
    pub compression: String,
    pub tls_min_warning: String,
}

/// Parse and extract a safe, secret-free summary from an `.ovpn` profile.
pub fn parse_ovpn_summary(ovpn_text: &str) -> Result<OvpnSummary, String> {
    let text = ovpn_text.trim();
    if text.is_empty() {
        return Err("OpenVPN 配置内容为空".to_string());
    }

    let mut summary = OvpnSummary {
        primary_proto: "udp".to_string(),
        is_tun: true,
        ..Default::default()
    };

    let mut global_proto: Option<String> = None;
    let mut in_inline_block = false;
    let mut is_client = false;
    let mut has_tls_version_max_legacy = false;
    let mut dev_value = String::new();

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if line.starts_with('<') && line.ends_with('>') {
            let tag = line[1..line.len() - 1].trim().to_ascii_lowercase();
            if tag.starts_with('/') {
                in_inline_block = false;
            } else {
                in_inline_block = true;
                match tag.as_str() {
                    "ca" => summary.has_ca = true,
                    "cert" => summary.has_cert = true,
                    "key" => summary.has_key = true,
                    "tls-auth" => summary.has_tls_auth = true,
                    "tls-crypt" => summary.has_tls_crypt = true,
                    "tls-crypt-v2" => summary.has_tls_crypt_v2 = true,
                    _ => {}
                }
            }
            continue;
        }
        if in_inline_block {
            continue;
        }

        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        let directive = parts[0].to_ascii_lowercase();
        match directive.as_str() {
            "client" => is_client = true,
            "dev" => {
                if parts.len() >= 2 {
                    dev_value = parts[1].to_ascii_lowercase();
                    if dev_value.starts_with("tap") {
                        summary.is_tun = false;
                    } else if dev_value.starts_with("tun") {
                        summary.is_tun = true;
                    }
                }
            }
            "proto" => {
                if parts.len() >= 2 {
                    global_proto = Some(normalize_proto(parts[1]));
                }
            }
            "remote" => {
                if parts.len() >= 2 {
                    let host = parts[1].to_string();
                    let port = parts
                        .get(2)
                        .and_then(|p| p.parse::<u16>().ok())
                        .unwrap_or(1194);
                    let proto = parts
                        .get(3)
                        .map(|p| normalize_proto(p))
                        .unwrap_or_default();
                    summary.remotes.push(OvpnRemote { host, port, proto });
                }
            }
            "auth-user-pass" => summary.requires_auth = true,
            "ca" => summary.has_ca = true,
            "cert" => summary.has_cert = true,
            "key" => summary.has_key = true,
            "tls-auth" => summary.has_tls_auth = true,
            "tls-crypt" => summary.has_tls_crypt = true,
            "tls-crypt-v2" => summary.has_tls_crypt_v2 = true,
            "cipher" | "data-ciphers" => {
                if parts.len() >= 2 && summary.cipher.is_empty() {
                    summary.cipher = parts[1].to_string();
                }
            }
            "auth" => {
                if parts.len() >= 2 {
                    summary.auth_digest = parts[1].to_string();
                }
            }
            "compress" | "comp-lzo" => {
                summary.compression = if parts.len() >= 2 {
                    parts[1].to_string()
                } else {
                    "lzo".to_string()
                };
            }
            "tls-version-max" => {
                if let Some(ver) = parts.get(1) {
                    if *ver == "1.0" || *ver == "1.1" {
                        has_tls_version_max_legacy = true;
                    }
                }
            }
            _ => {}
        }
    }

    if !summary.is_tun {
        return Err(format!(
            "暂不支持二层 TAP 设备（dev {dev_value}），请使用 L3 TUN 模式服务端配置"
        ));
    }

    if summary.remotes.is_empty() {
        return Err("配置中缺少有效的 remote 服务端地址".to_string());
    }

    let fallback_proto = global_proto.unwrap_or_else(|| "udp".to_string());
    for remote in &mut summary.remotes {
        if remote.proto.is_empty() {
            remote.proto = fallback_proto.clone();
        }
    }

    if let Some(first) = summary.remotes.first() {
        summary.primary_host = first.host.clone();
        summary.primary_port = first.port;
        summary.primary_proto = first.proto.clone();
    }

    if !is_client && !summary.has_cert && !summary.requires_auth {
        return Err("配置缺少 client 指令及认证信息，可能不是有效的客户端 .ovpn 文件".to_string());
    }

    if has_tls_version_max_legacy {
        summary.tls_min_warning =
            "检测到 tls-version-max 1.0/1.1：当前引擎基于 rustls，仅支持 TLS 1.2 及以上".to_string();
    }

    Ok(summary)
}

pub fn normalize_proto(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    if lower.starts_with("tcp") {
        "tcp".to_string()
    } else {
        "udp".to_string()
    }
}

/// Map low-level OpenVPN / rustls errors into clear Chinese user-facing messages.
pub fn map_ovpn_error(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("tls 1.0")
        || lower.contains("tls 1.1")
        || lower.contains("tlsv1")
        || lower.contains("tls-version-max")
        || lower.contains("protocol version")
        || lower.contains("legacy tls")
    {
        return "服务端仅支持已废弃的 TLS 1.0/1.1，当前引擎仅支持 TLS 1.2/1.3，请在服务端升级 TLS 版本".to_string();
    }
    if lower.contains("auth_failed") || lower.contains("authentication failed") {
        return "账号或密码认证失败，请核对后重试".to_string();
    }
    if lower.contains("certificate") && (lower.contains("verify") || lower.contains("expired")) {
        return format!("服务端证书校验失败：{raw}");
    }
    raw.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_OVPN: &str = concat!(
        "\nclient\n",
        "dev tun\n",
        "proto tcp-client\n",
        "remote nas.example.com 1194\n",
        "remote backup.example.com 443 udp\n",
        "auth-user-pass\n",
        "cipher AES-256-GCM\n",
        "auth SHA256\n",
        "<ca>\n",
        "-----BEGIN ", "CERTIFICATE-----\n",
        "DUMMYCA\n",
        "-----END ", "CERTIFICATE-----\n",
        "</ca>\n",
        "<tls-crypt>\n",
        "DUMMYKEY\n",
        "</tls-crypt>\n",
    );

    #[test]
    fn parses_inline_ovpn_summary_without_leaking_secrets() {
        let s = parse_ovpn_summary(SAMPLE_OVPN).expect("valid ovpn");
        assert_eq!(s.remotes.len(), 2);
        assert_eq!(s.primary_host, "nas.example.com");
        assert_eq!(s.primary_port, 1194);
        assert_eq!(s.primary_proto, "tcp");
        assert_eq!(s.remotes[1].proto, "udp");
        assert_eq!(s.remotes[1].port, 443);
        assert!(s.has_ca);
        assert!(!s.has_cert);
        assert!(!s.has_key);
        assert!(s.has_tls_crypt);
        assert!(!s.has_tls_auth);
        assert!(s.requires_auth);
        assert!(s.is_tun);
        assert_eq!(s.cipher, "AES-256-GCM");
        assert_eq!(s.auth_digest, "SHA256");
    }

    #[test]
    fn rejects_tap_device() {
        let err = parse_ovpn_summary("client\ndev tap\nremote 1.2.3.4 1194\n").unwrap_err();
        assert!(err.contains("TAP"));
    }

    #[test]
    fn rejects_missing_remote() {
        let err = parse_ovpn_summary("client\ndev tun\n").unwrap_err();
        assert!(err.contains("remote"));
    }

    #[test]
    fn flags_legacy_tls_max_warning() {
        let ovpn = "client\ndev tun\nremote 1.2.3.4 1194\nauth-user-pass\ntls-version-max 1.1\n";
        let s = parse_ovpn_summary(ovpn).expect("parses with warning");
        assert!(s.tls_min_warning.contains("TLS 1.2"));
    }

    #[test]
    fn maps_legacy_tls_and_auth_errors() {
        assert!(map_ovpn_error("TLS 1.0 is not supported").contains("TLS 1.2/1.3"));
        assert!(map_ovpn_error("AUTH_FAILED").contains("认证失败"));
    }
}

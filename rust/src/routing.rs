use ip_network::IpNetwork;
use ip_network_table::IpNetworkTable;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

/// WireGuard Cryptokey Router backed by Longest Prefix Match tables for IPv4 & IPv6.
pub struct CryptokeyRouter {
    table: IpNetworkTable<usize>,
}

impl CryptokeyRouter {
    pub fn new() -> Self {
        Self {
            table: IpNetworkTable::new(),
        }
    }

    pub fn insert(&mut self, cidr: IpNetwork, peer_idx: usize) {
        self.table.insert(cidr, peer_idx);
    }

    pub fn len(&self) -> usize {
        self.table.len().0 + self.table.len().1
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Outbound routing: pick peer owning the destination IP via LPM.
    pub fn lookup_outbound(&self, packet: &[u8]) -> Option<usize> {
        let dst = extract_dst_ip(packet)?;
        self.table.longest_match(dst).map(|(_, &peer_idx)| peer_idx)
    }

    /// Inbound Cryptokey Routing check: source IP must route back to the exact peer
    /// that decrypted the packet.
    pub fn validate_inbound(&self, peer_idx: usize, packet: &[u8]) -> bool {
        let Some(src) = extract_src_ip(packet) else {
            return false;
        };
        match self.table.longest_match(src) {
            Some((_, &matched)) => matched == peer_idx,
            None => false,
        }
    }
}

impl Default for CryptokeyRouter {
    fn default() -> Self {
        Self::new()
    }
}

pub fn extract_src_ip(packet: &[u8]) -> Option<IpAddr> {
    if packet.is_empty() {
        return None;
    }
    match packet[0] >> 4 {
        4 => {
            if packet.len() < 20 {
                return None;
            }
            let ihl = ((packet[0] & 0x0f) as usize) * 4;
            if ihl < 20 || packet.len() < ihl {
                return None;
            }
            Some(IpAddr::V4(Ipv4Addr::new(
                packet[12], packet[13], packet[14], packet[15],
            )))
        }
        6 => {
            if packet.len() < 40 {
                return None;
            }
            let mut bytes = [0u8; 16];
            bytes.copy_from_slice(&packet[8..24]);
            Some(IpAddr::V6(Ipv6Addr::from(bytes)))
        }
        _ => None,
    }
}

pub fn extract_dst_ip(packet: &[u8]) -> Option<IpAddr> {
    if packet.is_empty() {
        return None;
    }
    match packet[0] >> 4 {
        4 => {
            if packet.len() < 20 {
                return None;
            }
            let ihl = ((packet[0] & 0x0f) as usize) * 4;
            if ihl < 20 || packet.len() < ihl {
                return None;
            }
            Some(IpAddr::V4(Ipv4Addr::new(
                packet[16], packet[17], packet[18], packet[19],
            )))
        }
        6 => {
            if packet.len() < 40 {
                return None;
            }
            let mut bytes = [0u8; 16];
            bytes.copy_from_slice(&packet[24..40]);
            Some(IpAddr::V6(Ipv6Addr::from(bytes)))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::str::FromStr;

    fn make_ipv4(src: [u8; 4], dst: [u8; 4]) -> Vec<u8> {
        let mut p = vec![0u8; 20];
        p[0] = 0x45; // IPv4, IHL=5 (20 bytes)
        p[2] = 0;
        p[3] = 20;
        p[12..16].copy_from_slice(&src);
        p[16..20].copy_from_slice(&dst);
        p
    }

    fn make_ipv6(src: Ipv6Addr, dst: Ipv6Addr) -> Vec<u8> {
        let mut p = vec![0u8; 40];
        p[0] = 0x60; // IPv6
        p[8..24].copy_from_slice(&src.octets());
        p[24..40].copy_from_slice(&dst.octets());
        p
    }

    #[test]
    fn lpm_prefers_more_specific_prefix() {
        let mut router = CryptokeyRouter::new();
        router.insert(IpNetwork::from_str("0.0.0.0/0").unwrap(), 0);
        router.insert(IpNetwork::from_str("192.168.0.0/16").unwrap(), 1);
        router.insert(IpNetwork::from_str("192.168.10.0/24").unwrap(), 2);

        assert_eq!(
            router.lookup_outbound(&make_ipv4([10, 9, 0, 3], [8, 8, 8, 8])),
            Some(0)
        );
        assert_eq!(
            router.lookup_outbound(&make_ipv4([10, 9, 0, 3], [192, 168, 1, 5])),
            Some(1)
        );
        assert_eq!(
            router.lookup_outbound(&make_ipv4([10, 9, 0, 3], [192, 168, 10, 42])),
            Some(2)
        );
    }

    #[test]
    fn cryptokey_inbound_validation_blocks_spoofed_source() {
        let mut router = CryptokeyRouter::new();
        router.insert(IpNetwork::from_str("192.168.0.0/16").unwrap(), 0);
        router.insert(IpNetwork::from_str("10.20.0.0/16").unwrap(), 1);

        let valid_from_0 = make_ipv4([192, 168, 5, 10], [10, 9, 0, 3]);
        let spoofed_from_0 = make_ipv4([10, 20, 1, 1], [10, 9, 0, 3]);
        let unknown_src = make_ipv4([8, 8, 8, 8], [10, 9, 0, 3]);

        assert!(router.validate_inbound(0, &valid_from_0));
        assert!(!router.validate_inbound(1, &valid_from_0));
        assert!(!router.validate_inbound(0, &spoofed_from_0));
        assert!(!router.validate_inbound(0, &unknown_src));
    }

    #[test]
    fn ipv6_routing_and_validation() {
        let mut router = CryptokeyRouter::new();
        router.insert(IpNetwork::from_str("fd00::/8").unwrap(), 0);
        let pkt = make_ipv6(
            Ipv6Addr::from_str("fd00::1").unwrap(),
            Ipv6Addr::from_str("fd00::2").unwrap(),
        );
        assert_eq!(router.lookup_outbound(&pkt), Some(0));
        assert!(router.validate_inbound(0, &pkt));
        assert!(!router.validate_inbound(1, &pkt));
    }

    #[test]
    fn malformed_packets_rejected_safely() {
        let mut router = CryptokeyRouter::new();
        router.insert(IpNetwork::from_str("0.0.0.0/0").unwrap(), 0);
        assert_eq!(router.lookup_outbound(&[]), None);
        assert_eq!(router.lookup_outbound(&[0x45, 0, 0]), None);
        assert_eq!(router.lookup_outbound(&[0x60, 0, 0, 0]), None);
        assert!(!router.validate_inbound(0, &[0x35; 20]));
    }
}

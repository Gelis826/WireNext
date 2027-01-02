use crate::config::{parse_config, ParsedConfig};
use crate::routing::CryptokeyRouter;
use crate::{wg_debug, wg_error, wg_info, wg_warn};
use boringtun::noise::errors::WireGuardError;
use boringtun::noise::{Packet, Tunn, TunnResult};
use boringtun::x25519::{PublicKey as X25519Public, StaticSecret as X25519Secret};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::os::unix::io::RawFd;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use zeroize::Zeroize;

const MAX_PACKET_SIZE: usize = 65535;
const POLL_TIMEOUT_MS: i32 = 250;
const TIMER_INTERVAL: Duration = Duration::from_millis(250);
const HANDSHAKE_TRIGGER_COOLDOWN: Duration = Duration::from_millis(500);
const UDP_BUF_SIZE: libc::c_int = 4 * 1024 * 1024;

#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TunnelState {
    Disconnected = 0,
    Preparing = 1,
    Connecting = 2,
    Connected = 3,
    Reconnecting = 4,
    Stopping = 5,
    Failed = 6,
}

impl TunnelState {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => Self::Preparing,
            2 => Self::Connecting,
            3 => Self::Connected,
            4 => Self::Reconnecting,
            5 => Self::Stopping,
            6 => Self::Failed,
            _ => Self::Disconnected,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Disconnected => "disconnected",
            Self::Preparing => "preparing",
            Self::Connecting => "connecting",
            Self::Connected => "connected",
            Self::Reconnecting => "reconnecting",
            Self::Stopping => "stopping",
            Self::Failed => "failed",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedEndpoint {
    pub peer_index: usize,
    pub ip: String,
    pub port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TunnelStats {
    pub state: i32,
    pub state_name: String,
    pub error_code: i32,
    pub error_message: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub rx_packets: u64,
    pub tx_packets: u64,
    pub rx_drops: u64,
    pub tx_drops: u64,
    pub decrypt_errors: u64,
    pub handshakes: u64,
    /// Unix epoch seconds of latest successful handshake (0 if none yet).
    pub last_handshake_sec: u64,
    /// Unix epoch seconds when state first became Connected (0 if not connected).
    pub connected_at_sec: u64,
    pub uptime_sec: u64,
    pub peer_count: usize,
    pub endpoint_resolved: String,
    pub rtt_ms: i64,
}

struct SharedState {
    state: AtomicI32,
    error_code: AtomicI32,
    error_message: Mutex<String>,
    endpoint_resolved: Mutex<String>,
    rx_bytes: AtomicU64,
    tx_bytes: AtomicU64,
    rx_packets: AtomicU64,
    tx_packets: AtomicU64,
    rx_drops: AtomicU64,
    tx_drops: AtomicU64,
    decrypt_errors: AtomicU64,
    handshakes: AtomicU64,
    last_handshake_sec: AtomicU64,
    connected_at_sec: AtomicU64,
    rtt_ms: AtomicI32,
    stop_flag: AtomicBool,
    pending_cmd: Mutex<Option<WorkerCommand>>,
}

impl SharedState {
    fn new(peer_count: usize) -> Self {
        let _ = peer_count;
        Self {
            state: AtomicI32::new(TunnelState::Preparing as i32),
            error_code: AtomicI32::new(0),
            error_message: Mutex::new(String::new()),
            endpoint_resolved: Mutex::new(String::new()),
            rx_bytes: AtomicU64::new(0),
            tx_bytes: AtomicU64::new(0),
            rx_packets: AtomicU64::new(0),
            tx_packets: AtomicU64::new(0),
            rx_drops: AtomicU64::new(0),
            tx_drops: AtomicU64::new(0),
            decrypt_errors: AtomicU64::new(0),
            handshakes: AtomicU64::new(0),
            last_handshake_sec: AtomicU64::new(0),
            connected_at_sec: AtomicU64::new(0),
            rtt_ms: AtomicI32::new(-1),
            stop_flag: AtomicBool::new(false),
            pending_cmd: Mutex::new(None),
        }
    }

    fn set_state(&self, st: TunnelState) {
        let prev = self.state.swap(st as i32, Ordering::SeqCst);
        if prev != st as i32 {
            wg_info!(
                "state {} -> {}",
                TunnelState::from_i32(prev).as_str(),
                st.as_str()
            );
            if st == TunnelState::Connected {
                let now = now_epoch_sec();
                let _ = self
                    .connected_at_sec
                    .compare_exchange(0, now, Ordering::SeqCst, Ordering::Relaxed);
            } else if st == TunnelState::Disconnected || st == TunnelState::Failed {
                self.connected_at_sec.store(0, Ordering::SeqCst);
            }
        }
    }

    fn set_error(&self, code: i32, msg: impl Into<String>) {
        self.error_code.store(code, Ordering::SeqCst);
        if let Ok(mut guard) = self.error_message.lock() {
            *guard = msg.into();
        }
    }

    fn snapshot(&self, peer_count: usize) -> TunnelStats {
        let state_val = self.state.load(Ordering::SeqCst);
        let state = TunnelState::from_i32(state_val);
        let connected_at = self.connected_at_sec.load(Ordering::SeqCst);
        let now = now_epoch_sec();
        let uptime = if connected_at > 0 && now >= connected_at {
            now - connected_at
        } else {
            0
        };
        let err_msg = self
            .error_message
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let ep = self
            .endpoint_resolved
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        TunnelStats {
            state: state_val,
            state_name: state.as_str().to_string(),
            error_code: self.error_code.load(Ordering::SeqCst),
            error_message: err_msg,
            rx_bytes: self.rx_bytes.load(Ordering::Relaxed),
            tx_bytes: self.tx_bytes.load(Ordering::Relaxed),
            rx_packets: self.rx_packets.load(Ordering::Relaxed),
            tx_packets: self.tx_packets.load(Ordering::Relaxed),
            rx_drops: self.rx_drops.load(Ordering::Relaxed),
            tx_drops: self.tx_drops.load(Ordering::Relaxed),
            decrypt_errors: self.decrypt_errors.load(Ordering::Relaxed),
            handshakes: self.handshakes.load(Ordering::Relaxed),
            last_handshake_sec: self.last_handshake_sec.load(Ordering::Relaxed),
            connected_at_sec: connected_at,
            uptime_sec: uptime,
            peer_count,
            endpoint_resolved: ep,
            rtt_ms: self.rtt_ms.load(Ordering::Relaxed) as i64,
        }
    }
}

struct PeerRuntime {
    tunn: Box<Tunn>,
    endpoint: Option<SocketAddr>,
    last_handshake_seen: Option<Duration>,
    last_handshake_trigger: Option<Instant>,
    connected_ever: bool,
    handshake_requested: bool,
    awaiting_recovery: bool,
    hs_baseline: Option<Duration>,
}

#[derive(Default)]
struct UdpSockets {
    v4: Option<RawFd>,
    v6: Option<RawFd>,
}

impl UdpSockets {
    fn fds(&self) -> Vec<RawFd> {
        let mut v = Vec::with_capacity(2);
        if let Some(fd) = self.v4 {
            v.push(fd);
        }
        if let Some(fd) = self.v6 {
            v.push(fd);
        }
        v
    }

    fn close_all(&mut self) {
        if let Some(fd) = self.v4.take() {
            unsafe { libc::close(fd) };
        }
        if let Some(fd) = self.v6.take() {
            unsafe { libc::close(fd) };
        }
    }

    fn fd_for(&self, addr: &SocketAddr) -> Option<RawFd> {
        match addr {
            SocketAddr::V4(_) => self.v4,
            SocketAddr::V6(_) => self.v6,
        }
    }
}

impl Drop for UdpSockets {
    fn drop(&mut self) {
        self.close_all();
    }
}

struct NetworkUpdatePayload {
    sockets: UdpSockets,
    endpoints: Vec<Option<SocketAddr>>,
    endpoint_label: String,
}

enum WorkerCommand {
    SwapNetwork(NetworkUpdatePayload),
    TriggerHandshake,
}

struct PreparedContext {
    peers: Vec<PeerRuntime>,
    router: CryptokeyRouter,
    sockets: UdpSockets,
}

pub struct TunnelEngine {
    shared: Arc<SharedState>,
    peer_count: usize,
    prepared: Option<PreparedContext>,
    event_fd: RawFd,
    worker: Option<JoinHandle<()>>,
    pending_update: Option<NetworkUpdatePayload>,
}

impl TunnelEngine {
    pub fn prepare(
        conf_text: &str,
        resolved_endpoints: &[ResolvedEndpoint],
    ) -> Result<(Self, Vec<RawFd>), String> {
        let config = parse_config(conf_text).map_err(|e| e.to_string())?;
        let peer_count = config.peers.len();
        let endpoints = map_endpoints(&config, resolved_endpoints)?;

        let mut need_v4 = false;
        let mut need_v6 = false;
        let mut first_ep_label = String::new();
        for ep in endpoints.iter().flatten() {
            if first_ep_label.is_empty() {
                first_ep_label = ep.to_string();
            }
            match ep {
                SocketAddr::V4(_) => need_v4 = true,
                SocketAddr::V6(_) => need_v6 = true,
            }
        }
        // Always open at least an IPv4 socket if no IPv6 endpoint is set (supports roaming/later resolve)
        if !need_v4 && !need_v6 {
            need_v4 = true;
        }

        let mut sockets = UdpSockets::default();
        if need_v4 {
            sockets.v4 = Some(open_udp_socket(false)?);
        }
        if need_v6 {
            sockets.v6 = Some(open_udp_socket(true)?);
        }
        let udp_fds = sockets.fds();

        let mut router = CryptokeyRouter::new();
        let mut peers = Vec::with_capacity(peer_count);

        for (idx, p) in config.peers.iter().enumerate() {
            let mut priv_bytes = *config.private_key;
            let secret = X25519Secret::from(priv_bytes);
            priv_bytes.zeroize();

            let peer_pub = X25519Public::from(p.public_key);
            let psk_opt = p.preshared_key.as_ref().map(|z| **z);
            let tunn_index = ((idx as u32) + 1) << 2;

            let tunn = Tunn::new(
                secret,
                peer_pub,
                psk_opt,
                p.persistent_keepalive,
                tunn_index,
                None,
            );

            for cidr in &p.allowed_ips {
                router.insert(*cidr, idx);
            }

            peers.push(PeerRuntime {
                tunn: Box::new(tunn),
                endpoint: endpoints[idx],
                last_handshake_seen: None,
                last_handshake_trigger: None,
                connected_ever: false,
                handshake_requested: false,
                awaiting_recovery: false,
                hs_baseline: None,
            });
        }

        let shared = Arc::new(SharedState::new(peer_count));
        if let Ok(mut guard) = shared.endpoint_resolved.lock() {
            *guard = first_ep_label;
        }
        shared.set_state(TunnelState::Preparing);
        wg_info!(
            "prepared tunnel: peers={}, routes={}, udpFds={:?}",
            peer_count,
            router.len(),
            udp_fds
        );

        let engine = Self {
            shared,
            peer_count,
            prepared: Some(PreparedContext {
                peers,
                router,
                sockets,
            }),
            event_fd: -1,
            worker: None,
            pending_update: None,
        };
        Ok((engine, udp_fds))
    }

    /// Borrow `tun_fd` (Rust NEVER closes it) and spawn the single-threaded poll event loop.
    pub fn start(&mut self, tun_fd: RawFd) -> Result<(), String> {
        if tun_fd < 0 {
            self.shared.set_state(TunnelState::Failed);
            self.shared.set_error(-22, "无效的 TUN 文件描述符");
            return Err("无效的 TUN 文件描述符".to_string());
        }
        let ctx = self
            .prepared
            .take()
            .ok_or_else(|| "隧道已启动或未处于准备状态".to_string())?;

        // Ensure tun_fd is non-blocking (best-effort)
        unsafe {
            let flags = libc::fcntl(tun_fd, libc::F_GETFL, 0);
            if flags >= 0 {
                libc::fcntl(tun_fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
            }
        }

        let event_fd = unsafe { libc::eventfd(0, libc::EFD_NONBLOCK | libc::EFD_CLOEXEC) };
        if event_fd < 0 {
            let err = std::io::Error::last_os_error();
            self.shared.set_state(TunnelState::Failed);
            self.shared.set_error(err.raw_os_error().unwrap_or(-1), err.to_string());
            return Err(format!("创建 eventfd 失败: {}", err));
        }
        self.event_fd = event_fd;
        self.shared.stop_flag.store(false, Ordering::SeqCst);
        self.shared.set_state(TunnelState::Connecting);

        let shared = Arc::clone(&self.shared);
        let worker = thread::Builder::new()
            .name("wglink-poll".to_string())
            .spawn(move || {
                run_poll_loop(tun_fd, event_fd, ctx, shared);
            })
            .map_err(|e| {
                unsafe { libc::close(event_fd) };
                self.event_fd = -1;
                self.shared.set_state(TunnelState::Failed);
                self.shared.set_error(-1, format!("启动事件循环线程失败: {}", e));
                format!("启动事件循环线程失败: {}", e)
            })?;

        self.worker = Some(worker);
        Ok(())
    }

    /// Stage fresh UDP socket(s) and endpoints for two-phase network switching.
    pub fn prepare_network_update(
        &mut self,
        resolved_endpoints: &[ResolvedEndpoint],
    ) -> Result<Vec<RawFd>, String> {
        if self.worker.is_none() {
            return Err("隧道尚未启动".to_string());
        }
        // Clean any stale staged update first
        self.pending_update.take();

        let mut endpoints: Vec<Option<SocketAddr>> = vec![None; self.peer_count];
        let mut need_v4 = false;
        let mut need_v6 = false;
        let mut label = String::new();

        for ep in resolved_endpoints {
            if ep.peer_index >= self.peer_count {
                return Err(format!("peerIndex 越界: {}", ep.peer_index));
            }
            let ip: IpAddr = ep
                .ip
                .trim()
                .parse()
                .map_err(|_| format!("无效的已解析 IP: {}", ep.ip))?;
            if ep.port == 0 {
                return Err("Endpoint 端口不能为 0".to_string());
            }
            let sa = SocketAddr::new(ip, ep.port);
            if label.is_empty() {
                label = sa.to_string();
            }
            match sa {
                SocketAddr::V4(_) => need_v4 = true,
                SocketAddr::V6(_) => need_v6 = true,
            }
            endpoints[ep.peer_index] = Some(sa);
        }
        if !need_v4 && !need_v6 {
            need_v4 = true;
        }

        let mut sockets = UdpSockets::default();
        if need_v4 {
            sockets.v4 = Some(open_udp_socket(false)?);
        }
        if need_v6 {
            sockets.v6 = Some(open_udp_socket(true)?);
        }
        let fds = sockets.fds();

        self.pending_update = Some(NetworkUpdatePayload {
            sockets,
            endpoints,
            endpoint_label: label,
        });
        self.shared.set_state(TunnelState::Reconnecting);
        wg_info!("prepared network update, new udpFds={:?}", fds);
        Ok(fds)
    }

    pub fn commit_network_update(&mut self) -> Result<(), String> {
        let payload = self
            .pending_update
            .take()
            .ok_or_else(|| "没有待提交的网络切换".to_string())?;
        if let Ok(mut g) = self.shared.pending_cmd.lock() {
            *g = Some(WorkerCommand::SwapNetwork(payload));
        }
        self.wake_worker();
        Ok(())
    }

    pub fn abort_network_update(&mut self) {
        if self.pending_update.take().is_some() {
            wg_warn!("aborted staged network update, rolling back");
            // Restore Connected if a handshake was previously established
            let prev_hs = self.shared.last_handshake_sec.load(Ordering::Relaxed);
            if prev_hs > 0 {
                self.shared.set_state(TunnelState::Connected);
            }
        }
    }

    pub fn trigger_handshake(&mut self) {
        if self.worker.is_none() {
            return;
        }
        self.shared.set_state(TunnelState::Reconnecting);
        if let Ok(mut g) = self.shared.pending_cmd.lock() {
            *g = Some(WorkerCommand::TriggerHandshake);
        }
        self.wake_worker();
    }

    pub fn stats(&self) -> TunnelStats {
        self.shared.snapshot(self.peer_count)
    }

    /// Millisecond stop via eventfd + synchronous thread join.
    /// NEVER closes tun_fd (owned by ArkTS VpnConnection).
    pub fn stop(&mut self) {
        let has_worker = self.worker.is_some();
        if has_worker {
            self.shared.set_state(TunnelState::Stopping);
            self.shared.stop_flag.store(true, Ordering::SeqCst);
            self.wake_worker();
            if let Some(handle) = self.worker.take() {
                let _ = handle.join();
            }
        }
        self.pending_update.take();
        self.prepared.take();
        if self.event_fd >= 0 {
            unsafe { libc::close(self.event_fd) };
            self.event_fd = -1;
        }
        self.shared.set_state(TunnelState::Disconnected);
        wg_info!("tunnel stopped cleanly");
    }

    fn wake_worker(&self) {
        if self.event_fd >= 0 {
            let val: u64 = 1;
            unsafe {
                libc::write(
                    self.event_fd,
                    &val as *const u64 as *const libc::c_void,
                    std::mem::size_of::<u64>(),
                );
            }
        }
    }
}

impl Drop for TunnelEngine {
    fn drop(&mut self) {
        self.stop();
    }
}

fn map_endpoints(
    config: &ParsedConfig,
    resolved: &[ResolvedEndpoint],
) -> Result<Vec<Option<SocketAddr>>, String> {
    let mut out = vec![None; config.peers.len()];
    let mut map: HashMap<usize, SocketAddr> = HashMap::new();
    for ep in resolved {
        if ep.peer_index >= config.peers.len() {
            return Err(format!("peerIndex 越界: {}", ep.peer_index));
        }
        let ip: IpAddr = ep
            .ip
            .trim()
            .parse()
            .map_err(|_| format!("无效的已解析 Endpoint IP: {}", ep.ip))?;
        if ep.port == 0 {
            return Err("Endpoint 端口必须大于 0".to_string());
        }
        map.insert(ep.peer_index, SocketAddr::new(ip, ep.port));
    }

    for (idx, p) in config.peers.iter().enumerate() {
        if let Some(sa) = map.get(&idx) {
            out[idx] = Some(*sa);
        } else if let Some(ref ep) = p.endpoint {
            // If host is already an IP literal, accept directly.
            if let Ok(ip) = ep.host.parse::<IpAddr>() {
                out[idx] = Some(SocketAddr::new(ip, ep.port));
            } else {
                return Err(format!(
                    "Peer {} 的域名 Endpoint 尚未在物理网络解析: {}",
                    idx, ep.host
                ));
            }
        }
    }
    Ok(out)
}

fn open_udp_socket(ipv6: bool) -> Result<RawFd, String> {
    let domain = if ipv6 { libc::AF_INET6 } else { libc::AF_INET };
    let fd = unsafe {
        libc::socket(
            domain,
            libc::SOCK_DGRAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
            libc::IPPROTO_UDP,
        )
    };
    if fd < 0 {
        return Err(format!("创建 UDP socket 失败: {}", std::io::Error::last_os_error()));
    }

    unsafe {
        if libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            &UDP_BUF_SIZE as *const libc::c_int as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        ) != 0
        {
            wg_warn!("SO_RCVBUF failed on fd={}: {}", fd, std::io::Error::last_os_error());
        }
        if libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            &UDP_BUF_SIZE as *const libc::c_int as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        ) != 0
        {
            wg_warn!("SO_SNDBUF failed on fd={}: {}", fd, std::io::Error::last_os_error());
        }

        if ipv6 {
            let one: libc::c_int = 1;
            if libc::setsockopt(
                fd,
                libc::IPPROTO_IPV6,
                libc::IPV6_V6ONLY,
                &one as *const libc::c_int as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            ) != 0
            {
                wg_warn!("IPV6_V6ONLY failed on fd={}: {}", fd, std::io::Error::last_os_error());
            }
            let mut addr: libc::sockaddr_in6 = std::mem::zeroed();
            addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            addr.sin6_port = 0;
            addr.sin6_addr = libc::in6_addr {
                s6_addr: Ipv6Addr::UNSPECIFIED.octets(),
            };
            if libc::bind(
                fd,
                &addr as *const libc::sockaddr_in6 as *const libc::sockaddr,
                std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
            ) < 0
            {
                let err = std::io::Error::last_os_error();
                libc::close(fd);
                return Err(format!("绑定 IPv6 UDP socket 失败: {}", err));
            }
        } else {
            let mut addr: libc::sockaddr_in = std::mem::zeroed();
            addr.sin_family = libc::AF_INET as libc::sa_family_t;
            addr.sin_port = 0;
            addr.sin_addr = libc::in_addr {
                s_addr: u32::from_ne_bytes(Ipv4Addr::UNSPECIFIED.octets()),
            };
            if libc::bind(
                fd,
                &addr as *const libc::sockaddr_in as *const libc::sockaddr,
                std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
            ) < 0
            {
                let err = std::io::Error::last_os_error();
                libc::close(fd);
                return Err(format!("绑定 IPv4 UDP socket 失败: {}", err));
            }
        }
    }
    Ok(fd)
}

fn run_poll_loop(
    tun_fd: RawFd,
    event_fd: RawFd,
    mut ctx: PreparedContext,
    shared: Arc<SharedState>,
) {
    let mut read_buf = vec![0u8; MAX_PACKET_SIZE];
    let mut scratch_buf = vec![0u8; MAX_PACKET_SIZE];

    // Kick off initial WireGuard handshake immediately!
    trigger_all_handshakes(&mut ctx.peers, &ctx.sockets, &mut scratch_buf, &shared, true);
    let mut last_timer = Instant::now();

    while !shared.stop_flag.load(Ordering::SeqCst) {
        let mut fds: Vec<libc::pollfd> = Vec::with_capacity(4);
        fds.push(libc::pollfd {
            fd: event_fd,
            events: libc::POLLIN,
            revents: 0,
        });
        fds.push(libc::pollfd {
            fd: tun_fd,
            events: libc::POLLIN,
            revents: 0,
        });
        let udp_v4_idx = if let Some(fd) = ctx.sockets.v4 {
            let i = fds.len();
            fds.push(libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            });
            Some((i, fd))
        } else {
            None
        };
        let udp_v6_idx = if let Some(fd) = ctx.sockets.v6 {
            let i = fds.len();
            fds.push(libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            });
            Some((i, fd))
        } else {
            None
        };

        let rc = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, POLL_TIMEOUT_MS) };
        if rc < 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            wg_error!("poll error: {}", err);
            shared.set_error(err.raw_os_error().unwrap_or(-1), format!("poll 错误: {}", err));
            shared.set_state(TunnelState::Failed);
            break;
        }

        // 1. Control eventfd
        if (fds[0].revents & libc::POLLIN) != 0 {
            drain_eventfd(event_fd);
            if shared.stop_flag.load(Ordering::SeqCst) {
                break;
            }
            if let Some(cmd) = shared.pending_cmd.lock().ok().and_then(|mut g| g.take()) {
                match cmd {
                    WorkerCommand::SwapNetwork(payload) => {
                        let old = std::mem::replace(&mut ctx.sockets, payload.sockets);
                        drop(old); // closes old UDP sockets; NEVER closes tun_fd
                        for (idx, ep_opt) in payload.endpoints.into_iter().enumerate() {
                            if idx < ctx.peers.len() && ep_opt.is_some() {
                                ctx.peers[idx].endpoint = ep_opt;
                            }
                        }
                        if let Ok(mut g) = shared.endpoint_resolved.lock() {
                            *g = payload.endpoint_label;
                        }
                        wg_info!("swapped UDP sockets on network update, triggering handshake");
                        for peer in ctx.peers.iter_mut() {
                            peer.awaiting_recovery = true;
                            peer.hs_baseline = peer.tunn.stats().0;
                        }
                        trigger_all_handshakes(
                            &mut ctx.peers,
                            &ctx.sockets,
                            &mut scratch_buf,
                            &shared,
                            true,
                        );
                        // Rebuild pollfd array immediately so we never touch the closed old fd.
                        continue;
                    }
                    WorkerCommand::TriggerHandshake => {
                        wg_info!("manual/tier-1 handshake trigger");
                        for peer in ctx.peers.iter_mut() {
                            peer.awaiting_recovery = true;
                            peer.hs_baseline = peer.tunn.stats().0;
                        }
                        trigger_all_handshakes(
                            &mut ctx.peers,
                            &ctx.sockets,
                            &mut scratch_buf,
                            &shared,
                            true,
                        );
                    }
                }
            }
        }

        // 2. TUN -> UDP (outbound)
        if (fds[1].revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL)) != 0 {
            wg_warn!("TUN fd signaled revents=0x{:x}", fds[1].revents);
            if (fds[1].revents & libc::POLLNVAL) != 0 {
                shared.set_error(-9, "TUN 设备描述符已失效");
                shared.set_state(TunnelState::Failed);
                break;
            }
        }
        if (fds[1].revents & libc::POLLIN) != 0 {
            handle_tun_readable(
                tun_fd,
                &mut ctx.peers,
                &ctx.router,
                &ctx.sockets,
                &mut read_buf,
                &mut scratch_buf,
                &shared,
            );
        }

        // 3. UDP -> TUN (inbound)
        if let Some((i, fd)) = udp_v4_idx {
            if (fds[i].revents & libc::POLLIN) != 0 {
                handle_udp_readable(
                    fd,
                    tun_fd,
                    &mut ctx.peers,
                    &ctx.router,
                    &ctx.sockets,
                    &mut read_buf,
                    &mut scratch_buf,
                    &shared,
                );
            }
        }
        if let Some((i, fd)) = udp_v6_idx {
            if (fds[i].revents & libc::POLLIN) != 0 {
                handle_udp_readable(
                    fd,
                    tun_fd,
                    &mut ctx.peers,
                    &ctx.router,
                    &ctx.sockets,
                    &mut read_buf,
                    &mut scratch_buf,
                    &shared,
                );
            }
        }

        // 4. Periodic BoringTun timers (keepalive, rekey, handshake retry)
        if last_timer.elapsed() >= TIMER_INTERVAL {
            last_timer = Instant::now();
            drive_timers(&mut ctx.peers, &ctx.sockets, &mut scratch_buf, &shared);
        }
    }

    // Worker exits; ctx (UDP sockets + BoringTun sessions + keys) drops and zeroizes here.
    // tun_fd is intentionally NOT closed.
    wg_info!("wglink-poll loop exited");
}

fn drain_eventfd(fd: RawFd) {
    let mut val: u64 = 0;
    loop {
        let n = unsafe {
            libc::read(
                fd,
                &mut val as *mut u64 as *mut libc::c_void,
                std::mem::size_of::<u64>(),
            )
        };
        if n <= 0 {
            break;
        }
    }
}

fn trigger_all_handshakes(
    peers: &mut [PeerRuntime],
    sockets: &UdpSockets,
    dst: &mut [u8],
    shared: &SharedState,
    force: bool,
) {
    for (idx, peer) in peers.iter_mut().enumerate() {
        let Some(ep) = peer.endpoint else {
            continue;
        };
        if !force {
            if let Some(last) = peer.last_handshake_trigger {
                if last.elapsed() < HANDSHAKE_TRIGGER_COOLDOWN {
                    continue;
                }
            }
        }
        match peer.tunn.format_handshake_initiation(dst, force) {
            TunnResult::WriteToNetwork(packet) => {
                peer.last_handshake_trigger = Some(Instant::now());
                peer.handshake_requested = true;
                send_udp(sockets, ep, packet, shared);
                wg_info!("sent handshake initiation to peer {} ({})", idx, ep);
            }
            TunnResult::Err(e) => {
                wg_warn!("handshake init error for peer {}: {:?}", idx, e);
            }
            _ => {}
        }
    }
}

fn handle_tun_readable(
    tun_fd: RawFd,
    peers: &mut [PeerRuntime],
    router: &CryptokeyRouter,
    sockets: &UdpSockets,
    read_buf: &mut [u8],
    scratch: &mut [u8],
    shared: &SharedState,
) {
    for _ in 0..128 {
        let n = unsafe {
            libc::read(
                tun_fd,
                read_buf.as_mut_ptr() as *mut libc::c_void,
                read_buf.len(),
            )
        };
        if n < 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EAGAIN)
                || err.raw_os_error() == Some(libc::EWOULDBLOCK)
            {
                break;
            }
            if err.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            wg_warn!("tun read error: {}", err);
            break;
        }
        if n == 0 {
            break;
        }

        let pkt = &read_buf[..n as usize];
        let Some(peer_idx) = router.lookup_outbound(pkt) else {
            shared.tx_drops.fetch_add(1, Ordering::Relaxed);
            continue;
        };
        let peer = &mut peers[peer_idx];
        let Some(ep) = peer.endpoint else {
            shared.tx_drops.fetch_add(1, Ordering::Relaxed);
            continue;
        };

        match peer.tunn.encapsulate(pkt, scratch) {
            TunnResult::WriteToNetwork(enc) => {
                if send_udp(sockets, ep, enc, shared) {
                    shared.tx_bytes.fetch_add(pkt.len() as u64, Ordering::Relaxed);
                    shared.tx_packets.fetch_add(1, Ordering::Relaxed);
                }
            }
            TunnResult::Err(e) => {
                shared.tx_drops.fetch_add(1, Ordering::Relaxed);
                wg_debug!("encapsulate error peer {}: {:?}", peer_idx, e);
            }
            TunnResult::Done => {}
            _ => {}
        }
    }
}

fn handle_udp_readable(
    udp_fd: RawFd,
    tun_fd: RawFd,
    peers: &mut [PeerRuntime],
    router: &CryptokeyRouter,
    sockets: &UdpSockets,
    read_buf: &mut [u8],
    scratch: &mut [u8],
    shared: &SharedState,
) {
    for _ in 0..256 {
        let mut storage: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
        let mut slen = std::mem::size_of::<libc::sockaddr_storage>() as libc::socklen_t;
        let n = unsafe {
            libc::recvfrom(
                udp_fd,
                read_buf.as_mut_ptr() as *mut libc::c_void,
                read_buf.len(),
                0,
                &mut storage as *mut libc::sockaddr_storage as *mut libc::sockaddr,
                &mut slen,
            )
        };
        if n < 0 {
            let err = std::io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EAGAIN)
                || err.raw_os_error() == Some(libc::EWOULDBLOCK)
            {
                break;
            }
            if err.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            wg_warn!("udp recvfrom error: {}", err);
            break;
        }
        if n == 0 {
            break;
        }

        let src_addr = sockaddr_to_std(&storage);
        let datagram = &read_buf[..n as usize];
        let src_ip = src_addr.map(|s| s.ip());

        // Single-peer fast path avoids header parsing overhead completely.
        if peers.len() == 1 {
            process_peer_datagram(0, src_addr, src_ip, datagram, tun_fd, peers, router, sockets, scratch, shared);
            continue;
        }

        // Multi-peer demux: prefer WireGuard receiver_index (accurate across NAT/IP roaming),
        // then endpoint match, and for HandshakeInit try candidate peers cleanly.
        match resolve_multi_peer_target(datagram, src_addr, peers) {
            PeerRoute::Direct(target_idx) => {
                process_peer_datagram(
                    target_idx, src_addr, src_ip, datagram, tun_fd, peers, router, sockets, scratch, shared,
                );
            }
            PeerRoute::Drop => {
                shared.rx_drops.fetch_add(1, Ordering::Relaxed);
            }
            PeerRoute::ProbeHandshakeInit => {
                let mut accepted = false;
                // Prefer peers without a known endpoint first, then remaining peers.
                for pass in 0..2 {
                    for idx in 0..peers.len() {
                        if (pass == 0) != peers[idx].endpoint.is_none() {
                            continue;
                        }
                        if process_peer_datagram(
                            idx, src_addr, src_ip, datagram, tun_fd, peers, router, sockets, scratch, shared,
                        ) {
                            accepted = true;
                            break;
                        }
                    }
                    if accepted {
                        break;
                    }
                }
                if !accepted {
                    shared.rx_drops.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
    }
}

enum PeerRoute {
    Direct(usize),
    ProbeHandshakeInit,
    Drop,
}

fn peer_index_from_receiver(receiver_idx: u32, peer_count: usize) -> Option<usize> {
    // Matches `tunn_index = ((idx + 1) << 2)` and boringtun's `index << 8` prefix.
    let tunn_idx = receiver_idx >> 8;
    if tunn_idx == 0 || (tunn_idx & 0x3) != 0 {
        return None;
    }
    let idx = ((tunn_idx >> 2) - 1) as usize;
    (idx < peer_count).then_some(idx)
}

fn resolve_multi_peer_target(
    datagram: &[u8],
    src_addr: Option<SocketAddr>,
    peers: &[PeerRuntime],
) -> PeerRoute {
    match Tunn::parse_incoming_packet(datagram) {
        Ok(Packet::HandshakeResponse(p)) => peer_index_from_receiver(p.receiver_idx, peers.len())
            .map(PeerRoute::Direct)
            .unwrap_or(PeerRoute::Drop),
        Ok(Packet::PacketCookieReply(p)) => peer_index_from_receiver(p.receiver_idx, peers.len())
            .map(PeerRoute::Direct)
            .unwrap_or(PeerRoute::Drop),
        Ok(Packet::PacketData(p)) => peer_index_from_receiver(p.receiver_idx, peers.len())
            .map(PeerRoute::Direct)
            .unwrap_or(PeerRoute::Drop),
        Ok(Packet::HandshakeInit(_)) => {
            if let Some(sa) = src_addr {
                if let Some(i) = peers.iter().position(|p| p.endpoint == Some(sa)) {
                    return PeerRoute::Direct(i);
                }
            }
            PeerRoute::ProbeHandshakeInit
        }
        Err(_) => PeerRoute::Drop,
    }
}

#[allow(clippy::too_many_arguments)]
fn process_peer_datagram(
    target_idx: usize,
    src_addr: Option<SocketAddr>,
    src_ip: Option<IpAddr>,
    datagram: &[u8],
    tun_fd: RawFd,
    peers: &mut [PeerRuntime],
    router: &CryptokeyRouter,
    sockets: &UdpSockets,
    scratch: &mut [u8],
    shared: &SharedState,
) -> bool {
    let peer = &mut peers[target_idx];
    let mut result = peer.tunn.decapsulate(src_ip, datagram, scratch);
    loop {
        match result {
            TunnResult::WriteToNetwork(packet) => {
                if let Some(ep) = src_addr.or(peer.endpoint) {
                    send_udp(sockets, ep, packet, shared);
                }
                // Drain any queued packets after handshake response
                result = peer.tunn.decapsulate(None, &[], scratch);
            }
            TunnResult::WriteToTunnelV4(ip_pkt, _) | TunnResult::WriteToTunnelV6(ip_pkt, _) => {
                // Cryptokey Routing: enforce source IP matches this peer's AllowedIPs!
                if !router.validate_inbound(target_idx, ip_pkt) {
                    shared.rx_drops.fetch_add(1, Ordering::Relaxed);
                    wg_warn!("dropped inbound packet failing Cryptokey Routing check for peer {}", target_idx);
                } else {
                    let written = unsafe {
                        libc::write(
                            tun_fd,
                            ip_pkt.as_ptr() as *const libc::c_void,
                            ip_pkt.len(),
                        )
                    };
                    if written > 0 {
                        shared.rx_bytes.fetch_add(ip_pkt.len() as u64, Ordering::Relaxed);
                        shared.rx_packets.fetch_add(1, Ordering::Relaxed);
                    } else {
                        shared.rx_drops.fetch_add(1, Ordering::Relaxed);
                    }
                }
                // Authenticated packet arrived -> check handshake update & update roaming endpoint
                if let Some(sa) = src_addr {
                    peer.endpoint = Some(sa);
                }
                observe_handshake(target_idx, peer, shared);
                return true;
            }
            TunnResult::Err(WireGuardError::NoCurrentSession) => {
                shared.decrypt_errors.fetch_add(1, Ordering::Relaxed);
                return false;
            }
            TunnResult::Err(e) => {
                shared.decrypt_errors.fetch_add(1, Ordering::Relaxed);
                wg_debug!("decapsulate error peer {}: {:?}", target_idx, e);
                return false;
            }
            TunnResult::Done => {
                // Handshake response / keepalive completed cleanly
                if let Some(sa) = src_addr {
                    peer.endpoint = Some(sa);
                }
                observe_handshake(target_idx, peer, shared);
                return true;
            }
        }
    }
}

fn is_fresh_handshake_after_recovery(
    awaiting_recovery: bool,
    baseline: Option<Duration>,
    elapsed: Duration,
    last_seen: Option<Duration>,
    requested: bool,
) -> bool {
    if awaiting_recovery {
        match baseline {
            None => true,
            Some(base) => elapsed < base,
        }
    } else {
        match last_seen {
            None => true,
            Some(prev) => {
                elapsed + Duration::from_secs(1) < prev
                    || (requested && elapsed < Duration::from_secs(5))
            }
        }
    }
}

fn observe_handshake(peer_idx: usize, peer: &mut PeerRuntime, shared: &SharedState) {
    let (time_since_hs, _tx, _rx, _loss, rtt) = peer.tunn.stats();
    if let Some(r) = rtt {
        shared.rtt_ms.store(r as i32, Ordering::Relaxed);
    }
    if let Some(elapsed) = time_since_hs {
        let is_new = is_fresh_handshake_after_recovery(
            peer.awaiting_recovery,
            peer.hs_baseline,
            elapsed,
            peer.last_handshake_seen,
            peer.handshake_requested,
        );
        peer.last_handshake_seen = Some(elapsed);
        if is_new {
            peer.awaiting_recovery = false;
            peer.hs_baseline = None;
            peer.handshake_requested = false;
            let now = now_epoch_sec();
            let hs_epoch = now.saturating_sub(elapsed.as_secs());
            shared.last_handshake_sec.store(hs_epoch, Ordering::SeqCst);
            shared.handshakes.fetch_add(1, Ordering::SeqCst);
            peer.connected_ever = true;
            wg_info!(
                "handshake succeeded with peer {} (elapsed={}s, rtt={:?}ms)",
                peer_idx,
                elapsed.as_secs(),
                rtt
            );
            let st = TunnelState::from_i32(shared.state.load(Ordering::SeqCst));
            if st == TunnelState::Connecting || st == TunnelState::Reconnecting {
                shared.set_state(TunnelState::Connected);
            }
        } else if !peer.awaiting_recovery {
            let st = TunnelState::from_i32(shared.state.load(Ordering::SeqCst));
            if st == TunnelState::Connecting || st == TunnelState::Reconnecting {
                shared.set_state(TunnelState::Connected);
            }
        }
    }
}

fn drive_timers(
    peers: &mut [PeerRuntime],
    sockets: &UdpSockets,
    scratch: &mut [u8],
    shared: &SharedState,
) {
    for (idx, peer) in peers.iter_mut().enumerate() {
        observe_handshake(idx, peer, shared);
        match peer.tunn.update_timers(scratch) {
            TunnResult::WriteToNetwork(packet) => {
                if let Some(ep) = peer.endpoint {
                    send_udp(sockets, ep, packet, shared);
                }
            }
            TunnResult::Err(WireGuardError::ConnectionExpired) => {
                // Only warn; idle period without traffic MUST NOT falsely disconnect.
                // Re-initiate handshake on timer only if peer explicitly needs attention.
                wg_debug!("peer {} session expired, boringtun will retry handshake on traffic/timer", idx);
            }
            TunnResult::Err(e) => {
                wg_debug!("peer {} timer err: {:?}", idx, e);
            }
            _ => {}
        }
    }
}

fn send_udp(sockets: &UdpSockets, ep: SocketAddr, packet: &[u8], shared: &SharedState) -> bool {
    let Some(fd) = sockets.fd_for(&ep) else {
        shared.tx_drops.fetch_add(1, Ordering::Relaxed);
        return false;
    };
    let n = match ep {
        SocketAddr::V4(v4) => {
            let mut addr: libc::sockaddr_in = unsafe { std::mem::zeroed() };
            addr.sin_family = libc::AF_INET as libc::sa_family_t;
            addr.sin_port = v4.port().to_be();
            addr.sin_addr = libc::in_addr {
                s_addr: u32::from_ne_bytes(v4.ip().octets()),
            };
            unsafe {
                libc::sendto(
                    fd,
                    packet.as_ptr() as *const libc::c_void,
                    packet.len(),
                    0,
                    &addr as *const libc::sockaddr_in as *const libc::sockaddr,
                    std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                )
            }
        }
        SocketAddr::V6(v6) => {
            let mut addr: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
            addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            addr.sin6_port = v6.port().to_be();
            addr.sin6_addr = libc::in6_addr {
                s6_addr: v6.ip().octets(),
            };
            unsafe {
                libc::sendto(
                    fd,
                    packet.as_ptr() as *const libc::c_void,
                    packet.len(),
                    0,
                    &addr as *const libc::sockaddr_in6 as *const libc::sockaddr,
                    std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                )
            }
        }
    };
    if n < 0 {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() != Some(libc::EAGAIN)
            && err.raw_os_error() != Some(libc::EWOULDBLOCK)
        {
            shared.tx_drops.fetch_add(1, Ordering::Relaxed);
            wg_debug!("udp sendto {} error: {}", ep, err);
        }
        return false;
    }
    true
}

fn sockaddr_to_std(storage: &libc::sockaddr_storage) -> Option<SocketAddr> {
    match storage.ss_family as libc::c_int {
        libc::AF_INET => {
            let addr = unsafe { &*(storage as *const libc::sockaddr_storage as *const libc::sockaddr_in) };
            let ip = Ipv4Addr::from(addr.sin_addr.s_addr.to_ne_bytes());
            let port = u16::from_be(addr.sin_port);
            Some(SocketAddr::V4(std::net::SocketAddrV4::new(ip, port)))
        }
        libc::AF_INET6 => {
            let addr = unsafe { &*(storage as *const libc::sockaddr_storage as *const libc::sockaddr_in6) };
            let ip = Ipv6Addr::from(addr.sin6_addr.s6_addr);
            let port = u16::from_be(addr.sin6_port);
            Some(SocketAddr::V6(std::net::SocketAddrV6::new(ip, port, 0, 0)))
        }
        _ => None,
    }
}

fn now_epoch_sec() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::generate_keypair;

    #[test]
    fn selftest_create_destroy_tunn_repeatedly() {
        for i in 0..10u32 {
            let a = generate_keypair();
            let b = generate_keypair();
            let priv_a = crate::config::decode_key_32(&a.private_key, None, "PrivateKey").unwrap();
            let pub_b = crate::config::decode_key_32(&b.public_key, None, "PublicKey").unwrap();
            let secret = X25519Secret::from(*priv_a);
            let peer_pub = X25519Public::from(*pub_b);
            let mut tunn = Tunn::new(secret, peer_pub, None, None, (i + 1) << 2, None);
            let mut buf = [0u8; 256];
            match tunn.format_handshake_initiation(&mut buf, false) {
                TunnResult::WriteToNetwork(pkt) => assert_eq!(pkt.len(), 148),
                _ => panic!("expected handshake initiation packet"),
            }
        }
    }

    #[test]
    fn state_transitions_enum_roundtrip() {
        for v in 0..=6 {
            assert_eq!(TunnelState::from_i32(v) as i32, v);
        }
        assert_eq!(TunnelState::Disconnected.as_str(), "disconnected");
        assert_eq!(TunnelState::Connected.as_str(), "connected");
        assert_eq!(TunnelState::Reconnecting.as_str(), "reconnecting");
    }

    /// Live WireGuard handshake verification against a config file path provided via
    /// WGLINK_TEST_CONF env var (never hardcoded in repo). Uses a Unix socketpair as the
    /// borrowed tun_fd so it works even on emulator kernels lacking /dev/net/tun.
    #[test]
    #[ignore]
    fn live_handshake_and_reconnect_cycles() {
        let conf_path = std::env::var("WGLINK_TEST_CONF")
            .expect("Set WGLINK_TEST_CONF to a local WireGuard .conf path");
        let conf_text = std::fs::read_to_string(&conf_path).expect("read conf");

        for cycle in 1..=3 {
            let mut sv = [0 as libc::c_int; 2];
            let rc = unsafe {
                libc::socketpair(
                    libc::AF_UNIX,
                    libc::SOCK_DGRAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                    0,
                    sv.as_mut_ptr(),
                )
            };
            assert_eq!(rc, 0, "socketpair failed");
            let tun_fd = sv[0];
            let peer_fd = sv[1];

            let (mut engine, udp_fds) = TunnelEngine::prepare(&conf_text, &[])
                .expect("prepare failed");
            assert!(!udp_fds.is_empty());
            engine.start(tun_fd).expect("start failed");

            let deadline = Instant::now() + Duration::from_secs(12);
            let mut connected = false;
            while Instant::now() < deadline {
                let st = engine.stats();
                if st.state == TunnelState::Connected as i32 && st.handshakes >= 1 && st.last_handshake_sec > 0 {
                    println!(
                        "CYCLE {} HANDSHAKE OK: state={} handshakes={} lastHandshakeSec={} rttMs={} endpoint={}",
                        cycle, st.state_name, st.handshakes, st.last_handshake_sec, st.rtt_ms, st.endpoint_resolved
                    );
                    connected = true;
                    break;
                }
                thread::sleep(Duration::from_millis(200));
            }
            assert!(connected, "cycle {} did not complete WireGuard handshake in time", cycle);

            // Verify Tier-2 two-phase network socket swap (prepare -> commit) + re-handshake
            if cycle == 2 {
                let ep_str = engine.stats().endpoint_resolved;
                let sa: SocketAddr = ep_str.parse().expect("valid resolved endpoint");
                let new_fds = engine
                    .prepare_network_update(&[ResolvedEndpoint {
                        peer_index: 0,
                        ip: sa.ip().to_string(),
                        port: sa.port(),
                    }])
                    .expect("prepare_network_update failed");
                assert!(!new_fds.is_empty());
                engine.commit_network_update().expect("commit_network_update failed");
                thread::sleep(Duration::from_secs(3));
                let st2 = engine.stats();
                println!(
                    "CYCLE 2 NET-SWAP OK: state={} handshakes={} rttMs={}",
                    st2.state_name, st2.handshakes, st2.rtt_ms
                );
                assert_eq!(st2.state, TunnelState::Connected as i32);
                assert!(st2.handshakes >= 2, "expected re-handshake after socket swap");
            }

            // Stop via eventfd + thread join
            let stop_start = Instant::now();
            engine.stop();
            let stop_ms = stop_start.elapsed().as_millis();
            println!("CYCLE {} STOP JOINED IN {} ms", cycle, stop_ms);
            assert!(stop_ms < 2000, "stop should wake via eventfd quickly");

            // Confirm Rust did NOT close our borrowed tun_fd!
            let flags = unsafe { libc::fcntl(tun_fd, libc::F_GETFD) };
            assert!(flags >= 0, "borrowed tun_fd MUST remain open after engine.stop()");

            unsafe {
                libc::close(tun_fd);
                libc::close(peer_fd);
            }
        }
    }

    #[test]
    fn recovery_baseline_rejects_stale_handshake() {
        // Pre-switch handshake was 3s ago; 4s later it is still stale (must NOT confirm recovery).
        assert!(!is_fresh_handshake_after_recovery(
            true,
            Some(Duration::from_secs(3)),
            Duration::from_secs(4),
            Some(Duration::from_secs(3)),
            true,
        ));
        // Fresh post-switch handshake reset elapsed to 0s (MUST confirm recovery).
        assert!(is_fresh_handshake_after_recovery(
            true,
            Some(Duration::from_secs(3)),
            Duration::from_secs(0),
            Some(Duration::from_secs(4)),
            true,
        ));
        // No baseline (never connected) accepts first handshake.
        assert!(is_fresh_handshake_after_recovery(
            true,
            None,
            Duration::from_secs(1),
            None,
            true,
        ));
    }
}

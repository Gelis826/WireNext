use crate::parser::map_ovpn_error;
use openvpn_connect::{
    Client, Config, Credentials, DnsOptions, Event, EventHandler, TunBuilder,
};
use serde::{Deserialize, Serialize};
use std::ffi::CString;
use std::os::raw::c_char;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use zeroize::Zeroize;

pub type SessionEventCallback =
    extern "C" fn(handle: u64, event_type: *const c_char, payload_json: *const c_char);

pub type LogCallback = extern "C" fn(level: i32, msg: *const c_char);

static LOG_CB: AtomicPtr<()> = AtomicPtr::new(std::ptr::null_mut());

pub fn set_log_callback(cb: Option<LogCallback>) {
    match cb {
        Some(f) => LOG_CB.store(f as *mut (), Ordering::Release),
        None => LOG_CB.store(std::ptr::null_mut(), Ordering::Release),
    }
}

pub fn log_msg(level: i32, msg: &str) {
    let ptr = LOG_CB.load(Ordering::Acquire);
    if ptr.is_null() {
        return;
    }
    if let Ok(cstr) = CString::new(msg.replace('\0', " ")) {
        let cb: LogCallback = unsafe { std::mem::transmute(ptr) };
        cb(level, cstr.as_ptr());
    }
}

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

    pub fn as_str(self) -> &'static str {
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

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OvpnSessionOptions {
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub password: String,
    #[serde(default)]
    pub private_key_password: String,
    #[serde(default)]
    pub server_override: String,
    #[serde(default)]
    pub port_override: String,
    #[serde(default)]
    pub proto_override: String,
    #[serde(default)]
    pub physical_net_id: i32,
}

impl Drop for OvpnSessionOptions {
    fn drop(&mut self) {
        self.username.zeroize();
        self.password.zeroize();
        self.private_key_password.zeroize();
    }
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingTunAddress {
    pub address: String,
    pub prefix_length: i32,
    pub ipv6: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingTunRoute {
    pub address: String,
    pub prefix_length: i32,
    pub ipv6: bool,
    pub excluded: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingTunSpec {
    pub session_name: String,
    pub addresses: Vec<PendingTunAddress>,
    pub routes: Vec<PendingTunRoute>,
    pub dns_addresses: Vec<String>,
    pub search_domains: Vec<String>,
    pub mtu: i32,
    pub allow_ipv4: bool,
    pub allow_ipv6: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UnifiedStats {
    pub protocol: i32,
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
    pub last_handshake_sec: u64,
    pub connected_at_sec: u64,
    pub uptime_sec: u64,
    pub peer_count: usize,
    pub endpoint_resolved: String,
    pub rtt_ms: i64,
    pub virtual_ip: String,
}

struct SharedState {
    handle: u64,
    state: AtomicI32,
    error_code: AtomicI32,
    error_message: Mutex<String>,
    endpoint_resolved: Mutex<String>,
    virtual_ip: Mutex<String>,
    connected_at_sec: AtomicU64,
    stop_flag: AtomicBool,
    event_cb: AtomicPtr<()>,
    finished: AtomicBool,
    tun_spec: Mutex<PendingTunSpec>,
    tun_fd_wait: (Mutex<Option<i32>>, Condvar),
}

impl SharedState {
    fn new(handle: u64) -> Self {
        Self {
            handle,
            state: AtomicI32::new(TunnelState::Preparing as i32),
            error_code: AtomicI32::new(0),
            error_message: Mutex::new(String::new()),
            endpoint_resolved: Mutex::new(String::new()),
            virtual_ip: Mutex::new(String::new()),
            connected_at_sec: AtomicU64::new(0),
            stop_flag: AtomicBool::new(false),
            event_cb: AtomicPtr::new(std::ptr::null_mut()),
            finished: AtomicBool::new(false),
            tun_spec: Mutex::new(PendingTunSpec::default()),
            tun_fd_wait: (Mutex::new(None), Condvar::new()),
        }
    }

    fn set_state(&self, st: TunnelState) {
        let prev = self.state.swap(st as i32, Ordering::SeqCst);
        if prev != st as i32 {
            log_msg(
                4,
                &format!(
                    "[ovpn] state {} -> {}",
                    TunnelState::from_i32(prev).as_str(),
                    st.as_str()
                ),
            );
            if st == TunnelState::Connected {
                let now = now_epoch_sec();
                let _ = self
                    .connected_at_sec
                    .compare_exchange(0, now, Ordering::SeqCst, Ordering::Relaxed);
            } else if st == TunnelState::Disconnected || st == TunnelState::Failed {
                self.connected_at_sec.store(0, Ordering::SeqCst);
            }
            let payload = serde_json::json!({
                "state": st as i32,
                "stateName": st.as_str(),
            })
            .to_string();
            self.emit_event("state_changed", &payload);
        }
    }

    fn set_error(&self, code: i32, msg: impl Into<String>) {
        let mapped = map_ovpn_error(&msg.into());
        self.error_code.store(code, Ordering::SeqCst);
        if let Ok(mut guard) = self.error_message.lock() {
            *guard = mapped.clone();
        }
        let payload = serde_json::json!({ "code": code, "message": mapped }).to_string();
        self.emit_event("error", &payload);
    }

    fn set_event_cb(&self, cb: Option<SessionEventCallback>) {
        match cb {
            Some(f) => self.event_cb.store(f as *mut (), Ordering::Release),
            None => self.event_cb.store(std::ptr::null_mut(), Ordering::Release),
        }
    }

    fn emit_event(&self, event_type: &str, payload_json: &str) {
        let ptr = self.event_cb.load(Ordering::Acquire);
        if ptr.is_null() {
            return;
        }
        let (Ok(c_type), Ok(c_payload)) = (
            CString::new(event_type.replace('\0', " ")),
            CString::new(payload_json.replace('\0', " ")),
        ) else {
            return;
        };
        let cb: SessionEventCallback = unsafe { std::mem::transmute(ptr) };
        cb(self.handle, c_type.as_ptr(), c_payload.as_ptr());
    }

    fn clear_tun_fd(&self) {
        let (lock, _cv) = &self.tun_fd_wait;
        if let Ok(mut guard) = lock.lock() {
            guard.take();
        }
    }

    fn provide_tun_fd(&self, fd: i32) {
        let (lock, cv) = &self.tun_fd_wait;
        if let Ok(mut guard) = lock.lock() {
            *guard = Some(fd);
            cv.notify_all();
        }
    }

    fn wait_for_tun_fd(&self, timeout: Duration) -> Option<i32> {
        let (lock, cv) = &self.tun_fd_wait;
        let Ok(mut guard) = lock.lock() else {
            return None;
        };
        let deadline = std::time::Instant::now() + timeout;
        loop {
            if self.stop_flag.load(Ordering::SeqCst) {
                return None;
            }
            if let Some(fd) = guard.take() {
                return if fd >= 0 { Some(fd) } else { None };
            }
            let now = std::time::Instant::now();
            if now >= deadline {
                return None;
            }
            let wait_res = cv.wait_timeout(guard, deadline - now);
            match wait_res {
                Ok((g, _)) => guard = g,
                Err(_) => return None,
            }
        }
    }
}

struct BridgeHandler {
    shared: Arc<SharedState>,
    builder: BridgeTunBuilder,
}

impl EventHandler for BridgeHandler {
    fn event(&self, event: Event) {
        let name = event.name.as_str();
        log_msg(
            if event.error { 5 } else { 4 },
            &format!("[ovpn] event={name} error={} fatal={} info={}", event.error, event.fatal, event.info),
        );
        match name {
            "CONNECTING" | "WAIT" | "WAIT_PROXY" | "AUTH" | "GET_CONFIG" | "ASSIGN_IP"
            | "ADD_ROUTES" | "RESOLVE" => {
                self.shared.set_state(TunnelState::Connecting);
            }
            "CONNECTED" => {
                if !event.info.is_empty() {
                    if let Ok(mut ep) = self.shared.endpoint_resolved.lock() {
                        *ep = event.info.clone();
                    }
                }
                self.shared.set_state(TunnelState::Connected);
            }
            "RECONNECTING" | "PAUSE" => {
                self.shared.set_state(TunnelState::Reconnecting);
            }
            "DISCONNECTED" => {
                if !self.shared.stop_flag.load(Ordering::SeqCst)
                    && self.shared.error_code.load(Ordering::SeqCst) != 0
                {
                    self.shared.set_state(TunnelState::Failed);
                } else {
                    self.shared.set_state(TunnelState::Disconnected);
                }
            }
            "AUTH_FAILED" => {
                self.shared.stop_flag.store(true, Ordering::SeqCst);
                self.shared.set_error(-401, "AUTH_FAILED");
                self.shared.set_state(TunnelState::Failed);
                self.shared.emit_event("auth_failed", "{\"message\":\"账号或密码认证失败\"}");
                self.shared.provide_tun_fd(-1);
            }
            "DYNAMIC_CHALLENGE" => {
                let payload = serde_json::json!({
                    "kind": "dynamic_challenge",
                    "message": "服务端要求动态口令或二次验证，请在凭据中补充后重连"
                })
                .to_string();
                self.shared.emit_event("error", &payload);
            }
            "AUTH_PENDING" => {
                self.shared.set_state(TunnelState::Connecting);
                self.shared.emit_event(
                    "state_changed",
                    &serde_json::json!({
                        "state": TunnelState::Connecting as i32,
                        "stateName": "connecting",
                        "backendState": "AUTH_PENDING"
                    })
                    .to_string(),
                );
            }
            _ => {
                if event.error || event.fatal {
                    self.shared.set_error(-1, event.info.clone());
                    if event.fatal {
                        self.shared.set_state(TunnelState::Failed);
                    }
                }
            }
        }
    }

    fn log(&self, text: &str) {
        let t = text.trim();
        if !t.is_empty() {
            log_msg(3, &format!("[ovpn-core] {t}"));
        }
    }

    fn socket_protect(&self, socket: isize, _remote: &str, _ipv6: bool) -> bool {
        if socket < 0 {
            return true;
        }
        match ohos_netconn::protect_socket_fd_always(socket as i32) {
            Ok(()) => true,
            Err(e) => {
                log_msg(5, &format!("[ovpn] socket_protect fd={socket} failed: {e}"));
                false
            }
        }
    }

    fn tun_builder(&self) -> Option<&dyn TunBuilder> {
        Some(&self.builder)
    }
}

struct BridgeTunBuilder {
    shared: Arc<SharedState>,
}

impl TunBuilder for BridgeTunBuilder {
    fn new_tunnel(&self) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            *spec = PendingTunSpec {
                allow_ipv4: true,
                allow_ipv6: false,
                ..Default::default()
            };
        }
        true
    }

    fn set_layer(&self, layer: i32) -> bool {
        if layer != 3 {
            log_msg(5, &format!("[ovpn] unsupported tun layer={layer}, only L3 (3) supported"));
            return false;
        }
        true
    }

    fn set_remote_address(&self, address: &str, ipv6: bool) -> bool {
        log_msg(4, &format!("[ovpn] tun_builder remote={address} ipv6={ipv6}"));
        true
    }

    fn set_allow_family(&self, address_family: i32, allow: bool) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            // AF_INET == 2, AF_INET6 == 10 on Linux/OHOS
            if address_family == 2 {
                spec.allow_ipv4 = allow;
            } else if address_family == 10 {
                spec.allow_ipv6 = allow;
            }
        }
        true
    }

    fn set_allow_local_dns(&self, _allow: bool) -> bool {
        true
    }

    fn add_proxy_bypass(&self, _host: &str) -> bool {
        true
    }

    fn set_proxy_auto_config_url(&self, _url: &str) -> bool {
        true
    }

    fn set_proxy_http(&self, _host: &str, _port: i32) -> bool {
        true
    }

    fn set_proxy_https(&self, _host: &str, _port: i32) -> bool {
        true
    }

    fn add_wins_server(&self, _address: &str) -> bool {
        true
    }

    fn add_address(
        &self,
        address: &str,
        prefix_length: i32,
        _gateway: &str,
        ipv6: bool,
        _net30: bool,
    ) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            spec.addresses.push(PendingTunAddress {
                address: address.to_string(),
                prefix_length,
                ipv6,
            });
            if ipv6 {
                spec.allow_ipv6 = true;
            } else {
                spec.allow_ipv4 = true;
            }
        }
        if !ipv6 {
            if let Ok(mut vip) = self.shared.virtual_ip.lock() {
                *vip = format!("{address}/{prefix_length}");
            }
        }
        true
    }

    fn reroute_gateway(&self, ipv4: bool, ipv6: bool, _flags: u32) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            if ipv4 {
                spec.routes.push(PendingTunRoute {
                    address: "0.0.0.0".to_string(),
                    prefix_length: 0,
                    ipv6: false,
                    excluded: false,
                });
            }
            if ipv6 {
                spec.routes.push(PendingTunRoute {
                    address: "::".to_string(),
                    prefix_length: 0,
                    ipv6: true,
                    excluded: false,
                });
            }
        }
        true
    }

    fn add_route(&self, address: &str, prefix_length: i32, _metric: i32, ipv6: bool) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            spec.routes.push(PendingTunRoute {
                address: address.to_string(),
                prefix_length,
                ipv6,
                excluded: false,
            });
        }
        true
    }

    fn exclude_route(&self, address: &str, prefix_length: i32, _metric: i32, ipv6: bool) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            spec.routes.push(PendingTunRoute {
                address: address.to_string(),
                prefix_length,
                ipv6,
                excluded: true,
            });
        }
        true
    }

    fn set_dns_options(&self, dns: &DnsOptions) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            for s in &dns.servers {
                for a in &s.addresses {
                    let addr = a.address.trim();
                    if !addr.is_empty() && !spec.dns_addresses.iter().any(|x| x == addr) {
                        spec.dns_addresses.push(addr.to_string());
                    }
                }
            }
            for d in &dns.search_domains {
                if !d.is_empty() && !spec.search_domains.contains(d) {
                    spec.search_domains.push(d.clone());
                }
            }
        }
        true
    }

    fn set_mtu(&self, mtu: i32) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            spec.mtu = mtu;
        }
        true
    }

    fn set_session_name(&self, name: &str) -> bool {
        if let Ok(mut spec) = self.shared.tun_spec.lock() {
            spec.session_name = name.to_string();
        }
        true
    }

    /// Asynchronously asks ArkTS VpnExtAbility to create VpnConnection using the
    /// server-pushed spec, waits for `ovpn_provide_tun_fd`, then returns a
    /// **duplicated** fd (`F_DUPFD_CLOEXEC`) because OpenVPN 3 Core takes ownership
    /// and closes the fd returned here on teardown.
    fn establish(&self) -> i32 {
        let (spec_json, summary_log) = self
            .shared
            .tun_spec
            .lock()
            .ok()
            .map(|s| {
                let json = serde_json::to_string(&*s).unwrap_or_else(|_| "{}".to_string());
                let info = format!(
                    "addrs={} routes={} dns={} mtu={}",
                    s.addresses.len(),
                    s.routes.len(),
                    s.dns_addresses.len(),
                    s.mtu
                );
                (json, info)
            })
            .unwrap_or_else(|| ("{}".to_string(), "addrs=0 routes=0 dns=0 mtu=0".to_string()));

        // Clear any stale fd BEFORE emitting tun_spec_ready so a fast ArkTS reply is never dropped.
        self.shared.clear_tun_fd();
        log_msg(4, &format!("[ovpn] establish emitting tun_spec_ready ({summary_log})"));
        self.shared.emit_event("tun_spec_ready", &spec_json);

        let Some(orig_fd) = self.shared.wait_for_tun_fd(Duration::from_secs(30)) else {
            log_msg(5, "[ovpn] timed out or cancelled waiting for TUN fd from ArkTS");
            return -1;
        };

        match dup_fd_cloexec(orig_fd) {
            Ok(duped) => {
                log_msg(4, &format!("[ovpn] establish duped tunFd {orig_fd} -> {duped}"));
                duped
            }
            Err(e) => {
                log_msg(6, &format!("[ovpn] dup_fd_cloexec({orig_fd}) failed: {e}"));
                -1
            }
        }
    }

    fn teardown(&self, _disconnect: bool) {
        self.shared.emit_event("tun_teardown", "{}");
    }
}

#[cfg(unix)]
fn dup_fd_cloexec(fd: i32) -> Result<i32, std::io::Error> {
    let duped = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if duped < 0 {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(duped)
    }
}

#[cfg(not(unix))]
fn dup_fd_cloexec(_fd: i32) -> Result<i32, std::io::Error> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "dup_fd_cloexec is unix-only",
    ))
}

pub struct OvpnSession {
    shared: Arc<SharedState>,
    client: Client,
    worker: Option<JoinHandle<()>>,
}

impl OvpnSession {
    pub fn prepare(
        handle: u64,
        ovpn_text: &str,
        mut opts: OvpnSessionOptions,
    ) -> Result<Self, String> {
        let _ = crate::parser::parse_ovpn_summary(ovpn_text)?;
        if opts.physical_net_id > 0 {
            ohos_netconn::set_physical_net_id_hint(opts.physical_net_id);
        }
        ohos_netconn::enable_socket_protect();

        let shared = Arc::new(SharedState::new(handle));
        let handler = BridgeHandler {
            shared: Arc::clone(&shared),
            builder: BridgeTunBuilder {
                shared: Arc::clone(&shared),
            },
        };
        let client = Client::new(handler).map_err(|e| map_ovpn_error(&e.to_string()))?;

        let mut cfg = Config::new(ovpn_text);
        cfg.gui_version = "WireNext/1.0".to_string();
        cfg.tun_persist = false;
        cfg.enable_route_emulation = true;
        if !opts.server_override.trim().is_empty() {
            cfg.server_override = opts.server_override.trim().to_string();
        }
        if !opts.port_override.trim().is_empty() {
            cfg.port_override = opts.port_override.trim().to_string();
        }
        if !opts.proto_override.trim().is_empty() {
            cfg.proto_override = opts.proto_override.trim().to_string();
        }
        if !opts.private_key_password.is_empty() {
            cfg.private_key_password = opts.private_key_password.clone();
        }

        let eval = client
            .evaluate(&cfg)
            .map_err(|e| map_ovpn_error(&e.to_string()))?;

        if !opts.username.is_empty() || !opts.password.is_empty() {
            let creds = Credentials::new(opts.username.clone(), opts.password.clone());
            client
                .provide_credentials(&creds)
                .map_err(|e| map_ovpn_error(&e.to_string()))?;
        } else if !eval.autologin {
            return Err("该 OpenVPN 配置需要输入用户名和密码".to_string());
        }

        // Explicitly clear secrets in local opts before drop
        opts.username.zeroize();
        opts.password.zeroize();
        opts.private_key_password.zeroize();

        if !eval.remote_host.is_empty() {
            if let Ok(mut ep) = shared.endpoint_resolved.lock() {
                *ep = format!("{}:{}", eval.remote_host, eval.remote_port);
            }
        }
        shared.set_state(TunnelState::Preparing);

        Ok(Self {
            shared,
            client,
            worker: None,
        })
    }

    pub fn set_event_cb(&self, cb: Option<SessionEventCallback>) {
        self.shared.set_event_cb(cb);
    }

    pub fn start(&mut self) -> Result<(), String> {
        let cur = TunnelState::from_i32(self.shared.state.load(Ordering::SeqCst));
        if self.worker.is_some()
            || self.shared.finished.load(Ordering::Acquire)
            || cur == TunnelState::Failed
        {
            return Err("OpenVPN 会话已启动或已处于终态，请先停止后重试".to_string());
        }
        self.shared.stop_flag.store(false, Ordering::SeqCst);
        self.shared.set_state(TunnelState::Connecting);

        let client = self.client.clone();
        let shared = Arc::clone(&self.shared);
        let worker = thread::Builder::new()
            .name("wglink-ovpn".to_string())
            .spawn(move || {
                match client.connect() {
                    Ok(status) => {
                        log_msg(4, &format!("[ovpn] session ended: {} ({})", status.status, status.message));
                        if !shared.stop_flag.load(Ordering::SeqCst)
                            && status.status.eq_ignore_ascii_case("AUTH_FAILED")
                        {
                            shared.set_error(-401, "AUTH_FAILED");
                            shared.set_state(TunnelState::Failed);
                        } else if shared.state.load(Ordering::SeqCst) != TunnelState::Failed as i32 {
                            shared.set_state(TunnelState::Disconnected);
                        }
                    }
                    Err(err) => {
                        let msg = map_ovpn_error(&err.to_string());
                        log_msg(6, &format!("[ovpn] session error: {msg}"));
                        if !shared.stop_flag.load(Ordering::SeqCst) {
                            shared.set_error(-1, msg);
                            shared.set_state(TunnelState::Failed);
                        } else {
                            shared.set_state(TunnelState::Disconnected);
                        }
                    }
                }
                shared.finished.store(true, Ordering::Release);
                shared.provide_tun_fd(-1);
                ohos_netconn::disable_socket_protect();
            })
            .map_err(|e| format!("启动 OpenVPN 线程失败: {e}"))?;

        self.worker = Some(worker);
        Ok(())
    }

    pub fn is_live(&self) -> bool {
        let st = TunnelState::from_i32(self.shared.state.load(Ordering::SeqCst));
        !self.shared.finished.load(Ordering::Acquire) && is_live_state(st)
    }

    pub fn provide_tun_fd(&self, tun_fd: i32) {
        self.shared.provide_tun_fd(tun_fd);
    }

    pub fn reconnect(&self) {
        self.shared.set_state(TunnelState::Reconnecting);
        self.client.pause("network change");
        self.client.resume();
        self.client.reconnect(1);
    }

    pub fn stats(&self) -> UnifiedStats {
        let state_val = self.shared.state.load(Ordering::SeqCst);
        let state = TunnelState::from_i32(state_val);
        let connected_at = self.shared.connected_at_sec.load(Ordering::SeqCst);
        let now = now_epoch_sec();
        let uptime = if connected_at > 0 && now >= connected_at {
            now - connected_at
        } else {
            0
        };
        let tstats = self.client.transport_stats();
        let istats = self.client.interface_stats();
        let ep = self
            .shared
            .endpoint_resolved
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let vip = self
            .shared
            .virtual_ip
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let err_msg = self
            .shared
            .error_message
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        UnifiedStats {
            protocol: 2,
            state: state_val,
            state_name: state.as_str().to_string(),
            error_code: self.shared.error_code.load(Ordering::SeqCst),
            error_message: err_msg,
            rx_bytes: tstats.bytes_in.max(0) as u64,
            tx_bytes: tstats.bytes_out.max(0) as u64,
            rx_packets: tstats.packets_in.max(0) as u64,
            tx_packets: tstats.packets_out.max(0) as u64,
            rx_drops: istats.errors_in.max(0) as u64,
            tx_drops: istats.errors_out.max(0) as u64,
            decrypt_errors: 0,
            handshakes: if connected_at > 0 { 1 } else { 0 },
            last_handshake_sec: connected_at,
            connected_at_sec: connected_at,
            uptime_sec: uptime,
            peer_count: if state == TunnelState::Connected { 1 } else { 0 },
            endpoint_resolved: ep,
            rtt_ms: -1,
            virtual_ip: vip,
        }
    }

    pub fn stop(&mut self) {
        self.shared.set_state(TunnelState::Stopping);
        self.shared.stop_flag.store(true, Ordering::SeqCst);
        self.shared.provide_tun_fd(-1);
        self.client.stop();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        self.shared.set_event_cb(None);
        ohos_netconn::disable_socket_protect();
        self.shared.set_state(TunnelState::Disconnected);
    }
}

impl Drop for OvpnSession {
    fn drop(&mut self) {
        self.stop();
    }
}

fn now_epoch_sec() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Returns true only while the session is actively preparing, connecting, connected, or reconnecting.
pub fn is_live_state(state: TunnelState) -> bool {
    matches!(
        state,
        TunnelState::Preparing
            | TunnelState::Connecting
            | TunnelState::Connected
            | TunnelState::Reconnecting
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terminal_and_failed_states_are_not_live() {
        assert!(!is_live_state(TunnelState::Disconnected));
        assert!(!is_live_state(TunnelState::Stopping));
        assert!(!is_live_state(TunnelState::Failed));
        assert!(is_live_state(TunnelState::Preparing));
        assert!(is_live_state(TunnelState::Connecting));
        assert!(is_live_state(TunnelState::Connected));
        assert!(is_live_state(TunnelState::Reconnecting));
    }

    #[test]
    fn shared_state_blocks_restart_after_finished_or_failed() {
        let shared = SharedState::new(1);
        shared.set_error(-401, "AUTH_FAILED");
        shared.set_state(TunnelState::Failed);
        shared.finished.store(true, Ordering::Release);
        assert!(!is_live_state(TunnelState::from_i32(
            shared.state.load(Ordering::SeqCst)
        )));
        assert!(shared.wait_for_tun_fd(Duration::from_millis(5)).is_none());
    }

    #[test]
    fn tun_builder_accepts_remote_address_and_early_tun_fd() {
        let shared = Arc::new(SharedState::new(42));
        let builder = BridgeTunBuilder {
            shared: Arc::clone(&shared),
        };
        assert!(builder.new_tunnel());
        assert!(builder.set_remote_address("192.0.2.1", false));
        assert!(builder.set_layer(3));
        assert!(!builder.set_layer(2));
        assert!(builder.set_allow_family(2, true));
        assert!(builder.set_allow_local_dns(true));
        assert!(builder.add_proxy_bypass("127.0.0.1"));
        assert!(builder.add_wins_server("10.0.0.1"));
        assert!(builder.set_proxy_http("127.0.0.1", 8080));
        assert!(builder.set_proxy_https("127.0.0.1", 8443));
        assert!(builder.set_proxy_auto_config_url("http://127.0.0.1/pac"));

        // Early fd delivered after clear_tun_fd() and before wait_for_tun_fd() must be preserved.
        shared.clear_tun_fd();
        shared.provide_tun_fd(17);
        assert_eq!(shared.wait_for_tun_fd(Duration::from_millis(50)), Some(17));
    }
}

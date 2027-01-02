use crate::config::{
    MeshPeerInfo, classify_conn_type, parse_easytier_input, validate_toml_strict,
};
use async_trait::async_trait;
use easytier::common::config::{ConfigLoader, TomlConfigLoader};
use easytier::common::global_ctx::GlobalCtxEvent;
use easytier::instance::factory::{
    NativeInstanceManager, native_compact_instance_manager_with_runtime,
    subscribe_native_instance_event,
};
use easytier::proto::api;
use easytier::socket_protector::{NativeSocketProtector, set_native_socket_protector};
use easytier_core::instance::manager::ConfigFileControl;
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::CString;
use std::io;
use std::os::raw::c_char;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::runtime::{Builder, Runtime};
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::Notify;
use uuid::Uuid;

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

struct OhosSocketProtector;

#[async_trait]
impl NativeSocketProtector for OhosSocketProtector {
    async fn protect(&self, socket_handle: u64) -> io::Result<()> {
        let fd = i32::try_from(socket_handle)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid socket fd"))?;
        ohos_netconn::protect_socket_fd_always(fd)
    }
}

/// Lazily initialized compact Tokio runtime (zero threads/RAM when EasyTier is unused).
struct RuntimeSlot {
    runtime: Runtime,
    manager: Arc<NativeInstanceManager>,
}

fn runtime_slot() -> &'static Mutex<Option<RuntimeSlot>> {
    static SLOT: OnceLock<Mutex<Option<RuntimeSlot>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

fn acquire_runtime() -> Result<Arc<NativeInstanceManager>, String> {
    let mut guard = runtime_slot()
        .lock()
        .map_err(|_| "runtime lock poisoned".to_string())?;
    if let Some(ref slot) = *guard {
        return Ok(Arc::clone(&slot.manager));
    }
    let runtime = Builder::new_multi_thread()
        .worker_threads(1)
        .max_blocking_threads(4)
        .thread_keep_alive(Duration::from_secs(10))
        .thread_stack_size(512 * 1024)
        .thread_name("wglink-et-rt")
        .enable_all()
        .build()
        .map_err(|e| format!("初始化 EasyTier Tokio 运行时失败: {e}"))?;
    let manager = Arc::new(native_compact_instance_manager_with_runtime(
        runtime.handle().clone(),
    ));
    ohos_netconn::enable_socket_protect();
    set_native_socket_protector(Some(Arc::new(OhosSocketProtector)));
    *guard = Some(RuntimeSlot {
        runtime,
        manager: Arc::clone(&manager),
    });
    Ok(manager)
}

fn with_runtime<R>(f: impl FnOnce(&Runtime, &Arc<NativeInstanceManager>) -> R) -> Option<R> {
    let guard = runtime_slot().lock().ok()?;
    let slot = guard.as_ref()?;
    Some(f(&slot.runtime, &slot.manager))
}

fn reclaim_runtime_if_idle() {
    let mut dropped: Option<RuntimeSlot> = None;
    if let Ok(mut guard) = runtime_slot().lock() {
        let is_empty = guard
            .as_ref()
            .map(|s| s.manager.instance_ids().is_empty())
            .unwrap_or(true);
        if is_empty {
            set_native_socket_protector(None);
            ohos_netconn::disable_socket_protect();
            dropped = guard.take();
        }
    }
    if let Some(slot) = dropped {
        drop(slot.manager);
        slot.runtime.shutdown_timeout(Duration::from_secs(2));
        flush_ohos_allocators();
    }
}

fn flush_ohos_allocators() {
    #[cfg(target_env = "ohos")]
    {
        unsafe extern "C" {
            fn mallopt(param: i32, value: i32) -> i32;
        }
        unsafe {
            // Only flush the current thread cache (M_FLUSH_THREAD_CACHE = -1002).
            // Do NOT mutate process-global M_DELAYED_FREE / M_OHOS_CONFIG allocator
            // modes while ArkTS, libuv, OpenVPN, or Tailscale Go may allocate concurrently.
            let _ = mallopt(-1002, 0);
        }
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
    pub mesh_peers: Vec<MeshPeerInfo>,
}

#[derive(Debug, Clone, Default)]
struct CachedEtStats {
    rx_bytes: u64,
    tx_bytes: u64,
    rx_packets: u64,
    tx_packets: u64,
    rtt_ms: i64,
    mesh_peers: Vec<MeshPeerInfo>,
}

struct SharedState {
    handle: u64,
    state: AtomicI32,
    error_code: AtomicI32,
    error_message: Mutex<String>,
    virtual_ip: Mutex<String>,
    endpoint_resolved: Mutex<String>,
    connected_at_sec: AtomicU64,
    stop_flag: AtomicBool,
    event_cb: AtomicPtr<()>,
    mtu: u16,
    last_routes: Mutex<Vec<String>>,
    cached_stats: Mutex<CachedEtStats>,
    refresh_notify: Arc<Notify>,
    tun_attached: AtomicBool,
    tun_ready: AtomicBool,
    tun_failed: AtomicBool,
}

impl SharedState {
    fn new(handle: u64, mtu: u16, endpoint_label: String, initial_vip: String) -> Self {
        Self {
            handle,
            state: AtomicI32::new(TunnelState::Preparing as i32),
            error_code: AtomicI32::new(0),
            error_message: Mutex::new(String::new()),
            virtual_ip: Mutex::new(initial_vip),
            endpoint_resolved: Mutex::new(endpoint_label),
            connected_at_sec: AtomicU64::new(0),
            stop_flag: AtomicBool::new(false),
            event_cb: AtomicPtr::new(std::ptr::null_mut()),
            mtu,
            last_routes: Mutex::new(Vec::new()),
            cached_stats: Mutex::new(CachedEtStats::default()),
            refresh_notify: Arc::new(Notify::new()),
            tun_attached: AtomicBool::new(false),
            tun_ready: AtomicBool::new(false),
            tun_failed: AtomicBool::new(false),
        }
    }

    fn set_error(&self, code: i32, msg: impl Into<String>) {
        let safe = sanitize_runtime_error(&msg.into());
        self.error_code.store(code, Ordering::SeqCst);
        if let Ok(mut guard) = self.error_message.lock() {
            *guard = safe.clone();
        }
        let payload = serde_json::json!({ "code": code, "message": safe }).to_string();
        self.emit_event("error", &payload);
    }

    fn set_state(&self, st: TunnelState) {
        let prev = self.state.swap(st as i32, Ordering::SeqCst);
        if prev != st as i32 {
            log_msg(
                4,
                &format!(
                    "[et] state {} -> {}",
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

    fn emit_tun_spec(&self, vip_cidr: &str, routes: &[String]) {
        let Some((ip, prefix_str)) = vip_cidr.split_once('/') else {
            return;
        };
        let prefix_length = prefix_str.parse::<i32>().unwrap_or(24);
        let mut route_objs = Vec::new();
        for r in routes {
            if let Some((addr, plen_str)) = r.split_once('/') {
                if let Ok(plen) = plen_str.parse::<i32>() {
                    route_objs.push(serde_json::json!({
                        "address": addr,
                        "prefixLength": plen,
                        "ipv6": addr.contains(':'),
                        "excluded": false,
                    }));
                }
            }
        }
        let spec = serde_json::json!({
            "sessionName": "easytier-mesh",
            "addresses": [{
                "address": ip,
                "prefixLength": prefix_length,
                "ipv6": false,
            }],
            "routes": route_objs,
            "dnsAddresses": [],
            "searchDomains": [],
            "mtu": self.mtu as i32,
            "allowIpv4": true,
            "allowIpv6": false,
        })
        .to_string();
        log_msg(
            4,
            &format!("[et] emit_tun_spec vip={vip_cidr} routes={route_count} ({routes:?})", route_count = route_objs.len()),
        );
        self.emit_event("tun_spec_ready", &spec);
    }
}

pub struct EasyTierSession {
    shared: Arc<SharedState>,
    toml_text: String,
    initial_vip_cidr: String,
    manual_routes: Vec<String>,
    instance_id: Option<Uuid>,
    manager: Arc<NativeInstanceManager>,
}

impl EasyTierSession {
    pub fn prepare(handle: u64, raw_config: &str, physical_net_id: i32) -> Result<Self, String> {
        let (summary, toml_text) = parse_easytier_input(raw_config)?;
        // Validate strict TOML syntax first so upstream error diagnostics can never leak secrets.
        let _ = validate_toml_strict(&toml_text)?;
        // Also validate via upstream TomlConfigLoader, mapping any error to a secret-free message.
        let _ = TomlConfigLoader::new_from_str(&toml_text)
            .map_err(|_| "EasyTier 配置校验失败（参数格式无效）".to_string())?;

        if physical_net_id > 0 {
            ohos_netconn::set_physical_net_id_hint(physical_net_id);
        }
        let manager = acquire_runtime()?;
        let initial_vip_cidr = if !summary.dhcp && !summary.virtual_ipv4.is_empty() {
            format!("{}/{}", summary.virtual_ipv4, summary.network_length)
        } else {
            String::new()
        };
        let ep_label = summary.peer_urls.first().cloned().unwrap_or_default();
        let shared = Arc::new(SharedState::new(
            handle,
            summary.mtu,
            ep_label,
            initial_vip_cidr.clone(),
        ));
        shared.set_state(TunnelState::Preparing);

        Ok(Self {
            shared,
            toml_text,
            initial_vip_cidr,
            manual_routes: summary.routes,
            instance_id: None,
            manager,
        })
    }

    pub fn set_event_cb(&self, cb: Option<SessionEventCallback>) {
        self.shared.set_event_cb(cb);
    }

    pub fn start(&mut self) -> Result<(), String> {
        if self.instance_id.is_some() {
            return Err("EasyTier 会话已启动".to_string());
        }
        let _ = validate_toml_strict(&self.toml_text)?;
        let cfg = TomlConfigLoader::new_from_str(&self.toml_text)
            .map_err(|_| "EasyTier 配置加载失败（参数格式无效）".to_string())?;
        let id = cfg.get_id();
        self.shared.stop_flag.store(false, Ordering::SeqCst);
        self.shared.tun_attached.store(false, Ordering::Release);
        self.shared.tun_ready.store(false, Ordering::Release);
        self.shared.tun_failed.store(false, Ordering::Release);
        self.shared.set_state(TunnelState::Connecting);

        self.manager
            .run_network_instance(cfg, ConfigFileControl::STATIC_CONFIG)
            .map_err(|e| {
                let safe = sanitize_runtime_error(&e.to_string());
                self.shared.set_error(-1, safe.clone());
                self.shared.set_state(TunnelState::Failed);
                format!("启动 EasyTier 实例失败: {safe}")
            })?;
        self.instance_id = Some(id);

        if !self.initial_vip_cidr.is_empty() {
            let mut init_routes = self.manual_routes.clone();
            normalize_routes(&mut init_routes);
            if let Ok(mut lr) = self.shared.last_routes.lock() {
                *lr = init_routes.clone();
            }
            self.shared
                .emit_tun_spec(&self.initial_vip_cidr, &init_routes);
        }

        // Subscribe to event-driven updates (DHCP IP assignment, proxy CIDRs, peers)
        if let Some(instance) = self.manager.instance(id) {
            if let Some(mut rx) = subscribe_native_instance_event(&instance) {
                let shared = Arc::clone(&self.shared);
                let manager = Arc::clone(&self.manager);
                let fallback_routes = self.manual_routes.clone();
                let _ = with_runtime(|rt, _| {
                    rt.spawn(async move {
                        while !shared.stop_flag.load(Ordering::SeqCst) {
                            match rx.recv().await {
                                Ok(ev) => match ev {
                                    GlobalCtxEvent::DhcpIpv4Changed(_, Some(inet)) => {
                                        let cidr = inet.to_string();
                                        log_msg(4, &format!("[et] DHCP assigned {cidr}"));
                                        if let Ok(mut vip) = shared.virtual_ip.lock() {
                                            *vip = cidr.clone();
                                        }
                                        let routes = collect_routes_for(&manager, id, &fallback_routes).await;
                                        if let Ok(mut lr) = shared.last_routes.lock() {
                                            *lr = routes.clone();
                                        }
                                        shared.emit_tun_spec(&cidr, &routes);
                                    }
                                    GlobalCtxEvent::ProxyCidrsUpdated(added, removed) => {
                                        let vip = shared
                                            .virtual_ip
                                            .lock()
                                            .map(|g| g.clone())
                                            .unwrap_or_default();
                                        if !vip.is_empty() {
                                            let mut routes =
                                                collect_routes_for(&manager, id, &fallback_routes).await;
                                            let added_strs: Vec<String> =
                                                added.iter().map(ToString::to_string).collect();
                                            let removed_strs: Vec<String> =
                                                removed.iter().map(ToString::to_string).collect();
                                            merge_proxy_cidrs_delta(
                                                &mut routes,
                                                &added_strs,
                                                &removed_strs,
                                                &fallback_routes,
                                            );
                                            if update_last_routes_if_changed(&shared, &routes) {
                                                shared.emit_tun_spec(&vip, &routes);
                                            }
                                        }
                                    }
                                    GlobalCtxEvent::PublicIpv6RoutesUpdated(_, _) => {
                                        let vip = shared
                                            .virtual_ip
                                            .lock()
                                            .map(|g| g.clone())
                                            .unwrap_or_default();
                                        if !vip.is_empty() {
                                            let routes =
                                                collect_routes_for(&manager, id, &fallback_routes).await;
                                            if update_last_routes_if_changed(&shared, &routes) {
                                                shared.emit_tun_spec(&vip, &routes);
                                            }
                                        }
                                    }
                                    GlobalCtxEvent::TunDeviceReady(dev) => {
                                        shared.tun_ready.store(true, Ordering::Release);
                                        shared.tun_failed.store(false, Ordering::Release);
                                        log_msg(4, &format!("[et] TUN device ready: {dev}"));
                                    }
                                    GlobalCtxEvent::TunDeviceError(_) => {
                                        shared.tun_ready.store(false, Ordering::Release);
                                        shared.tun_failed.store(true, Ordering::Release);
                                        shared.set_error(-2, "EasyTier 虚拟网卡初始化失败");
                                        shared.set_state(TunnelState::Failed);
                                    }
                                    GlobalCtxEvent::PeerConnAdded(_)
                                    | GlobalCtxEvent::PeerAdded(_) => {
                                        // Also sync remote proxy CIDRs in case peer routes arrived
                                        // before DHCP IP was ready or raced with ProxyCidrsUpdated.
                                        let vip = shared
                                            .virtual_ip
                                            .lock()
                                            .map(|g| g.clone())
                                            .unwrap_or_default();
                                        if !vip.is_empty() {
                                            let routes =
                                                collect_routes_for(&manager, id, &fallback_routes).await;
                                            if update_last_routes_if_changed(&shared, &routes) {
                                                shared.emit_tun_spec(&vip, &routes);
                                            }
                                        }
                                        // Gate Connected on confirmed TunDeviceReady (P1 #3).
                                        if shared.tun_ready.load(Ordering::Acquire)
                                            && !shared.tun_failed.load(Ordering::Acquire)
                                        {
                                            shared.set_state(TunnelState::Connected);
                                        }
                                    }
                                    _ => {}
                                },
                                Err(RecvError::Lagged(_)) => {
                                    refresh_snapshot_and_tun(&shared, &manager, id, &fallback_routes).await;
                                }
                                Err(RecvError::Closed) => break,
                            }
                        }
                    });
                });
            }
        }

        // Background async stats refresher so et_get_stats() NEVER calls rt.block_on()
        // on the ArkTS main thread (eliminates AppFreeze risk).
        {
            let shared = Arc::clone(&self.shared);
            let manager = Arc::clone(&self.manager);
            let fallback_routes = self.manual_routes.clone();
            let _ = with_runtime(|rt, _| {
                rt.spawn(async move {
                    let mut ticker = tokio::time::interval(Duration::from_secs(1));
                    while !shared.stop_flag.load(Ordering::SeqCst) {
                        tokio::select! {
                            _ = ticker.tick() => {},
                            _ = shared.refresh_notify.notified() => {},
                        }
                        if shared.stop_flag.load(Ordering::SeqCst) {
                            break;
                        }
                        refresh_snapshot_and_tun(&shared, &manager, id, &fallback_routes).await;
                    }
                });
            });
        }

        Ok(())
    }

    /// Borrow `tun_fd` from ArkTS (`close_fd_on_drop(false)` in EasyTier `virtual_nic.rs`).
    /// Does not mark `tun_ready` until EasyTier emits `GlobalCtxEvent::TunDeviceReady`.
    pub fn provide_tun_fd(&self, tun_fd: i32) -> Result<(), String> {
        let Some(id) = self.instance_id else {
            return Err("EasyTier 实例尚未启动".to_string());
        };
        if tun_fd < 0 {
            self.shared.tun_ready.store(false, Ordering::Release);
            self.shared.tun_failed.store(true, Ordering::Release);
            self.shared.set_error(-2, "无效的 TUN 文件描述符");
            self.shared.set_state(TunnelState::Failed);
            return Err("无效的 TUN 文件描述符".to_string());
        }
        self.shared.tun_ready.store(false, Ordering::Release);
        self.shared.tun_failed.store(false, Ordering::Release);
        self.manager.attach_tun_fd(id, tun_fd).map_err(|_| {
            self.shared.tun_failed.store(true, Ordering::Release);
            self.shared.set_error(-2, "EasyTier 挂载 TUN 句柄失败");
            self.shared.set_state(TunnelState::Failed);
            "EasyTier 挂载 TUN 句柄失败".to_string()
        })?;
        self.shared.tun_attached.store(true, Ordering::Release);
        log_msg(4, &format!("[et] queued borrowed tunFd={tun_fd} for {id}"));
        Ok(())
    }

    pub fn reconnect(&self) {
        let _ = ohos_netconn::refresh_physical_network();
        self.shared.set_state(TunnelState::Reconnecting);
        self.shared.refresh_notify.notify_one();
    }

    /// Non-blocking snapshot read: NEVER executes `rt.block_on()` on the caller thread.
    pub fn stats(&self) -> UnifiedStats {
        let vip = self
            .shared
            .virtual_ip
            .try_lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let err_msg = self
            .shared
            .error_message
            .try_lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let cached = self
            .shared
            .cached_stats
            .try_lock()
            .map(|g| g.clone())
            .unwrap_or_default();

        let effective_state = TunnelState::from_i32(self.shared.state.load(Ordering::SeqCst));
        let connected_at = self.shared.connected_at_sec.load(Ordering::SeqCst);
        let now = now_epoch_sec();
        let uptime = if connected_at > 0 && now >= connected_at {
            now - connected_at
        } else {
            0
        };
        let ep = self
            .shared
            .endpoint_resolved
            .try_lock()
            .map(|g| g.clone())
            .unwrap_or_default();

        UnifiedStats {
            protocol: 3,
            state: effective_state as i32,
            state_name: effective_state.as_str().to_string(),
            error_code: self.shared.error_code.load(Ordering::SeqCst),
            error_message: err_msg,
            rx_bytes: cached.rx_bytes,
            tx_bytes: cached.tx_bytes,
            rx_packets: cached.rx_packets,
            tx_packets: cached.tx_packets,
            rx_drops: 0,
            tx_drops: 0,
            decrypt_errors: 0,
            handshakes: if effective_state == TunnelState::Connected {
                1
            } else {
                0
            },
            last_handshake_sec: connected_at,
            connected_at_sec: connected_at,
            uptime_sec: uptime,
            peer_count: cached.mesh_peers.len(),
            endpoint_resolved: ep,
            rtt_ms: if cached.mesh_peers.is_empty() { -1 } else { cached.rtt_ms },
            virtual_ip: vip,
            mesh_peers: cached.mesh_peers,
        }
    }

    pub fn stop(&mut self) {
        self.shared.set_state(TunnelState::Stopping);
        self.shared.stop_flag.store(true, Ordering::SeqCst);
        self.shared.refresh_notify.notify_waiters();
        if let Some(id) = self.instance_id.take() {
            let _ = with_runtime(|rt, mgr| {
                let _ = rt.block_on(mgr.delete_network_instances([id]));
            });
        }
        self.shared.set_event_cb(None);
        self.shared.set_state(TunnelState::Disconnected);
        reclaim_runtime_if_idle();
    }
}

impl Drop for EasyTierSession {
    fn drop(&mut self) {
        self.stop();
    }
}

async fn refresh_snapshot_and_tun(
    shared: &Arc<SharedState>,
    manager: &Arc<NativeInstanceManager>,
    id: Uuid,
    fallback_routes: &[String],
) {
    let Ok(infos) = manager.collect_network_infos().await else {
        return;
    };
    let Some(info) = infos.get(&id) else {
        // Instance disappeared while not stopping -> clear tun_ready and report Disconnected.
        if !shared.stop_flag.load(Ordering::SeqCst) {
            shared.tun_ready.store(false, Ordering::Release);
            let cur = TunnelState::from_i32(shared.state.load(Ordering::SeqCst));
            if cur == TunnelState::Connected || cur == TunnelState::Reconnecting {
                shared.set_state(TunnelState::Disconnected);
            }
        }
        return;
    };

    if let Some(ref e) = info.error_msg {
        if !e.is_empty() {
            let safe = sanitize_runtime_error(e);
            if let Ok(mut g) = shared.error_message.lock() {
                *g = safe;
            }
        }
    }

    let mut vip = shared
        .virtual_ip
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let mut vip_updated = false;
    if let Some(ref my) = info.my_node_info {
        if let Some(ref inet) = my.virtual_ipv4 {
            let next_vip = inet.to_string();
            if next_vip != vip {
                vip = next_vip;
                vip_updated = true;
                if let Ok(mut g) = shared.virtual_ip.lock() {
                    *g = vip.clone();
                }
            }
        }
    }

    let mut rx_bytes = 0u64;
    let mut tx_bytes = 0u64;
    let mut rx_packets = 0u64;
    let mut tx_packets = 0u64;
    let mut min_rtt = -1i64;
    let mut conn_map: HashMap<u32, (u64, u64, u64, u64, i64, String, bool)> = HashMap::new();
    for peer in &info.peers {
        let has_direct = !peer.directly_connected_conns.is_empty();
        let mut p_rx = 0u64;
        let mut p_tx = 0u64;
        let mut p_rxp = 0u64;
        let mut p_txp = 0u64;
        let mut p_lat = -1i64;
        let mut p_proto = String::new();
        for conn in &peer.conns {
            if let Some(ref st) = conn.stats {
                p_rx = p_rx.saturating_add(st.rx_bytes);
                p_tx = p_tx.saturating_add(st.tx_bytes);
                p_rxp = p_rxp.saturating_add(st.rx_packets);
                p_txp = p_txp.saturating_add(st.tx_packets);
                if st.latency_us > 0 {
                    let ms = (st.latency_us / 1000).max(1) as i64;
                    if p_lat < 0 || ms < p_lat {
                        p_lat = ms;
                    }
                }
            }
            if p_proto.is_empty() {
                if let Some(ref t) = conn.tunnel {
                    p_proto = t.tunnel_type.clone();
                }
            }
        }
        rx_bytes = rx_bytes.saturating_add(p_rx);
        tx_bytes = tx_bytes.saturating_add(p_tx);
        rx_packets = rx_packets.saturating_add(p_rxp);
        tx_packets = tx_packets.saturating_add(p_txp);
        if p_lat > 0 && (min_rtt < 0 || p_lat < min_rtt) {
            min_rtt = p_lat;
        }
        conn_map.insert(
            peer.peer_id,
            (p_rx, p_tx, p_rxp, p_txp, p_lat, p_proto, has_direct),
        );
    }

    let mut mesh_peers: Vec<MeshPeerInfo> = Vec::new();
    let mut routes = fallback_routes.to_vec();
    for route in &info.routes {
        push_route_cidrs(&mut routes, route);
        let (prx, ptx, _, _, plat, pproto, has_direct) = conn_map
            .get(&route.peer_id)
            .cloned()
            .unwrap_or((0, 0, 0, 0, -1, String::new(), false));
        let latency_ms = if plat >= 0 {
            plat
        } else if route.path_latency > 0 {
            route.path_latency as i64
        } else {
            -1
        };
        let peer_vip = route
            .ipv4_addr
            .as_ref()
            .map(|inet| inet.to_string())
            .unwrap_or_default();
        let is_pub = route
            .feature_flag
            .as_ref()
            .map(|f| f.is_public_server)
            .unwrap_or(false);
        mesh_peers.push(MeshPeerInfo {
            peer_id: route.peer_id as u64,
            hostname: route.hostname.clone(),
            virtual_ip: peer_vip,
            latency_ms,
            conn_type: classify_conn_type(route.cost, has_direct),
            tunnel_proto: pproto,
            rx_bytes: prx,
            tx_bytes: ptx,
            proxy_cidrs: route.proxy_cidrs.clone(),
            is_public_server: is_pub,
        });
    }
    normalize_routes(&mut routes);

    if !vip.is_empty() && (vip_updated || update_last_routes_if_changed(shared, &routes)) {
        if let Ok(mut lr) = shared.last_routes.lock() {
            *lr = routes.clone();
        }
        shared.emit_tun_spec(&vip, &routes);
    }

    if let Ok(mut g) = shared.cached_stats.lock() {
        *g = CachedEtStats {
            rx_bytes,
            tx_bytes,
            rx_packets,
            tx_packets,
            rtt_ms: min_rtt,
            mesh_peers: mesh_peers.clone(),
        };
    }

    if !info.running {
        shared.tun_ready.store(false, Ordering::Release);
    }
    let cur = TunnelState::from_i32(shared.state.load(Ordering::SeqCst));
    let next = compute_et_effective_state(
        cur,
        info.running,
        shared.tun_ready.load(Ordering::Acquire),
        shared.tun_failed.load(Ordering::Acquire),
        !mesh_peers.is_empty() || !vip.is_empty(),
    );
    if next != cur {
        shared.set_state(next);
    }
}

async fn collect_routes_for(
    manager: &Arc<NativeInstanceManager>,
    id: Uuid,
    fallback: &[String],
) -> Vec<String> {
    let mut out = fallback.to_vec();
    if let Ok(infos) = manager.collect_network_infos().await {
        if let Some(info) = infos.get(&id) {
            for r in &info.routes {
                push_route_cidrs(&mut out, r);
            }
        }
    }
    normalize_routes(&mut out);
    out
}

fn normalize_routes(routes: &mut Vec<String>) {
    routes.retain(|c| !c.trim().is_empty());
    routes.sort();
    routes.dedup();
}

fn merge_proxy_cidrs_delta(
    routes: &mut Vec<String>,
    added: &[String],
    removed: &[String],
    fallback: &[String],
) {
    for rem in removed {
        if !fallback.iter().any(|f| f == rem) {
            routes.retain(|x| x != rem);
        }
    }
    for add in added {
        if !add.is_empty() && !routes.contains(add) {
            routes.push(add.clone());
        }
    }
    normalize_routes(routes);
}

fn update_last_routes_if_changed(shared: &SharedState, routes: &[String]) -> bool {
    shared
        .last_routes
        .lock()
        .map(|mut g| {
            if *g != routes {
                *g = routes.to_vec();
                true
            } else {
                false
            }
        })
        .unwrap_or(false)
}

fn push_route_cidrs(out: &mut Vec<String>, r: &api::instance::Route) {
    for cidr in &r.proxy_cidrs {
        if !cidr.is_empty() && !out.contains(cidr) {
            out.push(cidr.clone());
        }
    }
}

fn now_epoch_sec() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Gate EasyTier `Connected` transition strictly on confirmed TUN installation (`tun_ready`).
pub fn compute_et_effective_state(
    current: TunnelState,
    running: bool,
    tun_ready: bool,
    tun_failed: bool,
    has_peer_or_vip: bool,
) -> TunnelState {
    if matches!(
        current,
        TunnelState::Stopping | TunnelState::Disconnected | TunnelState::Failed
    ) {
        return current;
    }
    if tun_failed {
        return TunnelState::Failed;
    }
    if !running && matches!(current, TunnelState::Connected | TunnelState::Reconnecting) {
        return TunnelState::Disconnected;
    }
    if running && tun_ready && has_peer_or_vip {
        return TunnelState::Connected;
    }
    if current == TunnelState::Connected && !tun_ready {
        return TunnelState::Connecting;
    }
    current
}

/// Scrub potential TOML source lines, `network_secret`, or URI credentials from runtime errors.
pub fn sanitize_runtime_error(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("network_secret")
        || lower.contains("toml parse error")
        || (raw.contains('\n') && raw.contains(" | "))
    {
        return "EasyTier 配置或参数无效（详情已脱敏）".to_string();
    }
    let single = raw.lines().next().unwrap_or("").trim();
    if single.contains("://") && single.contains('@') {
        return "EasyTier 连接节点失败（含凭证的地址已脱敏）".to_string();
    }
    single.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn never_reports_connected_without_tun_ready() {
        assert_eq!(
            compute_et_effective_state(TunnelState::Connecting, true, false, false, true),
            TunnelState::Connecting
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Connecting, true, true, false, true),
            TunnelState::Connected
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Connecting, true, false, true, true),
            TunnelState::Failed
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Connected, true, false, false, true),
            TunnelState::Connecting
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Failed, true, true, false, true),
            TunnelState::Failed
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Connected, false, true, false, true),
            TunnelState::Disconnected
        );
        assert_eq!(
            compute_et_effective_state(TunnelState::Reconnecting, false, true, false, true),
            TunnelState::Disconnected
        );
    }

    #[test]
    fn scrubs_secret_from_runtime_errors() {
        let leaked = "TOML parse error at line 5, column 1\n  |\n5 | network_secret = \"top-secret\"\n  |";
        let scrubbed = sanitize_runtime_error(leaked);
        assert!(!scrubbed.contains("top-secret"));
        assert!(!scrubbed.contains("network_secret"));

        let uri_err = "connect failed: tcp://admin:pw123@host:11010?token=xyz";
        let scrubbed_uri = sanitize_runtime_error(uri_err);
        assert!(!scrubbed_uri.contains("pw123"));
        assert!(!scrubbed_uri.contains("token=xyz"));
    }

    #[test]
    fn merges_remote_proxy_cidrs_deterministically() {
        let fallback = vec!["10.99.0.0/24".to_string()];
        let mut routes = fallback.clone();
        let added = vec!["192.168.2.0/24".to_string(), "10.99.0.0/24".to_string()];
        let removed = vec!["10.99.0.0/24".to_string()];
        merge_proxy_cidrs_delta(&mut routes, &added, &removed, &fallback);
        assert_eq!(routes, vec!["10.99.0.0/24", "192.168.2.0/24"]);

        let rem_remote = vec!["192.168.2.0/24".to_string()];
        merge_proxy_cidrs_delta(&mut routes, &[], &rem_remote, &fallback);
        assert_eq!(routes, vec!["10.99.0.0/24"]);
    }
}

//! Shared HarmonyOS NEXT physical network detection and socket protection.
//!
//! Uses OHOS NDK `libnet_connection.so` (`OH_NetConn_BindSocket`) so OpenVPN and
//! EasyTier can protect outbound transport sockets directly from Rust worker
//! threads without synchronous Rust -> ArkTS callbacks.

use serde::Serialize;
use std::io;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock, RwLock};

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SocketProtectState {
    pub enabled: bool,
    pub physical_net_id: i32,
    pub ok_count: u64,
    pub err_count: u64,
    pub last_error: String,
    pub physical_dns_servers: Vec<String>,
}

static PROTECT_ENABLED: AtomicBool = AtomicBool::new(false);
static PROTECT_REFCOUNT: AtomicUsize = AtomicUsize::new(0);
static CACHED_PHYSICAL_NET_ID: AtomicI32 = AtomicI32::new(0);
static PROTECT_OK_COUNT: AtomicU64 = AtomicU64::new(0);
static PROTECT_ERR_COUNT: AtomicU64 = AtomicU64::new(0);

fn last_error_slot() -> &'static Mutex<String> {
    static SLOT: OnceLock<Mutex<String>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(String::new()))
}

fn physical_dns_slot() -> &'static RwLock<Vec<SocketAddr>> {
    static SLOT: OnceLock<RwLock<Vec<SocketAddr>>> = OnceLock::new();
    SLOT.get_or_init(|| RwLock::new(Vec::new()))
}

#[cfg(target_env = "ohos")]
fn set_last_error(msg: String) {
    if let Ok(mut guard) = last_error_slot().lock() {
        *guard = msg;
    }
}

fn clear_last_error() {
    if let Ok(mut guard) = last_error_slot().lock() {
        guard.clear();
    }
}

pub fn physical_dns_servers() -> Vec<SocketAddr> {
    if let Ok(guard) = physical_dns_slot().read() {
        if !guard.is_empty() {
            return guard.clone();
        }
    }
    let _ = refresh_physical_network();
    physical_dns_slot()
        .read()
        .map(|g| g.clone())
        .unwrap_or_default()
}

pub fn socket_protect_state() -> SocketProtectState {
    let last_error = last_error_slot()
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let dns = physical_dns_slot()
        .read()
        .map(|g| g.iter().map(ToString::to_string).collect())
        .unwrap_or_default();
    SocketProtectState {
        enabled: PROTECT_ENABLED.load(Ordering::Acquire),
        physical_net_id: CACHED_PHYSICAL_NET_ID.load(Ordering::Acquire),
        ok_count: PROTECT_OK_COUNT.load(Ordering::Acquire),
        err_count: PROTECT_ERR_COUNT.load(Ordering::Acquire),
        last_error,
        physical_dns_servers: dns,
    }
}

pub fn refresh_physical_network() -> i32 {
    platform::query_physical_net_id()
}

pub fn enable_socket_protect() -> SocketProtectState {
    let prev = PROTECT_REFCOUNT.fetch_add(1, Ordering::AcqRel);
    if prev == 0 {
        PROTECT_ENABLED.store(true, Ordering::Release);
        platform::ensure_callback_registered();
        let _ = platform::query_physical_net_id();
    }
    socket_protect_state()
}

pub fn disable_socket_protect() -> SocketProtectState {
    let mut prev = PROTECT_REFCOUNT.load(Ordering::Acquire);
    while prev > 0 {
        match PROTECT_REFCOUNT.compare_exchange_weak(
            prev,
            prev - 1,
            Ordering::AcqRel,
            Ordering::Acquire,
        ) {
            Ok(_) => {
                if prev == 1 {
                    PROTECT_ENABLED.store(false, Ordering::Release);
                    platform::unregister_callback();
                }
                break;
            }
            Err(actual) => prev = actual,
        }
    }
    socket_protect_state()
}

pub fn protect_socket_fd(fd: i32) -> io::Result<()> {
    if fd < 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "negative socket fd",
        ));
    }
    if !PROTECT_ENABLED.load(Ordering::Acquire) {
        // Still allow callers that call protect directly to bind when enabled.
        return Ok(());
    }
    platform::bind_socket_to_physical(fd)
}

pub fn protect_socket_fd_always(fd: i32) -> io::Result<()> {
    if fd < 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "negative socket fd",
        ));
    }
    platform::bind_socket_to_physical(fd)
}

/// Hint the current physical network ID from ArkTS (`0` clears stale cache on net loss).
pub fn set_physical_net_id_hint(net_id: i32) {
    if net_id >= 0 {
        CACHED_PHYSICAL_NET_ID.store(net_id, Ordering::Release);
    }
}

#[cfg(target_env = "ohos")]
mod platform {
    use super::*;
    use std::ffi::CStr;
    use std::net::IpAddr;
    use std::os::raw::c_char;

    const NETCONN_MAX_NET_SIZE: usize = 32;
    const NETCONN_MAX_BEARER_TYPE_SIZE: usize = 32;
    const NETCONN_MAX_CAP_SIZE: usize = 32;
    const NETCONN_MAX_ADDR_SIZE: usize = 32;
    const NETCONN_MAX_ROUTE_SIZE: usize = 64;
    const NETCONN_MAX_EXCLUSION_SIZE: usize = 256;
    const NETCONN_MAX_STR_LEN: usize = 256;

    const NETCONN_CAP_INTERNET: i32 = 12;
    const NETCONN_BEARER_VPN: i32 = 4;

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default)]
    struct NetConnNetHandle {
        net_id: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnNetCapabilities {
        link_up_bandwidth_kbps: u32,
        link_down_bandwidth_kbps: u32,
        net_caps: [i32; NETCONN_MAX_CAP_SIZE],
        net_caps_size: i32,
        bearer_types: [i32; NETCONN_MAX_BEARER_TYPE_SIZE],
        bearer_types_size: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnNetAddr {
        family: u8,
        prefixlen: u8,
        port: u8,
        address: [c_char; NETCONN_MAX_STR_LEN],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnRoute {
        iface: [c_char; NETCONN_MAX_STR_LEN],
        destination: NetConnNetAddr,
        gateway: NetConnNetAddr,
        has_gateway: i32,
        is_default_route: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnHttpProxy {
        host: [c_char; NETCONN_MAX_STR_LEN],
        exclusion_list: [[c_char; NETCONN_MAX_STR_LEN]; NETCONN_MAX_EXCLUSION_SIZE],
        exclusion_list_size: i32,
        port: u16,
    }

    #[repr(C)]
    struct NetConnConnectionProperties {
        iface_name: [c_char; NETCONN_MAX_STR_LEN],
        domain: [c_char; NETCONN_MAX_STR_LEN],
        tcp_buffer_sizes: [c_char; NETCONN_MAX_STR_LEN],
        mtu: u16,
        net_addr_list: [NetConnNetAddr; NETCONN_MAX_ADDR_SIZE],
        net_addr_list_size: i32,
        dns_list: [NetConnNetAddr; NETCONN_MAX_ADDR_SIZE],
        dns_list_size: i32,
        route_list: [NetConnRoute; NETCONN_MAX_ROUTE_SIZE],
        route_list_size: i32,
        http_proxy: NetConnHttpProxy,
    }

    #[repr(C)]
    struct NetConnNetHandleList {
        net_handles: [NetConnNetHandle; NETCONN_MAX_NET_SIZE],
        net_handle_list_size: i32,
    }

    #[repr(C)]
    struct NetConnNetConnCallback {
        on_network_available: Option<unsafe extern "C" fn(*mut NetConnNetHandle)>,
        on_net_capabilities_change:
            Option<unsafe extern "C" fn(*mut NetConnNetHandle, *mut NetConnNetCapabilities)>,
        on_connetion_properties:
            Option<unsafe extern "C" fn(*mut NetConnNetHandle, *mut NetConnConnectionProperties)>,
        on_net_lost: Option<unsafe extern "C" fn(*mut NetConnNetHandle)>,
        on_net_unavailable: Option<unsafe extern "C" fn()>,
        on_net_block_status_change: Option<unsafe extern "C" fn(*mut NetConnNetHandle, bool)>,
    }

    #[link(name = "net_connection")]
    extern "C" {
        fn OH_NetConn_GetDefaultNet(net_handle: *mut NetConnNetHandle) -> i32;
        fn OH_NetConn_GetAllNets(net_handle_list: *mut NetConnNetHandleList) -> i32;
        fn OH_NetConn_GetNetCapabilities(
            net_handle: *mut NetConnNetHandle,
            net_capabilities: *mut NetConnNetCapabilities,
        ) -> i32;
        fn OH_NetConn_GetConnectionProperties(
            net_handle: *mut NetConnNetHandle,
            prop: *mut NetConnConnectionProperties,
        ) -> i32;
        fn OH_NetConn_BindSocket(socket_fd: i32, net_handle: *mut NetConnNetHandle) -> i32;
        fn OH_NetConn_RegisterDefaultNetConnCallback(
            callback: *mut NetConnNetConnCallback,
            callback_id: *mut u32,
        ) -> i32;
        fn OH_NetConn_UnregisterNetConnCallback(callback_id: u32) -> i32;
    }

    fn callback_id_slot() -> &'static Mutex<Option<u32>> {
        static SLOT: OnceLock<Mutex<Option<u32>>> = OnceLock::new();
        SLOT.get_or_init(|| Mutex::new(None))
    }

    fn is_non_vpn_physical(net_id: i32, require_internet: bool) -> bool {
        if net_id <= 0 {
            return false;
        }
        let mut handle = NetConnNetHandle { net_id };
        let mut caps: NetConnNetCapabilities = unsafe { std::mem::zeroed() };
        let rc = unsafe { OH_NetConn_GetNetCapabilities(&mut handle, &mut caps) };
        if rc != 0 {
            return !require_internet;
        }
        let bearer_len = (caps.bearer_types_size.max(0) as usize).min(NETCONN_MAX_BEARER_TYPE_SIZE);
        for &bearer in &caps.bearer_types[..bearer_len] {
            if bearer == NETCONN_BEARER_VPN {
                return false;
            }
        }
        if !require_internet {
            return true;
        }
        let cap_len = (caps.net_caps_size.max(0) as usize).min(NETCONN_MAX_CAP_SIZE);
        caps.net_caps[..cap_len].contains(&NETCONN_CAP_INTERNET)
    }

    fn update_dns_from_handle(net_id: i32) {
        if net_id <= 0 {
            if let Ok(mut guard) = physical_dns_slot().write() {
                guard.clear();
            }
            return;
        }
        let mut handle = NetConnNetHandle { net_id };
        // Heap-allocate (~80 KiB) to avoid touching compact 512 KiB worker stacks.
        let mut prop: Box<NetConnConnectionProperties> = unsafe {
            let layout = std::alloc::Layout::new::<NetConnConnectionProperties>();
            let ptr = std::alloc::alloc_zeroed(layout) as *mut NetConnConnectionProperties;
            if ptr.is_null() {
                std::alloc::handle_alloc_error(layout);
            }
            Box::from_raw(ptr)
        };
        let rc = unsafe { OH_NetConn_GetConnectionProperties(&mut handle, prop.as_mut()) };
        if rc != 0 {
            return;
        }
        let count = (prop.dns_list_size.max(0) as usize).min(NETCONN_MAX_ADDR_SIZE);
        let mut servers = Vec::new();
        for addr in &prop.dns_list[..count] {
            let raw = unsafe { CStr::from_ptr(addr.address.as_ptr()) };
            if let Ok(s) = raw.to_str() {
                if let Ok(ip) = s.trim().parse::<IpAddr>() {
                    if !ip.is_loopback() && !ip.is_unspecified() {
                        let sa = SocketAddr::new(ip, 53);
                        if !servers.contains(&sa) {
                            servers.push(sa);
                        }
                    }
                }
            }
        }
        if let Ok(mut guard) = physical_dns_slot().write() {
            *guard = servers;
        }
    }

    pub fn query_physical_net_id() -> i32 {
        let mut handle = NetConnNetHandle { net_id: 0 };
        let rc = unsafe { OH_NetConn_GetDefaultNet(&mut handle) };
        if rc == 0 && handle.net_id > 0 && is_non_vpn_physical(handle.net_id, false) {
            CACHED_PHYSICAL_NET_ID.store(handle.net_id, Ordering::Release);
            update_dns_from_handle(handle.net_id);
            return handle.net_id;
        }

        let mut list: NetConnNetHandleList = unsafe { std::mem::zeroed() };
        let rc_all = unsafe { OH_NetConn_GetAllNets(&mut list) };
        if rc_all == 0 {
            let count = (list.net_handle_list_size.max(0) as usize).min(NETCONN_MAX_NET_SIZE);
            for item in &list.net_handles[..count] {
                if is_non_vpn_physical(item.net_id, true) {
                    CACHED_PHYSICAL_NET_ID.store(item.net_id, Ordering::Release);
                    update_dns_from_handle(item.net_id);
                    return item.net_id;
                }
            }
        }

        CACHED_PHYSICAL_NET_ID.store(0, Ordering::Release);
        0
    }

    unsafe extern "C" fn on_network_available(net_handle: *mut NetConnNetHandle) {
        if net_handle.is_null() {
            return;
        }
        let net_id = (*net_handle).net_id;
        if net_id > 0 && is_non_vpn_physical(net_id, false) {
            CACHED_PHYSICAL_NET_ID.store(net_id, Ordering::Release);
            update_dns_from_handle(net_id);
        }
    }

    unsafe extern "C" fn on_net_lost(net_handle: *mut NetConnNetHandle) {
        if net_handle.is_null() {
            return;
        }
        let lost_id = (*net_handle).net_id;
        let _ = CACHED_PHYSICAL_NET_ID.compare_exchange(
            lost_id,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
    }

    unsafe extern "C" fn on_net_unavailable() {
        CACHED_PHYSICAL_NET_ID.store(0, Ordering::Release);
    }

    pub fn ensure_callback_registered() {
        let Ok(mut guard) = callback_id_slot().lock() else {
            return;
        };
        if guard.is_some() {
            return;
        }
        let mut cb = NetConnNetConnCallback {
            on_network_available: Some(on_network_available),
            on_net_capabilities_change: None,
            on_connetion_properties: None,
            on_net_lost: Some(on_net_lost),
            on_net_unavailable: Some(on_net_unavailable),
            on_net_block_status_change: None,
        };
        let mut id: u32 = 0;
        let rc = unsafe { OH_NetConn_RegisterDefaultNetConnCallback(&mut cb, &mut id) };
        if rc == 0 {
            *guard = Some(id);
        } else {
            set_last_error(format!("OH_NetConn_RegisterDefaultNetConnCallback rc={rc}"));
        }
    }

    pub fn unregister_callback() {
        let Ok(mut guard) = callback_id_slot().lock() else {
            return;
        };
        if let Some(id) = guard.take() {
            let _ = unsafe { OH_NetConn_UnregisterNetConnCallback(id) };
        }
    }

    pub fn bind_socket_to_physical(fd: i32) -> io::Result<()> {
        let mut net_id = CACHED_PHYSICAL_NET_ID.load(Ordering::Acquire);
        if net_id <= 0 {
            net_id = query_physical_net_id();
        }
        if net_id <= 0 {
            return Ok(());
        }
        let mut handle = NetConnNetHandle { net_id };
        let mut rc = unsafe { OH_NetConn_BindSocket(fd, &mut handle) };
        if rc != 0 {
            let refreshed = query_physical_net_id();
            if refreshed > 0 && refreshed != net_id {
                let mut retry_handle = NetConnNetHandle { net_id: refreshed };
                rc = unsafe { OH_NetConn_BindSocket(fd, &mut retry_handle) };
                net_id = refreshed;
            }
        }
        if rc == 0 {
            PROTECT_OK_COUNT.fetch_add(1, Ordering::Relaxed);
            clear_last_error();
            Ok(())
        } else {
            PROTECT_ERR_COUNT.fetch_add(1, Ordering::Relaxed);
            let msg = format!("OH_NetConn_BindSocket(fd={fd}, netId={net_id}) rc={rc}");
            set_last_error(msg.clone());
            Err(io::Error::new(io::ErrorKind::Other, msg))
        }
    }
}

#[cfg(not(target_env = "ohos"))]
mod platform {
    use super::*;

    pub fn query_physical_net_id() -> i32 {
        CACHED_PHYSICAL_NET_ID.load(Ordering::Acquire)
    }

    pub fn ensure_callback_registered() {}

    pub fn unregister_callback() {}

    pub fn bind_socket_to_physical(_fd: i32) -> io::Result<()> {
        PROTECT_OK_COUNT.fetch_add(1, Ordering::Relaxed);
        clear_last_error();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enable_protect_and_disable_roundtrip() {
        let st = enable_socket_protect();
        assert!(st.enabled);
        protect_socket_fd(7).expect("stub protect should succeed");
        assert!(protect_socket_fd(-1).is_err());
        let after = socket_protect_state();
        assert!(after.ok_count >= 1);
        assert_eq!(after.err_count, 0);
        let dis = disable_socket_protect();
        assert!(!dis.enabled);
    }

    #[test]
    fn net_id_hint_updates_cache() {
        set_physical_net_id_hint(108);
        assert_eq!(refresh_physical_network(), 108);
        set_physical_net_id_hint(0);
        assert_eq!(refresh_physical_network(), 0);
    }

    #[test]
    fn protect_refcount_prevents_premature_disable() {
        // Drain any leftover count from parallel tests safely
        while PROTECT_REFCOUNT.load(Ordering::Acquire) > 0 {
            disable_socket_protect();
        }
        let s1 = enable_socket_protect();
        assert!(s1.enabled);
        let s2 = enable_socket_protect();
        assert!(s2.enabled);
        let after_one_drop = disable_socket_protect();
        assert!(after_one_drop.enabled, "second holder still active");
        let after_last_drop = disable_socket_protect();
        assert!(!after_last_drop.enabled, "last holder released");
        // Extra disable must not underflow
        let extra = disable_socket_protect();
        assert!(!extra.enabled);
    }
}

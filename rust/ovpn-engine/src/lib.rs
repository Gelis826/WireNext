pub mod parser;
pub mod session;

use crate::parser::parse_ovpn_summary;
use crate::session::{
    LogCallback, OvpnSession, OvpnSessionOptions, SessionEventCallback, set_log_callback,
};
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::catch_unwind;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn registry() -> &'static Mutex<HashMap<u64, OvpnSession>> {
    static MAP: OnceLock<Mutex<HashMap<u64, OvpnSession>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(HashMap::new()))
}

fn to_c_json<T: Serialize>(value: &T) -> *mut c_char {
    let json = serde_json::to_string(value).unwrap_or_else(|_| "{\"ok\":false}".to_string());
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false}").unwrap())
        .into_raw()
}

fn err_json(msg: &str) -> *mut c_char {
    #[derive(Serialize)]
    struct ErrResp<'a> {
        ok: bool,
        error: &'a str,
    }
    to_c_json(&ErrResp {
        ok: false,
        error: msg,
    })
}

unsafe fn read_cstr<'a>(ptr: *const c_char) -> Result<&'a str, &'static str> {
    if ptr.is_null() {
        return Err("null string pointer");
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| "invalid UTF-8 string")
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_set_log_cb(cb: Option<LogCallback>) {
    set_log_callback(cb);
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_engine_version() -> *mut c_char {
    CString::new("ovpn-engine/0.1.0 (openvpn3-core 3.11.7 + rustls)")
        .unwrap()
        .into_raw()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ovpn_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ovpn_parse_profile(ovpn_text: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    struct Resp {
        ok: bool,
        protocol: &'static str,
        summary: Option<crate::parser::OvpnSummary>,
        error: String,
    }
    catch_unwind(|| {
        let text = match unsafe { read_cstr(ovpn_text) } {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        match parse_ovpn_summary(text) {
            Ok(summary) => to_c_json(&Resp {
                ok: true,
                protocol: "openvpn",
                summary: Some(summary),
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                protocol: "openvpn",
                summary: None,
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in ovpn_parse_profile"))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ovpn_prepare_session(
    ovpn_text: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        handle: u64,
        udp_fds: Vec<i32>,
        mode: &'static str,
        error: String,
    }
    catch_unwind(|| {
        let text = match unsafe { read_cstr(ovpn_text) } {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        let opts_str = if options_json.is_null() {
            "{}"
        } else {
            match unsafe { read_cstr(options_json) } {
                Ok(v) if !v.trim().is_empty() => v,
                _ => "{}",
            }
        };
        let opts: OvpnSessionOptions = match serde_json::from_str(opts_str) {
            Ok(v) => v,
            Err(e) => return err_json(&format!("OpenVPN 会话参数无效: {e}")),
        };
        let handle = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        match OvpnSession::prepare(handle, text, opts) {
            Ok(session) => {
                if let Ok(mut map) = registry().lock() {
                    map.insert(handle, session);
                }
                to_c_json(&Resp {
                    ok: true,
                    handle,
                    udp_fds: vec![],
                    mode: "dynamic_tun",
                    error: String::new(),
                })
            }
            Err(e) => to_c_json(&Resp {
                ok: false,
                handle: 0,
                udp_fds: vec![],
                mode: "dynamic_tun",
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in ovpn_prepare_session"))
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_set_event_cb(handle: u64, cb: Option<SessionEventCallback>) -> c_int {
    catch_unwind(|| {
        if let Ok(map) = registry().lock() {
            if let Some(session) = map.get(&handle) {
                session.set_event_cb(cb);
                return 0;
            }
        }
        -1
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_start_session(handle: u64) -> *mut c_char {
    #[derive(Serialize)]
    struct Resp {
        ok: bool,
        error: String,
    }
    catch_unwind(|| {
        let mut map = match registry().lock() {
            Ok(m) => m,
            Err(_) => return err_json("registry lock poisoned"),
        };
        let Some(session) = map.get_mut(&handle) else {
            return err_json("无效的 OpenVPN 会话句柄");
        };
        match session.start() {
            Ok(()) => to_c_json(&Resp {
                ok: true,
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in ovpn_start_session"))
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_provide_tun_fd(handle: u64, tun_fd: c_int) -> c_int {
    catch_unwind(|| {
        if let Ok(map) = registry().lock() {
            if let Some(session) = map.get(&handle) {
                session.provide_tun_fd(tun_fd);
                return 0;
            }
        }
        -1
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_reconnect_session(handle: u64) -> c_int {
    catch_unwind(|| {
        if let Ok(map) = registry().lock() {
            if let Some(session) = map.get(&handle) {
                session.reconnect();
                return 0;
            }
        }
        -1
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_get_stats(handle: u64) -> *mut c_char {
    catch_unwind(|| {
        let map = match registry().lock() {
            Ok(m) => m,
            Err(_) => return err_json("registry lock poisoned"),
        };
        let Some(session) = map.get(&handle) else {
            return err_json("无效的 OpenVPN 会话句柄");
        };
        to_c_json(&session.stats())
    })
    .unwrap_or_else(|_| err_json("panic in ovpn_get_stats"))
}

#[unsafe(no_mangle)]
pub extern "C" fn ovpn_stop_session(handle: u64) -> c_int {
    catch_unwind(|| {
        let session_opt = if let Ok(mut map) = registry().lock() {
            map.remove(&handle)
        } else {
            return -1;
        };
        if let Some(mut session) = session_opt {
            session.stop();
            0
        } else {
            -2
        }
    })
    .unwrap_or(-1)
}

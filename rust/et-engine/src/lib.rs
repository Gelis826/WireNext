pub mod config;
pub mod session;

use crate::config::parse_easytier_input;
use crate::session::{EasyTierSession, LogCallback, SessionEventCallback, set_log_callback};
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::catch_unwind;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn registry() -> &'static Mutex<HashMap<u64, EasyTierSession>> {
    static MAP: OnceLock<Mutex<HashMap<u64, EasyTierSession>>> = OnceLock::new();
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
pub extern "C" fn et_set_log_cb(cb: Option<LogCallback>) {
    set_log_callback(cb);
}

#[unsafe(no_mangle)]
pub extern "C" fn et_engine_version() -> *mut c_char {
    CString::new("et-engine/0.1.0 (easytier 2.7.2)")
        .unwrap()
        .into_raw()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn et_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn et_parse_profile(raw_text: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    struct Resp {
        ok: bool,
        protocol: &'static str,
        summary: Option<crate::config::EasyTierSummary>,
        error: String,
    }
    catch_unwind(|| {
        let text = match unsafe { read_cstr(raw_text) } {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        match parse_easytier_input(text) {
            Ok((summary, _)) => to_c_json(&Resp {
                ok: true,
                protocol: "easytier",
                summary: Some(summary),
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                protocol: "easytier",
                summary: None,
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in et_parse_profile"))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn et_prepare_session(
    raw_text: *const c_char,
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
        let text = match unsafe { read_cstr(raw_text) } {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        let mut physical_net_id = 0i32;
        if !options_json.is_null() {
            if let Ok(opts_str) = unsafe { read_cstr(options_json) } {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(opts_str) {
                    physical_net_id = v
                        .get("physicalNetId")
                        .and_then(|x| x.as_i64())
                        .unwrap_or(0) as i32;
                }
            }
        }
        let handle = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        match EasyTierSession::prepare(handle, text, physical_net_id) {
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
    .unwrap_or_else(|_| err_json("panic in et_prepare_session"))
}

#[unsafe(no_mangle)]
pub extern "C" fn et_set_event_cb(handle: u64, cb: Option<SessionEventCallback>) -> c_int {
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
pub extern "C" fn et_start_session(handle: u64) -> *mut c_char {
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
            return err_json("无效的 EasyTier 会话句柄");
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
    .unwrap_or_else(|_| err_json("panic in et_start_session"))
}

#[unsafe(no_mangle)]
pub extern "C" fn et_provide_tun_fd(handle: u64, tun_fd: c_int) -> c_int {
    catch_unwind(|| {
        if let Ok(map) = registry().lock() {
            if let Some(session) = map.get(&handle) {
                return if session.provide_tun_fd(tun_fd).is_ok() {
                    0
                } else {
                    -2
                };
            }
        }
        -1
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "C" fn et_reconnect_session(handle: u64) -> c_int {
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
pub extern "C" fn et_get_stats(handle: u64) -> *mut c_char {
    catch_unwind(|| {
        let map = match registry().lock() {
            Ok(m) => m,
            Err(_) => return err_json("registry lock poisoned"),
        };
        let Some(session) = map.get(&handle) else {
            return err_json("无效的 EasyTier 会话句柄");
        };
        to_c_json(&session.stats())
    })
    .unwrap_or_else(|_| err_json("panic in et_get_stats"))
}

#[unsafe(no_mangle)]
pub extern "C" fn et_stop_session(handle: u64) -> c_int {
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

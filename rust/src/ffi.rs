use crate::config::{
    derive_public_key_b64, extract_raw_interface_addresses, generate_keypair, parse_config,
};
use crate::engine::{ResolvedEndpoint, TunnelEngine};
use crate::log::{set_log_callback, LogCallback};
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::{PublicKey as X25519Public, StaticSecret as X25519Secret};
use rand_core::OsRng;
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::catch_unwind;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn registry() -> &'static Mutex<HashMap<u64, TunnelEngine>> {
    static MAP: OnceLock<Mutex<HashMap<u64, TunnelEngine>>> = OnceLock::new();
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
    CStr::from_ptr(ptr)
        .to_str()
        .map_err(|_| "invalid UTF-8 string")
}

#[no_mangle]
pub extern "C" fn wg_set_log_cb(cb: Option<LogCallback>) {
    set_log_callback(cb);
}

#[no_mangle]
pub extern "C" fn wg_version() -> *mut c_char {
    CString::new(concat!("wgcore/", env!("CARGO_PKG_VERSION"), " (boringtun 0.7)"))
        .unwrap()
        .into_raw()
}

/// Free any string returned by wg_* FFI functions.
#[no_mangle]
pub unsafe extern "C" fn wg_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

/// Phase 0 self-test: create & destroy boringtun::noise::Tunn N times with random keys.
/// Returns 0 on success, negative error code on failure.
#[no_mangle]
pub extern "C" fn wg_selftest_tunn(iterations: u32) -> c_int {
    let res = catch_unwind(|| {
        let count = iterations.clamp(1, 1000);
        for i in 0..count {
            let local = X25519Secret::random_from_rng(OsRng);
            let peer_secret = X25519Secret::random_from_rng(OsRng);
            let peer_pub = X25519Public::from(&peer_secret);
            let mut tunn = Tunn::new(local, peer_pub, Some([i as u8; 32]), None, (i + 1) << 2, None);
            let mut out = [0u8; 256];
            match tunn.format_handshake_initiation(&mut out, false) {
                TunnResult::WriteToNetwork(pkt) if pkt.len() == 148 => {}
                _ => return -2,
            }
        }
        0
    });
    res.unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn wg_generate_keypair() -> *mut c_char {
    catch_unwind(|| {
        let kp = generate_keypair();
        to_c_json(&kp)
    })
    .unwrap_or_else(|_| err_json("panic in generate_keypair"))
}

#[no_mangle]
pub unsafe extern "C" fn wg_derive_public_key(priv_b64: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        public_key: String,
        error: String,
    }
    catch_unwind(|| {
        let s = match read_cstr(priv_b64) {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        match derive_public_key_b64(s) {
            Ok(pk) => to_c_json(&Resp {
                ok: true,
                public_key: pk,
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                public_key: String::new(),
                error: e.to_string(),
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in derive_public_key"))
}

/// Parse and strictly validate a `.conf` document.
/// Returns safe ConfigSummary (NO PrivateKey/PresharedKey in output!).
#[no_mangle]
pub unsafe extern "C" fn wg_parse_config(conf_text: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        summary: Option<crate::config::ConfigSummary>,
        raw_addresses: Vec<String>,
        error: String,
    }
    catch_unwind(|| {
        let text = match read_cstr(conf_text) {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        match parse_config(text) {
            Ok(cfg) => {
                let raw_addresses = extract_raw_interface_addresses(text);
                let mut summary = cfg.to_summary();
                if !raw_addresses.is_empty() {
                    summary.addresses = raw_addresses.clone();
                }
                to_c_json(&Resp {
                    ok: true,
                    summary: Some(summary),
                    raw_addresses,
                    error: String::new(),
                })
            }
            Err(e) => to_c_json(&Resp {
                ok: false,
                summary: None,
                raw_addresses: vec![],
                error: e.to_string(),
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in parse_config"))
}

/// Phase 1 start: validate config, create UDP socket(s), return handle + udpFds for ArkTS protect().
#[no_mangle]
pub unsafe extern "C" fn wg_prepare_tunnel(
    conf_text: *const c_char,
    resolved_json: *const c_char,
) -> *mut c_char {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        handle: u64,
        udp_fds: Vec<i32>,
        error: String,
    }
    catch_unwind(|| {
        let text = match read_cstr(conf_text) {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        let resolved_str = if resolved_json.is_null() {
            "[]"
        } else {
            match read_cstr(resolved_json) {
                Ok(v) if !v.trim().is_empty() => v,
                _ => "[]",
            }
        };
        let resolved: Vec<ResolvedEndpoint> = match serde_json::from_str(resolved_str) {
            Ok(v) => v,
            Err(e) => return err_json(&format!("resolvedEndpoints JSON 无效: {}", e)),
        };

        match TunnelEngine::prepare(text, &resolved) {
            Ok((engine, fds)) => {
                let handle = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
                if let Ok(mut map) = registry().lock() {
                    map.insert(handle, engine);
                }
                to_c_json(&Resp {
                    ok: true,
                    handle,
                    udp_fds: fds,
                    error: String::new(),
                })
            }
            Err(e) => to_c_json(&Resp {
                ok: false,
                handle: 0,
                udp_fds: vec![],
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in prepare_tunnel"))
}

/// Phase 2 start: borrow tunFd and start poll event loop + initial handshake.
#[no_mangle]
pub extern "C" fn wg_start_tunnel(handle: u64, tun_fd: c_int) -> *mut c_char {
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
        let Some(engine) = map.get_mut(&handle) else {
            return err_json("无效的隧道句柄");
        };
        match engine.start(tun_fd) {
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
    .unwrap_or_else(|_| err_json("panic in start_tunnel"))
}

/// Two-phase network switch (phase 1): open fresh UDP socket(s), return fds to protect().
#[no_mangle]
pub unsafe extern "C" fn wg_prepare_network_update(
    handle: u64,
    resolved_json: *const c_char,
) -> *mut c_char {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        udp_fds: Vec<i32>,
        error: String,
    }
    catch_unwind(|| {
        let resolved_str = match read_cstr(resolved_json) {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        let resolved: Vec<ResolvedEndpoint> = match serde_json::from_str(resolved_str) {
            Ok(v) => v,
            Err(e) => return err_json(&format!("resolvedEndpoints JSON 无效: {}", e)),
        };
        let mut map = match registry().lock() {
            Ok(m) => m,
            Err(_) => return err_json("registry lock poisoned"),
        };
        let Some(engine) = map.get_mut(&handle) else {
            return err_json("无效的隧道句柄");
        };
        match engine.prepare_network_update(&resolved) {
            Ok(fds) => to_c_json(&Resp {
                ok: true,
                udp_fds: fds,
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                udp_fds: vec![],
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in prepare_network_update"))
}

/// Two-phase network switch (phase 2): commit staged sockets & trigger handshake.
#[no_mangle]
pub extern "C" fn wg_commit_network_update(handle: u64) -> *mut c_char {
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
        let Some(engine) = map.get_mut(&handle) else {
            return err_json("无效的隧道句柄");
        };
        match engine.commit_network_update() {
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
    .unwrap_or_else(|_| err_json("panic in commit_network_update"))
}

/// Roll back staged network switch.
#[no_mangle]
pub extern "C" fn wg_abort_network_update(handle: u64) -> c_int {
    catch_unwind(|| {
        if let Ok(mut map) = registry().lock() {
            if let Some(engine) = map.get_mut(&handle) {
                engine.abort_network_update();
                return 0;
            }
        }
        -1
    })
    .unwrap_or(-1)
}

/// Tier-1 network recovery: re-initiate handshake on existing sockets.
#[no_mangle]
pub extern "C" fn wg_trigger_handshake(handle: u64) -> c_int {
    catch_unwind(|| {
        if let Ok(mut map) = registry().lock() {
            if let Some(engine) = map.get_mut(&handle) {
                engine.trigger_handshake();
                return 0;
            }
        }
        -1
    })
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn wg_get_stats(handle: u64) -> *mut c_char {
    catch_unwind(|| {
        let map = match registry().lock() {
            Ok(m) => m,
            Err(_) => return err_json("registry lock poisoned"),
        };
        let Some(engine) = map.get(&handle) else {
            return err_json("无效的隧道句柄");
        };
        to_c_json(&engine.stats())
    })
    .unwrap_or_else(|_| err_json("panic in get_stats"))
}

/// Stop tunnel cleanly: signals eventfd, joins poll thread completely, removes handle.
/// Safe for ArkTS to call vpnConnection.destroy() after this returns.
#[no_mangle]
pub extern "C" fn wg_stop_tunnel(handle: u64) -> c_int {
    catch_unwind(|| {
        let engine_opt = if let Ok(mut map) = registry().lock() {
            map.remove(&handle)
        } else {
            return -1;
        };
        if let Some(mut engine) = engine_opt {
            engine.stop();
            0
        } else {
            -2
        }
    })
    .unwrap_or(-1)
}

/// Offline QR code decoder from raw PNG/JPEG bytes.
/// Returns JSON `{ ok, text, error }`. Never logs decoded content (may contain secrets).
#[no_mangle]
pub unsafe extern "C" fn wg_decode_qr_image(ptr: *const u8, len: usize) -> *mut c_char {
    #[derive(Serialize)]
    struct Resp {
        ok: bool,
        text: String,
        error: String,
    }
    catch_unwind(|| {
        if ptr.is_null() || len == 0 {
            return err_json("图片数据为空");
        }
        let slice = std::slice::from_raw_parts(ptr, len);
        match crate::qr::decode_qr_from_image_bytes(slice) {
            Ok(text) => to_c_json(&Resp {
                ok: true,
                text,
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                text: String::new(),
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in decode_qr_image"))
}

/// Offline QR code decoder from raw RGBA8888 pixels.
/// Returns JSON `{ ok, text, error }`. Never logs decoded content (may contain secrets).
#[no_mangle]
pub unsafe extern "C" fn wg_decode_qr_rgba(
    ptr: *const u8,
    len: usize,
    width: u32,
    height: u32,
) -> *mut c_char {
    #[derive(Serialize)]
    struct Resp {
        ok: bool,
        text: String,
        error: String,
    }
    catch_unwind(|| {
        if ptr.is_null() || len == 0 {
            return err_json("像素数据为空");
        }
        let slice = std::slice::from_raw_parts(ptr, len);
        match crate::qr::decode_qr_from_rgba(slice, width, height) {
            Ok(text) => to_c_json(&Resp {
                ok: true,
                text,
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                text: String::new(),
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in decode_qr_rgba"))
}

/// Pure-Rust offline QR PNG generator returning JSON `{ ok, pngBase64, error }`.
/// Never logs input content (may contain WireGuard secrets).
#[no_mangle]
pub unsafe extern "C" fn wg_encode_qr_png(
    text: *const c_char,
    module_px: u32,
    quiet: u32,
) -> *mut c_char {
    use base64::Engine;
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Resp {
        ok: bool,
        png_base64: String,
        error: String,
    }
    catch_unwind(|| {
        let content = match read_cstr(text) {
            Ok(v) => v,
            Err(e) => return err_json(e),
        };
        match crate::qr::encode_qr_png(content, module_px, quiet) {
            Ok(bytes) => to_c_json(&Resp {
                ok: true,
                png_base64: base64::engine::general_purpose::STANDARD.encode(&bytes),
                error: String::new(),
            }),
            Err(e) => to_c_json(&Resp {
                ok: false,
                png_base64: String::new(),
                error: e,
            }),
        }
    })
    .unwrap_or_else(|_| err_json("panic in encode_qr_png"))
}

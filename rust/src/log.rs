use std::ffi::CString;
use std::sync::atomic::{AtomicPtr, Ordering};

pub type LogCallback = extern "C" fn(level: i32, msg: *const libc::c_char);

pub const LOG_DEBUG: i32 = 3;
pub const LOG_INFO: i32 = 4;
pub const LOG_WARN: i32 = 5;
pub const LOG_ERROR: i32 = 6;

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

#[macro_export]
macro_rules! wg_info {
    ($($arg:tt)*) => {
        $crate::log::log_msg($crate::log::LOG_INFO, &format!($($arg)*))
    };
}

#[macro_export]
macro_rules! wg_warn {
    ($($arg:tt)*) => {
        $crate::log::log_msg($crate::log::LOG_WARN, &format!($($arg)*))
    };
}

#[macro_export]
macro_rules! wg_error {
    ($($arg:tt)*) => {
        $crate::log::log_msg($crate::log::LOG_ERROR, &format!($($arg)*))
    };
}

#[macro_export]
macro_rules! wg_debug {
    ($($arg:tt)*) => {
        $crate::log::log_msg($crate::log::LOG_DEBUG, &format!($($arg)*))
    };
}

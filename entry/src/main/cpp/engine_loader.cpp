#include "engine_loader.h"

#include <dlfcn.h>
#include <hilog/log.h>
#include <mutex>
#include <pthread.h>
#include <signal.h>
#include <cstring>
namespace wglink {

namespace {
constexpr unsigned int kLogDomain = 0x2026;
constexpr const char* kLogTag = "WgMulti";
constexpr uint64_t kHandleTagShift = 40;
constexpr uint64_t kHandleRawMask = (1ULL << kHandleTagShift) - 1;

std::mutex g_ovpn_mu;
std::mutex g_et_mu;
std::mutex g_ts_mu;
std::mutex g_oc_mu;
DynamicEngineVTable g_ovpn;
DynamicEngineVTable g_et;
DynamicEngineVTable g_ts;
DynamicEngineVTable g_oc;

LogLevel ToHilogLevel(int32_t level) {
    switch (level) {
        case 3:
            return LOG_DEBUG;
        case 4:
            return LOG_INFO;
        case 5:
            return LOG_WARN;
        case 6:
            return LOG_ERROR;
        default:
            return LOG_INFO;
    }
}

void EngineLogSink(int32_t level, const char* msg) {
    if (msg == nullptr) {
        return;
    }
    OH_LOG_Print(LOG_APP, ToHilogLevel(level), kLogDomain, kLogTag, "%{public}s", msg);
}

template <typename Fn>
bool LoadSym(void* dl, const char* name, Fn& out, std::string& err) {
    void* sym = dlsym(dl, name);
    if (sym == nullptr) {
        err = std::string("missing symbol: ") + name;
        return false;
    }
    out = reinterpret_cast<Fn>(sym);
    return true;
}

template <typename Fn>
void LoadOptionalSym(void* dl, const char* name, Fn& out) {
    void* sym = dlsym(dl, name);
    if (sym != nullptr) {
        out = reinterpret_cast<Fn>(sym);
    }
}

void EnsureGoSafeSignals() {
    // Earlier C/Rust engines (libovpn_engine.so, libet_engine.so, liboc_engine.so)
    // may touch sigaction, sigaltstack, or sigprocmask on worker threads.
    // 1) Never touch HarmonyOS musl internal/RT signals (32..63: SIGTIMER, SIGCANCEL,
    //    SIGSYNCCALL, MUSL_SIGNAL_*); Go c-shared initsig only handles standard signals.
    // 2) Unblock synchronous fault/pipe signals on the loader thread.
    // 3) Audit existing custom handlers on standard signals (1..31) for SA_ONSTACK.
    // 4) Log sigaltstack state and disable undersized (<32 KiB) altstack so Go's
    //    minitSignalStack() allocates a full 32 KiB gsignal stack instead of adopting
    //    OHOS arm64's 12 KiB SIGSTKSZ.
    stack_t ss;
    std::memset(&ss, 0, sizeof(ss));
    if (sigaltstack(nullptr, &ss) == 0) {
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                     "Pre-TS sigaltstack: flags=0x%{public}x size=%{public}zu",
                     static_cast<unsigned int>(ss.ss_flags), ss.ss_size);
        if ((ss.ss_flags & SS_DISABLE) == 0 && ss.ss_size < 32768) {
            stack_t off;
            std::memset(&off, 0, sizeof(off));
            off.ss_flags = SS_DISABLE;
            if (sigaltstack(&off, nullptr) == 0) {
                OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                             "Disabled undersized sigaltstack (%{public}zu < 32768) before loading libts_engine.so",
                             ss.ss_size);
            }
        }
    }

    sigset_t cur_mask;
    if (pthread_sigmask(SIG_SETMASK, nullptr, &cur_mask) == 0) {
        const int sync_sigs[] = {SIGILL, SIGBUS, SIGFPE, SIGSEGV, SIGABRT, SIGPIPE};
        sigset_t unblock;
        sigemptyset(&unblock);
        int unblocked = 0;
        for (int sig : sync_sigs) {
            if (sigismember(&cur_mask, sig) == 1) {
                sigaddset(&unblock, sig);
                unblocked++;
            }
        }
        if (unblocked > 0) {
            pthread_sigmask(SIG_UNBLOCK, &unblock, nullptr);
            OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                         "Unblocked %{public}d masked fault/pipe signals before loading libts_engine.so", unblocked);
        }
    }
    int patched = 0;
    const int go_sigs[] = {SIGILL, SIGBUS, SIGFPE, SIGSEGV, SIGABRT, SIGPIPE, SIGURG};
    for (int sig : go_sigs) {
        struct sigaction sa;
        if (sigaction(sig, nullptr, &sa) != 0) {
            continue;
        }
        bool is_custom = (sa.sa_flags & SA_SIGINFO)
            ? (sa.sa_sigaction != nullptr)
            : (sa.sa_handler != SIG_DFL && sa.sa_handler != SIG_IGN);
        if (is_custom && (sa.sa_flags & SA_ONSTACK) == 0) {
            struct sigaction next = sa;
            next.sa_flags |= SA_ONSTACK;
            if (sigaction(sig, &next, nullptr) == 0) {
                patched++;
                OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                             "Added SA_ONSTACK to existing handler for sig=%{public}d", sig);
            }
        }
    }
    pthread_key_t probe_key = 0;
    int key_rc = pthread_key_create(&probe_key, nullptr);
    if (key_rc == 0) {
        unsigned int key_idx = static_cast<unsigned int>(probe_key);
        pthread_key_delete(probe_key);
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                     "Signal/TLS audit before libts_engine.so complete (patched=%{public}d nextKey=%{public}u)",
                     patched, key_idx);
    } else {
        OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                     "Signal/TLS audit before libts_engine.so complete (patched=%{public}d keyProbeErr=%{public}d)",
                     patched, key_rc);
    }
}

void* DlopenCleanThread(const char* so_name, std::string& out_err) {
    // Load Go c-shared (libts_engine.so) on a fresh pthread with clean signal mask,
    // disabled sigaltstack, and >= 2 MiB stack so reused libuv workers never pollute
    // Go runtime initialization.
    void* result = nullptr;
    std::string err_local;
    pthread_attr_t attr;
    bool has_attr = (pthread_attr_init(&attr) == 0);
    if (has_attr) {
        pthread_attr_setstacksize(&attr, 2 * 1024 * 1024);
    }
    struct DlopenTask {
        const char* name;
        void** out_dl;
        std::string* out_err;
    } task{so_name, &result, &err_local};

    auto entry = [](void* arg) -> void* {
        auto* t = static_cast<DlopenTask*>(arg);
        EnsureGoSafeSignals();
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "dlopen begin (clean thread): %{public}s", t->name);
        void* dl = dlopen(t->name, RTLD_NOW | RTLD_LOCAL);
        if (dl == nullptr) {
            const char* dlerr = dlerror();
            *(t->out_err) = dlerr ? dlerr : "dlopen failed";
        }
        *(t->out_dl) = dl;
        return nullptr;
    };

    pthread_t tid;
    int rc = pthread_create(&tid, has_attr ? &attr : nullptr, entry, &task);
    if (has_attr) {
        pthread_attr_destroy(&attr);
    }
    if (rc == 0) {
        pthread_join(tid, nullptr);
        out_err = err_local;
        return result;
    }
    // Fallback to current thread if pthread_create fails.
    OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                 "pthread_create for clean dlopen failed (rc=%{public}d); loading inline", rc);
    EnsureGoSafeSignals();
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "dlopen begin (inline): %{public}s", so_name);
    result = dlopen(so_name, RTLD_NOW | RTLD_LOCAL);
    if (result == nullptr) {
        const char* dlerr = dlerror();
        out_err = dlerr ? dlerr : "dlopen failed";
    }
    return result;
}

const DynamicEngineVTable* LoadEngineLocked(
    DynamicEngineVTable& slot,
    const char* so_name,
    const char* prefix
) {
    if (slot.loaded) {
        return &slot;
    }
    if (!slot.load_error.empty() && slot.dl == nullptr) {
        return nullptr;
    }

    // RTLD_LOCAL prevents C++ STL/RTTI symbols inside libovpn_engine.so (libc++_static)
    // from ever colliding with libwg.so (libc++_shared.so).
    void* dl = nullptr;
    if (std::strcmp(so_name, "libts_engine.so") == 0) {
        dl = DlopenCleanThread(so_name, slot.load_error);
    } else {
        OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "dlopen begin: %{public}s", so_name);
        dl = dlopen(so_name, RTLD_NOW | RTLD_LOCAL);
        if (dl == nullptr) {
            const char* dlerr = dlerror();
            slot.load_error = dlerr ? dlerr : "dlopen failed";
        }
    }
    if (dl == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag,
                     "Failed to dlopen %{public}s: %{public}s", so_name, slot.load_error.c_str());
        return nullptr;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag, "dlopen ok: %{public}s", so_name);

    std::string p(prefix);
    std::string err;
    bool ok =
        LoadSym(dl, (p + "_set_log_cb").c_str(), slot.set_log_cb, err) &&
        LoadSym(dl, (p + "_engine_version").c_str(), slot.engine_version, err) &&
        LoadSym(dl, (p + "_free_string").c_str(), slot.free_string, err) &&
        LoadSym(dl, (p + "_parse_profile").c_str(), slot.parse_profile, err) &&
        LoadSym(dl, (p + "_prepare_session").c_str(), slot.prepare_session, err) &&
        LoadSym(dl, (p + "_set_event_cb").c_str(), slot.set_event_cb, err) &&
        LoadSym(dl, (p + "_start_session").c_str(), slot.start_session, err) &&
        LoadSym(dl, (p + "_provide_tun_fd").c_str(), slot.provide_tun_fd, err) &&
        LoadSym(dl, (p + "_reconnect_session").c_str(), slot.reconnect_session, err) &&
        LoadSym(dl, (p + "_get_stats").c_str(), slot.get_stats, err) &&
        LoadSym(dl, (p + "_stop_session").c_str(), slot.stop_session, err);

    if (!ok) {
        slot.load_error = err;
        dlclose(dl);
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag,
                     "Failed to resolve symbols in %{public}s: %{public}s", so_name, err.c_str());
        return nullptr;
    }

    slot.dl = dl;
    slot.loaded = true;
    slot.load_error.clear();
    // Optional extended hooks (Tailscale / OpenConnect)
    LoadOptionalSym(dl, (p + "_set_physical_net_id").c_str(), slot.set_physical_net_id);
    LoadOptionalSym(dl, (p + "_submit_auth_response").c_str(), slot.submit_auth_response);
    LoadOptionalSym(dl, (p + "_confirm_server_cert").c_str(), slot.confirm_server_cert);
    LoadOptionalSym(dl, (p + "_trim_memory").c_str(), slot.trim_memory);
    slot.set_log_cb(&EngineLogSink);
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                 "Lazily loaded engine %{public}s", so_name);
    return &slot;
}

const DynamicEngineVTable* LoadTsEngineLocked() {
    return LoadEngineLocked(g_ts, "libts_engine.so", "ts");
}

void EnsureTsPreloadedBefore(const char* next_engine) {
    // Real-device HarmonyOS NEXT verified: Go c-shared (libts_engine.so, GOOS=android)
    // runs inittls() via pthread_key_create + tlsbase[0..383] scan. If OpenSSL/Tokio
    // engines (liboc/libet/libovpn) initialize first, later dlopen("libts_engine.so")
    // CppCrashes (29189). Preloading libts_engine.so BEFORE any other dynamic engine
    // (~7ms, zero network/goroutines) makes all 5-core hot switches 100% stable, while
    // leaving pure WireGuard (libwg.so built-in) completely untouched.
    std::lock_guard<std::mutex> lock(g_ts_mu);
    if (g_ts.loaded || !g_ts.load_error.empty()) {
        return;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                 "Preloading libts_engine.so before %{public}s for clean Go TLS init", next_engine);
    if (LoadTsEngineLocked() == nullptr) {
        OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kLogTag,
                     "Preload libts_engine.so before %{public}s failed (non-fatal): %{public}s",
                     next_engine, g_ts.load_error.c_str());
    }
}

} // namespace

EngineProtocol ParseProtocolName(const std::string& name) {
    if (name == "wireguard" || name == "wg") {
        return EngineProtocol::WireGuard;
    }
    if (name == "openvpn" || name == "ovpn") {
        return EngineProtocol::OpenVpn;
    }
    if (name == "easytier" || name == "et") {
        return EngineProtocol::EasyTier;
    }
    if (name == "tailscale" || name == "headscale" || name == "ts") {
        return EngineProtocol::Tailscale;
    }
    if (name == "openconnect" || name == "anyconnect" || name == "oc") {
        return EngineProtocol::OpenConnect;
    }
    return EngineProtocol::Unknown;
}

uint64_t TagSessionHandle(EngineProtocol proto, uint64_t raw_handle) {
    return (static_cast<uint64_t>(proto) << kHandleTagShift) | (raw_handle & kHandleRawMask);
}

EngineProtocol ExtractHandleProtocol(uint64_t tagged_handle) {
    uint64_t tag = (tagged_handle >> kHandleTagShift) & 0xFFULL;
    switch (tag) {
        case 1:
            return EngineProtocol::WireGuard;
        case 2:
            return EngineProtocol::OpenVpn;
        case 3:
            return EngineProtocol::EasyTier;
        case 4:
            return EngineProtocol::Tailscale;
        case 5:
            return EngineProtocol::OpenConnect;
        default:
            return EngineProtocol::WireGuard;
    }
}

uint64_t ExtractRawHandle(uint64_t tagged_handle) {
    return tagged_handle & kHandleRawMask;
}

const DynamicEngineVTable* GetEngine(EngineProtocol proto) {
    if (proto == EngineProtocol::OpenVpn) {
        EnsureTsPreloadedBefore("libovpn_engine.so");
        std::lock_guard<std::mutex> lock(g_ovpn_mu);
        return LoadEngineLocked(g_ovpn, "libovpn_engine.so", "ovpn");
    }
    if (proto == EngineProtocol::EasyTier) {
        EnsureTsPreloadedBefore("libet_engine.so");
        std::lock_guard<std::mutex> lock(g_et_mu);
        return LoadEngineLocked(g_et, "libet_engine.so", "et");
    }
    if (proto == EngineProtocol::Tailscale) {
        std::lock_guard<std::mutex> lock(g_ts_mu);
        return LoadTsEngineLocked();
    }
    if (proto == EngineProtocol::OpenConnect) {
        EnsureTsPreloadedBefore("liboc_engine.so");
        std::lock_guard<std::mutex> lock(g_oc_mu);
        return LoadEngineLocked(g_oc, "liboc_engine.so", "oc");
    }
    return nullptr;
}

std::string TakeEngineString(const DynamicEngineVTable* eng, char* ptr) {
    if (ptr == nullptr) {
        return "{\"ok\":false,\"error\":\"null engine response\"}";
    }
    std::string out(ptr);
    if (eng != nullptr && eng->free_string != nullptr) {
        eng->free_string(ptr);
    }
    return out;
}

std::string GetEngineVersionsJson() {
    std::string ovpnVer = "unloaded";
    std::string etVer = "unloaded";
    std::string tsVer = "unloaded";
    std::string ocVer = "unloaded";
    {
        std::lock_guard<std::mutex> lock(g_ovpn_mu);
        if (g_ovpn.loaded && g_ovpn.engine_version != nullptr) {
            ovpnVer = TakeEngineString(&g_ovpn, g_ovpn.engine_version());
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_et_mu);
        if (g_et.loaded && g_et.engine_version != nullptr) {
            etVer = TakeEngineString(&g_et, g_et.engine_version());
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_ts_mu);
        if (g_ts.loaded && g_ts.engine_version != nullptr) {
            tsVer = TakeEngineString(&g_ts, g_ts.engine_version());
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_oc_mu);
        if (g_oc.loaded && g_oc.engine_version != nullptr) {
            ocVer = TakeEngineString(&g_oc, g_oc.engine_version());
        }
    }
    return std::string("{\"openvpn\":\"") + ovpnVer +
           "\",\"easytier\":\"" + etVer +
           "\",\"tailscale\":\"" + tsVer +
           "\",\"openconnect\":\"" + ocVer + "\"}";
}

} // namespace wglink

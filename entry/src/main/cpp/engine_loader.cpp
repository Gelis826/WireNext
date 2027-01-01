#include "engine_loader.h"

#include <dlfcn.h>
#include <hilog/log.h>
#include <mutex>

namespace wglink {

namespace {
constexpr unsigned int kLogDomain = 0x2026;
constexpr const char* kLogTag = "WgMulti";
constexpr uint64_t kHandleTagShift = 40;
constexpr uint64_t kHandleRawMask = (1ULL << kHandleTagShift) - 1;

std::mutex g_ovpn_mu;
std::mutex g_et_mu;
DynamicEngineVTable g_ovpn;
DynamicEngineVTable g_et;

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
    void* dl = dlopen(so_name, RTLD_NOW | RTLD_LOCAL);
    if (dl == nullptr) {
        const char* dlerr = dlerror();
        slot.load_error = dlerr ? dlerr : "dlopen failed";
        OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kLogTag,
                     "Failed to dlopen %{public}s: %{public}s", so_name, slot.load_error.c_str());
        return nullptr;
    }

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
    slot.set_log_cb(&EngineLogSink);
    OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kLogTag,
                 "Lazily loaded engine %{public}s", so_name);
    return &slot;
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
        default:
            return EngineProtocol::WireGuard;
    }
}

uint64_t ExtractRawHandle(uint64_t tagged_handle) {
    return tagged_handle & kHandleRawMask;
}

const DynamicEngineVTable* GetEngine(EngineProtocol proto) {
    if (proto == EngineProtocol::OpenVpn) {
        std::lock_guard<std::mutex> lock(g_ovpn_mu);
        return LoadEngineLocked(g_ovpn, "libovpn_engine.so", "ovpn");
    }
    if (proto == EngineProtocol::EasyTier) {
        std::lock_guard<std::mutex> lock(g_et_mu);
        return LoadEngineLocked(g_et, "libet_engine.so", "et");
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
    return std::string("{\"openvpn\":\"") + ovpnVer + "\",\"easytier\":\"" + etVer + "\"}";
}

} // namespace wglink

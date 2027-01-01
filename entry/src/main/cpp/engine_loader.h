#ifndef WGLINK_ENGINE_LOADER_H
#define WGLINK_ENGINE_LOADER_H

#include <cstdint>
#include <string>

namespace wglink {

using EngineLogCb = void (*)(int32_t level, const char* msg);
using EngineEventCb = void (*)(uint64_t handle, const char* event_type, const char* payload_json);

enum class EngineProtocol : uint8_t {
    Unknown = 0,
    WireGuard = 1,
    OpenVpn = 2,
    EasyTier = 3,
    Tailscale = 4,
    OpenConnect = 5,
};

struct DynamicEngineVTable {
    void* dl = nullptr;
    bool loaded = false;
    std::string load_error;

    void (*set_log_cb)(EngineLogCb) = nullptr;
    char* (*engine_version)() = nullptr;
    void (*free_string)(char*) = nullptr;
    char* (*parse_profile)(const char*) = nullptr;
    char* (*prepare_session)(const char*, const char*) = nullptr;
    int32_t (*set_event_cb)(uint64_t, EngineEventCb) = nullptr;
    char* (*start_session)(uint64_t) = nullptr;
    int32_t (*provide_tun_fd)(uint64_t, int32_t) = nullptr;
    int32_t (*reconnect_session)(uint64_t) = nullptr;
    char* (*get_stats)(uint64_t) = nullptr;
    int32_t (*stop_session)(uint64_t) = nullptr;

    // Optional extensions (Tailscale / OpenConnect); null on legacy engines
    void (*set_physical_net_id)(int32_t) = nullptr;
    int32_t (*submit_auth_response)(uint64_t, const char*) = nullptr;
    int32_t (*confirm_server_cert)(uint64_t, const char*, int32_t) = nullptr;
    void (*trim_memory)() = nullptr;
};

EngineProtocol ParseProtocolName(const std::string& name);
uint64_t TagSessionHandle(EngineProtocol proto, uint64_t raw_handle);
EngineProtocol ExtractHandleProtocol(uint64_t tagged_handle);
uint64_t ExtractRawHandle(uint64_t tagged_handle);

const DynamicEngineVTable* GetEngine(EngineProtocol proto);
std::string TakeEngineString(const DynamicEngineVTable* eng, char* ptr);
std::string GetEngineVersionsJson();

} // namespace wglink

#endif // WGLINK_ENGINE_LOADER_H

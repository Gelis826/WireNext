#include "wg_bridge.h"

#include <hilog/log.h>
#include <mutex>

namespace wglink {

namespace {
constexpr unsigned int kLogDomain = 0x2026;
constexpr const char* kLogTag = "WgCore";
std::once_flag g_log_once;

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

void NativeLogSink(int32_t level, const char* msg) {
    if (msg == nullptr) {
        return;
    }
    OH_LOG_Print(LOG_APP, ToHilogLevel(level), kLogDomain, kLogTag, "%{public}s", msg);
}
} // namespace

void InitNativeLogging() {
    std::call_once(g_log_once, []() {
        wg_set_log_cb(&NativeLogSink);
    });
}

std::string TakeOwnedString(char* ptr) {
    if (ptr == nullptr) {
        return "{\"ok\":false,\"error\":\"null native response\"}";
    }
    std::string out(ptr);
    wg_free_string(ptr);
    return out;
}

} // namespace wglink

#include "wg_bridge.h"

#include <hilog/log.h>
#include <napi/native_api.h>
#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace {

bool ReadUtf8Arg(napi_env env, napi_value val, std::string& out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.assign(len, '\0');
    size_t copied = 0;
    if (len > 0) {
        if (napi_get_value_string_utf8(env, val, &out[0], len + 1, &copied) != napi_ok) {
            return false;
        }
        out.resize(copied);
    }
    return true;
}

bool ReadHandleArg(napi_env env, napi_value val, uint64_t& out) {
    int64_t v = 0;
    if (napi_get_value_int64(env, val, &v) != napi_ok || v <= 0) {
        return false;
    }
    out = static_cast<uint64_t>(v);
    return true;
}

napi_value MakeString(napi_env env, const std::string& s) {
    napi_value result = nullptr;
    napi_create_string_utf8(env, s.c_str(), s.size(), &result);
    return result;
}

napi_value MakeInt32(napi_env env, int32_t v) {
    napi_value result = nullptr;
    napi_create_int32(env, v, &result);
    return result;
}

struct AsyncStringJob {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::function<std::string()> task;
    std::string result;
};

napi_value RunAsyncString(napi_env env, const char* name, std::function<std::string()> task) {
    napi_value promise = nullptr;
    auto* job = new AsyncStringJob();
    job->task = std::move(task);
    napi_create_promise(env, &job->deferred, &promise);

    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &resourceName);

    napi_status st = napi_create_async_work(
        env, nullptr, resourceName,
        [](napi_env /*env*/, void* data) {
            auto* j = static_cast<AsyncStringJob*>(data);
            j->result = j->task();
        },
        [](napi_env env, napi_status status, void* data) {
            std::unique_ptr<AsyncStringJob> j(static_cast<AsyncStringJob*>(data));
            if (status == napi_ok) {
                napi_resolve_deferred(env, j->deferred, MakeString(env, j->result));
            } else {
                napi_reject_deferred(env, j->deferred, MakeString(env, "{\"ok\":false,\"error\":\"async work failed\"}"));
            }
            napi_delete_async_work(env, j->work);
        },
        job, &job->work);
    if (st != napi_ok) {
        napi_reject_deferred(env, job->deferred, MakeString(env, "{\"ok\":false,\"error\":\"cannot queue async work\"}"));
        delete job;
        return promise;
    }
    napi_queue_async_work(env, job->work);
    return promise;
}

struct AsyncIntJob {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::function<int32_t()> task;
    int32_t result = -1;
};

napi_value RunAsyncInt(napi_env env, const char* name, std::function<int32_t()> task) {
    napi_value promise = nullptr;
    auto* job = new AsyncIntJob();
    job->task = std::move(task);
    napi_create_promise(env, &job->deferred, &promise);

    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &resourceName);

    napi_status st = napi_create_async_work(
        env, nullptr, resourceName,
        [](napi_env /*env*/, void* data) {
            auto* j = static_cast<AsyncIntJob*>(data);
            j->result = j->task();
        },
        [](napi_env env, napi_status status, void* data) {
            std::unique_ptr<AsyncIntJob> j(static_cast<AsyncIntJob*>(data));
            if (status == napi_ok) {
                napi_resolve_deferred(env, j->deferred, MakeInt32(env, j->result));
            } else {
                napi_reject_deferred(env, j->deferred, MakeInt32(env, -1));
            }
            napi_delete_async_work(env, j->work);
        },
        job, &job->work);
    if (st != napi_ok) {
        napi_reject_deferred(env, job->deferred, MakeInt32(env, -1));
        delete job;
        return promise;
    }
    napi_queue_async_work(env, job->work);
    return promise;
}

napi_value GetVersion(napi_env env, napi_callback_info /*info*/) {
    wglink::InitNativeLogging();
    return MakeString(env, wglink::TakeOwnedString(wg_version()));
}

napi_value SelftestTunn(napi_env env, napi_callback_info info) {
    wglink::InitNativeLogging();
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t iterations = 10;
    if (argc >= 1) {
        napi_get_value_int32(env, args[0], &iterations);
    }
    if (iterations < 1) {
        iterations = 1;
    }
    uint32_t count = static_cast<uint32_t>(iterations);
    return RunAsyncInt(env, "wg_selftest_tunn", [count]() {
        return wg_selftest_tunn(count);
    });
}

napi_value GenerateKeyPair(napi_env env, napi_callback_info /*info*/) {
    wglink::InitNativeLogging();
    return MakeString(env, wglink::TakeOwnedString(wg_generate_keypair()));
}

napi_value DerivePublicKey(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string priv;
    if (argc < 1 || !ReadUtf8Arg(env, args[0], priv)) {
        return MakeString(env, "{\"ok\":false,\"publicKey\":\"\",\"error\":\"missing privateKey\"}");
    }
    return MakeString(env, wglink::TakeOwnedString(wg_derive_public_key(priv.c_str())));
}

napi_value ParseConfig(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string confText;
    if (argc < 1 || !ReadUtf8Arg(env, args[0], confText)) {
        return MakeString(env, "{\"ok\":false,\"error\":\"missing config text\"}");
    }
    return RunAsyncString(env, "wg_parse_config", [confText = std::move(confText)]() {
        return wglink::TakeOwnedString(wg_parse_config(confText.c_str()));
    });
}

napi_value PrepareTunnel(napi_env env, napi_callback_info info) {
    wglink::InitNativeLogging();
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string confText;
    std::string resolvedJson = "[]";
    if (argc < 1 || !ReadUtf8Arg(env, args[0], confText)) {
        return RunAsyncString(env, "wg_prepare_err", []() {
            return std::string("{\"ok\":false,\"handle\":0,\"udpFds\":[],\"error\":\"missing config\"}");
        });
    }
    if (argc >= 2) {
        ReadUtf8Arg(env, args[1], resolvedJson);
    }
    return RunAsyncString(env, "wg_prepare_tunnel", [confText = std::move(confText), resolvedJson = std::move(resolvedJson)]() {
        return wglink::TakeOwnedString(wg_prepare_tunnel(confText.c_str(), resolvedJson.c_str()));
    });
}

napi_value StartTunnel(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    int32_t tunFd = -1;
    if (argc < 2 || !ReadHandleArg(env, args[0], handle) || napi_get_value_int32(env, args[1], &tunFd) != napi_ok) {
        return RunAsyncString(env, "wg_start_err", []() {
            return std::string("{\"ok\":false,\"error\":\"invalid handle or tunFd\"}");
        });
    }
    return RunAsyncString(env, "wg_start_tunnel", [handle, tunFd]() {
        return wglink::TakeOwnedString(wg_start_tunnel(handle, tunFd));
    });
}

napi_value PrepareNetworkUpdate(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    std::string resolvedJson;
    if (argc < 2 || !ReadHandleArg(env, args[0], handle) || !ReadUtf8Arg(env, args[1], resolvedJson)) {
        return RunAsyncString(env, "wg_net_prep_err", []() {
            return std::string("{\"ok\":false,\"udpFds\":[],\"error\":\"invalid args\"}");
        });
    }
    return RunAsyncString(env, "wg_prepare_network_update", [handle, resolvedJson = std::move(resolvedJson)]() {
        return wglink::TakeOwnedString(wg_prepare_network_update(handle, resolvedJson.c_str()));
    });
}

napi_value CommitNetworkUpdate(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    if (argc < 1 || !ReadHandleArg(env, args[0], handle)) {
        return RunAsyncString(env, "wg_net_commit_err", []() {
            return std::string("{\"ok\":false,\"error\":\"invalid handle\"}");
        });
    }
    return RunAsyncString(env, "wg_commit_network_update", [handle]() {
        return wglink::TakeOwnedString(wg_commit_network_update(handle));
    });
}

napi_value AbortNetworkUpdate(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    if (argc < 1 || !ReadHandleArg(env, args[0], handle)) {
        return MakeInt32(env, -1);
    }
    return MakeInt32(env, wg_abort_network_update(handle));
}

napi_value TriggerHandshake(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    if (argc < 1 || !ReadHandleArg(env, args[0], handle)) {
        return MakeInt32(env, -1);
    }
    return MakeInt32(env, wg_trigger_handshake(handle));
}

napi_value GetStats(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    if (argc < 1 || !ReadHandleArg(env, args[0], handle)) {
        return MakeString(env, "{\"ok\":false,\"error\":\"invalid handle\"}");
    }
    return MakeString(env, wglink::TakeOwnedString(wg_get_stats(handle)));
}

napi_value StopTunnel(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint64_t handle = 0;
    if (argc < 1 || !ReadHandleArg(env, args[0], handle)) {
        return RunAsyncInt(env, "wg_stop_err", []() { return -1; });
    }
    return RunAsyncInt(env, "wg_stop_tunnel", [handle]() {
        return wg_stop_tunnel(handle);
    });
}

bool ReadBytesArg(napi_env env, napi_value val, std::vector<uint8_t>& out) {
    bool isArrayBuffer = false;
    if (napi_is_arraybuffer(env, val, &isArrayBuffer) == napi_ok && isArrayBuffer) {
        void* data = nullptr;
        size_t len = 0;
        if (napi_get_arraybuffer_info(env, val, &data, &len) != napi_ok || data == nullptr) {
            return false;
        }
        out.resize(len);
        if (len > 0) {
            std::memcpy(out.data(), data, len);
        }
        return true;
    }
    bool isTypedArray = false;
    if (napi_is_typedarray(env, val, &isTypedArray) == napi_ok && isTypedArray) {
        napi_typedarray_type type;
        size_t len = 0;
        void* data = nullptr;
        napi_value buf = nullptr;
        size_t offset = 0;
        if (napi_get_typedarray_info(env, val, &type, &len, &data, &buf, &offset) != napi_ok || data == nullptr) {
            return false;
        }
        out.resize(len);
        if (len > 0) {
            std::memcpy(out.data(), data, len);
        }
        return true;
    }
    return false;
}

napi_value DecodeQrImage(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::vector<uint8_t> bytes;
    if (argc < 1 || !ReadBytesArg(env, args[0], bytes) || bytes.empty()) {
        return RunAsyncString(env, "wg_qr_img_err", []() {
            return std::string("{\"ok\":false,\"text\":\"\",\"error\":\"图片数据为空\"}");
        });
    }
    return RunAsyncString(env, "wg_decode_qr_image", [bytes = std::move(bytes)]() {
        return wglink::TakeOwnedString(wg_decode_qr_image(bytes.data(), bytes.size()));
    });
}

napi_value DecodeQrRgba(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::vector<uint8_t> bytes;
    uint32_t width = 0;
    uint32_t height = 0;
    if (argc < 3 ||
        !ReadBytesArg(env, args[0], bytes) ||
        napi_get_value_uint32(env, args[1], &width) != napi_ok ||
        napi_get_value_uint32(env, args[2], &height) != napi_ok ||
        bytes.empty()) {
        return RunAsyncString(env, "wg_qr_rgba_err", []() {
            return std::string("{\"ok\":false,\"text\":\"\",\"error\":\"像素参数无效\"}");
        });
    }
    return RunAsyncString(env, "wg_decode_qr_rgba", [bytes = std::move(bytes), width, height]() {
        return wglink::TakeOwnedString(wg_decode_qr_rgba(bytes.data(), bytes.size(), width, height));
    });
}

napi_value EncodeQrPng(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string text;
    uint32_t modulePx = 8;
    uint32_t quiet = 4;
    if (argc < 1 || !ReadUtf8Arg(env, args[0], text) || text.empty()) {
        return RunAsyncString(env, "wg_qr_enc_err", []() {
            return std::string("{\"ok\":false,\"pngBase64\":\"\",\"error\":\"二维码内容为空\"}");
        });
    }
    if (argc >= 2) {
        napi_get_value_uint32(env, args[1], &modulePx);
    }
    if (argc >= 3) {
        napi_get_value_uint32(env, args[2], &quiet);
    }
    return RunAsyncString(env, "wg_encode_qr_png", [text = std::move(text), modulePx, quiet]() {
        return wglink::TakeOwnedString(wg_encode_qr_png(text.c_str(), modulePx, quiet));
    });
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    wglink::InitNativeLogging();
    napi_property_descriptor desc[] = {
        {"getVersion", nullptr, GetVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"selftestTunn", nullptr, SelftestTunn, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"generateKeyPair", nullptr, GenerateKeyPair, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"derivePublicKey", nullptr, DerivePublicKey, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"parseConfig", nullptr, ParseConfig, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"prepareTunnel", nullptr, PrepareTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startTunnel", nullptr, StartTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"prepareNetworkUpdate", nullptr, PrepareNetworkUpdate, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"commitNetworkUpdate", nullptr, CommitNetworkUpdate, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"abortNetworkUpdate", nullptr, AbortNetworkUpdate, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"triggerHandshake", nullptr, TriggerHandshake, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getStats", nullptr, GetStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopTunnel", nullptr, StopTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"decodeQrImage", nullptr, DecodeQrImage, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"decodeQrRgba", nullptr, DecodeQrRgba, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"encodeQrPng", nullptr, EncodeQrPng, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module wgModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "wg",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterWgModule(void) {
    napi_module_register(&wgModule);
}

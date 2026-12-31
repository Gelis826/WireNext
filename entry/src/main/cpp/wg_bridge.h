#ifndef WGLINK_WG_BRIDGE_H
#define WGLINK_WG_BRIDGE_H

#include <cstdint>
#include <string>

extern "C" {
typedef void (*wg_log_cb_t)(int32_t level, const char* msg);

void wg_set_log_cb(wg_log_cb_t cb);
char* wg_version();
void wg_free_string(char* ptr);
int32_t wg_selftest_tunn(uint32_t iterations);
char* wg_generate_keypair();
char* wg_derive_public_key(const char* priv_b64);
char* wg_parse_config(const char* conf_text);
char* wg_prepare_tunnel(const char* conf_text, const char* resolved_json);
char* wg_start_tunnel(uint64_t handle, int32_t tun_fd);
char* wg_prepare_network_update(uint64_t handle, const char* resolved_json);
char* wg_commit_network_update(uint64_t handle);
int32_t wg_abort_network_update(uint64_t handle);
int32_t wg_trigger_handshake(uint64_t handle);
char* wg_get_stats(uint64_t handle);
int32_t wg_stop_tunnel(uint64_t handle);
char* wg_decode_qr_image(const uint8_t* ptr, size_t len);
char* wg_decode_qr_rgba(const uint8_t* ptr, size_t len, uint32_t width, uint32_t height);
char* wg_encode_qr_png(const char* text, uint32_t module_px, uint32_t quiet);
}

namespace wglink {

void InitNativeLogging();
std::string TakeOwnedString(char* ptr);

} // namespace wglink

#endif // WGLINK_WG_BRIDGE_H

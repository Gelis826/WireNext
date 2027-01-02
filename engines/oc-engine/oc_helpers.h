#ifndef WIRENEXT_OC_HELPERS_H
#define WIRENEXT_OC_HELPERS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char scheme[16];
    char host[256];
    int32_t port;
    char path[256];
    char auth_group[128];
    char username[128];
    char trusted_sha256[128];
    int32_t allow_dtls;
    int32_t has_password;
    int32_t has_client_cert;
} oc_profile_meta_t;

int oc_parse_server_url(const char* raw_url, char* scheme_out, size_t scheme_len,
                        char* host_out, size_t host_len, int32_t* port_out,
                        char* path_out, size_t path_len);

void oc_sanitize_error(const char* raw, char* out, size_t out_len);

void oc_json_escape(const char* src, char* out, size_t out_len);

int oc_netmask_to_prefix(const char* netmask);

void oc_secure_zero(void* ptr, size_t len);

/* Safe checked snprintf appender: returns 0 on success, -1 on truncation/error
 * without advancing *pos past buf_len - 1. */
int oc_buf_appendf(char* buf, size_t buf_len, size_t* pos, const char* fmt, ...);

/* Splits optional "<challengeId>|<sha256>" confirm string into numeric id and hash.
 * If no '|' prefix is present, *out_cid is set to 0 and out_hash receives trimmed input. */
int oc_split_cert_confirm(const char* input, uint64_t* out_cid, char* out_hash, size_t hash_len);

/* Dynamic heap JSON buffer with strict maximum capacity (prevents 4 KiB truncation). */
typedef struct {
    char* data;
    size_t len;
    size_t cap;
    size_t max_cap;
} oc_dyn_buf_t;

int oc_dyn_init(oc_dyn_buf_t* b, size_t initial_cap, size_t max_cap);
void oc_dyn_free(oc_dyn_buf_t* b);
int oc_dyn_appendf(oc_dyn_buf_t* b, const char* fmt, ...);

/* Proper lexical top-level JSON extractors (skip string values & nested structures). */
int oc_json_get_string(const char* json, const char* key, char* out, size_t out_len);
int oc_json_get_bool(const char* json, const char* key, int default_val);
int oc_json_get_int(const char* json, const char* key, int default_val);
uint64_t oc_json_get_uint64(const char* json, const char* key, uint64_t default_val);

/* Parses IPv4/IPv6 CIDR or IP/netmask into address, prefix length (/128 for bare IPv6), and family flag. */
int oc_parse_split_route(const char* raw, char* addr_out, size_t addr_len, int* prefix_out, int* is_v6_out);

/* Parses IPv6 prefix length from CIDR suffix or dotted/hex netmask string (defaults to 128). */
int oc_ipv6_netmask_to_prefix(const char* netmask6);

/* Returns validated OpenConnect protocol slug ("anyconnect", "gp", "fortinet", "pulse"), else "anyconnect". */
const char* oc_normalize_protocol(const char* raw);

#ifdef __cplusplus
}
#endif

#endif /* WIRENEXT_OC_HELPERS_H */

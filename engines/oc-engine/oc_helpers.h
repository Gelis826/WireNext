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

#ifdef __cplusplus
}
#endif

#endif /* WIRENEXT_OC_HELPERS_H */

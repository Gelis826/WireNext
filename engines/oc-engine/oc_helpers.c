#include "oc_helpers.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void oc_secure_zero(void* ptr, size_t len) {
    if (!ptr || len == 0) {
        return;
    }
    volatile unsigned char* p = (volatile unsigned char*)ptr;
    while (len--) {
        *p++ = 0;
    }
}

static int ci_starts_with(const char* s, const char* prefix) {
    while (*prefix) {
        if (!*s || tolower((unsigned char)*s) != tolower((unsigned char)*prefix)) {
            return 0;
        }
        s++;
        prefix++;
    }
    return 1;
}

int oc_parse_server_url(const char* raw_url, char* scheme_out, size_t scheme_len,
                        char* host_out, size_t host_len, int32_t* port_out,
                        char* path_out, size_t path_len) {
    if (!raw_url || !scheme_out || !host_out || !port_out || !path_out) {
        return -1;
    }
    scheme_out[0] = '\0';
    host_out[0] = '\0';
    path_out[0] = '\0';
    *port_out = 443;

    while (*raw_url && isspace((unsigned char)*raw_url)) raw_url++;
    if (*raw_url == '\0') {
        return -2;
    }

    const char* p = raw_url;
    const char* sep = strstr(p, "://");
    if (sep) {
        size_t slen = (size_t)(sep - p);
        if (slen == 0 || slen >= scheme_len) {
            return -3;
        }
        for (size_t i = 0; i < slen; i++) {
            scheme_out[i] = (char)tolower((unsigned char)p[i]);
        }
        scheme_out[slen] = '\0';
        if (strcmp(scheme_out, "https") != 0 && strcmp(scheme_out, "http") != 0) {
            return -4;
        }
        *port_out = (strcmp(scheme_out, "http") == 0) ? 80 : 443;
        p = sep + 3;
    } else {
        snprintf(scheme_out, scheme_len, "https");
        *port_out = 443;
    }

    /* Authority ends at '/', '?', or '#' */
    const char* auth_end = p;
    while (*auth_end && *auth_end != '/' && *auth_end != '?' && *auth_end != '#') {
        auth_end++;
    }
    /* Strip any userinfo (user:pass@) so secrets never enter metadata or logs */
    const char* at = NULL;
    for (const char* q = p; q < auth_end; q++) {
        if (*q == '@') at = q;
    }
    const char* host_start = at ? (at + 1) : p;
    if (host_start >= auth_end) {
        return -5;
    }

    if (*host_start == '[') {
        const char* rb = memchr(host_start, ']', (size_t)(auth_end - host_start));
        if (!rb) return -6;
        size_t hlen = (size_t)(rb - host_start - 1);
        if (hlen == 0 || hlen >= host_len) return -6;
        memcpy(host_out, host_start + 1, hlen);
        host_out[hlen] = '\0';
        if (rb + 1 < auth_end && *(rb + 1) == ':') {
            int parsed = atoi(rb + 2);
            if (parsed <= 0 || parsed > 65535) return -7;
            *port_out = parsed;
        }
    } else {
        const char* colon = NULL;
        for (const char* q = auth_end - 1; q >= host_start; q--) {
            if (*q == ':') { colon = q; break; }
        }
        size_t hlen = colon ? (size_t)(colon - host_start) : (size_t)(auth_end - host_start);
        if (hlen == 0 || hlen >= host_len) return -6;
        memcpy(host_out, host_start, hlen);
        host_out[hlen] = '\0';
        if (colon) {
            int parsed = atoi(colon + 1);
            if (parsed <= 0 || parsed > 65535) return -7;
            *port_out = parsed;
        }
    }

    if (*auth_end == '/') {
        const char* path_end = auth_end;
        while (*path_end && *path_end != '?' && *path_end != '#') path_end++;
        size_t plen = (size_t)(path_end - auth_end);
        if (plen >= path_len) plen = path_len - 1;
        memcpy(path_out, auth_end, plen);
        path_out[plen] = '\0';
    }
    return 0;
}

void oc_sanitize_error(const char* raw, char* out, size_t out_len) {
    if (!out || out_len == 0) return;
    out[0] = '\0';
    if (!raw || raw[0] == '\0') return;

    static const char* const kSecretKeys[] = {
        "password=", "password:", "passcode=", "passcode:",
        "otp=", "otp:", "cookie=", "cookie:",
        "webvpn=", "webvpn:", "token=", "token:",
        "authkey=", "authkey:", "secret=", "secret:",
        "bearer ", "tskey-", "nodekey:", "privkey:",
        NULL
    };

    size_t j = 0;
    const char* p = raw;
    while (*p && j + 1 < out_len) {
        int matched = 0;
        for (int i = 0; kSecretKeys[i] != NULL; i++) {
            const char* k = kSecretKeys[i];
            size_t klen = strlen(k);
            if (ci_starts_with(p, k)) {
                size_t copy = klen;
                if (j + copy + 4 >= out_len) copy = (out_len - 1 - j);
                memcpy(out + j, p, copy);
                j += copy;
                if (j + 3 < out_len) {
                    memcpy(out + j, "***", 3);
                    j += 3;
                }
                p += klen;
                while (*p && !isspace((unsigned char)*p) && *p != ';' && *p != '&' && *p != ',' && *p != '"' && *p != '}') {
                    p++;
                }
                matched = 1;
                break;
            }
        }
        if (matched) continue;
        /* Redact URL userinfo (://user:pass@) */
        if (p[0] == ':' && p[1] == '/' && p[2] == '/') {
            const char* after = p + 3;
            const char* scan = after;
            const char* at = NULL;
            while (*scan && !isspace((unsigned char)*scan) && *scan != '/' && *scan != '?') {
                if (*scan == '@') at = scan;
                scan++;
            }
            if (at) {
                if (j + 7 < out_len) {
                    memcpy(out + j, "://***@", 7);
                    j += 7;
                }
                p = at + 1;
                continue;
            }
        }
        out[j++] = *p++;
    }
    out[j] = '\0';
}

void oc_json_escape(const char* src, char* out, size_t out_len) {
    if (!out || out_len == 0) return;
    if (!src) {
        out[0] = '\0';
        return;
    }
    size_t j = 0;
    for (const unsigned char* p = (const unsigned char*)src; *p && j + 6 < out_len; p++) {
        switch (*p) {
            case '"': out[j++] = '\\'; out[j++] = '"'; break;
            case '\\': out[j++] = '\\'; out[j++] = '\\'; break;
            case '\b': out[j++] = '\\'; out[j++] = 'b'; break;
            case '\f': out[j++] = '\\'; out[j++] = 'f'; break;
            case '\n': out[j++] = '\\'; out[j++] = 'n'; break;
            case '\r': out[j++] = '\\'; out[j++] = 'r'; break;
            case '\t': out[j++] = '\\'; out[j++] = 't'; break;
            default:
                if (*p < 0x20) {
                    j += (size_t)snprintf(out + j, out_len - j, "\\u%04x", (unsigned int)*p);
                } else {
                    out[j++] = (char)*p;
                }
                break;
        }
    }
    out[j] = '\0';
}

int oc_netmask_to_prefix(const char* netmask) {
    if (!netmask || netmask[0] == '\0') return 32;
    unsigned int a = 0, b = 0, c = 0, d = 0;
    if (sscanf(netmask, "%u.%u.%u.%u", &a, &b, &c, &d) != 4) {
        int maybe_prefix = atoi(netmask);
        if (maybe_prefix >= 0 && maybe_prefix <= 32) return maybe_prefix;
        return 32;
    }
    if (a > 255 || b > 255 || c > 255 || d > 255) return 32;
    uint32_t mask = (a << 24) | (b << 16) | (c << 8) | d;
    int bits = 0;
    for (int i = 31; i >= 0; i--) {
        if ((mask >> i) & 1U) bits++;
        else break;
    }
    return bits;
}

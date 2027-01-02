#include "oc_helpers.h"

#include <ctype.h>
#include <stdarg.h>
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

static int is_ident_char(unsigned char c) {
    return isalnum(c) || c == '_' || c == '-';
}

int oc_buf_appendf(char* buf, size_t buf_len, size_t* pos, const char* fmt, ...) {
    if (!buf || !pos || !fmt || buf_len == 0) {
        return -1;
    }
    if (*pos >= buf_len) {
        buf[buf_len - 1] = '\0';
        return -1;
    }
    size_t rem = buf_len - *pos;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf + *pos, rem, fmt, ap);
    va_end(ap);
    if (n < 0 || (size_t)n >= rem) {
        /* Keep buffer strictly NUL-terminated at previous valid boundary */
        buf[*pos] = '\0';
        return -1;
    }
    *pos += (size_t)n;
    return 0;
}

int oc_split_cert_confirm(const char* input, uint64_t* out_cid, char* out_hash, size_t hash_len) {
    if (!input || !out_cid || !out_hash || hash_len == 0) {
        return -1;
    }
    *out_cid = 0;
    out_hash[0] = '\0';
    const char* bar = strchr(input, '|');
    if (bar) {
        char id_buf[32];
        size_t id_len = (size_t)(bar - input);
        if (id_len == 0 || id_len >= sizeof(id_buf)) {
            return -1;
        }
        for (size_t i = 0; i < id_len; i++) {
            if (!isdigit((unsigned char)input[i])) {
                return -1;
            }
            id_buf[i] = input[i];
        }
        id_buf[id_len] = '\0';
        *out_cid = (uint64_t)strtoull(id_buf, NULL, 10);
        input = bar + 1;
    }
    while (*input && isspace((unsigned char)*input)) input++;
    size_t hlen = strlen(input);
    if (hlen == 0 || hlen >= hash_len) {
        return -1;
    }
    memcpy(out_hash, input, hlen + 1);
    return 0;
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

static size_t append_str(char* out, size_t out_len, size_t j, const char* s, size_t slen) {
    if (j + 1 >= out_len) return j;
    size_t avail = out_len - 1 - j;
    size_t copy = slen < avail ? slen : avail;
    memcpy(out + j, s, copy);
    return j + copy;
}

void oc_sanitize_error(const char* raw, char* out, size_t out_len) {
    if (!out || out_len == 0) return;
    out[0] = '\0';
    if (!raw || raw[0] == '\0') return;

    /* Sensitive HTTP/CSTP headers: redact EVERYTHING until CR/LF (handles spaces after ':') */
    static const char* const kHeaderNames[] = {
        "set-cookie", "cookie", "proxy-authorization", "authorization",
        "x-cstp-address", "x-cstp-token", "x-cstp-cookie", "x-cstp-",
        NULL
    };
    /* Key/value secrets: allow arbitrary horizontal whitespace around '=' or ':' */
    static const char* const kKVKeys[] = {
        "password", "passcode", "otp", "cookie", "webvpn",
        "token", "authkey", "auth_key", "secret",
        NULL
    };

    size_t j = 0;
    const char* p = raw;
    while (*p && j + 1 < out_len) {
        int at_word_start = (p == raw || !is_ident_char((unsigned char)p[-1]));
        int matched = 0;

        /* 1. Sensitive header lines: e.g. "Cookie: session=abc; foo=bar" */
        if (at_word_start) {
            for (int i = 0; kHeaderNames[i] != NULL; i++) {
                const char* name = kHeaderNames[i];
                size_t nlen = strlen(name);
                if (ci_starts_with(p, name)) {
                    const char* scan = p + nlen;
                    /* For prefix "x-cstp-", consume the rest of the header name up to ':' */
                    if (name[nlen - 1] == '-') {
                        while (*scan && is_ident_char((unsigned char)*scan)) scan++;
                    }
                    while (*scan == ' ' || *scan == '\t') scan++;
                    if (*scan == ':') {
                        size_t header_len = (size_t)((scan + 1) - p);
                        j = append_str(out, out_len, j, p, header_len);
                        j = append_str(out, out_len, j, " [REDACTED]", 11);
                        p = scan + 1;
                        while (*p && *p != '\r' && *p != '\n') p++;
                        matched = 1;
                        break;
                    }
                }
            }
            if (matched) continue;
        }

        /* 2. Key/value secrets allowing whitespace before/after '=' or ':' */
        if (at_word_start) {
            for (int i = 0; kKVKeys[i] != NULL; i++) {
                const char* k = kKVKeys[i];
                size_t klen = strlen(k);
                if (ci_starts_with(p, k)) {
                    const char* scan = p + klen;
                    while (*scan == ' ' || *scan == '\t') scan++;
                    if (*scan == '=' || *scan == ':') {
                        size_t prefix_len = (size_t)((scan + 1) - p);
                        j = append_str(out, out_len, j, p, prefix_len);
                        p = scan + 1;
                        while (*p == ' ' || *p == '\t') {
                            j = append_str(out, out_len, j, p, 1);
                            p++;
                        }
                        j = append_str(out, out_len, j, "***", 3);
                        while (*p && !isspace((unsigned char)*p) &&
                               *p != ';' && *p != '&' && *p != ',' &&
                               *p != '"' && *p != '}') {
                            p++;
                        }
                        matched = 1;
                        break;
                    }
                }
            }
            if (matched) continue;
        }

        /* 3. Bearer / tskey- / nodekey: / privkey: tokens */
        if (at_word_start && ci_starts_with(p, "bearer")) {
            const char* scan = p + 6;
            if (*scan == ' ' || *scan == '\t') {
                j = append_str(out, out_len, j, p, 6);
                j = append_str(out, out_len, j, " ***", 4);
                while (*scan == ' ' || *scan == '\t') scan++;
                while (*scan && !isspace((unsigned char)*scan) &&
                       *scan != ';' && *scan != ',' && *scan != '"' && *scan != '}') {
                    scan++;
                }
                p = scan;
                continue;
            }
        }
        if (ci_starts_with(p, "tskey-")) {
            j = append_str(out, out_len, j, "tskey-***", 9);
            p += 6;
            while (*p && (isalnum((unsigned char)*p) || *p == '_' || *p == '-')) p++;
            continue;
        }
        if (ci_starts_with(p, "webvpn") && (p[6] == '=' || p[6] == ':' || isspace((unsigned char)p[6]))) {
            j = append_str(out, out_len, j, "webvpn=[REDACTED]", 17);
            p += 6;
            while (*p && *p != '\r' && *p != '\n' && *p != ';') p++;
            continue;
        }

        /* 4. URL userinfo (://user:pass@) */
        if (p[0] == ':' && p[1] == '/' && p[2] == '/') {
            const char* after = p + 3;
            const char* scan = after;
            const char* at = NULL;
            while (*scan && !isspace((unsigned char)*scan) && *scan != '/' && *scan != '?') {
                if (*scan == '@') at = scan;
                scan++;
            }
            if (at) {
                j = append_str(out, out_len, j, "://***@", 7);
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
                    size_t rem = out_len - j;
                    int n = snprintf(out + j, rem, "\\u%04x", (unsigned int)*p);
                    if (n < 0 || (size_t)n >= rem) {
                        out[j] = '\0';
                        return;
                    }
                    j += (size_t)n;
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

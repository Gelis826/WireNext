#include "oc_helpers.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "openconnect.h"

#ifndef OC_FORM_OPT_SECOND_AUTH
#define OC_FORM_OPT_SECOND_AUTH 0x8000
#endif

#define OC_STATE_DISCONNECTED 0
#define OC_STATE_PREPARING    1
#define OC_STATE_CONNECTING   2
#define OC_STATE_CONNECTED    3
#define OC_STATE_RECONNECTING 4
#define OC_STATE_STOPPING     5
#define OC_STATE_FAILED       6

#define MAX_SESSIONS 16

typedef struct {
    int32_t net_id;
} NetConn_NetHandle;

extern int32_t OH_NetConn_BindSocket(int32_t socketFd, NetConn_NetHandle* netHandle);

typedef void (*oc_log_cb_t)(int32_t level, const char* msg);
typedef void (*oc_event_cb_t)(uint64_t handle, const char* event_type, const char* payload_json);

typedef struct {
    uint64_t handle;
    int in_use;
    int stopping;
    int failed;
    int started;
    int tun_attached;
    int dup_tun_fd;
    int cmd_fd;
    int state;
    int64_t connected_at;
    char last_error[512];
    char server_url[512];
    char server_host[256];
    int32_t server_port;
    char server_path[256];
    char protocol[32];
    char auth_group[128];
    char username[128];
    char password[256];
    char key_password[256];
    char trusted_sha256[128];
    char cert_file[512];
    char key_file[512];
    char virtual_ip[64];
    int allow_dtls;
    int prefill_auth_attempts;
    int reconnect_requested;
    uint64_t rx_bytes;
    uint64_t tx_bytes;
    uint64_t rx_packets;
    uint64_t tx_packets;

    struct openconnect_info* vpninfo;
    pthread_t worker;
    int worker_started;
    pthread_mutex_t mu;
    pthread_cond_t cond;
    oc_event_cb_t event_cb;

#define OC_WAIT_NONE           0
#define OC_WAIT_AUTH_CHALLENGE 1
#define OC_WAIT_CERT_CONFIRM   2

#define OC_CERT_TIMEOUT_MS     90000
#define OC_AUTH_TIMEOUT_MS     120000
#define OC_TUN_TIMEOUT_MS      30000

    /* Interactive session-scoped challenge tracking */
    uint64_t next_challenge_id;
    uint64_t active_challenge_id;
    int waiting_type;
    char waiting_cert_hash[192];

    /* Interactive auth_challenge handoff */
    int waiting_auth;
    int auth_ready;
    int auth_cancelled;
    char auth_response_json[2048];

    /* Interactive cert_confirm handoff */
    int waiting_cert;
    int cert_ready;
    int cert_trusted;
} oc_session_t;

static pthread_mutex_t g_mgr_mu = PTHREAD_MUTEX_INITIALIZER;
static oc_session_t g_sessions[MAX_SESSIONS];
static uint64_t g_next_handle = 1;
static oc_log_cb_t g_log_cb = NULL;
static int32_t g_physical_net_id = 0;

static void emit_log(int32_t level, const char* msg) {
    if (!msg) return;
    oc_log_cb_t cb = __atomic_load_n(&g_log_cb, __ATOMIC_ACQUIRE);
    if (!cb) return;
    char safe[512];
    oc_sanitize_error(msg, safe, sizeof(safe));
    cb(level, safe);
}

static void stats_handler_cb(void* privdata, const struct oc_stats* stats) {
    oc_session_t* s = (oc_session_t*)privdata;
    if (!s || !stats) return;
    __atomic_store_n(&s->rx_bytes, stats->rx_bytes, __ATOMIC_RELAXED);
    __atomic_store_n(&s->tx_bytes, stats->tx_bytes, __ATOMIC_RELAXED);
    __atomic_store_n(&s->rx_packets, stats->rx_pkts, __ATOMIC_RELAXED);
    __atomic_store_n(&s->tx_packets, stats->tx_pkts, __ATOMIC_RELAXED);
}

static int json_get_string(const char* json, const char* key, char* out, size_t out_len) {
    return oc_json_get_string(json, key, out, out_len);
}

static int json_get_bool(const char* json, const char* key, int default_val) {
    return oc_json_get_bool(json, key, default_val);
}

static int json_get_int(const char* json, const char* key, int default_val) {
    return oc_json_get_int(json, key, default_val);
}

static uint64_t json_get_uint64(const char* json, const char* key, uint64_t default_val) {
    return oc_json_get_uint64(json, key, default_val);
}

static void emit_event(oc_session_t* s, const char* ev, const char* payload) {
    if (!s || !ev) return;
    pthread_mutex_lock(&s->mu);
    oc_event_cb_t cb = s->stopping ? NULL : s->event_cb;
    uint64_t h = s->handle;
    pthread_mutex_unlock(&s->mu);
    if (cb) {
        cb(h, ev, payload ? payload : "{}");
    }
}

static int cond_wait_timeout_ms(pthread_cond_t* cond, pthread_mutex_t* mu, int timeout_ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += timeout_ms / 1000;
    ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    return pthread_cond_timedwait(cond, mu, &ts);
}

static oc_session_t* find_session_locked(uint64_t handle) {
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].in_use && g_sessions[i].handle == handle) {
            return &g_sessions[i];
        }
    }
    return NULL;
}

static void cleanup_temp_files(oc_session_t* s) {
    if (s->cert_file[0]) {
        unlink(s->cert_file);
        s->cert_file[0] = '\0';
    }
    if (s->key_file[0]) {
        unlink(s->key_file);
        s->key_file[0] = '\0';
    }
}

static void set_state(oc_session_t* s, int new_state) {
    pthread_mutex_lock(&s->mu);
    int changed = (s->state != new_state);
    s->state = new_state;
    if (new_state == OC_STATE_CONNECTED && s->connected_at == 0) {
        s->connected_at = (int64_t)time(NULL);
    }
    pthread_mutex_unlock(&s->mu);
    if (changed) {
        char buf[96];
        snprintf(buf, sizeof(buf), "{\"state\":%d}", new_state);
        emit_event(s, "state_changed", buf);
    }
}

static void protect_socket_cb(void* privdata, int fd) {
    (void)privdata;
    int32_t nid = __atomic_load_n(&g_physical_net_id, __ATOMIC_ACQUIRE);
    if (nid > 0 && fd >= 0) {
        NetConn_NetHandle h = { .net_id = nid };
        int32_t rc = OH_NetConn_BindSocket(fd, &h);
        if (rc != 0) {
            char msg[128];
            snprintf(msg, sizeof(msg), "OH_NetConn_BindSocket(fd=%d, netId=%d) rc=%d", fd, nid, rc);
            emit_log(5, msg);
        }
    }
}

static void progress_cb(void* privdata, int level, const char* fmt, ...) {
    (void)privdata;
    if (level > PRG_INFO) return;
    char raw[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(raw, sizeof(raw), fmt, ap);
    va_end(ap);
    int32_t hilog_lvl = (level == PRG_ERR) ? 6 : (level == PRG_INFO ? 4 : 3);
    emit_log(hilog_lvl, raw);
}

static int validate_peer_cert_cb(void* privdata, const char* reason) {
    oc_session_t* s = (oc_session_t*)privdata;
    if (!s || !s->vpninfo) return -1;

    const char* hash = openconnect_get_peer_cert_hash(s->vpninfo);
    if (!hash || !hash[0]) {
        return -1;
    }
    /* Case-sensitive comparison: Base64 pin-sha256 fingerprints are case-sensitive. */
    if (s->trusted_sha256[0] && strcmp(hash, s->trusted_sha256) == 0) {
        return 0;
    }

    char esc_reason[256];
    char esc_hash[192];
    char esc_host[300];
    oc_json_escape(reason ? reason : "untrusted", esc_reason, sizeof(esc_reason));
    oc_json_escape(hash, esc_hash, sizeof(esc_hash));
    oc_json_escape(s->server_host, esc_host, sizeof(esc_host));

    pthread_mutex_lock(&s->mu);
    if (s->stopping) {
        pthread_mutex_unlock(&s->mu);
        return -1;
    }
    uint64_t cid = ++s->next_challenge_id;
    s->active_challenge_id = cid;
    s->waiting_type = OC_WAIT_CERT_CONFIRM;
    s->waiting_cert = 1;
    s->cert_ready = 0;
    s->cert_trusted = 0;
    snprintf(s->waiting_cert_hash, sizeof(s->waiting_cert_hash), "%s", hash);
    pthread_mutex_unlock(&s->mu);

    char payload[1280];
    size_t pos = 0;
    if (oc_buf_appendf(payload, sizeof(payload), &pos,
                       "{\"challengeId\":%llu,\"host\":\"%s\",\"port\":%d,\"sha256\":\"%s\",\"reason\":\"%s\"}",
                       (unsigned long long)cid, esc_host, s->server_port, esc_hash, esc_reason) != 0) {
        pthread_mutex_lock(&s->mu);
        s->waiting_cert = 0;
        s->waiting_type = OC_WAIT_NONE;
        s->active_challenge_id = 0;
        s->waiting_cert_hash[0] = '\0';
        pthread_mutex_unlock(&s->mu);
        return -1;
    }

    emit_event(s, "cert_confirm", payload);

    pthread_mutex_lock(&s->mu);
    int timed_out = 0;
    while (!s->cert_ready && !s->stopping) {
        if (cond_wait_timeout_ms(&s->cond, &s->mu, OC_CERT_TIMEOUT_MS) == ETIMEDOUT) {
            timed_out = 1;
            break;
        }
    }
    int trusted = (!timed_out && !s->stopping && s->cert_trusted);
    if (timed_out) {
        s->failed = 1;
        snprintf(s->last_error, sizeof(s->last_error), "等待确认服务端证书指纹超时");
    }
    s->waiting_cert = 0;
    s->waiting_type = OC_WAIT_NONE;
    s->active_challenge_id = 0;
    s->waiting_cert_hash[0] = '\0';
    if (trusted) {
        snprintf(s->trusted_sha256, sizeof(s->trusted_sha256), "%s", hash);
    }
    pthread_mutex_unlock(&s->mu);
    return trusted ? 0 : -1;
}

static int is_username_opt_name(const char* name) {
    if (!name || !name[0]) return 0;
    return (strcasecmp(name, "username") == 0 || strcasecmp(name, "user") == 0);
}

static int is_authgroup_opt(const struct oc_auth_form* form, const struct oc_form_opt* opt) {
    if (!form || !opt || !form->authgroup_opt) return 0;
    return (opt == &form->authgroup_opt->form);
}

static void build_form_banner(const struct oc_auth_form* form, char* out, size_t out_len) {
    if (!out || out_len == 0) return;
    out[0] = '\0';
    if (!form) return;
    const char* err = (form->error && form->error[0]) ? form->error : NULL;
    const char* msg = (form->message && form->message[0]) ? form->message : NULL;
    const char* ban = (form->banner && form->banner[0]) ? form->banner : NULL;
    char raw[512];
    size_t pos = 0;
    raw[0] = '\0';
    if (err) {
        (void)oc_buf_appendf(raw, sizeof(raw), &pos, "%s", err);
    }
    if (msg && (!err || strcmp(msg, err) != 0)) {
        (void)oc_buf_appendf(raw, sizeof(raw), &pos, "%s%s", pos > 0 ? " - " : "", msg);
    }
    if (ban && pos == 0) {
        (void)oc_buf_appendf(raw, sizeof(raw), &pos, "%s", ban);
    }
    if (raw[0]) {
        oc_sanitize_error(raw, out, out_len);
    }
}

static int process_auth_form_cb(void* privdata, struct oc_auth_form* form) {
    oc_session_t* s = (oc_session_t*)privdata;
    if (!s || !form) return OC_FORM_RESULT_CANCELLED;

    /* Only auto-submit pre-supplied credentials once when EVERY required field
     * (group/username/password) is non-empty and no OTP/second-auth is needed.
     * NEVER consume s->password when falling back to the interactive sheet. */
    int needs_prompt = (s->prefill_auth_attempts > 0);
    int has_password_opt = 0;
    for (struct oc_form_opt* opt = form->opts; opt; opt = opt->next) {
        if (opt->flags & OC_FORM_OPT_IGNORE) continue;
        if (opt->type == OC_FORM_OPT_SELECT) {
            if (!is_authgroup_opt(form, opt) || !s->auth_group[0]) {
                needs_prompt = 1;
            }
        } else if (opt->type == OC_FORM_OPT_TEXT) {
            if (!is_username_opt_name(opt->name) || !s->username[0]) {
                needs_prompt = 1;
            }
        } else if (opt->type == OC_FORM_OPT_PASSWORD) {
            has_password_opt = 1;
            if ((opt->flags & OC_FORM_OPT_SECOND_AUTH) || !s->password[0]) {
                needs_prompt = 1;
            }
        } else if (opt->type == OC_FORM_OPT_TOKEN) {
            needs_prompt = 1;
        }
    }

    if (!needs_prompt) {
        for (struct oc_form_opt* opt = form->opts; opt; opt = opt->next) {
            if (opt->flags & OC_FORM_OPT_IGNORE) continue;
            if (opt->type == OC_FORM_OPT_SELECT && is_authgroup_opt(form, opt) && s->auth_group[0]) {
                openconnect_set_option_value(opt, s->auth_group);
            } else if (opt->type == OC_FORM_OPT_TEXT && is_username_opt_name(opt->name) && s->username[0]) {
                openconnect_set_option_value(opt, s->username);
            } else if (opt->type == OC_FORM_OPT_PASSWORD && s->password[0]) {
                openconnect_set_option_value(opt, s->password);
            }
        }
        if (has_password_opt) {
            oc_secure_zero(s->password, sizeof(s->password)); /* consume once on real submit */
        }
        s->prefill_auth_attempts++;
        return OC_FORM_RESULT_OK;
    }

    pthread_mutex_lock(&s->mu);
    if (s->stopping) {
        pthread_mutex_unlock(&s->mu);
        return OC_FORM_RESULT_CANCELLED;
    }
    uint64_t cid = ++s->next_challenge_id;
    s->active_challenge_id = cid;
    s->waiting_type = OC_WAIT_AUTH_CHALLENGE;
    s->waiting_auth = 1;
    s->auth_ready = 0;
    s->auth_cancelled = 0;
    oc_secure_zero(s->auth_response_json, sizeof(s->auth_response_json));
    pthread_mutex_unlock(&s->mu);

    /* Serialize auth form options with strict truncation checks (P0 #2: zero OOB writes) */
    char payload[3072];
    size_t pos = 0;
    char banner_buf[512];
    char esc_banner[768];
    build_form_banner(form, banner_buf, sizeof(banner_buf));
    oc_json_escape(banner_buf, esc_banner, sizeof(esc_banner));
    if (oc_buf_appendf(payload, sizeof(payload), &pos,
                       "{\"challengeId\":%llu,\"banner\":\"%s\",\"fields\":[",
                       (unsigned long long)cid, esc_banner) != 0) {
        goto serialize_fail;
    }
    int first_field = 1;
    for (struct oc_form_opt* opt = form->opts; opt; opt = opt->next) {
        if (opt->flags & OC_FORM_OPT_IGNORE) continue;
        if (opt->type == OC_FORM_OPT_HIDDEN) continue;
        const char* kind = "text";
        const char* default_val = "";
        int is_group = (opt->type == OC_FORM_OPT_SELECT && is_authgroup_opt(form, opt));
        if (opt->type == OC_FORM_OPT_PASSWORD) {
            kind = "password";
        } else if (opt->type == OC_FORM_OPT_SELECT) {
            kind = "select";
            if (is_group && s->auth_group[0]) default_val = s->auth_group;
            else if (opt->_value && opt->_value[0]) default_val = opt->_value;
        } else if (opt->type == OC_FORM_OPT_TOKEN) {
            kind = "token";
        } else if (opt->type == OC_FORM_OPT_TEXT) {
            if (s->username[0] && is_username_opt_name(opt->name)) default_val = s->username;
            else if (opt->_value && opt->_value[0]) default_val = opt->_value;
        }

        char esc_name[128], esc_label[192], esc_def[192];
        oc_json_escape(opt->name ? opt->name : "", esc_name, sizeof(esc_name));
        oc_json_escape(opt->label ? opt->label : "", esc_label, sizeof(esc_label));
        oc_json_escape(default_val, esc_def, sizeof(esc_def));
        if (oc_buf_appendf(payload, sizeof(payload), &pos,
                           "%s{\"name\":\"%s\",\"label\":\"%s\",\"type\":\"%s\",\"secondAuth\":%s,\"isAuthGroup\":%s,\"defaultValue\":\"%s\"",
                           first_field ? "" : ",",
                           esc_name, esc_label, kind,
                           (opt->flags & OC_FORM_OPT_SECOND_AUTH) ? "true" : "false",
                           is_group ? "true" : "false",
                           esc_def) != 0) {
            goto serialize_fail;
        }
        first_field = 0;
        if (opt->type == OC_FORM_OPT_SELECT) {
            struct oc_form_opt_select* sel = (struct oc_form_opt_select*)opt;
            if (oc_buf_appendf(payload, sizeof(payload), &pos, ",\"choices\":[") != 0) {
                goto serialize_fail;
            }
            for (int c = 0; c < sel->nr_choices; c++) {
                char esc_cn[128], esc_cl[128];
                oc_json_escape(sel->choices[c]->name ? sel->choices[c]->name : "", esc_cn, sizeof(esc_cn));
                oc_json_escape(sel->choices[c]->label ? sel->choices[c]->label : "", esc_cl, sizeof(esc_cl));
                if (oc_buf_appendf(payload, sizeof(payload), &pos,
                                   "%s{\"name\":\"%s\",\"label\":\"%s\"}",
                                   c == 0 ? "" : ",", esc_cn, esc_cl) != 0) {
                    goto serialize_fail;
                }
            }
            if (oc_buf_appendf(payload, sizeof(payload), &pos, "]") != 0) {
                goto serialize_fail;
            }
        }
        if (oc_buf_appendf(payload, sizeof(payload), &pos, "}") != 0) {
            goto serialize_fail;
        }
    }
    if (oc_buf_appendf(payload, sizeof(payload), &pos, "]}") != 0) {
        goto serialize_fail;
    }

    emit_event(s, "auth_challenge", payload);

    pthread_mutex_lock(&s->mu);
    int timed_out = 0;
    while (!s->auth_ready && !s->stopping) {
        if (cond_wait_timeout_ms(&s->cond, &s->mu, OC_AUTH_TIMEOUT_MS) == ETIMEDOUT) {
            timed_out = 1;
            break;
        }
    }
    int cancelled = (timed_out || s->stopping || s->auth_cancelled);
    if (timed_out) {
        s->failed = 1;
        snprintf(s->last_error, sizeof(s->last_error), "等待交互式认证响应超时");
    }
    char resp_copy[2048];
    memcpy(resp_copy, s->auth_response_json, sizeof(resp_copy));
    oc_secure_zero(s->auth_response_json, sizeof(s->auth_response_json));
    s->waiting_auth = 0;
    s->waiting_type = OC_WAIT_NONE;
    s->active_challenge_id = 0;
    pthread_mutex_unlock(&s->mu);

    if (cancelled) {
        oc_secure_zero(resp_copy, sizeof(resp_copy));
        return OC_FORM_RESULT_CANCELLED;
    }

    int changed_group = json_get_bool(resp_copy, "newGroup", 0);
    int missing_username = 0;
    for (struct oc_form_opt* opt = form->opts; opt; opt = opt->next) {
        if (opt->flags & OC_FORM_OPT_IGNORE) continue;
        if (!opt->name) continue;
        char val[256];
        if (changed_group && !is_authgroup_opt(form, opt)) {
            continue;
        }
        if (json_get_string(resp_copy, opt->name, val, sizeof(val))) {
            if (!changed_group && opt->type == OC_FORM_OPT_TEXT && is_username_opt_name(opt->name)) {
                if (val[0] == '\0') {
                    if (s->username[0]) {
                        snprintf(val, sizeof(val), "%s", s->username);
                    } else {
                        missing_username = 1;
                    }
                } else {
                    snprintf(s->username, sizeof(s->username), "%s", val);
                }
            }
            if (!missing_username) {
                openconnect_set_option_value(opt, val);
                if (opt->type == OC_FORM_OPT_SELECT && is_authgroup_opt(form, opt) && val[0]) {
                    snprintf(s->auth_group, sizeof(s->auth_group), "%s", val);
                }
            }
            oc_secure_zero(val, sizeof(val));
        } else if (!changed_group && opt->type == OC_FORM_OPT_TEXT && is_username_opt_name(opt->name)) {
            if (s->username[0]) {
                openconnect_set_option_value(opt, s->username);
            } else {
                missing_username = 1;
            }
        }
    }
    oc_secure_zero(resp_copy, sizeof(resp_copy));
    if (missing_username) {
        emit_log(5, "OpenConnect refusing to submit empty username");
        pthread_mutex_lock(&s->mu);
        s->failed = 1;
        snprintf(s->last_error, sizeof(s->last_error), "用户名不能为空，已取消提交以防触发服务端封禁");
        pthread_mutex_unlock(&s->mu);
        return OC_FORM_RESULT_CANCELLED;
    }
    return changed_group ? OC_FORM_RESULT_NEWGROUP : OC_FORM_RESULT_OK;

serialize_fail:
    emit_log(6, "OpenConnect auth form exceeded buffer limit; cancelling form");
    pthread_mutex_lock(&s->mu);
    s->failed = 1;
    snprintf(s->last_error, sizeof(s->last_error), "服务端认证表单过长，已安全取消");
    s->waiting_auth = 0;
    s->waiting_type = OC_WAIT_NONE;
    s->active_challenge_id = 0;
    pthread_mutex_unlock(&s->mu);
    return OC_FORM_RESULT_CANCELLED;
}

static int emit_tun_spec_from_ip_info(oc_session_t* s, const struct oc_ip_info* info) {
    if (!info) return -1;
    int mtu = (info->mtu >= 576 && info->mtu <= 1500) ? info->mtu : 1400;
    int has_v4 = (info->addr && info->addr[0]);
    int has_v6 = (info->addr6 && info->addr6[0]);
    if (!has_v4 && !has_v6) {
        return -1;
    }

    if (has_v4) {
        snprintf(s->virtual_ip, sizeof(s->virtual_ip), "%s", info->addr);
    } else if (has_v6) {
        snprintf(s->virtual_ip, sizeof(s->virtual_ip), "%s", info->addr6);
    }

    oc_dyn_buf_t db;
    if (oc_dyn_init(&db, 4096, 131072) != 0) {
        return -1;
    }
    if (oc_dyn_appendf(&db, "{\"sessionName\":\"WireNext-OC\",\"addresses\":[") != 0) {
        goto fail;
    }
    int addr_count = 0;
    if (has_v4) {
        int prefix = oc_netmask_to_prefix(info->netmask);
        char esc_ip[128];
        oc_json_escape(info->addr, esc_ip, sizeof(esc_ip));
        if (oc_dyn_appendf(&db, "{\"address\":\"%s\",\"prefixLength\":%d,\"ipv6\":false}",
                           esc_ip, prefix) != 0) {
            goto fail;
        }
        addr_count++;
    }
    if (has_v6) {
        int prefix6 = 128;
        char addr6_copy[128];
        snprintf(addr6_copy, sizeof(addr6_copy), "%s", info->addr6);
        char* slash = strchr(addr6_copy, '/');
        if (slash) {
            *slash = '\0';
            prefix6 = oc_ipv6_netmask_to_prefix(slash + 1);
        } else if (info->netmask6 && info->netmask6[0]) {
            prefix6 = oc_ipv6_netmask_to_prefix(info->netmask6);
        }
        char esc_ip6[192];
        oc_json_escape(addr6_copy, esc_ip6, sizeof(esc_ip6));
        if (oc_dyn_appendf(&db, "%s{\"address\":\"%s\",\"prefixLength\":%d,\"ipv6\":true}",
                           addr_count > 0 ? "," : "", esc_ip6, prefix6) != 0) {
            goto fail;
        }
    }

    if (oc_dyn_appendf(&db, "],\"routes\":[") != 0) {
        goto fail;
    }
    int rt_count = 0;
    if (info->split_includes) {
        for (struct oc_split_include* r = info->split_includes; r; r = r->next) {
            if (!r->route) continue;
            char rc[128], esc_rc[192];
            int pref = 32, is6 = 0;
            if (oc_parse_split_route(r->route, rc, sizeof(rc), &pref, &is6) != 0) continue;
            oc_json_escape(rc, esc_rc, sizeof(esc_rc));
            if (oc_dyn_appendf(&db, "%s{\"address\":\"%s\",\"prefixLength\":%d,\"ipv6\":%s,\"excluded\":false}",
                               rt_count > 0 ? "," : "", esc_rc, pref, is6 ? "true" : "false") != 0) {
                goto fail;
            }
            rt_count++;
        }
    } else {
        if (has_v4) {
            if (oc_dyn_appendf(&db, "{\"address\":\"0.0.0.0\",\"prefixLength\":0,\"ipv6\":false,\"excluded\":false}") != 0) {
                goto fail;
            }
            rt_count++;
        }
        if (has_v6) {
            if (oc_dyn_appendf(&db, "%s{\"address\":\"::\",\"prefixLength\":0,\"ipv6\":true,\"excluded\":false}",
                               rt_count > 0 ? "," : "") != 0) {
                goto fail;
            }
            rt_count++;
        }
    }
    if (info->split_excludes) {
        for (struct oc_split_include* r = info->split_excludes; r; r = r->next) {
            if (!r->route) continue;
            char rc[128], esc_rc[192];
            int pref = 32, is6 = 0;
            if (oc_parse_split_route(r->route, rc, sizeof(rc), &pref, &is6) != 0) continue;
            oc_json_escape(rc, esc_rc, sizeof(esc_rc));
            if (oc_dyn_appendf(&db, "%s{\"address\":\"%s\",\"prefixLength\":%d,\"ipv6\":%s,\"excluded\":true}",
                               rt_count > 0 ? "," : "", esc_rc, pref, is6 ? "true" : "false") != 0) {
                goto fail;
            }
            rt_count++;
        }
    }

    if (oc_dyn_appendf(&db, "],\"dnsAddresses\":[") != 0) {
        goto fail;
    }
    int dns_count = 0;
    for (int i = 0; i < 3; i++) {
        if (info->dns[i] && info->dns[i][0]) {
            char esc_dns[192];
            oc_json_escape(info->dns[i], esc_dns, sizeof(esc_dns));
            if (oc_dyn_appendf(&db, "%s\"%s\"", dns_count > 0 ? "," : "", esc_dns) != 0) {
                goto fail;
            }
            dns_count++;
        }
    }

    if (oc_dyn_appendf(&db, "],\"searchDomains\":[") != 0) {
        goto fail;
    }
    if (info->domain && info->domain[0]) {
        const char* p = info->domain;
        int dom_count = 0;
        while (*p) {
            while (*p == ' ' || *p == '\t' || *p == ',' || *p == ';') p++;
            if (!*p) break;
            const char* start = p;
            while (*p && *p != ' ' && *p != '\t' && *p != ',' && *p != ';') p++;
            size_t len = (size_t)(p - start);
            if (len > 0) {
                char dom[256], esc_dom[320];
                if (len >= sizeof(dom)) len = sizeof(dom) - 1;
                memcpy(dom, start, len);
                dom[len] = '\0';
                oc_json_escape(dom, esc_dom, sizeof(esc_dom));
                if (oc_dyn_appendf(&db, "%s\"%s\"", dom_count > 0 ? "," : "", esc_dom) != 0) {
                    goto fail;
                }
                dom_count++;
            }
        }
    }

    if (oc_dyn_appendf(&db, "],\"mtu\":%d,\"allowIpv4\":%s,\"allowIpv6\":%s}",
                       mtu, has_v4 ? "true" : "false", has_v6 ? "true" : "false") != 0) {
        goto fail;
    }

    emit_event(s, "tun_spec_ready", db.data);
    oc_dyn_free(&db);
    return 0;

fail:
    oc_dyn_free(&db);
    return -1;
}

static void* worker_main(void* arg) {
    oc_session_t* s = (oc_session_t*)arg;
    set_state(s, OC_STATE_CONNECTING);

    int rc = openconnect_obtain_cookie(s->vpninfo);
    if (rc != 0) {
        if (!s->stopping) {
            char err[512];
            pthread_mutex_lock(&s->mu);
            s->failed = 1;
            if (s->last_error[0] == '\0') {
                snprintf(s->last_error, sizeof(s->last_error), "认证失败（code=%d）", rc);
            }
            snprintf(err, sizeof(err), "%s", s->last_error);
            pthread_mutex_unlock(&s->mu);
            set_state(s, OC_STATE_FAILED);
            char esc_err[640];
            char ev[768];
            oc_json_escape(err, esc_err, sizeof(esc_err));
            snprintf(ev, sizeof(ev), "{\"message\":\"%s\"}", esc_err);
            emit_event(s, "auth_failed", ev);
        }
        cleanup_temp_files(s);
        return NULL;
    }

    rc = openconnect_make_cstp_connection(s->vpninfo);
    if (rc != 0) {
        if (!s->stopping) {
            pthread_mutex_lock(&s->mu);
            s->failed = 1;
            snprintf(s->last_error, sizeof(s->last_error), "HTTPS CSTP 建连失败（code=%d）", rc);
            pthread_mutex_unlock(&s->mu);
            set_state(s, OC_STATE_FAILED);
            emit_event(s, "error", "{\"message\":\"HTTPS CSTP 建连失败\"}");
        }
        cleanup_temp_files(s);
        return NULL;
    }

    if (s->allow_dtls) {
        /* DTLS failure gracefully falls back to HTTPS CSTP/TCP */
        if (openconnect_setup_dtls(s->vpninfo, 60) != 0) {
            emit_log(5, "DTLS unavailable, falling back to HTTPS CSTP/TCP");
        }
    }

    const struct oc_ip_info* ipinfo = NULL;
    if (openconnect_get_ip_info(s->vpninfo, &ipinfo, NULL, NULL) != 0 || ipinfo == NULL ||
        emit_tun_spec_from_ip_info(s, ipinfo) != 0) {
        if (!s->stopping) {
            pthread_mutex_lock(&s->mu);
            s->failed = 1;
            snprintf(s->last_error, sizeof(s->last_error), "服务端未下发有效的虚拟网卡 IP / 路由信息");
            pthread_mutex_unlock(&s->mu);
            set_state(s, OC_STATE_FAILED);
            emit_event(s, "error", "{\"message\":\"服务端未下发有效的虚拟网卡 IP / 路由信息\"}");
        }
        cleanup_temp_files(s);
        return NULL;
    }

    /* Strictly wait for ArkTS to deliver dup'd TUN fd (with bounded timeout) before mainloop */
    pthread_mutex_lock(&s->mu);
    int tun_timed_out = 0;
    while (!s->tun_attached && !s->stopping) {
        if (cond_wait_timeout_ms(&s->cond, &s->mu, OC_TUN_TIMEOUT_MS) == ETIMEDOUT) {
            tun_timed_out = 1;
            break;
        }
    }
    int dup_fd = s->dup_tun_fd;
    int abort_now = tun_timed_out || s->stopping || dup_fd < 0;
    if (tun_timed_out && !s->stopping) {
        s->failed = 1;
        snprintf(s->last_error, sizeof(s->last_error), "等待系统创建 TUN 虚拟网卡超时");
    }
    pthread_mutex_unlock(&s->mu);

    if (abort_now) {
        if (tun_timed_out && !s->stopping) {
            set_state(s, OC_STATE_FAILED);
            emit_event(s, "error", "{\"message\":\"等待系统创建 TUN 虚拟网卡超时\"}");
        }
        cleanup_temp_files(s);
        return NULL;
    }

    if (openconnect_setup_tun_fd(s->vpninfo, dup_fd) != 0) {
        pthread_mutex_lock(&s->mu);
        s->failed = 1;
        snprintf(s->last_error, sizeof(s->last_error), "挂载 OpenConnect TUN 句柄失败");
        pthread_mutex_unlock(&s->mu);
        set_state(s, OC_STATE_FAILED);
        cleanup_temp_files(s);
        return NULL;
    }

    set_state(s, OC_STATE_CONNECTED);
    while (!s->stopping) {
        int ml_rc = openconnect_mainloop(s->vpninfo, 60, 10);
        pthread_mutex_lock(&s->mu);
        int want_reconnect = s->reconnect_requested && !s->stopping;
        s->reconnect_requested = 0;
        pthread_mutex_unlock(&s->mu);
        if (s->stopping) {
            break;
        }
        if (want_reconnect || ml_rc == -EAGAIN) {
            set_state(s, OC_STATE_RECONNECTING);
            /* If network is temporarily gone, wait until physicalNetId > 0 or stop. */
            pthread_mutex_lock(&s->mu);
            while (!s->stopping && __atomic_load_n(&g_physical_net_id, __ATOMIC_ACQUIRE) <= 0) {
                cond_wait_timeout_ms(&s->cond, &s->mu, 1000);
            }
            int stop_now = s->stopping;
            pthread_mutex_unlock(&s->mu);
            if (stop_now) break;
            if (openconnect_make_cstp_connection(s->vpninfo) == 0) {
                if (s->allow_dtls) {
                    (void)openconnect_setup_dtls(s->vpninfo, 60);
                }
                set_state(s, OC_STATE_CONNECTED);
                continue;
            }
            emit_log(5, "OpenConnect reconnect failed, exiting mainloop");
        }
        break;
    }

    if (!s->stopping) {
        set_state(s, OC_STATE_DISCONNECTED);
    }
    cleanup_temp_files(s);
    return NULL;
}

void oc_set_log_cb(oc_log_cb_t cb) {
    __atomic_store_n(&g_log_cb, cb, __ATOMIC_RELEASE);
}

char* oc_engine_version(void) {
    const char* v = openconnect_get_version();
    char* out = (char*)malloc(128);
    if (out) snprintf(out, 128, "oc-engine/0.1.0 (openconnect %s + openssl 3.5)", v ? v : "unknown");
    return out;
}

void oc_free_string(char* p) {
    free(p);
}

void oc_set_physical_net_id(int32_t net_id) {
    __atomic_store_n(&g_physical_net_id, net_id, __ATOMIC_RELEASE);
    if (net_id > 0) {
        pthread_mutex_lock(&g_mgr_mu);
        for (int i = 0; i < MAX_SESSIONS; i++) {
            if (g_sessions[i].in_use) {
                pthread_mutex_lock(&g_sessions[i].mu);
                pthread_cond_broadcast(&g_sessions[i].cond);
                pthread_mutex_unlock(&g_sessions[i].mu);
            }
        }
        pthread_mutex_unlock(&g_mgr_mu);
    }
}

void oc_trim_memory(void) {
    /* Pure C engine releases per-session allocations deterministically on stop */
}

char* oc_parse_profile(const char* raw) {
    if (!raw || raw[0] == '\0') {
        return strdup("{\"ok\":false,\"protocol\":\"openconnect\",\"error\":\"配置内容为空\"}");
    }
    char server_raw[512];
    if (!json_get_string(raw, "serverUrl", server_raw, sizeof(server_raw)) &&
        !json_get_string(raw, "server", server_raw, sizeof(server_raw))) {
        snprintf(server_raw, sizeof(server_raw), "%s", raw);
    }

    char scheme[16], host[256], path[256];
    int32_t port = 443;
    if (oc_parse_server_url(server_raw, scheme, sizeof(scheme), host, sizeof(host),
                            &port, path, sizeof(path)) != 0) {
        return strdup("{\"ok\":false,\"protocol\":\"openconnect\",\"error\":\"服务器地址格式无效\"}");
    }

    char group[128], user[128], sha[128];
    json_get_string(raw, "authGroup", group, sizeof(group));
    json_get_string(raw, "username", user, sizeof(user));
    json_get_string(raw, "trustedSha256", sha, sizeof(sha));
    int allow_dtls = json_get_bool(raw, "allowDtls", 1);

    char esc_scheme[32], esc_host[300], esc_path[300], esc_group[160], esc_user[160], esc_sha[160];
    oc_json_escape(scheme, esc_scheme, sizeof(esc_scheme));
    oc_json_escape(host, esc_host, sizeof(esc_host));
    oc_json_escape(path, esc_path, sizeof(esc_path));
    oc_json_escape(group, esc_group, sizeof(esc_group));
    oc_json_escape(user, esc_user, sizeof(esc_user));
    oc_json_escape(sha, esc_sha, sizeof(esc_sha));

    char* out = (char*)malloc(2048);
    if (!out) return strdup("{\"ok\":false,\"error\":\"oom\"}");
    snprintf(out, 2048,
             "{\"ok\":true,\"protocol\":\"openconnect\",\"summary\":{"
             "\"serverUrl\":\"%s://%s:%d%s\",\"host\":\"%s\",\"port\":%d,\"path\":\"%s\","
             "\"authGroup\":\"%s\",\"username\":\"%s\",\"trustedSha256\":\"%s\","
             "\"allowDtls\":%s},\"error\":\"\"}",
             esc_scheme, esc_host, port, esc_path,
             esc_host, port, esc_path,
             esc_group, esc_user, esc_sha,
             allow_dtls ? "true" : "false");
    return out;
}

char* oc_prepare_session(const char* secret_text, const char* options_json) {
    if (!secret_text || secret_text[0] == '\0') {
        return strdup("{\"ok\":false,\"handle\":0,\"udpFds\":[],\"mode\":\"dynamic_tun\",\"error\":\"缺少配置\"}");
    }

    char server_raw[512];
    if (!json_get_string(secret_text, "serverUrl", server_raw, sizeof(server_raw)) &&
        !json_get_string(secret_text, "server", server_raw, sizeof(server_raw))) {
        snprintf(server_raw, sizeof(server_raw), "%s", secret_text);
    }

    char scheme[16], host[256], path[256];
    int32_t port = 443;
    if (oc_parse_server_url(server_raw, scheme, sizeof(scheme), host, sizeof(host),
                            &port, path, sizeof(path)) != 0) {
        return strdup("{\"ok\":false,\"handle\":0,\"udpFds\":[],\"mode\":\"dynamic_tun\",\"error\":\"服务器地址格式无效\"}");
    }

    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = NULL;
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (!g_sessions[i].in_use) {
            s = &g_sessions[i];
            memset(s, 0, sizeof(*s));
            s->in_use = 1;
            s->handle = g_next_handle++;
            s->dup_tun_fd = -1;
            s->cmd_fd = -1;
            pthread_mutex_init(&s->mu, NULL);
            pthread_cond_init(&s->cond, NULL);
            break;
        }
    }
    pthread_mutex_unlock(&g_mgr_mu);

    if (!s) {
        return strdup("{\"ok\":false,\"handle\":0,\"udpFds\":[],\"mode\":\"dynamic_tun\",\"error\":\"活动会话已满\"}");
    }

    snprintf(s->server_host, sizeof(s->server_host), "%s", host);
    s->server_port = port;
    snprintf(s->server_path, sizeof(s->server_path), "%s", path);
    snprintf(s->server_url, sizeof(s->server_url), "%s://%s:%d%s", scheme, host, port, path);
    char proto_raw[32];
    if (json_get_string(secret_text, "protocol", proto_raw, sizeof(proto_raw))) {
        snprintf(s->protocol, sizeof(s->protocol), "%s", oc_normalize_protocol(proto_raw));
    } else {
        snprintf(s->protocol, sizeof(s->protocol), "anyconnect");
    }
    s->allow_dtls = json_get_bool(secret_text, "allowDtls", 1);
    json_get_string(secret_text, "authGroup", s->auth_group, sizeof(s->auth_group));
    json_get_string(secret_text, "username", s->username, sizeof(s->username));
    json_get_string(secret_text, "trustedSha256", s->trusted_sha256, sizeof(s->trusted_sha256));

    if (options_json) {
        int32_t nid = json_get_int(options_json, "physicalNetId", 0);
        if (nid > 0) oc_set_physical_net_id(nid);
        char tmp_val[256];
        if (json_get_string(options_json, "username", tmp_val, sizeof(tmp_val)) && tmp_val[0]) {
            snprintf(s->username, sizeof(s->username), "%s", tmp_val);
        }
        if (json_get_string(options_json, "password", s->password, sizeof(s->password))) {
            /* Kept only until first auth form submission, then zeroed */
        }
        if (json_get_string(options_json, "privateKeyPassword", s->key_password, sizeof(s->key_password))) {
        }
        if (json_get_string(options_json, "authGroup", tmp_val, sizeof(tmp_val)) && tmp_val[0]) {
            snprintf(s->auth_group, sizeof(s->auth_group), "%s", tmp_val);
        }
        if (json_get_string(options_json, "trustedSha256", tmp_val, sizeof(tmp_val)) && tmp_val[0]) {
            snprintf(s->trusted_sha256, sizeof(s->trusted_sha256), "%s", tmp_val);
        }
        json_get_string(options_json, "clientCertPath", s->cert_file, sizeof(s->cert_file));
        json_get_string(options_json, "clientKeyPath", s->key_file, sizeof(s->key_file));
        oc_secure_zero(tmp_val, sizeof(tmp_val));
    }

    s->vpninfo = openconnect_vpninfo_new(
        "AnyConnect HarmonyOS 2.0",
        validate_peer_cert_cb,
        NULL,
        process_auth_form_cb,
        progress_cb,
        s);
    if (!s->vpninfo) {
        cleanup_temp_files(s);
        pthread_mutex_destroy(&s->mu);
        pthread_cond_destroy(&s->cond);
        pthread_mutex_lock(&g_mgr_mu);
        s->in_use = 0;
        pthread_mutex_unlock(&g_mgr_mu);
        return strdup("{\"ok\":false,\"handle\":0,\"udpFds\":[],\"mode\":\"dynamic_tun\",\"error\":\"初始化 OpenConnect 失败\"}");
    }

    openconnect_set_protocol(s->vpninfo, s->protocol[0] ? s->protocol : "anyconnect");
    openconnect_set_stats_handler(s->vpninfo, stats_handler_cb);
    openconnect_set_protect_socket_handler(s->vpninfo, protect_socket_cb);
    openconnect_parse_url(s->vpninfo, s->server_url);
    if (s->cert_file[0]) {
        openconnect_set_client_cert(s->vpninfo, s->cert_file, s->key_file[0] ? s->key_file : NULL);
    }
    if (s->key_password[0]) {
        openconnect_set_key_password(s->vpninfo, s->key_password);
        oc_secure_zero(s->key_password, sizeof(s->key_password));
    }
    s->cmd_fd = openconnect_setup_cmd_pipe(s->vpninfo);
    s->state = OC_STATE_PREPARING;

    char* out = (char*)malloc(160);
    if (!out) return strdup("{\"ok\":false,\"error\":\"oom\"}");
    snprintf(out, 160,
             "{\"ok\":true,\"handle\":%llu,\"udpFds\":[],\"mode\":\"dynamic_tun\",\"error\":\"\"}",
             (unsigned long long)s->handle);
    return out;
}

int32_t oc_set_event_cb(uint64_t handle, oc_event_cb_t cb) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    if (!s) {
        pthread_mutex_unlock(&g_mgr_mu);
        return -1;
    }
    pthread_mutex_lock(&s->mu);
    s->event_cb = cb;
    pthread_mutex_unlock(&s->mu);
    pthread_mutex_unlock(&g_mgr_mu);
    return 0;
}

char* oc_start_session(uint64_t handle) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) {
        return strdup("{\"ok\":false,\"error\":\"会话不存在\"}");
    }
    pthread_mutex_lock(&s->mu);
    if (s->started) {
        pthread_mutex_unlock(&s->mu);
        return strdup("{\"ok\":true,\"error\":\"\"}");
    }
    s->started = 1;
    pthread_mutex_unlock(&s->mu);

    if (pthread_create(&s->worker, NULL, worker_main, s) != 0) {
        s->failed = 1;
        return strdup("{\"ok\":false,\"error\":\"启动工作线程失败\"}");
    }
    s->worker_started = 1;
    return strdup("{\"ok\":true,\"error\":\"\"}");
}

int32_t oc_provide_tun_fd(uint64_t handle, int32_t tun_fd) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) return -1;

    if (tun_fd < 0) {
        pthread_mutex_lock(&s->mu);
        s->stopping = 1;
        s->failed = 1;
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->mu);
        return -2;
    }

    int dup_fd = fcntl(tun_fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) return -3;

    pthread_mutex_lock(&s->mu);
    if (s->dup_tun_fd >= 0) {
        close(s->dup_tun_fd);
    }
    s->dup_tun_fd = dup_fd;
    s->tun_attached = 1;
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->mu);
    return 0;
}

int32_t oc_submit_auth_response(uint64_t handle, const char* json) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) return -1;

    pthread_mutex_lock(&s->mu);
    if (s->waiting_type != OC_WAIT_AUTH_CHALLENGE || !s->waiting_auth) {
        pthread_mutex_unlock(&s->mu);
        return -3; /* stale or wrong interaction type */
    }
    if (!json || !json[0]) {
        s->auth_cancelled = 1;
        s->auth_ready = 1;
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->mu);
        return 0;
    }
    uint64_t cid = json_get_uint64(json, "challengeId", 0);
    if (cid == 0 || cid != s->active_challenge_id) {
        pthread_mutex_unlock(&s->mu);
        return -4; /* missing or mismatched challengeId */
    }
    snprintf(s->auth_response_json, sizeof(s->auth_response_json), "%s", json);
    s->auth_cancelled = json_get_bool(json, "cancel", 0);
    s->auth_ready = 1;
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->mu);
    return 0;
}

int32_t oc_confirm_server_cert(uint64_t handle, const char* sha256_or_scoped, int32_t trust) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) return -1;

    uint64_t cid = 0;
    char hash_only[192];
    if (oc_split_cert_confirm(sha256_or_scoped, &cid, hash_only, sizeof(hash_only)) != 0) {
        return -2;
    }

    pthread_mutex_lock(&s->mu);
    if (s->waiting_type != OC_WAIT_CERT_CONFIRM || !s->waiting_cert) {
        pthread_mutex_unlock(&s->mu);
        return -3; /* stale or wrong interaction type */
    }
    if (cid == 0 || cid != s->active_challenge_id) {
        pthread_mutex_unlock(&s->mu);
        return -4; /* missing or mismatched challengeId */
    }
    /* Case-sensitive comparison: Base64 pin-sha256 fingerprints are case-sensitive. */
    if (s->waiting_cert_hash[0] == '\0' || strcmp(hash_only, s->waiting_cert_hash) != 0) {
        pthread_mutex_unlock(&s->mu);
        return -5; /* SHA-256 fingerprint mismatch */
    }
    if (trust) {
        snprintf(s->trusted_sha256, sizeof(s->trusted_sha256), "%s", s->waiting_cert_hash);
    }
    s->cert_trusted = trust ? 1 : 0;
    s->cert_ready = 1;
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->mu);
    return 0;
}

int32_t oc_reconnect_session(uint64_t handle) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) return -1;
    pthread_mutex_lock(&s->mu);
    s->reconnect_requested = 1;
    int cmd_fd = s->cmd_fd;
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->mu);
    if (cmd_fd >= 0) {
        char cmd = OC_CMD_PAUSE;
        (void)write(cmd_fd, &cmd, 1);
    }
    return 0;
}

char* oc_get_stats(uint64_t handle) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    pthread_mutex_unlock(&g_mgr_mu);
    if (!s) {
        return strdup("{\"ok\":false,\"state\":0,\"errorMessage\":\"会话不存在\"}");
    }

    pthread_mutex_lock(&s->mu);
    int st = s->state;
    int64_t conn_at = s->connected_at;
    char esc_err[512], esc_vip[80], esc_ep[320];
    oc_json_escape(s->last_error, esc_err, sizeof(esc_err));
    oc_json_escape(s->virtual_ip, esc_vip, sizeof(esc_vip));
    oc_json_escape(s->server_host, esc_ep, sizeof(esc_ep));
    int port = s->server_port;
    int cmd_fd = s->cmd_fd;
    pthread_mutex_unlock(&s->mu);

    if (st == OC_STATE_CONNECTED && cmd_fd >= 0) {
        char cmd = OC_CMD_STATS;
        (void)write(cmd_fd, &cmd, 1);
    }

    uint64_t rx_b = __atomic_load_n(&s->rx_bytes, __ATOMIC_RELAXED);
    uint64_t tx_b = __atomic_load_n(&s->tx_bytes, __ATOMIC_RELAXED);
    uint64_t rx_p = __atomic_load_n(&s->rx_packets, __ATOMIC_RELAXED);
    uint64_t tx_p = __atomic_load_n(&s->tx_packets, __ATOMIC_RELAXED);

    int64_t uptime = (st == OC_STATE_CONNECTED && conn_at > 0) ? ((int64_t)time(NULL) - conn_at) : 0;
    if (uptime < 0) uptime = 0;

    char* out = (char*)malloc(1536);
    if (!out) return strdup("{\"ok\":false,\"state\":0}");
    snprintf(out, 1536,
             "{\"protocol\":5,\"state\":%d,\"stateName\":\"%s\",\"errorCode\":0,"
             "\"errorMessage\":\"%s\",\"rxBytes\":%llu,\"txBytes\":%llu,\"rxPackets\":%llu,\"txPackets\":%llu,"
             "\"rxDrops\":0,\"txDrops\":0,\"decryptErrors\":0,\"handshakes\":%d,"
             "\"lastHandshakeSec\":%lld,\"connectedAtSec\":%lld,\"uptimeSec\":%lld,"
             "\"peerCount\":1,\"endpointResolved\":\"%s:%d\",\"rttMs\":-1,"
             "\"virtualIp\":\"%s\",\"activeTunnelId\":\"\"}",
             st,
             st == OC_STATE_CONNECTED ? "connected" :
               (st == OC_STATE_CONNECTING ? "connecting" :
               (st == OC_STATE_RECONNECTING ? "reconnecting" :
               (st == OC_STATE_PREPARING ? "preparing" :
               (st == OC_STATE_FAILED ? "failed" :
               (st == OC_STATE_STOPPING ? "stopping" : "disconnected"))))),
             esc_err,
             (unsigned long long)rx_b, (unsigned long long)tx_b,
             (unsigned long long)rx_p, (unsigned long long)tx_p,
             st == OC_STATE_CONNECTED ? 1 : 0,
             (long long)conn_at,
             (long long)conn_at, (long long)uptime,
             esc_ep, port, esc_vip);
    return out;
}

int32_t oc_stop_session(uint64_t handle) {
    pthread_mutex_lock(&g_mgr_mu);
    oc_session_t* s = find_session_locked(handle);
    if (!s) {
        pthread_mutex_unlock(&g_mgr_mu);
        return -1;
    }
    pthread_mutex_unlock(&g_mgr_mu);

    pthread_mutex_lock(&s->mu);
    s->stopping = 1;
    s->state = OC_STATE_STOPPING;
    s->waiting_type = OC_WAIT_NONE;
    s->active_challenge_id = 0;
    s->waiting_cert_hash[0] = '\0';
    s->auth_cancelled = 1;
    s->auth_ready = 1;
    s->cert_trusted = 0;
    s->cert_ready = 1;
    pthread_cond_broadcast(&s->cond);
    int cmd_fd = s->cmd_fd;
    pthread_mutex_unlock(&s->mu);

    if (cmd_fd >= 0) {
        char cmd = OC_CMD_CANCEL;
        (void)write(cmd_fd, &cmd, 1);
    }
    if (s->worker_started) {
        pthread_join(s->worker, NULL);
        s->worker_started = 0;
    }
    if (s->vpninfo) {
        openconnect_vpninfo_free(s->vpninfo);
        s->vpninfo = NULL;
    }
    if (s->dup_tun_fd >= 0) {
        close(s->dup_tun_fd);
        s->dup_tun_fd = -1;
    }
    cleanup_temp_files(s);
    oc_secure_zero(s->password, sizeof(s->password));
    oc_secure_zero(s->key_password, sizeof(s->key_password));
    oc_secure_zero(s->auth_response_json, sizeof(s->auth_response_json));
    pthread_mutex_destroy(&s->mu);
    pthread_cond_destroy(&s->cond);

    pthread_mutex_lock(&g_mgr_mu);
    s->in_use = 0;
    pthread_mutex_unlock(&g_mgr_mu);
    return 0;
}

#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "oc_helpers.h"

int main(void) {
    char scheme[16], host[256], path[256];
    int32_t port = 0;

    /* 1. Strips userinfo, query, and fragment */
    int rc = oc_parse_server_url("https://alice:s3cr3t@vpn.example.com:8443/corp?token=xyz#top",
                                 scheme, sizeof(scheme), host, sizeof(host), &port, path, sizeof(path));
    assert(rc == 0);
    assert(strcmp(scheme, "https") == 0);
    assert(strcmp(host, "vpn.example.com") == 0);
    assert(port == 8443);
    assert(strcmp(path, "/corp") == 0);

    /* 2. Default scheme/port */
    rc = oc_parse_server_url("oc.internal.test", scheme, sizeof(scheme), host, sizeof(host), &port, path, sizeof(path));
    assert(rc == 0);
    assert(strcmp(scheme, "https") == 0);
    assert(strcmp(host, "oc.internal.test") == 0);
    assert(port == 443);

    /* 3. IPv6 literal with port */
    rc = oc_parse_server_url("https://[2001:db8::1]:9443/vpn", scheme, sizeof(scheme), host, sizeof(host), &port, path, sizeof(path));
    assert(rc == 0);
    assert(strcmp(host, "2001:db8::1") == 0);
    assert(port == 9443);

    /* 4. Rejects non-http(s) */
    assert(oc_parse_server_url("ftp://evil.test", scheme, sizeof(scheme), host, sizeof(host), &port, path, sizeof(path)) != 0);

    /* 5. Sanitizer scrubs passwords, cookies (WITH SPACES after ':'), Set-Cookie, Authorization, X-CSTP-*, otp, userinfo */
    char clean[1024];
    oc_sanitize_error(
        "login failed password=MyPass123 passcode = 999888 otp: 123456\n"
        "Cookie: webvpn=secretCookie123; session=topSecretXYZ\n"
        "Set-Cookie:   webvpnlogin=alphaBeta99; Path=/; Secure\n"
        "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9\n"
        "X-CSTP-Address: 10.77.0.50\n"
        "X-CSTP-Token: cstpTok42\n"
        "url=https://bob:pw@v.test/a",
        clean, sizeof(clean));
    assert(strstr(clean, "MyPass123") == NULL);
    assert(strstr(clean, "999888") == NULL);
    assert(strstr(clean, "123456") == NULL);
    assert(strstr(clean, "secretCookie123") == NULL);
    assert(strstr(clean, "topSecretXYZ") == NULL);
    assert(strstr(clean, "alphaBeta99") == NULL);
    assert(strstr(clean, "eyJhbGciOiJIUzI1NiJ9") == NULL);
    assert(strstr(clean, "10.77.0.50") == NULL);
    assert(strstr(clean, "cstpTok42") == NULL);
    assert(strstr(clean, "bob:pw") == NULL);
    assert(strstr(clean, "[REDACTED]") != NULL);

    /* 6. Safe checked appender never advances pos past buffer or writes OOB */
    char small[16];
    char guard = 'Z';
    (void)guard;
    size_t pos = 0;
    assert(oc_buf_appendf(small, sizeof(small), &pos, "hello=") == 0);
    assert(pos == 6);
    /* Attempting to append 20 chars into 10 remaining bytes MUST fail & preserve previous NUL boundary */
    assert(oc_buf_appendf(small, sizeof(small), &pos, "01234567890123456789") != 0);
    assert(pos == 6);
    assert(strcmp(small, "hello=") == 0);

    /* 7. Scoped cert confirm parser (challengeId|sha256) */
    uint64_t cid = 0;
    char hash[128];
    assert(oc_split_cert_confirm("42|pin-sha256:ABCDEF=", &cid, hash, sizeof(hash)) == 0);
    assert(cid == 42);
    assert(strcmp(hash, "pin-sha256:ABCDEF=") == 0);
    assert(oc_split_cert_confirm("bad|pin-sha256:X", &cid, hash, sizeof(hash)) != 0);
    assert(oc_split_cert_confirm("|pin-sha256:X", &cid, hash, sizeof(hash)) != 0);
    assert(oc_split_cert_confirm("7|", &cid, hash, sizeof(hash)) != 0);
    assert(oc_split_cert_confirm("pin-sha256:PLAIN=", &cid, hash, sizeof(hash)) == 0);
    assert(cid == 0);
    assert(strcmp(hash, "pin-sha256:PLAIN=") == 0);

    /* 8. Netmask conversion */
    assert(oc_netmask_to_prefix("255.255.255.0") == 24);
    assert(oc_netmask_to_prefix("255.255.0.0") == 16);
    assert(oc_netmask_to_prefix("255.255.255.255") == 32);
    assert(oc_netmask_to_prefix("0.0.0.0") == 0);

    /* 9. JSON escaping */
    char esc[128];
    oc_json_escape("a\"b\\c\nd", esc, sizeof(esc));
    assert(strcmp(esc, "a\\\"b\\\\c\\nd") == 0);

    /* 10. Dynamic heap JSON buffer grows cleanly past 4 KiB */
    oc_dyn_buf_t db;
    assert(oc_dyn_init(&db, 64, 16384) == 0);
    for (int i = 0; i < 200; i++) {
        assert(oc_dyn_appendf(&db, "{\"r\":\"10.0.%d.0/24\"},", i) == 0);
    }
    assert(db.len > 4096);
    assert(oc_dyn_appendf(&db, "%020000d", 0) != 0); /* enforces max_cap */
    oc_dyn_free(&db);

    /* 11. Lexical JSON parser skips string values & nested objects */
    const char* tricky = "{\"note\":\"\\\"username\\\":\\\"fake\\\"\",\"nested\":{\"username\":\"inner\",\"flag\":true},\"username\":\"realuser\",\"count\":42,\"flag\":false}";
    char val[64];
    assert(oc_json_get_string(tricky, "username", val, sizeof(val)) == 1);
    assert(strcmp(val, "realuser") == 0);
    assert(oc_json_get_bool(tricky, "flag", 1) == 0);
    assert(oc_json_get_int(tricky, "count", 0) == 42);
    assert(oc_json_get_string("{\"a\":\"1\",\"newGroup\":true}", "newGroup", val, sizeof(val)) == 0);
    assert(oc_json_get_bool("{\"a\":\"1\",\"newGroup\":true}", "newGroup", 0) == 1);

    /* 12. Split route parser handles bare IPv6 as /128 & netmask6 */
    char raddr[128];
    int rpref = 0, rv6 = 0;
    assert(oc_parse_split_route("2001:db8::1", raddr, sizeof(raddr), &rpref, &rv6) == 0);
    assert(strcmp(raddr, "2001:db8::1") == 0 && rpref == 128 && rv6 == 1);
    assert(oc_parse_split_route("fd00::/48", raddr, sizeof(raddr), &rpref, &rv6) == 0);
    assert(strcmp(raddr, "fd00::") == 0 && rpref == 48 && rv6 == 1);
    assert(oc_parse_split_route("10.1.0.0/255.255.0.0", raddr, sizeof(raddr), &rpref, &rv6) == 0);
    assert(strcmp(raddr, "10.1.0.0") == 0 && rpref == 16 && rv6 == 0);
    assert(oc_ipv6_netmask_to_prefix("ffff:ffff:ffff:ffff::") == 64);

    /* 13. Protocol whitelist */
    assert(strcmp(oc_normalize_protocol("gp"), "gp") == 0);
    assert(strcmp(oc_normalize_protocol("fortinet"), "fortinet") == 0);
    assert(strcmp(oc_normalize_protocol("evil"), "anyconnect") == 0);
    assert(strcmp(oc_normalize_protocol(NULL), "anyconnect") == 0);

    printf("ALL oc_helpers unit tests passed.\n");
    return 0;
}

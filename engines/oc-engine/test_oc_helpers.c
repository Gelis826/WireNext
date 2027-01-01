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

    /* 5. Sanitizer scrubs passwords, cookies, otp, bearer tokens, userinfo */
    char clean[512];
    oc_sanitize_error("login failed password=MyPass123 passcode=999888 otp:123456 cookie=webvpnABC https://bob:pw@v.test/a",
                      clean, sizeof(clean));
    assert(strstr(clean, "MyPass123") == NULL);
    assert(strstr(clean, "999888") == NULL);
    assert(strstr(clean, "123456") == NULL);
    assert(strstr(clean, "webvpnABC") == NULL);
    assert(strstr(clean, "bob:pw") == NULL);

    /* 6. Netmask conversion */
    assert(oc_netmask_to_prefix("255.255.255.0") == 24);
    assert(oc_netmask_to_prefix("255.255.0.0") == 16);
    assert(oc_netmask_to_prefix("255.255.255.255") == 32);
    assert(oc_netmask_to_prefix("0.0.0.0") == 0);

    /* 7. JSON escaping */
    char esc[128];
    oc_json_escape("a\"b\\c\nd", esc, sizeof(esc));
    assert(strcmp(esc, "a\\\"b\\\\c\\nd") == 0);

    printf("ALL oc_helpers unit tests passed.\n");
    return 0;
}

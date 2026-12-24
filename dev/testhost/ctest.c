/* SPDX-License-Identifier: Apache-2.0
 * Plain C check of the C API: no C++ in this file.
 *   clang++ -std=c++17 -c -I plugin/sdk/cpp -I plugin/sdk/c plugin/sdk/c/preset_relay.cpp -o build/preset_relay.o
 *   clang -c -I plugin/sdk/c dev/testhost/ctest.c -o build/ctest.o && clang++ build/ctest.o build/preset_relay.o -o build/ctest && build/ctest
 * Add -fsanitize=address,undefined (or thread) to every command to run it under a sanitizer. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "preset_relay.h"
static char gCurrent[64] = ""; static int gModified = 0; static int gNeedAuth = 0; static int gFillAll = 0;
static int load_cb(void* u, const char* id, char* msg, size_t cap) {
    (void)u;
    if (gFillAll) { memset(msg, 'm', cap); return PR_LOAD_FAILED; }   /* a callback that never writes a NUL */
    if (gNeedAuth) { strcpy(msg, "revoked"); return PR_LOAD_NEEDS_AUTHORIZATION; }
    if (strcmp(id, "bad/1") == 0) { strcpy(msg, "boom"); return PR_LOAD_FAILED; }
    strncpy(gCurrent, id, sizeof gCurrent - 1); gModified = 0; return PR_LOAD_OK;
}
static int ref_cb(void* u, const char* id, char* st, size_t sc, char* kd, size_t kc, char* rq, size_t rc) {
    (void)u; (void)sc; (void)kc; (void)rc;
    if (strcmp(id, "bad/1") == 0) return PR_LOAD_NOT_ENTITLED;
    if (gFillAll) { memset(st, 'A', sc); memset(kd, 'k', kc); rq[0] = 0; return PR_LOAD_OK; }   /* no NUL anywhere */
    strcpy(st, "UFJSRUYx"); strcpy(kd, "vendor.c.ref"); strcpy(rq,
            "[{\"kind\":\"pack\",\"name\":\"P\"}]"); return PR_LOAD_OK;
}
static void current_cb(void* u, char* id, size_t cap, int* modified) { (void)u;
        if (gFillAll) { memset(id, 'i', cap); } else strcpy(id, gCurrent); *modified = gModified; }
static int gRevealSeen = -1;
static int reveal_cb(void* u, const char* id, int reveal, char* msg, size_t cap) {
    (void)u; (void)cap; gRevealSeen = reveal;
    if (strcmp(id, "a/2") == 0) { strcpy(msg, "policy"); return PR_LOAD_DENIED; }
    return PR_LOAD_OK;
}
static int entitled_cb(void* u, const char* item) {
    (void)u;
    if (strcmp(item, "a/1") == 0) return PR_ENTITLED_OWNED;
    if (strcmp(item, "bad/1") == 0) return PR_ENTITLED_NOT_OWNED;
    return PR_ENTITLED_UNKNOWN;
}
static char* ask(pr_catalog* c, const char* req) { char* r = NULL; size_t n = 0; pr_handle(c, req, strlen(req), &r, &n);
        return r; }
static int failures = 0;
static void check(const char* name, int ok) { printf("  %s %s\n", ok ? "PASS" : "FAIL", name); if (!ok) ++failures; }
static const char* nz(const char* s) { return s ? s : ""; }
int main(void) {
    pr_catalog* c = pr_create("C Test", "com.test.c", PR_ACCESS_AUDITION, 12);
    check("create", c != NULL);
    pr_set_records_json(c, "[{\"id\":\"a/1\",\"name\":\"One\"},{\"id\":\"a/2\",\"name\":\"Two\"},{\"id\":\"bad/1\",\"name\":\"Bad\"}]");
    char* r = ask(c, "{\"op\":\"hello\"}"); check("without callbacks hello does not offer load or current",
            strstr(r, "\"load\"") == NULL && strstr(r, "\"current\"") == NULL &&
                    strstr(r, "\"relay\":1") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\"}"); check("load is unsupported until set",
            strstr(r, "unsupported") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"current\"}"); check("current is unsupported until set",
            strstr(r, "unsupported") != NULL); pr_free(r);
    pr_set_load(c, load_cb, NULL); pr_set_current(c, current_cb, NULL);
    r = ask(c, "{\"op\":\"hello\"}"); check("hello", strstr(r, "\"relay\":1") && strstr(r, "\"presets\":3") &&
            strstr(r, "\"load\"") && strstr(r, "\"current\"")); pr_free(r);
    r = ask(c, "{\"op\":\"list\",\"limit\":2}"); check("list pages with an offset:revision cursor",
            strstr(r, "\"next\":\"2:") && strstr(r, "a/2"));
    { char cursor[256] = ""; const char* p = strstr(r, "\"next\":\"");
            if (p) { p += 8; const char* e = strchr(p, '"');
                    if (e && (size_t)(e - p) < sizeof cursor) { memcpy(cursor, p, (size_t)(e - p)); cursor[e - p] = 0;
                            } }
      char rq[400]; char* r2; snprintf(rq, sizeof rq, "{\"op\":\"list\",\"limit\":2,\"cursor\":\"%s\"}", cursor); r2 =
              ask(c, rq); check("the cursor continues the list", strstr(r2, "bad/1") != NULL); pr_free(r2); }
    pr_free(r);
    r = ask(c, "{\"op\":\"list\",\"cursor\":\"2\"}"); check("a cursor the plugin did not issue is bad_request",
            strstr(r, "bad_request") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"list\",\"limit\":0}"); check("limit 0 is bad_request",
            strstr(r, "bad_request") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"get\",\"id\":\"a/1\"}"); check("get", strstr(r, "One") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"list\",\"limit\":1}"); { char first[64] = ""; char* q = strstr(r, "\"revision\":\"");
            if (q) { q += 12; char* e = strchr(q, '"');
                    if (e && e - q < 60) { memcpy(first, q, (size_t)(e - q)); first[e - q] = 0; } }
      pr_set_records_json(c, "[{\"id\":\"a/1\",\"name\":\"One renamed\"},{\"id\":\"a/2\",\"name\":\"Two\"},{\"id\":\"bad/1\",\"name\":\"Bad\"}]");
      char* r2 = ask(c, "{\"op\":\"list\",\"limit\":1}"); check("the default revision follows the content of the records", first[0] && strstr(r2, first) == NULL); pr_free(r2);
      pr_set_records_json(c, "[{\"id\":\"a/1\",\"name\":\"One\"},{\"id\":\"a/2\",\"name\":\"Two\"},{\"id\":\"bad/1\",\"name\":\"Bad\"}]"); }
    pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/2\"}"); check("load ok", strstr(r, "\"ok\":true") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"current\"}"); check("current is the loaded id", strstr(r, "a/2") != NULL); pr_free(r);
    pr_set_current_rights_json(c, "{\"level\":\"restricted\",\"pack\":\"demo\"}"); r =
            ask(c, "{\"op\":\"current\"}"); check("current carries the rights set",
                    strstr(r, "\"rights\":{\"level\":\"restricted\"") != NULL); pr_free(r);
    pr_set_current_rights_json(c, NULL); r =
            ask(c, "{\"op\":\"current\"}"); check("and no rights after clearing",
                    strstr(r, "rights") == NULL); pr_free(r);
    gNeedAuth = 1; r = ask(c, "{\"op\":\"load\",\"id\":\"a/2\"}"); check("needs_authorization with its reason",
            strstr(r, "needs_authorization") && strstr(r, "\"reason\":\"revoked\"")); pr_free(r); gNeedAuth = 0;
    pr_set_authorization_json(c, "{\"state\":\"needed\"}"); r =
            ask(c, "{\"op\":\"hello\"}"); check("hello reports authorization",
                    strstr(r, "\"authorization\":{\"state\":\"needed\"") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\"}"); check("load while authorization is needed answers needs_authorization", strstr(r, "needs_authorization") != NULL); pr_free(r); pr_set_authorization_json(c, NULL);
    r = ask(c, "{\"op\":\"referenceState\",\"id\":\"a/1\"}"); check("referenceState unsupported until set",
            strstr(r, "unsupported") != NULL); pr_free(r);
    pr_set_reference_state(c, ref_cb, NULL);
    r = ask(c, "{\"op\":\"referenceState\",\"id\":\"a/1\"}"); check("referenceState returns state, kind, portability, requires", strstr(r, "\"state\":\"UFJSRUYx\"") && strstr(r, "vendor.c.ref") && strstr(r, "\"portability\":\"reference\"") && strstr(r, "\"requires\":[{")); pr_free(r);
    r = ask(c, "{\"op\":\"referenceState\",\"id\":\"bad/1\"}"); check("referenceState passes not_entitled",
            strstr(r, "not_entitled") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"bad/1\"}"); check("failed load carries its message", strstr(r, "boom") &&
            strstr(r, "failed")); pr_free(r);
    gModified = 1; r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\"}"); check("unsaved edits are protected",
            strstr(r, "unsaved") != NULL); pr_free(r); gModified = 0;

    gFillAll = 1;
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\"}"); check("a load callback that fills its buffer without a NUL still gives a reply", strstr(r, "failed") != NULL && strstr(r, "mmmm") != NULL && strlen(r) < 2000); pr_free(r);
    r = ask(c, "{\"op\":\"referenceState\",\"id\":\"a/1\"}"); check("a state callback that fills its buffers: 8192 characters of base64 are accepted", strstr(r, "\"ok\":true") != NULL && strstr(r, "AAAAAAAA") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"current\"}"); check("a current callback that fills its buffer gives no id but a reply",
            strstr(r, "\"ok\":true") != NULL && strstr(r, "iiii") == NULL); pr_free(r);
    gFillAll = 0;

    pr_set_ready(c, 0); r = ask(c, "{\"op\":\"list\"}"); check("busy while not ready",
            strstr(r, "busy") != NULL); pr_free(r);
    r = ask(c, "{\"op\":\"current\"}"); check("current is busy while not ready", strstr(r, "busy") != NULL); pr_free(r);
    pr_set_enabled(c, 0); r =
            ask(c, "{\"op\":\"hello\"}"); check("kill switch answers unsupported with no relay key",
                    strstr(r, "unsupported") && !strstr(r, "relay")); pr_free(r);
    pr_set_enabled(c, 1); pr_set_ready(c, 1); r =
            ask(c, "{\"op\":\"hello\"}"); check("and comes back on", strstr(r, "\"relay\":1") != NULL); pr_free(r);

    r = ask(c, "{\"op\":\"events\"}"); { char cursor[200] = ""; const char* p = strstr(r, "\"next\":\"");
            if (p) { p += 8; const char* e = strchr(p, '"');
                    if (e && (size_t)(e - p) < sizeof cursor) { memcpy(cursor, p, (size_t)(e - p)); cursor[e - p] = 0;
                            } }
      pr_post_event(c, "{\"type\":\"presetChanged\",\"id\":\"a/1\"}");
      char rq[400]; snprintf(rq, sizeof rq, "{\"op\":\"events\",\"since\":\"%s\"}", cursor); char* r2 =
              ask(c, rq); check("pr_post_event delivers an event", strstr(r2, "presetChanged") != NULL); pr_free(r2);
      pr_post_event(c, "not json"); pr_post_event(c, NULL); r2 =
              ask(c, rq); check("a bad event is dropped", strstr(r2, "not json") == NULL); pr_free(r2); }
    pr_free(r);
    r = ask(c, "{\"op\":\"events\",\"since\":\"zzz\"}"); check("an unknown events cursor gives catalogChanged",
            strstr(r, "catalogChanged") != NULL); pr_free(r);

    { char* big = malloc(70 * 1024); memset(big, ' ', 70 * 1024 - 1); big[70 * 1024 - 1] = 0; big[0] = '{'; big[100] =
            '}'; r = ask(c, big); check("a request over 64 KiB is bad_request",
                    strstr(r, "bad_request") != NULL); pr_free(r); free(big); }
    { char* rep = NULL; size_t n = 7; pr_handle(c, NULL, 0, &rep, &n);
            check("a NULL request gives bad_request", rep && strstr(rep, "bad_request") != NULL &&
                    n == strlen(rep)); pr_free(rep);
      pr_handle(c, "{\"op\":\"hello\"}", 14, NULL, NULL); check("a NULL reply pointer is ignored", 1);
      pr_handle(NULL, "{}", 2, &rep, &n); check("a NULL catalog gives no reply, not a crash", rep == NULL && n == 0);
      pr_handle(c, "{\"op\":\"hello\"}", 14, &rep, NULL); check("a NULL length pointer is allowed", rep &&
              strstr(rep, "relay") != NULL); pr_free(rep); }
    r = ask(c, "{\"op\":\"entitled\"}"); check("entitled is unsupported until set",
            strstr(r, "unsupported") != NULL); pr_free(r);
    pr_set_entitled(c, entitled_cb, NULL);
    r = ask(c, "{\"op\":\"entitled\",\"ids\":[\"a/1\",\"bad/1\",\"zz\"],\"packs\":[\"a/1\"]}");
    check("entitled answers owned, not_owned and unknown, one entry per item", strstr(r, "\"a/1\":\"owned\"") &&
            strstr(r, "\"bad/1\":\"not_owned\"") && strstr(r, "\"zz\":\"unknown\"")); pr_free(r);
    r = ask(c, "{\"op\":\"hello\"}"); check("hello lists entitled", strstr(nz(r), "\"entitled\"") != NULL); pr_free(r);
    pr_set_load(c, load_cb, NULL); pr_set_load_reveal(c, reveal_cb, NULL);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\",\"reveal\":true}"); check("reveal reaches the callback",
            strstr(nz(r), "\"ok\":true") && gRevealSeen == 1); pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/1\"}"); check("reveal is 0 when absent", strstr(nz(r), "\"ok\":true") &&
            gRevealSeen == 0); pr_free(r);
    r = ask(c, "{\"op\":\"load\",\"id\":\"a/2\"}"); check("a callback can answer denied", strstr(nz(r), "\"denied\"") &&
            strstr(r, "policy")); pr_free(r);
    pr_set_load_reveal(c, NULL, NULL); pr_set_entitled(c, NULL, NULL);
    r = ask(c, "{\"op\":\"entitled\",\"ids\":[\"a/1\"]}"); check("pr_set_entitled(NULL) takes entitled out again",
            strstr(nz(r), "unsupported") != NULL); pr_free(r);
    pr_set_load(c, NULL, NULL); r =
            ask(c, "{\"op\":\"hello\"}"); check("pr_set_load(NULL) takes load out of hello",
                    strstr(nz(r), "\"load\"") == NULL); pr_free(r);
    pr_set_records_json(NULL, "[]"); pr_set_kind(NULL, "x"); pr_post_event(NULL,
            "{}"); pr_destroy(NULL); pr_shutdown(NULL); check("setters ignore a NULL catalog", 1);
    pr_set_records_json(c, "[{\"id\":\"x\",\"name\":\"n\"},}]]],[{{"); r =
            ask(c, "{\"op\":\"hello\"}"); check("hostile record arrays do not hang or break hello",
                    strstr(nz(r), "\"relay\":1") != NULL); pr_free(r);
    pr_set_records_json(c, NULL); pr_set_policy_json(c, "{\"ai\":\"ask\"}"); pr_set_packs_json(c,
            "[{\"id\":\"p\",\"name\":\"P\"}]"); pr_set_kind(c, "effect"); pr_set_id_stability(c, "session");
    r = ask(c, "{\"op\":\"hello\"}"); check("policy, packs, kind and stability are reported",
            strstr(nz(r), "\"policy\":{\"ai\":\"ask\"}") && strstr(r, "\"packs\":[{") &&
                    strstr(r, "\"kind\":\"effect\"") && strstr(r, "\"idStability\":\"session\"")); pr_free(r);
    pr_shutdown(c);
    r = ask(c, "{\"op\":\"hello\"}"); check("after pr_shutdown requests answer unsupported",
            strstr(nz(r), "unsupported") != NULL); pr_free(r);
    pr_destroy(c);
    puts(failures ? "FAILED" : "ALL PASSED"); return failures ? 1 : 0;
}

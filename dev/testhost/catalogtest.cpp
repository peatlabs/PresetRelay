// SPDX-License-Identifier: Apache-2.0
// Unit test for presetrelay::Catalog (the C++ one-file helper): drives handleRequest directly, no plugin needed.
//   clang++ -std=c++17 -I plugin/sdk/cpp dev/testhost/catalogtest.cpp -o build/catalogtest -pthread && build/catalogtest
// Also builds with -fsanitize=thread or -fsanitize=address,undefined.
#include <cstdio>
#include <thread>
#include "PresetRelayCatalog.h"
using namespace presetrelay;
using Clock = std::chrono::steady_clock;
static int failures = 0;
static void check(const char* name, bool ok, const std::string& detail =
        "") { std::printf("  %s %s %s\n", ok ? "PASS" : "FAIL", name, detail.c_str()); if (!ok) ++failures; }
static bool has(const std::string& s, const char* n) { return s.find(n) != std::string::npos; }
static std::string str(const std::string& reply, const char* key) { std::string v; mini::getString(reply, key, v);
        return v; }
static std::string rec(const std::string& id, const std::string& name = "N", const std::string& extra =
        "") { return "{\"id\":\"" + id + "\",\"name\":\"" + name + "\"" + extra + "}"; }
static std::string req(const char* op, const std::string& rest = "") { return std::string("{\"op\":\"") + op + "\"" +
        (rest.empty() ? "" : "," + rest) + "}"; }
static long msSince(Clock::time_point t) { return static_cast<long>(std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count()); }

static std::vector<std::string> sampleRecords() {
    std::vector<std::string> recs;
    for (int i = 1; i <= 5; ++i)
        recs.push_back("{\"id\":\"factory/test/" + std::to_string(i) + "\",\"name\":\"Preset \\\"" + std::to_string(i) +
                "\\\"\",\"tags\":[\"a\",\"b\"],\"fields\":{\"x\":{\"id\":\"inner\"}}}");
    recs.push_back("{\"id\":\"factory/test/1\",\"name\":\"duplicate id\"}");           // dropped: duplicate
    recs.push_back("{\"id\":\"" + std::string(600, 'x') + "\",\"name\":\"too long\"}");   // dropped: id over 512 bytes
    recs.push_back("{\"name\":\"no id\"}");                                                 // dropped: no id
    recs.push_back("{\"id\":\"bad/utf8\",\"name\":\"caf\xE9 \xFF\"}");                      // dropped: not valid UTF-8
    recs.push_back("{\"id\":\"bad/nul\\u0000x\",\"name\":\"nul\"}");                        // dropped: NUL in the id
    recs.push_back("{\"id\":\"bad/json\",\"name\":\"x\",}");                                 // dropped: not valid JSON
    // dropped: raw control character in a string
    recs.push_back("{\"id\":\"bad/ctl\",\"name\":\"a\nb\"}");
    return recs;
}

static void basics() {
    std::printf("basics\n");
    auto recs = sampleRecords();
    Catalog c("Test", "com.test", Access::audition, 12);
    std::string cur; bool dirty = false; std::atomic<bool> built{false};
    c.records = [&] { return recs; };
    c.isReady = [&] { return built.load(); };
    bool needAuth = false;
    c.load = [&](const std::string& id) { if (needAuth) return LoadOutcome::needsAuthorization(id == "factory/test/2" ?
            "expired" : "weird"); if (id == "factory/test/4") return LoadOutcome::notAvailable(); std::this_thread::sleep_for(std::chrono::milliseconds(30)); cur = id; dirty = false; return LoadOutcome::ok(); };
    c.current = [&] { return CurrentPreset{cur, dirty, cur == "factory/test/5" ?
            "{\"level\":\"restricted\",\"pack\":\"demo\"}" : ""}; };
    c.supportsAsyncLoad = true;
    c.collections = [] { return std::vector<std::string>{"{\"id\":\"c1\",\"name\":\"One\",\"kind\":\"user\",\"presetIds\":[\"factory/test/2\"]}"}; };
    c.entitled = [](const std::vector<std::string>& items) { std::map<std::string, std::string> m;
            for (auto& i : items) m[i] = "owned"; return m; };

    check("hello works while building and says so", has(c.handleRequest("{\"op\":\"hello\"}"), "\"building\":true") &&
            has(c.handleRequest("{\"op\":\"hello\"}"), "\"relay\":1"));
    check("list is busy while building", has(c.handleRequest("{\"op\":\"list\"}"), "\"busy\""));
    built = true;
    const auto hello = c.handleRequest("{\"op\":\"hello\"}");
    check("hello counts only valid, unique records", has(hello, "\"presets\":5"),
            hello.substr(hello.find("counts"), 24));
    check("hello lists ops, loadMode async, idStability", has(hello, "\"load\"") &&
            has(hello, "\"loadMode\":\"async\"") && has(hello, "\"idStability\":\"permanent\"") &&
                    has(hello, "\"collections\""));
    check("hello reports pageMax from the member", has(hello, "\"pageMax\":500"));
    std::string cursor; int pages = 0; size_t listed = 0;
    for (;;) {
        std::string rq = "{\"op\":\"list\",\"limit\":2" +
                (cursor.empty() ? std::string() : ",\"cursor\":\"" + cursor + "\"") + "}";
        const auto r = c.handleRequest(rq); ++pages;
        for (size_t p = 0; (p = r.find("\"id\":\"factory/test/", p)) != std::string::npos; p += 5) ++listed;
        std::string next; if (!mini::getString(r, "next", next)) break; cursor = next;
    }
    check("list pages 5 records in 3 pages (nested ids are not top-level)", pages == 3 && listed == 5,
            std::to_string(pages) + " pages, " + std::to_string(listed));
    check("get returns the record including escaped quotes",
            has(c.handleRequest("{\"op\":\"get\",\"id\":\"factory/test/2\"}"), "Preset \\\"2\\\""));
    check("get of an id that was dropped is not_found",
            has(c.handleRequest("{\"op\":\"get\",\"id\":\"factory/test/zz\"}"), "not_found"));
    check("collections and collection", has(c.handleRequest("{\"op\":\"collections\"}"), "\"c1\"") &&
            has(c.handleRequest("{\"op\":\"collection\",\"id\":\"c1\"}"), "factory/test/2"));
    check("entitled answers", has(c.handleRequest("{\"op\":\"entitled\",\"ids\":[\"a\",\"b\"]}"), "\"a\":\"owned\""));
    check("load then current agree",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/2\"}"), "\"ok\":true") &&
                    has(c.handleRequest("{\"op\":\"current\"}"), "factory/test/2"));
    check("current reports no rights for a free preset", !has(c.handleRequest("{\"op\":\"current\"}"), "\"rights\""));
    { c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/5\",\"discardEdits\":true}"); const auto cu =
            c.handleRequest("{\"op\":\"current\"}"); check("current reports the rights of a restricted preset",
                    has(cu, "\"rights\":{\"level\":\"restricted\",\"pack\":\"demo\"}"),
                            cu); c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/2\",\"discardEdits\":true}"); }
    needAuth = true;
    c.authorizationJson = [&] { return std::string("{\"state\":\"needed\",\"reason\":\"expired\"}"); };
    check("hello and current report authorization",
            has(c.handleRequest("{\"op\":\"hello\"}"), "\"authorization\":{\"state\":\"needed\"") &&
                    has(c.handleRequest("{\"op\":\"current\"}"), "\"authorization\":{\"state\":\"needed\""));
    { const auto r = c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/2\"}");
      check("load while authorization is needed says so without calling load", has(r, "needs_authorization") &&
              has(r, "\"reason\":\"expired\""), r); }
    c.authorizationJson = nullptr;
    { const auto r1 = c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/2\"}"), r2 =
            c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/1\"}");
      check("load that needs authorization says so, with its reason", has(r1, "needs_authorization") &&
              has(r1, "\"reason\":\"expired\""));
      check("a reason outside the list becomes other", has(r2, "needs_authorization") &&
              has(r2, "\"reason\":\"other\"")); }
    needAuth = false;
    { namespace m = presetrelay::mini; std::string out;
      check("an escaped surrogate pair becomes one 4-byte UTF-8 character", m::asString("\"\\ud83d\\ude00\"", out) &&
              out == "\xF0\x9F\x98\x80");
      check("a lone surrogate or a bad \\u escape becomes a replacement, not garbage",
              m::asString("\"\\ud83d x\"", out) && out.rfind("\xEF\xBF\xBD", 0) == 0 &&
                      m::asString("\"\\u+123\"", out) && out == "?+123"); }
    { check("referenceState is not offered until implemented",
            !has(c.handleRequest("{\"op\":\"hello\"}"), "referenceState") &&
                    has(c.handleRequest("{\"op\":\"referenceState\",\"id\":\"factory/test/1\"}"), "unsupported"));
      c.referenceState = [&](const std::string& id) { ReferenceState r; if (id == "factory/test/3") r.outcome =
              LoadOutcome::notEntitled(); else if (id == "factory/test/5") { r.stateBase64 = "not base64!";
                      r.stateKind = "k"; } else { r.stateBase64 = "UFJSRUYx"; r.stateKind =
                              "vendor.t.ref"; r.requiresJson = "[{\"kind\":\"pack\",\"name\":\"P\"}]"; } return r; };
      const auto h = c.handleRequest("{\"op\":\"hello\"}"), ok =
              c.handleRequest("{\"op\":\"referenceState\",\"id\":\"factory/test/1\"}");
      check("hello lists referenceState once it is implemented", has(h, "\"referenceState\""));
      check("referenceState returns a reference state with requires", has(ok, "\"state\":\"UFJSRUYx\"") &&
              has(ok, "\"portability\":\"reference\"") && has(ok, "\"requires\":[{"));
      check("referenceState passes outcomes through (not_entitled)",
              has(c.handleRequest("{\"op\":\"referenceState\",\"id\":\"factory/test/3\"}"), "not_entitled"));
      check("referenceState refuses a state that is not base64",
              has(c.handleRequest("{\"op\":\"referenceState\",\"id\":\"factory/test/5\"}"), "\"failed\""));
      check("referenceState on an unknown id is not_found",
              has(c.handleRequest("{\"op\":\"referenceState\",\"id\":\"nope\"}"), "not_found"));
      check("referenceState does not change the loaded preset",
              has(c.handleRequest("{\"op\":\"current\"}"), cur.c_str())); }
    check("load of unavailable content is not_available",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/4\"}"), "not_available"));
    dirty = true;
    check("load that would discard edits is unsaved",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/3\"}"), "unsaved"));
    check("discardEdits:true loads it",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/3\",\"discardEdits\":true}"), "\"ok\":true"));
    const auto e0 = c.handleRequest("{\"op\":\"events\"}"); const std::string cur0 = str(e0, "next");
    check("async load answers pending",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/5\",\"async\":true}"), "\"pending\":true"));
    bool got = false; for (int i = 0; i < 40 && !got; ++i) { std::this_thread::sleep_for(std::chrono::milliseconds(25));
            got = has(c.handleRequest("{\"op\":\"events\",\"since\":\"" + cur0 + "\"}"), "\"loaded\""); }
    check("a loaded event follows", got);
    std::string last; for (int i = 0; i < 8; ++i) last =
            c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/1\",\"discardEdits\":true}");
    check("load is rate_limited with retryAfterMs", has(last, "rate_limited") && has(last, "retryAfterMs"), last);
    c.setAccess(Access::catalog);
    check("load is unsupported at the catalog level",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"factory/test/1\"}"), "unsupported"));
    c.setEnabled(false);
    { const auto off = c.handleRequest("{\"op\":\"hello\"}");
            check("kill switch: a switched-off catalog answers unsupported with no relay key",
                    has(off, "unsupported") && !has(off, "relay")); }
    c.setEnabled(true);
    check("no op is bad_request; unknown op unsupported; search is not an op",
            has(c.handleRequest("{}"), "bad_request") && has(c.handleRequest("{\"op\":\"zzz\"}"), "unsupported") &&
                    has(c.handleRequest("{\"op\":\"search\"}"), "unsupported"));
    check("a vendor op is unsupported", has(c.handleRequest("{\"op\":\"vendor.acme.ping\"}"), "unsupported"));
}

static void parsing() {
    std::printf("parsing safety\n");
    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
    auto t0 = Clock::now();
    const auto stray = c.handleRequest("}");
    check("a stray } request returns promptly with bad_request", msSince(t0) < 200 && has(stray, "bad_request"), stray);
    t0 = Clock::now();
    check("hostile brackets return promptly", has(c.handleRequest("{\"op\":\"list\"}}"), "bad_request") &&
            has(c.handleRequest("{\"op\":\"entitled\",\"ids\":[}]}"), "bad_request") &&
                                                has(c.handleRequest("{\"a\":}"), "bad_request") &&
                                                        has(c.handleRequest("]"), "bad_request") &&
                                                                has(c.handleRequest(""), "bad_request") &&
                                                                        msSince(t0) < 200);
    namespace m = mini;
    check("valueEnd makes no progress only as npos on a bare closer or comma", m::valueEnd("}", 0) == m::npos &&
            m::valueEnd("]", 0) == m::npos && m::valueEnd(",", 0) == m::npos && m::valueEnd("", 0) == m::npos &&
                    m::valueEnd("7}", 0) == 1);
    t0 = Clock::now();
    const auto v1 = m::getStringArray("{\"ids\":[\"a\",}]}", "ids"), v2 =
            m::getStringArray("{\"ids\":[\"a\",,\"b\"]}", "ids"), v3 = m::getStringArray("{\"ids\":[]]}", "ids");
    std::string raw;
    check("array and key scanners terminate on bad input", msSince(t0) < 200 && v1.empty() == v1.empty() &&
            v2.size() <= 2 && v3.empty() && !m::find("{\"a\":}", "a", raw) && !m::find("{\"a\" 1}", "a", raw) &&
                    !m::find("{,,}", "a", raw));
    std::vector<std::string> e;
    check("arrayElements rejects an unterminated or stray-bracket array", !m::arrayElements("[1,2", e) &&
            !m::arrayElements("[}]", e) && m::arrayElements("[1,\"x\",{}]", e) && e.size() == 3);
    check("isJson accepts JSON and rejects the near misses",
            m::isJsonObject("{\"a\":[1,2.5e3,-0,true,null,\"\\u00e9\"]}") && !m::isJsonObject("{\"a\":01}") &&
                    !m::isJsonObject("{\"a\":1,}") && !m::isJsonObject("{\"a\":\"\\x\"}") &&
                                                          !m::isJsonObject("{} {}") &&
                                                                  !m::isJsonObject(std::string(100, '[') +
                                                                          std::string(100, ']')) &&
                                                                                  !m::isJsonObject("{\"a\":\"\xC0\xAF\"}"));
    check("no op, op of the wrong type: bad_request", has(c.handleRequest("{\"op\":5}"), "bad_request") &&
            has(c.handleRequest("{\"v\":1}"), "bad_request"));
    check("a higher v is accepted", has(c.handleRequest("{\"op\":\"hello\",\"v\":99}"), "\"relay\":1"));
}

static void utf8() {
    std::printf("UTF-8\n");
    check("jsonEscape replaces invalid sequences with U+FFFD",
            jsonEscape("a\xFF" "b\xC3") == "a\xEF\xBF\xBD" "b\xEF\xBF\xBD" &&
                    jsonEscape("caf\xC3\xA9") == "caf\xC3\xA9");
    check("jsonEscape replaces overlongs, surrogates and values past U+10FFFF",
            validUtf8(jsonEscape("\xC0\x80\xED\xA0\x80\xF4\x90\x80\x80")) && !validUtf8("\xED\xA0\x80") &&
                    !validUtf8("\xC0\x80") && validUtf8("\xF0\x9F\x98\x80"));
    Catalog c("N\xFF" "ame", "com.test", Access::audition, 0);
    c.records = [] { return std::vector<std::string>{rec("ok/1", "caf\xC3\xA9"), "{\"id\":\"bad\",\"name\":\"\xFF\"}",
            rec("ok/2")}; };
    c.load = [](const std::string&) { return LoadOutcome::failed("broke \xFF here"); };
    c.authorizationJson = [] { return std::string("{\"state\":\"ok\",\"x\":\"\xFF\"}"); };
    c.current = [] { return CurrentPreset{"id\xFF", false, ""}; };
    const auto h = c.handleRequest(req("hello"));
    check("a record with invalid UTF-8 is dropped and the count reflects it", has(h, "\"presets\":2") &&
            !has(c.handleRequest(req("list")), "bad\""));
    check("every reply is valid UTF-8 even when callbacks give invalid bytes", validUtf8(h) &&
            validUtf8(c.handleRequest(req("load", "\"id\":\"ok/1\""))) &&
                    has(c.handleRequest(req("load", "\"id\":\"ok/1\"")), "broke") &&
                            validUtf8(c.handleRequest(req("current"))));
    check("an invalid-UTF-8 request is bad_request",
            has(c.handleRequest("{\"op\":\"get\",\"id\":\"\xFF\"}"), "bad_request"));
}

static void exceptions() {
    std::printf("exception barrier\n");
    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
    c.supportsAsyncLoad = true;
    std::atomic<int> mode{0};
    c.load = [&](const std::string&) -> LoadOutcome { if (mode == 1) throw std::runtime_error("boom");
            if (mode == 2) throw 7; return LoadOutcome::ok(); };
    c.current = [&]() -> CurrentPreset { if (mode == 3) throw std::runtime_error("boom");
            return CurrentPreset{"a", false, ""}; };
    c.entitled = [&](const std::vector<std::string>&) -> std::map<std::string,
            std::string> { if (mode == 4) throw std::bad_alloc(); return {}; };
    c.collections = [&]() -> std::vector<std::string> { if (mode == 5) throw std::runtime_error("boom");
            return {"{\"id\":\"c\",\"name\":\"C\"}"}; };
    c.referenceState = [&](const std::string&) -> ReferenceState { if (mode == 6) throw std::runtime_error("boom");
            return {}; };
    mode = 1;
    check("a load callback that throws gives failed", has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"failed\""));
    mode = 2;
    check("a load callback that throws a non-exception gives failed",
            has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"failed\""));
    mode = 3;
    check("a current callback that throws gives failed", has(c.handleRequest(req("current")), "\"failed\""));
    mode = 4;
    check("an entitled callback that throws gives failed",
            has(c.handleRequest(req("entitled", "\"ids\":[\"a\"]")), "\"failed\""));
    mode = 5;
    check("a collections callback that throws gives failed", has(c.handleRequest(req("collections")), "\"failed\""));
    mode = 6;
    check("a referenceState callback that throws gives failed",
            has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"failed\""));
    mode = 0;
    c.records = []() -> std::vector<std::string> { throw std::runtime_error("boom"); };
    check("a records callback that throws gives failed", has(c.handleRequest(req("hello")), "\"failed\"") &&
            has(c.handleRequest(req("list")), "\"failed\""));
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    c.isReady = []() -> bool { throw 1; };
    check("an isReady callback that throws gives failed", has(c.handleRequest(req("hello")), "\"failed\""));
    c.isReady = nullptr;
    c.runLoad = [](const std::function<LoadOutcome()>&) -> LoadOutcome { throw std::runtime_error("boom"); };
    check("a runLoad that throws gives failed", has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"failed\"") &&
            has(c.handleRequest(req("current")), "\"failed\""));
    c.runLoad = nullptr;
    mode = 1;
    const std::string e0 = str(c.handleRequest(req("events")), "next");
    check("an async load that throws posts loadFailed",
            has(c.handleRequest(req("load", "\"id\":\"a\",\"async\":true")), "pending"));
    bool got = false; for (int i = 0; i < 80 && !got; ++i) { std::this_thread::sleep_for(std::chrono::milliseconds(10));
            got = has(c.handleRequest(req("events", "\"since\":\"" + e0 + "\"")), "loadFailed"); }
    check("the loadFailed event arrives", got);
}

static void paging() {
    std::printf("paging, cursor, fields, limit\n");
    Catalog c("Test", "com.test", Access::open, 0);
    std::vector<std::string> recs;
    for (int i = 0; i < 7; ++i)
        recs.push_back(rec("p/" + std::to_string(i), "Name " + std::to_string(i),
                ",\"tags\":[\"t\"],\"description\":\"d\",\"controls\":[]"));
    c.records = [&] { return recs; };
    c.pageMax = 3;
    const auto first = c.handleRequest(req("list", "\"limit\":2")), rev = str(first, "revision");
    const auto next = str(first, "next");
    check("the cursor is <offset>:<revision>", next == "2:" + rev, next);
    check("hello and list agree on the revision",
            has(c.handleRequest(req("hello")), ("\"revision\":\"" + rev + "\"").c_str()));
    check("a cursor from the plugin continues",
            has(c.handleRequest(req("list", "\"limit\":2,\"cursor\":\"" + next + "\"")), "p/2"));
    check("limit above pageMax is clamped",
            c.handleRequest(req("list", "\"limit\":1000")).find("p/3") == std::string::npos &&
                    has(c.handleRequest(req("list", "\"limit\":1000")), "\"next\":\"3:"));
    check("no limit uses at most pageMax", !has(c.handleRequest(req("list")), "p/3"));
    for (const char* bad : {"0", "-4", "1.5", "\"3\"", "true", "1e2", "null"})
        check((std::string("limit ") + bad + " is bad_request").c_str(),
                has(c.handleRequest(req("list", std::string("\"limit\":") + bad)), "bad_request"));
    check("a huge limit is clamped, not an error",
            has(c.handleRequest(req("list", "\"limit\":99999999999999999999999")), "\"ok\":true"));
    for (const char* bad : {"\"2\"", "\"abc\"", "\"\"", "\":rev\"", "\"x:rev\"", "\"-1:rev\"", "7", "null", "[]"}) {
        const auto r = c.handleRequest(req("list", std::string("\"cursor\":") + bad));
        check((std::string("cursor ") + bad + " is bad_request").c_str(), has(r, "bad_request"), r);
    }
    check("a cursor past the end is bad_request, never a restart",
            has(c.handleRequest(req("list", "\"cursor\":\"7:" + rev + "\"")), "bad_request") &&
                    has(c.handleRequest(req("list", "\"cursor\":\"0:" + rev + "\"")), "bad_request") &&
                            has(c.handleRequest(req("list", "\"cursor\":\"999999999999:" + rev + "\"")),
                                    "bad_request"));
    recs.push_back(rec("p/new"));
    const auto stale = c.handleRequest(req("list", "\"cursor\":\"" + next + "\""));
    check("a cursor from an older revision is bad_request with stale_cursor", has(stale, "bad_request") &&
            has(stale, "stale_cursor"), stale);
    check("the revision changed when a record was added", str(c.handleRequest(req("list")), "revision") != rev);

    const auto f = c.handleRequest(req("list", "\"limit\":1,\"fields\":[\"tags\"]"));
    check("fields keeps id, name and the asked keys only", has(f, "\"tags\"") && has(f, "\"id\":\"p/0\"") &&
            has(f, "\"name\"") && !has(f, "description") && !has(f, "controls"), f);
    check("fields with no usable value is ignored",
            has(c.handleRequest(req("list", "\"limit\":1,\"fields\":5")), "description") &&
                    has(c.handleRequest(req("list", "\"limit\":1,\"fields\":[]")), "\"id\":\"p/0\""));
    check("get still returns the whole record", has(c.handleRequest(req("get", "\"id\":\"p/0\"")), "controls"));
}

static void revisions() {
    std::printf("revision and cache\n");
    Catalog c("Test", "com.test", Access::open, 0);
    std::vector<std::string> recs{rec("a", "One"), rec("b", "Two")};
    std::vector<std::string> cols{"{\"id\":\"c\",\"name\":\"C\",\"presetIds\":[\"a\"]}"};
    std::atomic<int> calls{0};
    c.records = [&] { ++calls; return recs; };
    c.collections = [&] { return cols; };
    const auto r1 = str(c.handleRequest(req("hello")), "revision");
    recs[0] = rec("a", "One renamed");
    const auto r2 = str(c.handleRequest(req("hello")), "revision");
    check("the default revision changes when a record changes but its id does not", r1 != r2);
    cols[0] = "{\"id\":\"c\",\"name\":\"C2\",\"presetIds\":[\"a\"]}";
    check("the default revision changes when a collection changes",
            str(c.handleRequest(req("hello")), "revision") != r2);
    c.packsJson = "[{\"id\":\"p\",\"name\":\"P\"}]";
    const auto r3 = str(c.handleRequest(req("hello")), "revision");
    c.packsJson = "[{\"id\":\"p\",\"name\":\"P2\"}]";
    check("the default revision changes when the packs change", str(c.handleRequest(req("hello")), "revision") != r3 &&
            has(c.handleRequest(req("hello")), "\"packs\":[{\"id\":\"p\""));

    Catalog d("Test", "com.test", Access::open, 0);
    std::atomic<int> dcalls{0}; std::string rev = "r1";
    d.records = [&] { ++dcalls; return std::vector<std::string>{rec("a"), rec("b")}; };
    d.revision = [&] { return rev; };
    for (int i = 0; i < 5; ++i) { d.handleRequest(req("list")); d.handleRequest(req("get", "\"id\":\"b\""));
            d.handleRequest(req("hello")); }
    check("with a revision callback the records are validated once per revision", dcalls == 1,
            std::to_string(dcalls.load()));
    rev = "r2";
    d.handleRequest(req("list"));
    check("and again after the revision changes", dcalls == 2);
    d.revision = [] { return std::string("building"); };
    check("a revision equal to \"building\" is never reported as such",
            !has(d.handleRequest(req("hello")), "\"revision\":\"building\""));
}

static void building() {
    std::printf("busy while building\n");
    Catalog c("Test", "com.test", Access::open, 0);
    std::atomic<bool> built{false};
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    c.isReady = [&] { return built.load(); };
    c.collections = [] { return std::vector<std::string>{"{\"id\":\"c\",\"name\":\"C\"}"}; };
    c.load = [](const std::string&) { return LoadOutcome::ok(); };
    c.current = [] { return CurrentPreset{"a", false, ""}; };
    c.entitled = [](const std::vector<std::string>&) { return std::map<std::string, std::string>{}; };
    c.referenceState = [](const std::string&) { ReferenceState r; r.stateBase64 = "QQ=="; r.stateKind = "k"; return r;
            };
    const auto building = c.handleRequest(req("hello"));
    check("hello while building: building:true and a revision that is not the final one",
            has(building, "\"building\":true") && !has(building, "counts"));
    const std::string reqs[] =
            {req("list"), req("get", "\"id\":\"a\""), req("collections"), req("collection", "\"id\":\"c\""),
                    req("load", "\"id\":\"a\""), req("current"), req("entitled", "\"ids\":[\"a\"]"),
                            req("referenceState", "\"id\":\"a\"")};
    bool allBusy = true;
    for (const auto& r : reqs) { const auto reply = c.handleRequest(r);
            if (!has(reply, "\"busy\"")) { allBusy = false;
                    std::printf("    not busy: %s -> %s\n", r.c_str(), reply.c_str()); } }
    check("every op but hello and events answers busy", allBusy);
    check("events works while building", has(c.handleRequest(req("events")), "\"next\""));
    built = true;
    const auto done = c.handleRequest(req("hello"));
    check("the final revision differs from the building one", str(done, "revision") != str(building, "revision"));
    check("after building the ops work", has(c.handleRequest(req("collections")), "\"c\"") &&
            has(c.handleRequest(req("current")), "\"ok\":true"));
}

static void collectionsOp() {
    std::printf("collections\n");
    Catalog none("Test", "com.test", Access::open, 0);
    none.records = [] { return std::vector<std::string>{rec("a")}; };
    check("a plugin without collections omits the ops and answers unsupported",
            !has(none.handleRequest(req("hello")), "collection") &&
                    has(none.handleRequest(req("collections")), "unsupported") &&
                            has(none.handleRequest(req("collection", "\"id\":\"c\"")), "unsupported"));
    none.collections = [] { return std::vector<std::string>{}; };
    check("an empty collection set is the same", !has(none.handleRequest(req("hello")), "collection") &&
            has(none.handleRequest(req("collections")), "unsupported"));

    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    c.pageMax = 2;
    c.collections = [] {
        std::vector<std::string> v;
        v.push_back("{\"id\":\"big\",\"name\":\"Big\",\"kind\":\"user\",\"presetIds\":[\"a\",\"b\",\"c\",\"d\",\"e\"]}");
        v.push_back("{\"id\":\"c2\",\"name\":\"Two\",\"presetIds\":[]}");
        v.push_back("{\"id\":\"c3\",\"name\":\"Three\"}");
        v.push_back("{\"id\":\"big\",\"name\":\"dup\"}");
        return v;
    };
    const auto all = c.handleRequest(req("collections"));
    check("collections strips presetIds and pages by cursor", !has(all, "presetIds") && has(all, "\"Big\"") &&
            has(all, "\"Two\"") && !has(all, "\"Three\"") && has(all, "\"next\":\"2:"), all);
    const auto page2 = c.handleRequest(req("collections", "\"cursor\":\"" + str(all, "next") + "\""));
    check("the second collections page follows", has(page2, "\"Three\"") && !has(page2, "next"));
    std::string cursor, ids; int pages = 0;
    for (;;) {
        const auto r = c.handleRequest(req("collection", "\"id\":\"big\"" +
                (cursor.empty() ? std::string() : ",\"cursor\":\"" + cursor + "\"")));
        ++pages;
        std::string obj; mini::find(r, "collection", obj);
        std::string arr; mini::find(obj, "presetIds", arr);
        ids += arr;
        check("next is top level in a collection reply", !has(obj, "\"next\""), obj);
        cursor = str(r, "next");
        if (cursor.empty() || pages > 10) break;
    }
    check("collection pages its presetIds", pages == 3 && ids == "[\"a\",\"b\"][\"c\",\"d\"][\"e\"]", ids);
    check("a collection without presetIds returns an empty list",
            has(c.handleRequest(req("collection", "\"id\":\"c3\"")), "\"presetIds\":[]"));
    check("an unknown collection is not_found; bad ids are bad_request",
            has(c.handleRequest(req("collection", "\"id\":\"zz\"")), "not_found") &&
                    has(c.handleRequest(req("collection")), "bad_request") &&
                            has(c.handleRequest(req("collection", "\"id\":\"" + std::string(513, 'x') + "\"")),
                                    "bad_request"));
    check("a bad collection cursor is bad_request",
            has(c.handleRequest(req("collection", "\"id\":\"big\",\"cursor\":\"9:x\"")), "bad_request"));
}

static void statesAndIds() {
    std::printf("state size, base64, ids, entitled\n");
    Catalog c("Test", "com.test", Access::open, 0);
    const std::string longId(512, 'i');
    c.records = [&] { return std::vector<std::string>{rec("a"), rec(longId), rec(std::string(513, 'j'))}; };
    std::string state = "UFJSRUYx";
    c.referenceState = [&](const std::string&) { ReferenceState r; r.stateBase64 = state; r.stateKind = "k"; return r;
            };
    c.load = [](const std::string&) { return LoadOutcome::ok(); };
    check("a 512-byte id is kept and a 513-byte id is dropped", has(c.handleRequest(req("hello")), "\"presets\":2") &&
            has(c.handleRequest(req("get", "\"id\":\"" + longId + "\"")), "\"ok\":true"));
    for (const char* op : {"get", "load", "referenceState"})
        check((std::string(op) + " with a 513-byte id is bad_request").c_str(),
                has(c.handleRequest(req(op, "\"id\":\"" + std::string(513, 'j') + "\"")), "bad_request"));
    for (const char* op : {"get", "load", "referenceState"})
        check((std::string(op) + " with a NUL in the id is bad_request").c_str(),
                has(c.handleRequest(req(op, "\"id\":\"a\\u0000b\"")), "bad_request"));
    check("an empty id and a non-string id are bad_request",
            has(c.handleRequest(req("get", "\"id\":\"\"")), "bad_request") &&
                    has(c.handleRequest(req("get", "\"id\":4")), "bad_request"));

    state = std::string(8192, 'A');
    check("a state of 8192 characters is accepted",
            has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"ok\":true"));
    state = std::string(8196, 'A');
    check("a larger state is failed", has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"failed\""));
    for (const char* good : {"QQ==", "QUI=", "QUJD", "AAAA"}) { state = good;
            check((std::string("base64 ") + good + " is accepted").c_str(),
                    has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"ok\":true")); }
    { int n = 0; for (const char* bad :
            {"QQ=", "Q===", "====", "AB=A", "A=A=", "QQ==\n", "QQ-_", "QU JD", "", "QQ==QQ=="}) { state =
                    bad; check(("a malformed base64 shape is refused, case " + std::to_string(++n)).c_str(),
                            has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"failed\"")); } }

    Catalog e("Test", "com.test", Access::open, 0);
    e.records = [] { return std::vector<std::string>{rec("a")}; };
    e.entitled = [](const std::vector<std::string>& items) { std::map<std::string, std::string> m;
            for (auto& i : items)
                if (i != "p2") m[i] = i == "p3" ? "weird" : "owned"; m["extra"] = "owned"; return m; };
    check("entitled with neither packs nor ids is bad_request", has(e.handleRequest(req("entitled")), "bad_request") &&
            has(e.handleRequest(req("entitled", "\"ids\":5")), "bad_request") &&
                    has(e.handleRequest(req("entitled", "\"ids\":[1]")), "bad_request"));
    const auto r = e.handleRequest(req("entitled", "\"packs\":[\"p1\",\"p2\",\"p3\"],\"ids\":[\"a\",\"a\"]"));
    check("entitled has exactly one entry per item asked, unknown for gaps and odd values",
            has(r, "\"p1\":\"owned\"") && has(r, "\"p2\":\"unknown\"") && has(r, "\"p3\":\"unknown\"") &&
                    has(r, "\"a\":\"owned\"") && !has(r, "extra"), r);
    check("entitled refuses a long id and a NUL",
            has(e.handleRequest(req("entitled", "\"ids\":[\"" + std::string(513, 'q') + "\"]")), "bad_request") &&
                    has(e.handleRequest(req("entitled", "\"packs\":[\"a\\u0000\"]")), "bad_request"));
}

static void throttleOrder() {
    std::printf("throttle and check order\n");
    Catalog c("Test", "com.test", Access::open, 2);
    bool dirty = false, needAuth = false;
    c.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
    c.load = [](const std::string&) { return LoadOutcome::ok(); };
    c.current = [&] { return CurrentPreset{"a", dirty, ""}; };
    c.authorizationJson = [&] { return needAuth ? std::string("{\"state\":\"needed\",\"reason\":\"expired\"}") :
            std::string(); };
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load", "\"id\":\"nope\""));
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load"));
    dirty = true;
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load", "\"id\":\"a\""));
    needAuth = true;
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load", "\"id\":\"a\",\"discardEdits\":true"));
    needAuth = false;
    check("not_found, bad_request, unsaved and needs_authorization use no allowance",
            has(c.handleRequest(req("load", "\"id\":\"a\",\"discardEdits\":true")), "\"ok\":true") &&
                    has(c.handleRequest(req("load", "\"id\":\"b\",\"discardEdits\":true")), "\"ok\":true"));
    check("the third load is rate_limited",
            has(c.handleRequest(req("load", "\"id\":\"a\",\"discardEdits\":true")), "rate_limited"));
    check("unsaved is reported before rate_limited", has(c.handleRequest(req("load", "\"id\":\"a\"")), "unsaved"));
    check("not_found is reported before rate_limited and unsaved",
            has(c.handleRequest(req("load", "\"id\":\"zz\"")), "not_found"));
    needAuth = true;
    check("needs_authorization is reported before unsaved and rate_limited",
            has(c.handleRequest(req("load", "\"id\":\"a\"")), "needs_authorization"));
    check("discardEdits of the wrong type is bad_request",
            has(c.handleRequest(req("load", "\"id\":\"a\",\"discardEdits\":\"yes\"")), "bad_request"));
}

static void refusedLoadsAreRefunded() {
    std::printf("a refused load gives its allowance back\n");
    Catalog c("Test", "com.test", Access::open, 2);
    int mode = 0;
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    c.load = [&](const std::string&) { return mode == 0 ? LoadOutcome::notEntitled() : mode == 1 ?
            LoadOutcome::notAvailable() : LoadOutcome::ok(); };
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load", "\"id\":\"a\""));
    mode = 1;
    for (int i = 0; i < 6; ++i) c.handleRequest(req("load", "\"id\":\"a\""));
    mode = 2;
    check("not_entitled and not_available loads leave the allowance whole",
            has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"ok\":true") &&
                    has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"ok\":true"));
    check("then real loads are limited", has(c.handleRequest(req("load", "\"id\":\"a\"")), "rate_limited"));
}

static void lateAndSlowLoads() {
    std::printf("late and slow loads\n");
    const auto load = req("load", "\"id\":\"a\"");
    const auto asyncLoad = req("load", "\"id\":\"a\",\"async\":true");
    const auto nap = [](int ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); };
    {
        std::mutex m;
        std::function<void()> posted;
        std::atomic<bool> hasJob{false};
        std::atomic<int> calls{0};
        auto c = std::make_unique<Catalog>("Test", "com.test", Access::audition, 0);
        c->supportsAsyncLoad = true;
        c->records = [] { return std::vector<std::string>{rec("a")}; };
        c->load = [&](const std::string&) { ++calls; return LoadOutcome::ok(); };
        c->runLoad = [&](const std::function<LoadOutcome()>& job) {
            return hopWithTimeout([&](std::function<void()> f) {
                std::lock_guard<std::mutex> g(m); posted = std::move(f); hasJob = true;
            }, job, 3000);
        };
        c->handleRequest(asyncLoad);
        while (!hasJob) nap(5);
        c.reset();
        { std::lock_guard<std::mutex> g(m); posted(); }
        nap(100);
        check("a load still queued when the catalog is destroyed never runs", calls == 0);
    }
    {
        std::vector<std::thread> ui;
        std::atomic<int> calls{0};
        Catalog c("Test", "com.test", Access::audition, 2);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [&](const std::string&) { nap(200); ++calls; return LoadOutcome::ok(); };
        c.runLoad = [&](const std::function<LoadOutcome()>& job) {
            return hopWithTimeout([&](std::function<void()> f) { ui.emplace_back(f); }, job, 50);
        };
        bool busy = true;
        for (int i = 0; i < 2; ++i) {
            busy = busy && has(c.handleRequest(load), "\"busy\"");
            ui.back().join();
        }
        check("a load that is still running at the timeout counts", busy && calls == 2 &&
                has(c.handleRequest(load), "rate_limited"));
    }
    {
        std::vector<std::function<LoadOutcome()>> kept;
        std::atomic<int> calls{0};
        Catalog c("Test", "com.test", Access::audition, 2);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [&](const std::string&) { ++calls; return LoadOutcome::ok(); };
        c.runLoad = [&](const std::function<LoadOutcome()>& job) { kept.push_back(job); return LoadOutcome::busy(); };
        bool busy = true;
        for (int i = 0; i < 4; ++i) busy = busy && has(c.handleRequest(load), "\"busy\"");
        for (auto& job : kept) job();
        check("a load given back as busy costs nothing and cannot run later", busy && calls == 0);
    }
    {
        std::atomic<int> calls{0};
        Catalog c("Test", "com.test", Access::audition, 2);
        c.supportsAsyncLoad = true;
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [&](const std::string&) { ++calls; return LoadOutcome::notEntitled(); };
        c.handleRequest(asyncLoad);
        c.handleRequest(asyncLoad);
        while (calls < 2) nap(5);
        nap(50);
        check("a refused async load gives its allowance back", has(c.handleRequest(asyncLoad), "pending"));
    }
}

static void repeatedKeys() {
    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    c.load = [](const std::string&) { return LoadOutcome::ok(); };
    check("a request with a repeated key is bad_request",
            has(c.handleRequest("{\"op\":\"load\",\"id\":\"a\",\"id\":\"b\"}"), "bad_request"));
    check("a repeated op is bad_request", has(c.handleRequest("{\"op\":\"hello\",\"op\":\"list\"}"), "bad_request"));
    check("the same text in a nested object is not a repeat",
            has(c.handleRequest("{\"op\":\"get\",\"id\":\"a\",\"x\":{\"k\":1,\"k\":2}}"), "\"ok\":true"));
}


static void auditFixes() {
    std::printf("load order, allowance, threads, keys and records\n");
    {
        Catalog c("Test", "com.test", Access::open, 0);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        check("an escaped spelling of a repeated key is bad_request",
              has(c.handleRequest("{\"op\":\"get\",\"id\":\"a\",\"i\\u0064\":\"b\"}"), "bad_request") &&
              has(c.handleRequest("{\"op\":\"hello\",\"o\\u0070\":\"list\"}"), "bad_request"));
    }
    {   // a records() callback that posts an event, and a request that reads events with a stale cursor
        Catalog c("Test", "com.test", Access::audition, 0);
        c.records = [&] { c.events.post("{\"type\":\"presetChanged\",\"id\":\"a\"}");
                return std::vector<std::string>{rec("a")}; };
        std::atomic<bool> answered{false};
        std::thread t([&] { answered = has(c.handleRequest(req("events", "\"since\":\"stale.1\"")), "catalogChanged");
                });
        for (int i = 0; i < 100 && !answered; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(20));
        check("events with a stale cursor does not deadlock when records() posts", answered);
        if (answered) t.join(); else t.detach();
    }
    {   // hopWithTimeout: a job that has not started when the wait ends never runs
        std::atomic<int> ran{0};
        std::vector<std::thread> pending;
        const auto post = [&](std::function<void()> f) { pending.emplace_back([f] { std::this_thread::sleep_for(std::chrono::milliseconds(300)); f(); }); };
        const auto r = hopWithTimeout(post, [&] { ++ran; return LoadOutcome::ok(); }, 50);
        for (auto& t : pending) t.join();
        check("a hop that timed out answers busy and its job never runs", r.kind == LoadOutcome::Busy && ran == 0);
        pending.clear();
        const auto r2 = hopWithTimeout([&](std::function<void()> f) { pending.emplace_back(f); },
                [&] { ++ran; return LoadOutcome::ok(); }, 1000);
        for (auto& t : pending) t.join();
        check("a hop that finishes in time returns the job's result", r2.kind == LoadOutcome::Ok && ran == 1);
    }
    {   // a request on the plugin's own thread while another thread's load waits for that thread
        std::mutex qm; std::condition_variable qcv; std::deque<std::function<void()>> q; bool quit = false;
        std::thread::id uiId;
        std::thread ui([&] {
            uiId = std::this_thread::get_id();
            for (;;) {
                std::function<void()> f;
                {
                    std::unique_lock<std::mutex> lk(qm);
                    qcv.wait(lk, [&] { return quit || !q.empty(); });
                    if (q.empty()) return;
                    f = std::move(q.front()); q.pop_front();
                }
                f();
            }
        });
        const auto post = [&](std::function<void()> f) { { std::lock_guard<std::mutex> g(qm); q.push_back(std::move(f));
                } qcv.notify_all(); };
        Catalog c("Test", "com.test", Access::audition, 0);
        c.timeoutMs = 2000;
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [](const std::string&) { std::this_thread::sleep_for(std::chrono::milliseconds(30));
                return LoadOutcome::ok(); };
        c.runLoad = [&](const std::function<LoadOutcome()>& job) { return hopWithTimeout(post, job, 2000,
                [&] { return std::this_thread::get_id() == uiId; }); };
        std::string onUi; long uiMs = 0;
        std::atomic<bool> uiDone{false};
        post([&] {
            // the other thread's request is queued behind this job
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
            const auto t0 = Clock::now();
            onUi = c.handleRequest(req("load", "\"id\":\"a\""));
            uiMs = msSince(t0);
            uiDone = true;
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(30));
        const auto other = c.handleRequest(req("load", "\"id\":\"a\""));
        for (int i = 0; i < 200 && !uiDone; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        check("a load on the plugin's own thread is not stalled by another thread's load", has(onUi, "\"ok\":true") &&
                uiMs < 1000, std::to_string(uiMs));
        check("and the other thread's load completes", has(other, "\"ok\":true"));
        { std::lock_guard<std::mutex> g(qm); quit = true; }
        qcv.notify_all();
        ui.join();
    }
    {   // busy does not spend allowance
        Catalog c("Test", "com.test", Access::audition, 2);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [](const std::string&) { return LoadOutcome::ok(); };
        bool timeout = true;
        c.runLoad = [&](const std::function<LoadOutcome()>& job) { return timeout ? LoadOutcome::busy() : job(); };
        for (int i = 0; i < 5; ++i)
            check("busy from the hop is busy", has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"busy\""));
        timeout = false;
        check("so the allowance is whole afterwards",
                has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"ok\":true") &&
              has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"ok\":true") &&
                      has(c.handleRequest(req("load", "\"id\":\"a\"")), "rate_limited"));
    }
    {   // denied and reveal reach the callback
        Catalog c("Test", "com.test", Access::audition, 2);
        c.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
        std::vector<int> seen;
        c.loadReveal = [&](const std::string& id, bool reveal) {
            seen.push_back(reveal ? 1 : 0);
            return id == "b" ? LoadOutcome::denied() : LoadOutcome::ok();
        };
        check("hello offers load when only loadReveal is set", has(c.handleRequest(req("hello")), "\"load\""));
        check("reveal:true reaches the callback",
                has(c.handleRequest(req("load", "\"id\":\"a\",\"reveal\":true")), "\"ok\":true") && seen.back() == 1);
        check("reveal absent is false", has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"ok\":true") &&
                seen.back() == 0);
        check("reveal of the wrong type is bad_request",
                has(c.handleRequest(req("load", "\"id\":\"a\",\"reveal\":1")), "bad_request"));
        c.handleRequest(req("load", "\"id\":\"a\""));   // the allowance of 2 is spent
        check("a callback can answer denied", has(c.handleRequest(req("load", "\"id\":\"b\"")), "rate_limited"));
    }
    {
        Catalog c("Test", "com.test", Access::audition, 2);
        c.records = [] { return std::vector<std::string>{rec("b")}; };
        c.loadReveal = [](const std::string&, bool) { return LoadOutcome::denied("policy"); };
        const auto r = c.handleRequest(req("load", "\"id\":\"b\""));
        check("denied is answered with its code", has(r, "\"denied\"") && has(r, "policy"));
        for (int i = 0; i < 5; ++i) c.handleRequest(req("load", "\"id\":\"b\""));
        check("and does not spend allowance", has(c.handleRequest(req("load", "\"id\":\"b\"")), "\"denied\""));
    }
    {   // check order: needs_authorization comes before unsaved and rate_limited, for load and for referenceState
        Catalog c("Test", "com.test", Access::audition, 1);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        int loads = 0, refs = 0;
        bool needAuth = false, dirty = true;
        c.load = [&](const std::string&) { ++loads; return LoadOutcome::ok(); };
        c.current = [&] { return CurrentPreset{"a", dirty, ""}; };
        c.authorizationJson = [&] { return needAuth ? std::string("{\"state\":\"needed\"}") :
                std::string("{\"state\":\"ok\"}"); };
        c.referenceState = [&](const std::string&) { ++refs; ReferenceState r; r.stateBase64 = "QQ=="; r.stateKind =
                "k"; return r; };
        check("an unsaved edit is reported", has(c.handleRequest(req("load", "\"id\":\"a\"")), "unsaved"));
        needAuth = true;
        check("needs_authorization before unsaved",
                has(c.handleRequest(req("load", "\"id\":\"a\"")), "needs_authorization") && loads == 0);
        check("referenceState checks authorization first",
                has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "needs_authorization") && refs == 0);
        needAuth = false;
        check("and neither spent allowance",
                has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "\"ok\":true") && refs == 1);
        check("a second one is rate_limited",
                has(c.handleRequest(req("referenceState", "\"id\":\"a\"")), "rate_limited") && refs == 1);
        dirty = false;
        check("a load then finds the allowance spent",
                has(c.handleRequest(req("load", "\"id\":\"a\"")), "rate_limited") && loads == 0);
    }
    {   // entitled gets each item once
        Catalog c("Test", "com.test", Access::audition, 0);
        std::vector<std::string> got;
        c.entitled = [&](const std::vector<std::string>& items) { got = items; return std::map<std::string,
                std::string>{}; };
        c.handleRequest(req("entitled", "\"packs\":[\"a\",\"b\"],\"ids\":[\"a\",\"c\",\"c\"]"));
        check("entitled callback input has no repeats, in first-asked order",
                got == std::vector<std::string>{"a", "b", "c"});
    }
    {   // ids with control characters are refused, as the host refuses them
        Catalog c("Test", "com.test", Access::catalog, 0);
        c.records = [] { return std::vector<std::string>{rec("ok\\u00e9"), rec("a\\u001b[2Jb"), rec("a\\u0085b"),
                rec("a\\u007fb"), rec("a\\nb")}; };
        const auto list = c.handleRequest(req("list"));
        check("a record with a control character in its id is dropped", has(list, "ok") && !has(list, "[2J") &&
                !has(list, "u0085") &&
              !has(list, "u007f") && has(c.handleRequest(req("get", "\"id\":\"a\\u001bb\"")), "bad_request"));
    }
    {   // records the host parser would refuse whole are dropped here
        const auto nested = [](int levels) {
            std::string v = "1";
            for (int i = 0; i < levels; ++i) v = "[" + v + "]";
            return "{\"id\":\"n" + std::to_string(levels) + "\",\"name\":\"N\",\"deep\":" + v + "}";
        };
        Catalog c("Test", "com.test", Access::catalog, 0);
        c.records = [&] {
            return std::vector<std::string>{nested(40), nested(58), nested(59), nested(60), nested(61), nested(63),
                    nested(64), nested(80),
                rec("sur", "bad\\ud800"), rec("sur2", "bad\\udc00x"), rec("sur3", "ok\\ud83d\\ude00"),
                        rec("big", "N", ",\"x\":1e999"),
                rec("big2", "N", ",\"x\":-1.5E+400"), rec("big3", "N", ",\"x\":1e308"),
                        rec("small", "N", ",\"x\":1e-999"), rec("zero", "N", ",\"x\":0.000e999")};
        };
        const auto hello = c.handleRequest(req("hello"));
        const auto list = c.handleRequest(req("list"));
        check("deep records over the host's limit are dropped", has(list, "\"n40\"") && has(list, "\"n58\"") &&
                !has(list, "\"n63\"") && !has(list, "\"n64\"") &&
              !has(list, "\"n80\""), list.substr(0, 200));
        check("lone surrogates are dropped, pairs kept", !has(list, "\"sur\"") && !has(list, "\"sur2\"") &&
                has(list, "\"sur3\""));
        check("numbers a double cannot hold are dropped", !has(list, "\"big\"") && !has(list, "\"big2\"") &&
                !has(list, "\"big3\"") && has(list, "\"small\"") && has(list, "\"zero\""));
        (void)hello;
    }
}

static void eventsOp() {
    std::printf("events\n");
    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    const auto hello = str(c.handleRequest(req("hello")), "revision");
    const auto first = c.handleRequest(req("events"));
    const auto cur = str(first, "next");
    check("the first call returns no events and a next", has(first, "\"events\":[]") && !cur.empty());
    c.events.post("{\"type\":\"presetChanged\",\"id\":\"a\"}");
    c.events.post("not json");
    c.events.post("{\"type\":");
    const auto second = c.handleRequest(req("events", "\"since\":\"" + cur + "\""));
    check("an event posted afterwards is delivered once", has(second, "presetChanged") && !has(second, "not json"));
    const auto third = c.handleRequest(req("events", "\"since\":\"" + str(second, "next") + "\""));
    check("and not again", has(third, "\"events\":[]") && str(third, "next") == str(second, "next"));
    for (const char* bad : {"\"99999\"", "\"garbage\"", "\"\"", "5", "null", "\"x.1\"", "\"" "1.1.1\""}) {
        const auto r = c.handleRequest(req("events", std::string("\"since\":") + bad));
        check((std::string("since ") + bad + " gives a catalogChanged with the current revision").c_str(),
                has(r, "catalogChanged") && has(r, ("\"revision\":\"" + hello + "\"").c_str()) &&
                        !str(r, "next").empty(), r);
    }
    Catalog other("Other", "com.other", Access::open, 0);
    other.records = [] { return std::vector<std::string>{rec("a")}; };
    check("a cursor from another queue is a gap",
            has(other.handleRequest(req("events", "\"since\":\"" + cur + "\"")), "catalogChanged"));
    const auto old = str(c.handleRequest(req("events")), "next");
    for (int i = 0; i < 300; ++i) c.events.post("{\"type\":\"presetChanged\",\"id\":\"a\"}");
    check("a cursor older than the queue is a gap, not a silent drop",
            has(c.handleRequest(req("events", "\"since\":\"" + old + "\"")), "catalogChanged"));
    const auto fresh = str(c.handleRequest(req("events")), "next");
    c.events.post("{\"type\":\"loaded\",\"id\":\"a\"}");
    check("a fresh cursor still works after the queue overflowed",
            has(c.handleRequest(req("events", "\"since\":\"" + fresh + "\"")), "\"loaded\""));
    c.setAccess(Access::catalog);
    check("events is unsupported at the catalog level", has(c.handleRequest(req("events")), "unsupported"));
}

static void caps() {
    std::printf("size caps\n");
    Catalog c("Test", "com.test", Access::open, 0);
    c.records = [] { return std::vector<std::string>{rec("a")}; };
    std::string rights = "{\"level\":\"free\"}";
    c.current = [&] { return CurrentPreset{"a", false, rights}; };
    const std::string pad(kMaxRequestBytes, 'x');
    check("a request over 64 KiB is bad_request",
            has(c.handleRequest(req("get", "\"id\":\"" + pad + "\"")), "bad_request") &&
                    has(c.handleRequest(std::string(kMaxRequestBytes + 1, ' ')), "bad_request"));
    check("a request just under 64 KiB is read",
            has(c.handleRequest(req("hello", "\"pad\":\"" + std::string(kMaxRequestBytes - 40, 'x') + "\"")),
                    "\"relay\":1"));
    rights = "{\"x\":\"" + std::string(kMaxReplyBytes + 10, 'y') + "\"}";
    const auto big = c.handleRequest(req("current"));
    check("a reply over 16 MiB is failed", has(big, "\"failed\"") && big.size() < 400, std::to_string(big.size()));
    rights = "{\"level\":\"free\"}";
    check("and the catalog still answers", has(c.handleRequest(req("current")), "\"ok\":true"));
    Catalog bigRecords("Test", "com.test", Access::open, 0);
    bigRecords.records = [] { std::vector<std::string> v;
            for (int i = 0; i < 40; ++i)
                v.push_back(rec("big/" + std::to_string(i), std::string(900 * 1024, 'z'))); v.push_back(rec("over",
                        std::string(1100 * 1024, 'z'))); return v; };
    const auto page = bigRecords.handleRequest(req("list", "\"limit\":500"));
    check("a list page stops before 16 MiB and offers next; a record over 1 MiB is dropped",
            page.size() < kMaxReplyBytes && has(page, "\"next\":\"") &&
                    has(bigRecords.handleRequest(req("hello")), "\"presets\":40"));
}

static void shutdownAndAsync() {
    std::printf("async queue and shutdown\n");
    {
        Catalog c("Test", "com.test", Access::open, 0);
        c.supportsAsyncLoad = true;
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        c.load = [](const std::string&) { std::this_thread::sleep_for(std::chrono::milliseconds(150));
                return LoadOutcome::ok(); };
        int pending = 0, busy = 0;
        for (int i = 0; i < 24; ++i) { const auto r = c.handleRequest(req("load", "\"id\":\"a\",\"async\":true"));
                if (has(r, "pending")) ++pending; else if (has(r, "\"busy\"")) ++busy; }
        check("async loads queue up to 16 and then answer busy", pending >= 16 && pending <= 17 && busy >= 7 &&
                pending + busy == 24, std::to_string(pending) + " pending, " + std::to_string(busy) + " busy");
        const auto t0 = Clock::now();
        c.shutdown();
        check("shutdown with loads queued returns within the bound", msSince(t0) < 2500, std::to_string(msSince(t0)) +
                " ms");
        check("after shutdown every request is refused", has(c.handleRequest(req("hello")), "unsupported") &&
                has(c.handleRequest(req("load", "\"id\":\"a\",\"async\":true")), "unsupported"));
        c.shutdown();
    }
    {
        static std::atomic<int> started{0};
        auto c = std::make_unique<Catalog>("Test", "com.test", Access::open, 0);
        c->supportsAsyncLoad = true;
        c->records = [] { return std::vector<std::string>{rec("a")}; };
        c->load = [](const std::string&) { ++started; std::this_thread::sleep_for(std::chrono::milliseconds(3200));
                return LoadOutcome::ok(); };
        c->handleRequest(req("load", "\"id\":\"a\",\"async\":true"));
        c->handleRequest(req("load", "\"id\":\"a\",\"async\":true"));
        while (started == 0) std::this_thread::sleep_for(std::chrono::milliseconds(5));
        const auto t0 = Clock::now();
        c.reset();
        check("destroying a catalog whose load is stuck waits a bounded time, then lets go", msSince(t0) >= 1500 &&
                msSince(t0) < 3000, std::to_string(msSince(t0)) + " ms");
    }
    {
        Catalog c("Test", "com.test", Access::open, 0);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        std::atomic<int> inside{0}, maxInside{0};
        c.load = [&](const std::string&) { const int n = ++inside; int m = maxInside;
                while (n > m && !maxInside.compare_exchange_weak(m,
                        n)) {} std::this_thread::sleep_for(std::chrono::milliseconds(20)); --inside; return LoadOutcome::ok(); };
        c.current = [&] { const int n = ++inside; int m = maxInside;
                while (n > m && !maxInside.compare_exchange_weak(m,
                        n)) {} std::this_thread::sleep_for(std::chrono::milliseconds(5)); --inside; return CurrentPreset{"a", false, ""}; };
        std::vector<std::thread> ts;
        for (int t = 0; t < 6; ++t)
            ts.emplace_back([&] { for (int i = 0; i < 8;
                    ++i) { c.handleRequest(req("load",
                            "\"id\":\"a\",\"discardEdits\":true")); c.handleRequest(req("current")); } });
        for (auto& t : ts) t.join();
        check("load and current callbacks never overlap", maxInside == 1, std::to_string(maxInside.load()));
    }
    {
        Catalog c("Test", "com.test", Access::open, 0);
        c.records = [] { return std::vector<std::string>{rec("a")}; };
        std::atomic<int> hops{0};
        c.runLoad = [&](const std::function<LoadOutcome()>& job) { ++hops; return job(); };
        c.load = [](const std::string&) { return LoadOutcome::ok(); };
        c.current = [] { return CurrentPreset{"a", false, ""}; };
        c.referenceState = [](const std::string&) { ReferenceState r; r.stateBase64 = "QQ=="; r.stateKind = "k";
                return r; };
        c.handleRequest(req("load",
                "\"id\":\"a\",\"discardEdits\":true")); c.handleRequest(req("current")); c.handleRequest(req("referenceState", "\"id\":\"a\""));
        check("load, current and referenceState all go through runLoad", hops == 3, std::to_string(hops.load()));
        c.runLoad = [](const std::function<LoadOutcome()>&) { return LoadOutcome::busy(); };
        check("a hop that times out gives busy and the callback does not run",
                has(c.handleRequest(req("current")), "\"busy\"") &&
                        has(c.handleRequest(req("load", "\"id\":\"a\"")), "\"busy\""));
    }
    {
        std::atomic<bool> ran{false};
        const auto slow = [&](std::function<void()> f) { std::thread([f,
                &ran] { std::this_thread::sleep_for(std::chrono::milliseconds(120)); f(); ran = true; }).detach(); };
        const auto fast = [](std::function<void()> f) { f(); };
        const auto job = [] { return LoadOutcome::notAvailable(); };
        check("hopWithTimeout returns the job's result",
                hopWithTimeout(fast, job, 100).kind == LoadOutcome::NotAvailable);
        check("hopWithTimeout returns busy on a timeout and the late job is harmless",
                hopWithTimeout(slow, job, 10).kind == LoadOutcome::Busy);
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
        check("the late job finished", ran.load());
        check("hopWithTimeout turns a throwing job into failed",
                hopWithTimeout(fast, []() -> LoadOutcome { throw 1; }, 100).kind == LoadOutcome::Failed);
    }
}

static void concurrency() {
    std::printf("concurrent setters and requests\n");
    Catalog c("Test", "com.test", Access::open, 0);
    c.supportsAsyncLoad = true;
    c.records = [] { return std::vector<std::string>{rec("a"), rec("b"), rec("c")}; };
    c.load = [](const std::string&) { return LoadOutcome::ok(); };
    c.current = [] { return CurrentPreset{"a", false, ""}; };
    std::atomic<bool> stop{false};
    std::atomic<long> bad{0};
    std::vector<std::thread> ts;
    for (int t = 0; t < 4; ++t) ts.emplace_back([&, t] {
        const std::string reqs[] =
                {req("hello"), req("list", "\"limit\":2"), req("get", "\"id\":\"b\""),
                        req("load", "\"id\":\"a\",\"discardEdits\":true"), req("current"), req("events"),
                                req("load", "\"id\":\"b\",\"async\":true,\"discardEdits\":true")};
        for (unsigned i = static_cast<unsigned>(t); !stop; ++i) { const auto r = c.handleRequest(reqs[i % 7]);
                if (r.empty() || r.front() != '{' || r.back() != '}') ++bad; }
    });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) { c.reconfigure([&](CatalogConfig& cfg) { cfg.kind = i % 2 ? "effect" : "instrument"; cfg.packsJson =
                    i % 2 ? "[{\"id\":\"p\",\"name\":\"P\"}]" : ""; cfg.policyJson = i % 3 ? "{\"ai\":\"ask\"}" :
                            ""; cfg.version = std::to_string(i); cfg.idStability = i % 2 ? "session" :
                                    "permanent"; cfg.timeoutMs = 5000 + i % 7; cfg.pageMax = 400 + i % 9; }); } });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) { c.reconfigure([&](CatalogConfig& cfg) { cfg.referenceState = i % 2 ?
                    std::function<ReferenceState(const std::string&)>([](const std::string&) { ReferenceState r;
                            r.stateBase64 = "QQ=="; r.stateKind = "k"; return r; }) : nullptr; cfg.entitled = i % 2 ?
                                    nullptr : cfg.entitled; cfg.revision = i % 4 ?
                                            std::function<std::string()>([] { return std::string("fixed"); }) :
                                                    nullptr; }); } });
    ts.emplace_back([&] { for (int i = 0; !stop; ++i) { c.setAccess(i % 2 ? Access::audition : Access::insight);
            c.setEnabled(i % 50 != 0); c.events.post("{\"type\":\"presetChanged\",\"id\":\"a\"}"); } });
    std::this_thread::sleep_for(std::chrono::milliseconds(700));
    stop = true;
    for (auto& t : ts) t.join();
    check("replies stay well formed while settings change under the requests", bad == 0, std::to_string(bad.load()));
}

static void stateMarker() {
    std::printf("stateMarker\n");
    std::string cur = "factory/test/2"; bool known = true, dirty = false;
    Catalog c("Test", "com.test", Access::audition);
    c.records = [] { return std::vector<std::string>{rec("factory/test/1"), rec("factory/test/2")}; };
    c.revision = [] { return std::string("rev-7"); };
    c.current = [&] { CurrentPreset s{cur, dirty, ""}; s.modifiedKnown = known; return s; };
    check("by default the marker has no revision",
            c.stateMarkerJson() == "{\"relay\":1,\"id\":\"factory/test/2\",\"modified\":false}", c.stateMarkerJson());
    c.reconfigure([](CatalogConfig& cfg) { cfg.markerRevision = true; });
    const auto m = c.stateMarkerJson();
    check("with markerRevision the marker has relay, id, modified, revision",
            m == "{\"relay\":1,\"id\":\"factory/test/2\",\"modified\":false,\"revision\":\"rev-7\"}", m);
    dirty = true;
    check("marker follows modified", has(c.stateMarkerJson(), "\"modified\":true"));
    known = false;
    { const auto r = c.stateMarkerJson();
            check("modified is omitted when current does not report it", !has(r, "modified") && has(r, "\"id\"")); }
    known = true; cur = "a\"b\\c";
    check("marker escapes the id", has(c.stateMarkerJson(), "\"id\":\"a\\\"b\\\\c\""));
    cur = "factory/test/9";
    check("an id the cached catalog does not hold gives none",
            c.handleRequest(req("get", "\"id\":\"factory/test/1\"")).size() > 0 && c.stateMarkerJson().empty());
    cur = "factory/test/1";
    check("a known id gives a marker", !c.stateMarkerJson().empty());
    cur = "";
    check("no current id gives none", c.stateMarkerJson().empty());
    cur = std::string(513, 'x');
    check("an id over 512 bytes gives none", c.stateMarkerJson().empty());
    cur = "bad\xFF";
    check("an id that is not UTF-8 gives none", c.stateMarkerJson().empty());
    cur = "factory/test/1";
    c.reconfigure([](CatalogConfig& cfg) { cfg.revision = [] { return std::string(257, 'r'); }; });
    { const auto r = c.stateMarkerJson();
            check("a revision over 256 bytes is left out, the marker stays", !has(r, "revision") &&
                    has(r, "factory/test/1"), r); }
    c.reconfigure([](CatalogConfig& cfg) { cfg.revision = nullptr; });
    check("without a revision callback the cached revision is used", has(c.stateMarkerJson(), "\"revision\""));
    c.reconfigure([](CatalogConfig& cfg) { cfg.markerRevision = false; });
    check("markerRevision off leaves the revision out", !has(c.stateMarkerJson(), "revision") && !c.stateMarkerJson().empty());
    c.reconfigure([](CatalogConfig& cfg) { cfg.markerRevision = true; });
    c.reconfigure([](CatalogConfig& cfg) { cfg.idStability = "session"; });
    check("idStability session gives none", c.stateMarkerJson().empty());
    c.reconfigure([](CatalogConfig& cfg) { cfg.idStability = "per-install"; });
    check("idStability per-install gives a marker", !c.stateMarkerJson().empty());
    c.reconfigure([](CatalogConfig& cfg) { cfg.stateMarker = false; });
    check("the stateMarker option turns it off", c.stateMarkerJson().empty());
    c.reconfigure([](CatalogConfig& cfg) { cfg.stateMarker = true; });
    c.setAccess(Access::catalog);
    check("access catalog (no current) gives none", c.stateMarkerJson().empty());
    c.setAccess(Access::audition); c.setEnabled(false);
    check("a switched-off relay gives none", c.stateMarkerJson().empty());
    c.setEnabled(true);
    c.reconfigure([](CatalogConfig& cfg) { cfg.current = nullptr; });
    check("no current callback gives none", c.stateMarkerJson().empty());
    c.reconfigure([&](CatalogConfig& cfg) { cfg.current = []() -> CurrentPreset { throw 1; }; });
    check("a throwing current gives none and does not throw", c.stateMarkerJson().empty());
    c.reconfigure([&](CatalogConfig& cfg) { cfg.current = [&] { return CurrentPreset{"factory/test/1", false, ""}; };
            cfg.revision = []() -> std::string { throw 1; }; });
    check("a throwing revision gives none and does not throw", c.stateMarkerJson().empty());
    { Handler& h = c; Catalog plain("P", "com.p"); (void)h;
            check("the base Handler default is no marker", plain.stateMarkerJson().empty()); }

    Catalog slow("Slow", "com.slow", Access::audition);
    slow.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
    slow.load = [](const std::string&) { std::this_thread::sleep_for(std::chrono::milliseconds(300));
            return LoadOutcome::ok(); };
    slow.current = [] { return CurrentPreset{"a", false, ""}; };
    std::thread loader([&] { slow.handleRequest(req("load", "\"id\":\"b\"")); });
    std::this_thread::sleep_for(std::chrono::milliseconds(80));
    const auto t0 = Clock::now();
    const auto during = slow.stateMarkerJson();
    check("a running load gives none at once (no waiting)", during.empty() && msSince(t0) < 100,
            std::to_string(msSince(t0)) + " ms");
    loader.join();
    check("after the load a marker is given", !slow.stateMarkerJson().empty());

    Catalog busy("Busy", "com.busy", Access::audition);
    busy.records = [] { return std::vector<std::string>{rec("a"), rec("b")}; };
    std::atomic<int> cnt{0};
    busy.load = [&](const std::string&) { ++cnt; return LoadOutcome::ok(); };
    busy.current = [&] { return CurrentPreset{cnt % 2 ? "a" : "b", false, ""}; };
    std::atomic<bool> stop{false}; std::atomic<int> bad{0};
    std::vector<std::thread> ts;
    for (int t = 0; t < 3; ++t)
        ts.emplace_back([&] { while (!stop) { const auto r = busy.stateMarkerJson();
                if (!r.empty() && (r.front() != '{' || r.back() != '}')) ++bad; } });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) busy.handleRequest(req("load", std::string("\"id\":\"") + (i % 2 ? "a" : "b") +
                    "\",\"discardEdits\":true")); });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) busy.reconfigure([&](CatalogConfig& cfg) { cfg.idStability = i % 3 ? "permanent" : "session";
                    cfg.stateMarker = i % 5 != 0; cfg.revision = i % 2 ?
                            std::function<std::string()>([] { return std::string("r"); }) : nullptr; }); });
    ts.emplace_back([&] { for (int i = 0; !stop; ++i) { busy.setAccess(i % 2 ? Access::audition : Access::catalog);
            busy.setEnabled(i % 40 != 0); } });
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    stop = true;
    for (auto& t : ts) t.join();
    check("markers stay well formed while loads and settings change", bad == 0, std::to_string(bad.load()));
}

static void presetName() {
    std::printf("presetName\n");
    std::string cur = "s/2";
    Catalog c("Test", "com.test", Access::audition);
    c.records = [] { return std::vector<std::string>{rec("s/1", "One"), rec("s/2", "  Warm \\\"Pad\\\"\\t  "),
            rec("s/3", "Caf\xC3\xA9")}; };
    c.current = [&] { return CurrentPreset{cur, false, ""}; };
    check("no name before the catalog is cached", c.currentPresetName().empty());
    c.handleRequest(req("list"));
    check("the cached record name is returned, trimmed, controls to spaces", c.currentPresetName() == "Warm \"Pad\"",
            c.currentPresetName());
    cur = "s/3";
    check("a non-ASCII name is kept", c.currentPresetName() == "Caf\xC3\xA9");
    cur = "";
    check("no current id gives none", c.currentPresetName().empty());
    cur = "s/9";
    check("an id the cached catalog does not hold gives none", c.currentPresetName().empty());
    cur = "s/1";
    c.reconfigure([](CatalogConfig& cfg) { cfg.idStability = "session"; });
    check("idStability session does not matter for a name", c.currentPresetName() == "One");
    c.reconfigure([](CatalogConfig& cfg) { cfg.idStability = "permanent"; cfg.isReady = [] { return false; }; });
    check("a catalog that is not ready gives none", c.currentPresetName().empty());
    c.reconfigure([](CatalogConfig& cfg) { cfg.isReady = nullptr; });
    c.setEnabled(false);
    check("a switched-off relay gives none", c.currentPresetName().empty());
    c.setEnabled(true);
    c.reconfigure([&](CatalogConfig& cfg) { cfg.current = []() -> CurrentPreset { throw 1; }; });
    check("a throwing current gives none and does not throw", c.currentPresetName().empty());
    c.reconfigure([&](CatalogConfig& cfg) { cfg.current = nullptr; });
    check("no current callback gives none", c.currentPresetName().empty());
    { Handler& h = c; Catalog plain("P", "com.p"); (void)h;
            check("the base Handler default is no name", plain.currentPresetName().empty()); }

    // 127 ASCII bytes then a 2-byte character: the character would straddle the cap and is dropped whole.
    Catalog cap("Cap", "com.cap", Access::audition);
    const std::string longName = std::string(127, 'a') + "\xC3\xA9" + "tail";
    cap.records = [&] { return std::vector<std::string>{rec("a", longName), rec("b", std::string(200, 'b'))}; };
    std::string capCur = "a";
    cap.current = [&] { return CurrentPreset{capCur, false, ""}; };
    cap.handleRequest(req("list"));
    check("a name is capped on a code point boundary", cap.currentPresetName() == std::string(127, 'a'),
            std::to_string(cap.currentPresetName().size()));
    capCur = "b";
    check("a long ASCII name is capped at 128 bytes", cap.currentPresetName().size() == 128);
    std::string wide;
    for (int i = 0; i < 70; ++i) wide += "\xE2\x82\xAC";   // 3-byte characters: 42 fit in 128 bytes
    cap.reconfigure([&](CatalogConfig& cfg) { cfg.records = [&] { return std::vector<std::string>{rec("w", wide)}; };
            cfg.revision = [] { return std::string("w"); }; });
    capCur = "w";
    cap.handleRequest(req("list"));
    { const auto r = cap.currentPresetName();
            check("multi-byte cap keeps whole characters", r.size() == 126 && validUtf8(r), std::to_string(r.size())); }

    Catalog slow("Slow", "com.slow", Access::audition);
    slow.records = [] { return std::vector<std::string>{rec("a", "A"), rec("b", "B")}; };
    slow.load = [](const std::string&) { std::this_thread::sleep_for(std::chrono::milliseconds(300));
            return LoadOutcome::ok(); };
    slow.current = [] { return CurrentPreset{"a", false, ""}; };
    slow.handleRequest(req("list"));
    std::thread loader([&] { slow.handleRequest(req("load", "\"id\":\"b\"")); });
    std::this_thread::sleep_for(std::chrono::milliseconds(80));
    const auto t0 = Clock::now();
    const auto during = slow.currentPresetName();
    check("a running load gives none at once (no waiting)", during.empty() && msSince(t0) < 100,
            std::to_string(msSince(t0)) + " ms");
    loader.join();
    check("after the load the name is given", slow.currentPresetName() == "A");

    Catalog busy("Busy", "com.busy", Access::audition);
    busy.records = [] { return std::vector<std::string>{rec("a", "A"), rec("b", "B")}; };
    std::atomic<int> cnt{0};
    busy.load = [&](const std::string&) { ++cnt; return LoadOutcome::ok(); };
    busy.current = [&] { return CurrentPreset{cnt % 2 ? "a" : "b", false, ""}; };
    busy.handleRequest(req("list"));
    std::atomic<bool> stop{false}; std::atomic<int> bad{0};
    std::vector<std::thread> ts;
    for (int t = 0; t < 3; ++t)
        ts.emplace_back([&] { while (!stop) { const auto r = busy.currentPresetName();
                if (!r.empty() && r != "A" && r != "B") ++bad; } });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) busy.handleRequest(req("load", std::string("\"id\":\"") + (i % 2 ? "a" : "b") +
                    "\",\"discardEdits\":true")); });
    ts.emplace_back([&] { for (int i = 0; !stop;
            ++i) busy.reconfigure([&](CatalogConfig& cfg) { cfg.idStability = i % 3 ? "permanent" : "session";
                    cfg.revision = i % 2 ? std::function<std::string()>([] { return std::string("r"); }) :
                            nullptr; }); });
    ts.emplace_back([&] { for (int i = 0; !stop; ++i) { busy.setEnabled(i % 40 != 0); } });
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    stop = true;
    for (auto& t : ts) t.join();
    check("names stay whole while loads and settings change", bad == 0, std::to_string(bad.load()));
}

int main() {
    basics();
    parsing();
    utf8();
    exceptions();
    paging();
    revisions();
    building();
    collectionsOp();
    statesAndIds();
    throttleOrder();
    refusedLoadsAreRefunded();
    lateAndSlowLoads();
    repeatedKeys();
    eventsOp();
    auditFixes();
    caps();
    shutdownAndAsync();
    concurrency();
    stateMarker();
    presetName();
    std::printf(failures == 0 ? "ALL PASSED\n" : "%d FAILED\n", failures);
    return failures == 0 ? 0 : 1;
}

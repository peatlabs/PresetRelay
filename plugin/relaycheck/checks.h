// SPDX-License-Identifier: Apache-2.0
// PresetRelay conformance checks (spec appendix A, plugin/guide/IMPLEMENTING.md section 9), independent of the plugin
// format. A transport supplies one function, request JSON in and reply JSON out; runChecks returns the number of
// failures.
#pragma once
#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "PresetRelayCatalog.h"

namespace relaycheck {
using Call = std::function<std::string(const std::string&)>;
namespace mini = presetrelay::mini;

// One read of an Audio Unit's saved state. `json` is the value of the key "PresetRelay" as compact JSON; a value that
// JSON cannot hold (data, a date) is given as the string "<not JSON>".
struct StateRead {
    bool available = false;   // the state could be read
    bool present = false;     // the key "PresetRelay" is there
    std::string json;
    std::string why;          // why it could not be read
    // The ordinary current-preset name (spec E.5): the state dictionary's "name" and AUAudioUnit.currentPreset.
    bool hasStateName = false, hasPresetName = false;
    std::string stateName, presetName;
};

struct Options {
    bool load = true;        // exercise load/current; replaces the preset of the instance the checker opened
    bool throttle = true;    // exhaust the load allowance at the very end
    int maxListed = 100000;  // stop paging after this many records
    int waitSeconds = 60;    // how long to wait for a plugin that reports building:true
    std::string logPath;     // every request and reply is appended here as JSON lines (tools/vectors.py validate-log)
    // Audio Unit only: reads the state dictionary (AUAudioUnit.fullState) and reports the top-level key "PresetRelay".
    // Empty for formats whose state is an opaque stream (spec E.4 defines no carrier for them).
    std::function<StateRead()> readState;
};

struct Report {
    int passed = 0, failed = 0, skipped = 0;
    void ok(const std::string& name, const std::string& detail = "") {
        ++passed;
        std::printf("  PASS  %s %s\n", name.c_str(), detail.c_str());
    }
    void fail(const std::string& name, const std::string& detail = "") {
        ++failed;
        std::printf("  FAIL  %s %s\n", name.c_str(), detail.c_str());
    }
    // A finding for a SHOULD: printed, never counted as a failure.
    void note(const std::string& name, const std::string& detail = "") {
        std::printf("  note  %s %s\n", name.c_str(), detail.c_str());
    }
    void skip(const std::string& name, const std::string& why) {
        ++skipped;
        std::printf("  skip  %s (%s)\n", name.c_str(), why.c_str());
    }
    void check(const std::string& name, bool ok, const std::string& detail = "") {
        if (ok) this->ok(name, detail); else fail(name, detail);
    }
};

// Top-level elements of a JSON array, as raw text.
inline std::vector<std::string> elements(const std::string& rawArray) {
    std::vector<std::string> out;
    for (std::size_t i = 1; i < rawArray.size();) {
        i = mini::skipWs(rawArray, i);
        if (i >= rawArray.size() || rawArray[i] == ']') break;
        if (rawArray[i] == ',') { ++i; continue; }
        const auto e = mini::valueEnd(rawArray, i);
        if (e == std::string::npos || e <= i) break;
        out.push_back(rawArray.substr(i, e - i));
        i = e;
    }
    return out;
}

// Top-level members of a JSON object as (key, raw value); keys are not unescaped.
inline std::vector<std::pair<std::string, std::string>> members(const std::string& obj) {
    std::vector<std::pair<std::string, std::string>> out;
    std::size_t i = mini::skipWs(obj, 0);
    if (i >= obj.size() || obj[i] != '{') return out;
    ++i;
    while (i < obj.size()) {
        i = mini::skipWs(obj, i);
        if (i >= obj.size() || obj[i] == '}') break;
        if (obj[i] == ',') { ++i; continue; }
        if (obj[i] != '"') break;
        const auto ke = mini::valueEnd(obj, i);
        if (ke == std::string::npos || ke < i + 2) break;
        const std::string key = obj.substr(i + 1, ke - i - 2);
        i = mini::skipWs(obj, ke);
        if (i >= obj.size() || obj[i] != ':') break;
        i = mini::skipWs(obj, i + 1);
        const auto ve = mini::valueEnd(obj, i);
        if (ve == std::string::npos || ve <= i) break;
        out.emplace_back(key, obj.substr(i, ve - i));
        i = ve;
    }
    return out;
}

inline std::string str(const std::string& obj, const char* key) {
    std::string v;
    mini::getString(obj, key, v);
    return v;
}
inline bool isOk(const std::string& reply) {
    bool b = false;
    return mini::getBool(reply, "ok", b) && b;
}
inline std::string errCode(const std::string& reply) {
    std::string e;
    return mini::find(reply, "error", e) ? str(e, "code") : std::string();
}
inline std::string short_(const std::string& s, std::size_t n = 110) {
    return s.size() <= n ? s : s.substr(0, n) + "...";
}
inline std::string quote(const std::string& s) { return "\"" + presetrelay::jsonEscape(s) + "\""; }

inline bool isInteger(const std::string& raw) {
    std::size_t i = (!raw.empty() && raw[0] == '-') ? 1 : 0;
    if (i >= raw.size()) return false;
    for (; i < raw.size(); ++i) if (!std::isdigit(static_cast<unsigned char>(raw[i]))) return false;
    return true;
}

// RFC 4648 section 4: standard alphabet, '=' padding to a multiple of four, no line breaks.
inline bool isBase64(const std::string& s) {
    if (s.empty() || s.size() % 4 != 0) return false;
    std::size_t pad = 0;
    while (pad < 2 && pad < s.size() && s[s.size() - 1 - pad] == '=') ++pad;
    for (std::size_t i = 0; i + pad < s.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(s[i]);
        if (!(std::isalnum(c) || c == '+' || c == '/')) return false;
    }
    return true;
}

// A path that is absolute on the user's machine can carry the account name.
inline bool isAbsolutePath(const std::string& v) {
    if (v.empty()) return false;
    if (v[0] == '/' || v.rfind("~/", 0) == 0 || v.rfind("file:", 0) == 0) return true;
    return v.size() >= 3 && std::isalpha(static_cast<unsigned char>(v[0])) && v[1] == ':' &&
           (v[2] == '\\' || v[2] == '/');
}
// An absolute path written inside free text (description, notes, tags, fields, error messages): a known folder root, a
// Windows drive or UNC path, or a file: URL, at the start of a string or after a space, bracket or equals sign.
// The text is raw JSON, so a UNC path shows as four backslashes and a drive path as `C:\\`.
inline std::string pathInText(const std::string& raw) {
    static const char* const roots[] =
            {"/Users/", "/Volumes/", "/home/", "/private/", "/var/", "/Library/", "~/", "file:", "\\\\\\\\"};
    for (const char* root : roots) {
        const std::string r = root;
        for (std::size_t at = raw.find(r); at != std::string::npos; at = raw.find(r, at + 1)) {
            const char before = at == 0 ? '"' : raw[at - 1];
            if (before == '"' || before == ' ' || before == '(' || before == '=' || before == '[')
                return raw.substr(at, 40);
        }
    }
    for (std::size_t at = raw.find(":\\\\"); at != std::string::npos; at = raw.find(":\\\\", at + 1))
        if (at >= 1 && std::isalpha(static_cast<unsigned char>(raw[at - 1])) &&
                (at == 1 || raw[at - 2] == '"' || raw[at - 2] == ' ')) return raw.substr(at - 1, 40);
    return std::string();
}
// The first absolute path found in a record, in its documented path fields or in its text, or "".
inline std::string absolutePathIn(const std::string& rec) {
    if (const std::string t = pathInText(rec); !t.empty()) return t;
    std::string loc, prev, st, req;
    if (mini::find(rec, "location", loc) && isAbsolutePath(str(loc, "uri"))) return str(loc, "uri");
    if (mini::find(rec, "preview", prev) && isAbsolutePath(str(prev, "audio"))) return str(prev, "audio");
    if (mini::find(rec, "state", st) && mini::find(st, "requires", req))
        for (auto& e : elements(req))
            if (str(e, "kind") == "file" && isAbsolutePath(str(e, "name"))) return str(e, "name");
    return std::string();
}

// Errors that mean "this preset cannot be exported or referenced here".
inline bool isRefusal(const std::string& code) {
    for (const char* c : {"denied", "not_entitled", "not_available", "needs_authorization", "busy", "rate_limited",
                          "unsaved"})
        if (code == c) return true;
    return false;
}

class Checker {
public:
    Checker(const Call& raw, const Options& opt) : raw_(raw), opt_(opt) {
        if (!opt.logPath.empty()) log_ = std::fopen(opt.logPath.c_str(), "w");
    }
    ~Checker() { if (log_) std::fclose(log_); }
    Checker(const Checker&) = delete;
    Checker& operator=(const Checker&) = delete;

    int run() {
        const Start start = checkHello();
        if (start == Start::NotRelay) { std::printf("not a PresetRelay plugin; stopping\n"); return 1; }
        if (start == Start::Building) {
            r_.skip("catalog checks", "the plugin still reports building:true; run again in a moment");
            return finish();
        }
        checkList();
        checkGet();
        checkCollections();
        checkRobustness();
        checkEvents();
        checkLoad();
        checkStateMarker();
        checkPresetName();
        checkEntitled();
        checkParams();
        checkRecordShapes();
        checkExportState();
        checkReferenceState();
        checkProtection();
        checkThrottle();
        return finish();
    }

private:
    enum class Start { NotRelay, Building, Ready };
    static constexpr const char* kUnknownId = "no/such/id/zzz";

    Call raw_;
    Options opt_;
    Report r_;
    FILE* log_ = nullptr;
    double slowest_ = 0;
    std::string slowestOp_;

    std::string hello_, revision_, buildingRevision_, helloAuth_, protectBad_, cursorEv_, eventBad_;
    std::set<std::string> ops_;
    std::map<std::string, std::string> packs_;   // pack id -> raw pack object
    long long pageMax_ = 500, timeoutMs_ = 30000, loadsPerMinute_ = 0;
    int level_ = 0;
    bool authNeeded_ = false;
    std::vector<std::string> ids_;
    struct Guarded { std::string id, pack; bool unavailable; };
    std::vector<Guarded> guarded_;               // restricted, private or unavailable records (at most kMaxGuarded)
    static constexpr std::size_t kMaxGuarded = 2000;
    std::map<std::string, std::string> kept_;    // every 16th listed record plus the last, to compare with `get`

    std::string call(const std::string& req) {
        const auto t = std::chrono::steady_clock::now();
        const std::string reply = raw_(req);
        const double ms =
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t).count();
        if (log_) {
            const std::string line = "{\"request\":" + quote(req) + ",\"reply\":" + quote(reply) + "}\n";
            std::fwrite(line.data(), 1, line.size(), log_);
            std::fflush(log_);
        }
        if (ms > slowest_) { slowest_ = ms; slowestOp_ = str(req, "op"); }
        return reply;
    }
    std::string withId(const char* op, const std::string& id) {
        return std::string("{\"op\":\"") + op + "\",\"id\":" + quote(id) + "}";
    }
    // A request every op can parse; the ids are unknown so nothing is loaded or exported.
    std::string probe(const std::string& op) {
        return "{\"op\":" + quote(op) + ",\"id\":" + quote(kUnknownId) + ",\"ids\":[" + quote(kUnknownId) + "]}";
    }
    std::vector<std::string> sample(std::size_t n) const {
        std::vector<std::string> out;
        const std::size_t step = std::max<std::size_t>(1, ids_.size() / std::max<std::size_t>(1, n));
        for (std::size_t i = 0; i < ids_.size() && out.size() < n; i += step) out.push_back(ids_[i]);
        return out;
    }
    bool has(const char* op) const { return ops_.count(op) > 0; }
    std::string currentId() { return str(call("{\"op\":\"current\"}"), "id"); }

    int finish() {
        r_.check("every event carries the fields its type requires", eventBad_.empty(), eventBad_);
        std::printf("\nslowest call: %s, %.0f ms (limits.timeoutMs %lld)\n", slowestOp_.c_str(), slowest_, timeoutMs_);
        std::printf("%d passed, %d failed, %d skipped\n", r_.passed, r_.failed, r_.skipped);
        return r_.failed;
    }

    // rights and policy statements (spec 3.4, 7): only a clear contradiction fails
    void protectionOf(const std::string& where, const std::string& obj) {
        std::string ro, po;
        static const std::set<std::string> three = {"allow", "ask", "deny"}, two = {"allow", "deny"};
        auto flag = [&](const std::string& msg) { if (protectBad_.empty()) protectBad_ = where + ": " + msg; };
        if (mini::find(obj, "policy", po)) {
            for (const char* k : {"analysis", "ai", "share", "render"}) {
                const std::string v = str(po, k);
                if (!v.empty() && !three.count(v)) flag(std::string("policy.") + k + " is \"" + v + "\"");
            }
            for (const char* k : {"training", "capture"}) {
                const std::string v = str(po, k);
                if (!v.empty() && !two.count(v)) flag(std::string("policy.") + k + " is \"" + v + "\"");
            }
        }
        if (mini::find(obj, "rights", ro)) {
            const std::string acquire = str(ro, "acquire");
            if (!acquire.empty() && acquire.rfind("https://", 0) != 0) flag("rights.acquire is not an https link");
        }
    }

    void parseHello() {
        revision_ = str(hello_, "revision");
        const std::string access = str(hello_, "access");
        level_ = access == "catalog" ? 1 : access == "audition" ? 2 : access == "insight" ? 3 : access == "open" ? 4 :
                0;
        ops_.clear();
        std::string opsRaw;
        if (mini::find(hello_, "ops", opsRaw))
            for (auto& e : elements(opsRaw)) { std::string s; if (mini::asString(e, s)) ops_.insert(s); }
        std::string limits;
        if (mini::find(hello_, "limits", limits)) {
            mini::getInt(limits, "pageMax", pageMax_);
            mini::getInt(limits, "timeoutMs", timeoutMs_);
            mini::getInt(limits, "loadsPerMinute", loadsPerMinute_);
        }
    }
    bool building() const { bool b = false; return mini::getBool(hello_, "building", b) && b; }

    // While building, every op except hello and events answers busy.
    void checkBusyWhileBuilding() {
        std::printf("building\n");
        buildingRevision_ = revision_;
        std::string notBusy;
        for (const char* op : {"list", "get", "collections", "collection", "current", "entitled", "load",
                               "exportState", "referenceState", "params"}) {
            if (!has(op)) continue;
            const std::string code = errCode(call(probe(op)));
            if (code != "busy" && notBusy.empty())
                notBusy = std::string(op) + " answered " + (code.empty() ? "ok" : code);
        }
        r_.check("while building, every listed op except hello and events answers busy", notBusy.empty(), notBusy);
        if (has("events")) r_.check("events answers while building", errCode(call("{\"op\":\"events\"}")) != "busy");
    }

    Start checkHello() {
        std::printf("hello\n");
        hello_ = call("{\"op\":\"hello\",\"v\":1,\"host\":{\"name\":\"relaycheck\"}}");
        parseHello();
        if (building()) checkBusyWhileBuilding();
        for (int waited = 0; waited < opt_.waitSeconds && building(); ++waited) {
            if (waited == 0) std::printf("  (still building its catalog; waiting up to %d s)\n", opt_.waitSeconds);
            std::this_thread::sleep_for(std::chrono::seconds(1));
            hello_ = call("{\"op\":\"hello\",\"v\":1}");
            parseHello();
        }
        long long relay = 0;
        const bool isRelay = mini::getInt(hello_, "relay", relay) && relay == 1;
        r_.check("hello returns a dictionary with an integer relay", isRelay, short_(hello_));
        if (!isRelay) return Start::NotRelay;
        r_.check("hello says ok:true", isOk(hello_));
        r_.check("hello names an access level", level_ > 0, "(" + str(hello_, "access") + ")");
        std::string plugin;
        r_.check("hello describes the plugin (name, id)",
                 mini::find(hello_, "plugin", plugin) && !str(plugin, "name").empty() && !str(plugin, "id").empty());
        std::string ap;
        if (mini::find(plugin, "accessibilityProfile", ap))
            r_.check("plugin.accessibilityProfile, when given, is the integer 1", ap == "1", ap);
        r_.check("hello lists the operations it answers (at least hello, list, get)",
                 has("hello") && has("list") && has("get"));
        r_.check("hello gives a revision", !revision_.empty());
        r_.check("limits.timeoutMs (30000 when absent) is at most 60000", timeoutMs_ >= 1 && timeoutMs_ <= 60000,
                 "(" + std::to_string(timeoutMs_) + ")");
        r_.check("limits.pageMax is at least 1", pageMax_ >= 1, "(" + std::to_string(pageMax_) + ")");
        const std::string stability = str(hello_, "idStability");
        r_.check("idStability, if declared, is permanent, per-install or session",
                 stability.empty() || stability == "permanent" || stability == "per-install" || stability == "session",
                 "(" + stability + ")");
        r_.check("hello ignores a higher request version v", isOk(call("{\"op\":\"hello\",\"v\":99}")));
        r_.check("hello works without v", isOk(call("{\"op\":\"hello\"}")));
        checkHelloAuthorizationAndPacks();
        if (!buildingRevision_.empty() && !building())
            r_.check("the revision changed once the catalog was built", revision_ != buildingRevision_);
        return building() ? Start::Building : Start::Ready;
    }

    void checkHelloAuthorizationAndPacks() {
        protectionOf("hello", hello_);
        std::string ao;
        if (mini::find(hello_, "authorization", ao)) {
            helloAuth_ = str(ao, "state");
            r_.check("hello.authorization has a state of ok, needed or limited (spec 6.9)",
                     helloAuth_ == "ok" || helloAuth_ == "needed" || helloAuth_ == "limited", "(" + helloAuth_ + ")");
        }
        std::string packsRaw;
        if (!mini::find(hello_, "packs", packsRaw)) return;
        std::string badPack;
        for (auto& pk : elements(packsRaw)) {
            const std::string pid = str(pk, "id");
            const bool idBad = pid.empty() || pid.size() > 512 || pid.find('\0') != std::string::npos;
            if ((idBad || !packs_.emplace(pid, pk).second) && badPack.empty())
                badPack = "an id is empty, over 512 bytes, holds a NUL, or repeats";
            protectionOf("pack " + pid, pk);
        }
        r_.check("hello.packs entries have unique ids of 1 to 512 bytes", badPack.empty(), badPack);
    }

    void checkList() {
        std::printf("list\n");
        std::set<std::string> unique, seenCursors;
        std::string cursor, bad, leaked, firstRevision, lastId, lastRec;
        int pages = 0;
        bool recordsOk = true, pagesOk = true, revisionOk = true, stable = true;
        while (static_cast<int>(ids_.size()) < opt_.maxListed) {
            const std::string rq = "{\"op\":\"list\",\"limit\":" + std::to_string(pageMax_) +
                                   (cursor.empty() ? "" : ",\"cursor\":" + quote(cursor)) + "}";
            const std::string rep = call(rq);
            if (!isOk(rep)) { if (pages == 0) r_.fail("list returns ok:true", short_(rep)); break; }
            std::string arr;
            if (!mini::find(rep, "presets", arr)) { r_.fail("list reply has a presets array", short_(rep)); break; }
            const std::string rev = str(rep, "revision");
            if (pages == 0) firstRevision = rev;
            if (rev.empty() || rev != revision_) revisionOk = false;
            if (rev != firstRevision) stable = false;
            const auto recs = elements(arr);
            if (static_cast<long long>(recs.size()) > pageMax_) pagesOk = false;
            for (auto& rec : recs) {
                const std::string id = str(rec, "id"), nm = str(rec, "name");
                protectionOf("record " + id, rec);
                const std::string leak = absolutePathIn(rec);
                if (!leak.empty() && leaked.empty()) leaked = "a listed record carries the path " + short_(leak, 40);
                if (id.empty() || id.size() > 512 || id.find('\0') != std::string::npos || nm.empty()) {
                    recordsOk = false;
                    if (bad.empty()) bad = short_(rec, 80);
                } else if (!unique.insert(id).second) {
                    recordsOk = false;
                    if (bad.empty()) bad = "duplicate id " + id;
                } else {
                    if (ids_.size() % 16 == 0) kept_[id] = rec;
                    noteGuarded(id, rec);
                    lastId = id;
                    lastRec = rec;
                    ids_.push_back(id);
                }
            }
            ++pages;
            cursor = str(rep, "next");
            if (cursor.empty()) break;
            if (!seenCursors.insert(cursor).second || pages > 100000) {
                pagesOk = false;
                r_.fail("list paging ends (a cursor was repeated)", "(" + short_(cursor, 40) + ")");
                break;
            }
        }
        if (!lastId.empty()) kept_[lastId] = lastRec;
        r_.check("list returns ok:true and a presets array", pages > 0);
        r_.check("every record has a unique id (1 to 512 bytes, no NUL) and a name", recordsOk, bad);
        r_.check("no page is larger than limits.pageMax", pagesOk);
        r_.check("every list reply carries a revision equal to hello's", revisionOk, "(" + revision_ + ")");
        r_.check("the revision does not change between pages", stable);
        r_.check("rights and policy statements are well formed and do not contradict each other (spec 3.4, 7)",
                 protectBad_.empty(), protectBad_);
        r_.check("no record carries an absolute path (it can contain the user's account name)", leaked.empty(),
                 leaked);
        std::string counts;
        long long counted = -1;
        if (mini::find(hello_, "counts", counts) && mini::getInt(counts, "presets", counted))
            r_.check("counts.presets equals the number of records listed over all pages",
                     counted == static_cast<long long>(ids_.size()),
                     "(" + std::to_string(counted) + " vs " + std::to_string(ids_.size()) + ")");
        std::printf("      %zu records in %d page(s)\n", ids_.size(), pages);
        checkListArguments();
    }

    // limit, fields and cursor handling
    void checkListArguments() {
        for (const char* limit : {"0", "-5", "1.5", "\"3\"", "null"})
            r_.check(std::string("list with limit ") + limit + " is bad_request",
                     errCode(call(std::string("{\"op\":\"list\",\"limit\":") + limit + "}")) == "bad_request");
        auto size = [&](const std::string& rep) {
            std::string arr;
            return mini::find(rep, "presets", arr) ? static_cast<long long>(elements(arr).size()) : -1LL;
        };
        const std::string big = call("{\"op\":\"list\",\"limit\":" + std::to_string(pageMax_ * 10 + 7) + "}");
        r_.check("a limit above pageMax is clamped", isOk(big) && size(big) <= pageMax_, short_(big, 70));
        const std::string none = call("{\"op\":\"list\"}");
        r_.check("list without a limit returns at most pageMax records", isOk(none) && size(none) <= pageMax_);
        const std::string fields = call("{\"op\":\"list\",\"limit\":20,\"fields\":[\"tags\"]}");
        std::string arr;
        bool keep = isOk(fields) && mini::find(fields, "presets", arr);
        if (keep) for (auto& rec : elements(arr)) if (str(rec, "id").empty() || str(rec, "name").empty()) keep = false;
        r_.check("list with fields keeps id and name in every record", keep, short_(fields, 70));
        for (const char* c : {"%%%garbage%%%", "0:garbage", "999999999:0"}) {
            const std::string rep = call(std::string("{\"op\":\"list\",\"limit\":2,\"cursor\":\"") + c + "\"}");
            r_.check(std::string("a cursor the plugin did not issue (") + c + ") is bad_request",
                     errCode(rep) == "bad_request", short_(rep, 70));
        }
    }

    // A scalar key present in both the list record and the get record must be equal.
    static std::string differingKey(const std::string& listRec, const std::string& getRec) {
        std::map<std::string, std::string> g;
        for (auto& m : members(getRec)) g[m.first] = m.second;
        for (auto& m : members(listRec)) {
            const auto it = g.find(m.first);
            const bool scalar = !m.second.empty() && m.second[0] != '{' && m.second[0] != '[';
            if (scalar && it != g.end() && it->second != m.second) return m.first;
        }
        return std::string();
    }

    void checkGet() {
        std::printf("get\n");
        if (ids_.empty()) {
            r_.skip("get/load checks", "the catalog is empty");
        } else {
            bool getOk = true, same = true;
            std::string getBad, sameBad, leaked;
            for (std::size_t i : {std::size_t(0), ids_.size() / 2, ids_.size() - 1}) {
                const std::string rep = call(withId("get", ids_[i]));
                std::string rec;
                if (!isOk(rep) || !mini::find(rep, "preset", rec) || str(rec, "id") != ids_[i]) {
                    getOk = false;
                    getBad = short_(rep);
                    continue;
                }
                const std::string leak = absolutePathIn(rec);
                if (!leak.empty() && leaked.empty()) leaked = "a get reply carries the path " + short_(leak, 40);
                const auto k = kept_.find(ids_[i]);
                if (k == kept_.end()) continue;
                if (str(k->second, "name") != str(rec, "name")) { same = false; sameBad = "name of " + ids_[i]; }
                const std::string key = differingKey(k->second, rec);
                if (!key.empty()) { same = false; sameBad = "key " + key + " of " + ids_[i]; }
            }
            r_.check("get returns the same id for first, middle and last record", getOk, getBad);
            r_.check("a scalar key present in both the list and the get record is equal", same, sameBad);
            r_.check("no get reply carries an absolute path", leaked.empty(), leaked);
        }
        r_.check("get of an unknown id is not_found", errCode(call(withId("get", kUnknownId))) == "not_found");
        r_.check("get without an id is bad_request", errCode(call("{\"op\":\"get\"}")) == "bad_request");
        r_.check("an id with a NUL is bad_request",
                 errCode(call("{\"op\":\"get\",\"id\":\"a\\u0000b\"}")) == "bad_request");
        r_.check("an id of 513 bytes is bad_request",
                 errCode(call(withId("get", std::string(513, 'x')))) == "bad_request");
        std::string twoByte;
        for (int i = 0; i < 257; ++i) twoByte += "\xC3\xA9";
        r_.check("the id limit counts bytes: 257 two-byte characters (514 bytes) is bad_request",
                 errCode(call(withId("get", twoByte))) == "bad_request");
        twoByte.resize(512);
        r_.check("an id of exactly 512 bytes is accepted (not_found)",
                 errCode(call(withId("get", twoByte))) == "not_found");
    }

    void checkCollections() {
        if (!has("collections")) {
            r_.check("a plugin without collections answers unsupported to collections and collection",
                     errCode(call("{\"op\":\"collections\"}")) == "unsupported" &&
                         errCode(call("{\"op\":\"collection\",\"id\":\"x\"}")) == "unsupported");
            return;
        }
        std::printf("collections\n");
        std::set<std::string> seen, unique;
        std::string cursor, firstId, bad;
        bool idsOk = true, noPresetIds = true;
        for (int page = 0; page < 1000; ++page) {
            const std::string rep =
                call("{\"op\":\"collections\"" + (cursor.empty() ? "" : ",\"cursor\":" + quote(cursor)) + "}");
            std::string arr;
            if (!isOk(rep) || !mini::find(rep, "collections", arr)) {
                r_.fail("collections returns ok:true and a collections array", short_(rep));
                return;
            }
            for (auto& c : elements(arr)) {
                const std::string id = str(c, "id");
                std::string tmp;
                const bool idBad = id.empty() || id.size() > 512 || id.find('\0') != std::string::npos;
                if ((idBad || str(c, "name").empty() || !unique.insert(id).second) && bad.empty()) {
                    idsOk = false;
                    bad = short_(c, 80);
                }
                if (mini::find(c, "presetIds", tmp)) noPresetIds = false;
                if (firstId.empty()) firstId = id;
            }
            cursor = str(rep, "next");
            if (cursor.empty()) break;
            if (!seen.insert(cursor).second) { idsOk = false; bad = "repeated cursor"; break; }
        }
        r_.check("collections returns unique ids (1 to 512 bytes) and names", idsOk, bad);
        r_.check("collections replies strip presetIds", noPresetIds);
        if (!has("collection") || firstId.empty()) return;
        std::set<std::string> seenCursors;
        std::string cur, why;
        bool shape = true;
        for (int page = 0; page < 1000; ++page) {
            const std::string rep = call("{\"op\":\"collection\",\"id\":" + quote(firstId) +
                                         (cur.empty() ? "" : ",\"cursor\":" + quote(cur)) + "}");
            std::string col, pids, nested;
            if (!isOk(rep) || !mini::find(rep, "collection", col)) { shape = false; why = short_(rep, 70); break; }
            if (str(col, "id") != firstId || mini::find(col, "next", nested)) {
                shape = false;
                why = "id wrong or next inside the collection";
            }
            if (!mini::find(col, "presetIds", pids)) { shape = false; why = "no presetIds"; break; }
            if (static_cast<long long>(elements(pids).size()) > pageMax_) { shape = false; why = "page above pageMax"; }
            cur = str(rep, "next");
            if (cur.empty() || !seenCursors.insert(cur).second) break;
        }
        r_.check("collection returns {collection:{id, presetIds:[page]}, next?} with next at the top level", shape,
                why);
        r_.check("collection of an unknown id is not_found",
                 errCode(call(withId("collection", kUnknownId))) == "not_found");
        r_.check("collection without an id is bad_request", errCode(call("{\"op\":\"collection\"}")) == "bad_request");
    }

    void checkRobustness() {
        std::printf("robustness\n");
        r_.check("a request without an op is bad_request", errCode(call("{}")) == "bad_request");
        r_.check("an unknown op is unsupported", errCode(call("{\"op\":\"zzz-not-an-op\"}")) == "unsupported");
        r_.check("a vendor op the plugin does not know is unsupported",
                 errCode(call("{\"op\":\"vendor.relaycheck.zzz\"}")) == "unsupported");
        const std::string big = call(withId("get", std::string(70 * 1024, 'x')));
        r_.check("a request over 64 KiB (70 KiB sent) is bad_request", errCode(big) == "bad_request", short_(big, 70));
        const std::string bad = call("{\"op\":\"get\",\"id\":");
        r_.check("malformed JSON is refused with an error", !isOk(bad) && !bad.empty(), short_(bad, 70));
        for (const char* op : {"collections", "collection", "exportState", "referenceState", "params", "load",
                               "current", "entitled", "events"}) {
            const std::string code = errCode(call(probe(op)));
            if (has(op))
                r_.check(std::string("an op that hello lists (") + op + ") is answered, not unsupported",
                         code != "unsupported");
            else
                r_.check(std::string("an op that hello does not list (") + op + ") is unsupported",
                         code == "unsupported");
        }
    }

    // Every event must carry the fields of its type; problems are reported at the end.
    void noteEvents(const std::string& rep) {
        std::string arr;
        if (!mini::find(rep, "events", arr)) return;
        for (auto& e : elements(arr)) {
            const std::string type = str(e, "type");
            std::string tmp;
            auto need = [&](const char* key) {
                if (!mini::find(e, key, tmp) && eventBad_.empty()) eventBad_ = type + " event without " + key;
            };
            if (type == "presetChanged" || type == "loaded") need("id");
            else if (type == "loadFailed") { need("id"); need("error"); }
            else if (type == "catalogChanged") need("revision");
            else if (type == "authorizationChanged") need("state");
        }
    }

    void checkEvents() {
        if (!has("events")) return;
        std::printf("events\n");
        const std::string e0 = call("{\"op\":\"events\"}");
        cursorEv_ = str(e0, "next");
        std::string arr;
        r_.check("events: the first call returns ok, no events and a next cursor",
                 isOk(e0) && !cursorEv_.empty() && mini::find(e0, "events", arr) && elements(arr).empty(),
                 short_(e0, 70));
        noteEvents(e0);
        const std::string e1 = call("{\"op\":\"events\",\"since\":" + quote(cursorEv_) + "}");
        r_.check("events: a later call with the cursor returns ok and a next cursor",
                 isOk(e1) && !str(e1, "next").empty());
        noteEvents(e1);
        const std::string lost = call("{\"op\":\"events\",\"since\":\"zz.garbage/%%\"}");
        bool gap = false;
        if (mini::find(lost, "events", arr))
            for (auto& e : elements(arr))
                if (str(e, "type") == "catalogChanged" && !str(e, "revision").empty()) gap = true;
        r_.check("events: a cursor the plugin cannot place yields catalogChanged and a current next",
                 isOk(lost) && gap && !str(lost, "next").empty(), short_(lost, 70));
        noteEvents(lost);
    }

    void settle(const std::string& id) {
        if (!has("events")) return;
        for (int i = 0; i < 100; ++i) {
            const std::string ev = call("{\"op\":\"events\",\"since\":" + quote(cursorEv_) + "}");
            noteEvents(ev);
            const std::string n = str(ev, "next");
            if (!n.empty()) cursorEv_ = n;
            if (ev.find("\"loaded\"") != std::string::npos && ev.find(id) != std::string::npos) return;
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }
    std::string doLoad(const std::string& id) {
        const std::string rep = call("{\"op\":\"load\",\"id\":" + quote(id) + ",\"discardEdits\":true}");
        bool pending = false;
        mini::getBool(rep, "pending", pending);
        if (pending) settle(id);
        return rep;
    }

    // spec 7.1: current.rights, when reported, is well formed and agrees with the loaded preset's own record
    void rightsCheck(const std::string& id) {
        auto levelOf = [&](const std::string& obj) {
            std::string ro;
            return mini::find(obj, "rights", ro) ? str(ro, "level") : std::string();
        };
        const std::string recA = call(withId("get", id)), curA = call("{\"op\":\"current\"}");
        std::string recObj;
        mini::find(recA, "preset", recObj);
        const std::string recLevel = levelOf(recObj), curLevel = levelOf(curA);
        static const std::set<std::string> levels = {"free", "restricted", "private"};
        if (!curLevel.empty())
            r_.check("current.rights is well formed and agrees with the loaded preset's record (spec 7.1)",
                     levels.count(curLevel) && (recLevel.empty() || recLevel == curLevel),
                     "(current: " + curLevel + ", record: " + (recLevel.empty() ? "none" : recLevel) + ")");
        else if (recLevel == "restricted" || recLevel == "private")
            r_.skip("current.rights for a restricted or private preset",
                    "recommended (spec 7.1): lets a host keep the preset's recipe away from outside services");
    }

    void checkLoad() {
        if (!has("load") || ids_.empty()) {
            if (level_ >= 2) r_.skip("load checks", "load is not advertised or the catalog is empty");
            return;
        }
        std::printf("load\n");
        if (!opt_.load) { r_.skip("load/current checks", "--no-load"); return; }
        const std::string a = ids_.front(), b = ids_.back();
        const std::string la = doLoad(a);
        const bool needsAuth = errCode(la) == "needs_authorization";
        if (needsAuth) {
            authNeeded_ = true;
            std::string eo;
            mini::find(la, "error", eo);
            const std::string why = str(eo, "reason");
            r_.check("needs_authorization carries only a known reason, if any (spec 6)",
                     why.empty() || why == "expired" || why == "not_activated" || why == "offline" ||
                         why == "revoked" || why == "other", "(" + why + ")");
            if (!helloAuth_.empty())
                r_.check("hello.authorization agrees with the load refusal (spec 6)", helloAuth_ == "needed",
                         "(hello says " + helloAuth_ + ")");
            r_.skip("load, current and throttle checks", "the plugin needs authorizing: sign in, then run again");
        } else {
            const std::string code = errCode(la);
            if (!isOk(la) && (code == "not_available" || code == "not_entitled"))
                r_.skip("load of the first id succeeds",
                        "the first preset is not available or not owned here (" + code + ")");
            else
                r_.check("load of the first id succeeds", isOk(la), short_(la));
            if (isOk(la) && helloAuth_ == "needed")
                r_.check("hello.authorization agrees with a load that worked (spec 6)", false, "(hello said needed)");
        }
        if (has("current") && !needsAuth) {
            r_.check("current reports the first id after it loaded", currentId() == a);
            rightsCheck(a);
            if (a != b) {
                const std::string lb = doLoad(b);
                r_.check("load of the last id succeeds", isOk(lb), short_(lb));
                r_.check("current changed to the last id (load took effect before it returned)", currentId() == b);
                rightsCheck(b);
                doLoad(a);
                r_.check("loading the first id again restores it", currentId() == a);
            }
            bool modified = false;
            const bool reports = mini::getBool(call("{\"op\":\"current\"}"), "modified", modified);
            if (reports) r_.ok("current has a modified flag");
            else r_.skip("current has a modified flag", "absent means modified:true to a host");
            if (errCode(call(withId("load", a))) == "unsaved")
                r_.check("unsaved is only answered by a plugin that reports modified", reports);
        } else {
            r_.skip("current checks", needsAuth ? "the plugin needs authorizing" : "current is not advertised");
        }
        r_.check("load of an unknown id is not_found", errCode(call(withId("load", kUnknownId))) == "not_found");
        r_.check("load without an id is bad_request", errCode(call("{\"op\":\"load\"}")) == "bad_request");
    }

    // Spec E.4. Optional: a plugin without the key is skipped, never failed. Every marker that is there must follow the
    // rules, and after a load the marker must name what `current` reports.
    static bool codePointsAtMost(const std::string& s, std::size_t n) {
        std::size_t c = 0;
        for (unsigned char b : s) if ((b & 0xC0) != 0x80) ++c;
        return c <= n;
    }
    // Why `json` is not a valid state marker, or "" when it is. Also fills `id`.
    std::string markerFault(const std::string& json, std::string& id) {
        id.clear();
        const std::size_t at = mini::skipWs(json, 0);
        if (at >= json.size() || json[at] != '{') return "the marker is not an object";
        if (json.size() >= 1024) return "the marker is " + std::to_string(json.size()) + " bytes (limit: under 1 KiB)";
        for (auto& kv : members(json))
            if (kv.first != "relay" && kv.first != "id" && kv.first != "modified" && kv.first != "revision")
                return "unknown key " + short_(kv.first, 40);
        std::string raw;
        if (!mini::find(json, "relay", raw) || raw != "1") return "relay is not 1";
        if (!mini::find(json, "id", raw)) return "id is missing";
        if (!mini::asString(raw, id) || id.empty() || id.size() > 512 || id.find('\0') != std::string::npos ||
            !presetrelay::validUtf8(id)) {
            id.clear();
            return "id is not 1 to 512 bytes of UTF-8 without NUL";
        }
        if (mini::find(json, "modified", raw) && raw != "true" && raw != "false") return "modified is not a boolean";
        std::string rev;
        if (mini::find(json, "revision", raw) &&
            (!mini::asString(raw, rev) || rev.empty() || !codePointsAtMost(rev, 256) || !presetrelay::validUtf8(rev)))
            return "revision is not 1 to 256 characters of text";
        return {};
    }

    // Reads the state; returns whether a marker was found. Reports a state that cannot be read as a skip, once.
    bool readMarker(StateRead& out, bool& unreadable) {
        out = opt_.readState();
        if (!out.available) {
            if (!unreadable) r_.skip("state marker", "the state could not be read: " + out.why);
            unreadable = true;
            return false;
        }
        return out.present;
    }

    void checkStateMarker() {
        if (!opt_.readState) {
            r_.skip("state marker", "no Audio Unit state to read; optional");
            return;
        }
        std::printf("state marker\n");
        bool unreadable = false;
        const bool canLoad = opt_.load && has("load") && !ids_.empty() && !authNeeded_;
        const bool canCurrent = canLoad && has("current");
        std::vector<StateRead> reads;
        StateRead sr;
        std::string id, fault;
        auto verify = [&](const char* when, const StateRead& st) {
            const std::string f = markerFault(st.json, id);
            r_.check(std::string("the marker ") + when + " follows the rules (spec E.4)", f.empty(),
                     f.empty() ? "" : "(" + f + ": " + short_(st.json, 80) + ")");
            if (f.empty())
                r_.check(std::string("the marker's id ") + when + " is in the catalog (get)",
                         isOk(call(withId("get", id))), "(" + short_(id, 60) + ")");
            if (!f.empty()) id.clear();
        };
        auto sessionCheck = [&] {
            if (str(hello_, "idStability") == "session")
                r_.fail("a plugin with idStability session writes no marker id (spec E.4)");
        };
        bool any = false;
        if (readMarker(sr, unreadable)) {
            any = true;
            verify("before any load", sr);
            sessionCheck();
        }
        if (!unreadable && canCurrent) {
            std::vector<std::string> targets = {ids_.front()};
            if (ids_.back() != ids_.front()) targets.push_back(ids_.back());
            for (const auto& t : targets) {
                doLoad(t);
                const std::string cur = currentId();
                if (cur.empty()) continue;
                if (!readMarker(sr, unreadable)) {
                    if (!unreadable && any)
                        r_.fail("the marker stays after a load, because current names a preset",
                                "(a plugin that cannot tell what is loaded removes it; this one can)");
                    continue;
                }
                if (!any) sessionCheck();
                any = true;
                verify("after a load", sr);
                if (!id.empty()) r_.check("the marker's id equals current.id after the load", id == cur,
                                          "(marker " + short_(id, 50) + ", current " + short_(cur, 50) + ")");
            }
            doLoad(ids_.front());
        } else if (!unreadable && canLoad && !any) {
            doLoad(ids_.front());
            if (readMarker(sr, unreadable)) { any = true; verify("after a load", sr); sessionCheck(); }
        }
        if (!any && !unreadable) r_.skip("state marker", "no marker; optional");
    }

    static std::string trimmed(const std::string& s) {
        const char* ws = " \t\r\n";
        const std::size_t b = s.find_first_not_of(ws);
        return b == std::string::npos ? std::string() : s.substr(b, s.find_last_not_of(ws) - b + 1);
    }

    // Spec E.5, a SHOULD: after a load the state dictionary's "name" and the current preset carry the preset's name.
    // Reports ok or a note; never a failure.
    void checkPresetName() {
        if (!opt_.readState) {
            r_.skip("preset name", "no Audio Unit state to read; optional");
            return;
        }
        if (!(opt_.load && has("load") && !ids_.empty() && !authNeeded_)) {
            r_.skip("preset name", "no load to make");
            return;
        }
        std::printf("preset name (SHOULD, spec E.5)\n");
        const std::string id = ids_.front();
        std::string rec;
        if (!mini::find(call(withId("get", id)), "preset", rec)) {
            r_.skip("preset name", "get did not return the preset");
            return;
        }
        const std::string want = trimmed(str(rec, "name"));
        doLoad(id);
        const StateRead sr = opt_.readState();
        if (!sr.available) {
            r_.skip("preset name", "the state could not be read: " + sr.why);
            return;
        }
        auto report = [&](const char* where, bool present, const std::string& got) {
            const std::string t = trimmed(got);
            if (present && !t.empty() && t == want)
                r_.ok(std::string("the ") + where + " is the preset's name", "(ok)");
            else r_.note(std::string("the ") + where + " is not the preset's name",
                         "(expected " + short_(want, 50) + ", got " + (present ? short_(t, 50) : "none") + ")");
        };
        report("state dictionary name", sr.hasStateName, sr.stateName);
        report("current preset name", sr.hasPresetName, sr.presetName);
    }

    // Remembers records the user may not own: restricted or private rights (the record's or its pack's), or
    // available:false.
    void noteGuarded(const std::string& id, const std::string& rec) {
        if (guarded_.size() >= kMaxGuarded) return;
        std::string ro, po;
        std::string level = mini::find(rec, "rights", ro) ? str(ro, "level") : std::string();
        std::string pack = mini::find(rec, "pack", po) ? str(po, "id") : std::string();
        if (pack.empty()) pack = str(ro, "pack");
        if (level.empty() && !pack.empty()) {
            const auto it = packs_.find(pack);
            std::string pr;
            if (it != packs_.end() && mini::find(it->second, "rights", pr)) level = str(pr, "level");
        }
        bool available = true;
        mini::getBool(rec, "available", available);
        if (level == "restricted" || level == "private" || !available) guarded_.push_back({id, pack, !available});
    }

    // entitled for the given items, as item -> owned | not_owned | unknown.
    std::map<std::string, std::string> askEntitled(const char* key, const std::vector<std::string>& items) {
        std::map<std::string, std::string> out;
        for (std::size_t i = 0; i < items.size(); i += 200) {
            std::string req = std::string("{\"op\":\"entitled\",\"") + key + "\":[";
            for (std::size_t j = i; j < items.size() && j < i + 200; ++j) req += (j > i ? "," : "") + quote(items[j]);
            const std::string rep = call(req + "]}");
            std::string obj;
            if (!isOk(rep) || !mini::find(rep, "entitled", obj)) continue;
            for (auto& kv : members(obj)) {
                std::string v;
                if (mini::asString(kv.second, v)) out[kv.first] = v;
            }
        }
        return out;
    }

    // The spec 6.4 check order puts not_available and not_entitled before denied, so a preset the user does not own is
    // refused with one of those on load, referenceState and exportState: never ok, never denied. A refused load uses no
    // throttle allowance, so --no-throttle changes nothing here; --no-load skips only the load probes.
    void checkProtection() {
        if (!has("entitled") || !(has("load") || has("referenceState") || has("exportState"))) {
            r_.skip("protection of presets the user does not own",
                    "entitled and a load or state op are not both offered");
            return;
        }
        if (authNeeded_) {
            r_.skip("protection of presets the user does not own", "the plugin needs authorizing");
            return;
        }
        std::printf("protection (presets the user does not own)\n");
        std::set<std::string> packSet;
        for (auto& g : guarded_)
            if (!g.pack.empty()) packSet.insert(g.pack);
        const auto byPack = askEntitled("packs", std::vector<std::string>(packSet.begin(), packSet.end()));
        std::vector<std::string> notOwned, rest;
        for (auto& g : guarded_) {
            const auto it = byPack.find(g.pack);
            if (g.unavailable || (it != byPack.end() && it->second == "not_owned")) notOwned.push_back(g.id);
            else rest.push_back(g.id);
        }
        const auto byId = askEntitled("ids", rest);
        for (auto& id : rest) {
            const auto it = byId.find(id);
            if (it != byId.end() && it->second == "not_owned") notOwned.push_back(id);
        }
        if (notOwned.empty()) {
            r_.skip("protection of presets the user does not own", "nothing to check: no preset reported as not owned");
            return;
        }
        std::vector<std::string> picked;
        const std::size_t step = std::max<std::size_t>(1, notOwned.size() / 5);
        for (std::size_t i = 0; i < notOwned.size() && picked.size() < 5; i += step) picked.push_back(notOwned[i]);
        std::printf("      %zu not-owned preset(s) found, %zu sampled\n", notOwned.size(), picked.size());

        std::string loadLeak, refLeak, expLeak, switched, order;
        bool loaded = false, referenced = false, exported = false, limited = false;
        const std::string before = has("current") ? currentId() : std::string();
        for (auto& id : picked) {
            auto probe = [&](const char* op, bool& ran, std::string& leak) {
                const std::string rep = call(withId(op, id));
                ran = true;
                const std::string code = errCode(rep);
                const std::string what = std::string(op) + " of " + short_(id, 40);
                if (isOk(rep) || !str(rep, "state").empty()) {
                    if (leak.empty()) leak = what + " answered ok";
                } else if (code == "rate_limited") {
                    limited = true;
                } else if (code != "not_entitled" && code != "not_available" && order.empty()) {
                    order = what + " answered " + (code.empty() ? "no error" : code);
                }
            };
            if (has("load") && opt_.load) probe("load", loaded, loadLeak);
            if (has("referenceState")) probe("referenceState", referenced, refLeak);
            if (has("exportState")) probe("exportState", exported, expLeak);
            if (has("current") && loaded && switched.empty() && currentId() != before)
                switched = "the loaded preset changed after " + short_(id, 40);
        }
        if (loaded) r_.check("load of a preset the user does not own is refused, never ok", loadLeak.empty(), loadLeak);
        else if (has("load")) r_.skip("load of a preset the user does not own", "--no-load");
        if (loaded && has("current"))
            r_.check("a refused load does not switch the loaded preset", switched.empty(), switched);
        if (referenced)
            r_.check("referenceState of a preset the user does not own is refused, with no state", refLeak.empty(),
                     refLeak);
        if (exported)
            r_.check("exportState of a preset the user does not own is refused, with no state bytes", expLeak.empty(),
                     expLeak);
        if (limited)
            r_.note("some protection probes were answered rate_limited and could not be judged (loads and referenceState share one allowance)");
        r_.check("an unowned preset is refused with not_entitled or not_available, not denied (spec 6.4)",
                order.empty(),
                 order);
    }

    void checkEntitled() {
        if (!has("entitled") || ids_.empty()) return;
        std::printf("entitled\n");
        r_.check("entitled with neither packs nor ids is bad_request",
                 errCode(call("{\"op\":\"entitled\"}")) == "bad_request");
        const std::string en =
            call("{\"op\":\"entitled\",\"ids\":[" + quote(ids_.front()) + "," + quote(kUnknownId) + "]}");
        std::string obj;
        bool valid = isOk(en) && mini::find(en, "entitled", obj);
        const auto m = members(obj);
        std::string unknownValue;
        for (auto& kv : m) {
            std::string v;
            if (!mini::asString(kv.second, v) || (v != "owned" && v != "not_owned" && v != "unknown")) valid = false;
            if (kv.first == kUnknownId) unknownValue = v;
        }
        r_.check("entitled answers one owned, not_owned or unknown entry per id asked", valid && m.size() == 2,
                 short_(en, 70));
        r_.check("entitled answers unknown for an id it has never heard of", unknownValue == "unknown");
        const std::string pk = call("{\"op\":\"entitled\",\"packs\":[\"relaycheck-no-such-pack\"]}");
        std::string pobj;
        r_.check("entitled answers one entry for a pack asked",
                 isOk(pk) && mini::find(pk, "entitled", pobj) && members(pobj).size() == 1, short_(pk, 70));
    }

    void checkParams() {
        if (!has("params")) return;
        std::printf("params (level 3)\n");
        const std::string pr = call("{\"op\":\"params\"}");
        std::string arr;
        r_.check("params returns ok:true and a parameters array", isOk(pr) && mini::find(pr, "parameters", arr),
                 short_(pr, 70));
        static const char* roots[] = {"filter.", "env.", "osc.", "amp.", "pan", "fx.", "comp.", "eq.", "drive", "mix",
                                      "output.", "macro.", "lfo.", "pitch", "performance.", "vendor."};
        auto isRole = [&](const std::string& role) {
            for (auto* x : roots) if (role.rfind(x, 0) == 0) return true;
            return false;
        };
        bool shape = true, ranges = true, roles = true;
        std::string badRole;
        std::size_t n = 0;
        for (auto& e : elements(arr)) {
            ++n;
            std::string raw, lo, hi;
            if (!mini::find(e, "id", raw) || !mini::find(e, "name", raw)) shape = false;
            if (mini::find(e, "min", lo) && mini::find(e, "max", hi) && std::atof(lo.c_str()) > std::atof(hi.c_str()))
                ranges = false;
            const std::string role = str(e, "role");
            if (!role.empty() && !isRole(role)) { roles = false; if (badRole.empty()) badRole = role; }
        }
        r_.check("every parameter has an id and a name", shape && n > 0, "(" + std::to_string(n) + " parameters)");
        r_.check("min is not above max", ranges);
        r_.check("roles come from the starter vocabulary or start with vendor.", roles, badRole);
    }

    void checkRecordShapes() {
        if (level_ < 3 || ids_.empty()) return;
        std::printf("records at level 3\n");
        std::size_t withControls = 0, entries = 0;
        bool ctlShape = true, amountOk = true, polarityOk = true, scalesOk = true, auditionOk = true, stateOk = true;
        std::string why;
        static const std::set<std::string> kinds = {"keyed", "drums", "keyswitch", "sequence", "arranger", "pad",
                                                    "oneshot", "insert", "send", "generator"};
        for (auto& id : sample(40)) {
            std::string rec;
            if (!mini::find(call(withId("get", id)), "preset", rec)) continue;
            std::string carr;
            if (mini::find(rec, "controls", carr)) {
                ++withControls;
                for (auto& c : elements(carr)) {
                    ++entries;
                    std::string amt;
                    if (str(c, "source").empty() || str(c, "target").empty()) { ctlShape = false; why = short_(c, 80); }
                    if (mini::find(c, "amount", amt)) {
                        const double v = std::atof(amt.c_str());
                        if (v < -1.0001 || v > 1.0001) amountOk = false;
                    }
                    const std::string pol = str(c, "polarity");
                    if (!pol.empty() && pol != "up" && pol != "down" && pol != "bipolar") polarityOk = false;
                    if (str(c, "mode") == "scales" && str(c, "scales").empty()) scalesOk = false;
                }
            }
            std::string aud, st;
            if (mini::find(rec, "audition", aud)) {
                const std::string k = str(aud, "kind");
                if (!k.empty() && !kinds.count(k)) auditionOk = false;
            }
            if (mini::find(rec, "state", st)) {
                const std::string p = str(st, "portability");
                if (!p.empty() && p != "self-contained" && p != "reference" && p != "requires-content") stateOk = false;
            }
        }
        std::printf("      %zu of the sampled records carry controls (%zu routings)\n", withControls, entries);
        r_.check("controls entries have a source and a target", ctlShape, why);
        r_.check("controls amount is within -1 to 1", amountOk);
        r_.check("controls polarity is up, down or bipolar", polarityOk);
        r_.check("a controls entry with mode scales names what it scales", scalesOk);
        r_.check("audition.kind is from the vocabulary", auditionOk);
        r_.check("state.portability is self-contained, reference or requires-content", stateOk);
    }

    // The record's own policy.capture, else its pack's, else the plugin's.
    std::string effectiveCapture(const std::string& rec) {
        std::string po, pack;
        if (mini::find(rec, "policy", po) && !str(po, "capture").empty()) return str(po, "capture");
        if (mini::find(rec, "pack", pack)) {
            const auto it = packs_.find(str(pack, "id"));
            if (it != packs_.end() && mini::find(it->second, "policy", po) && !str(po, "capture").empty())
                return str(po, "capture");
        }
        return mini::find(hello_, "policy", po) ? str(po, "capture") : std::string();
    }

    void checkExportState() {
        if (!has("exportState") || ids_.empty()) return;
        std::printf("exportState (level 4)\n");
        bool ok = true, kind = true, port = true, parts = true, denies = true;
        std::size_t done = 0;
        std::string why;
        const std::string before = has("current") ? currentId() : std::string();
        for (auto& id : sample(10)) {
            const std::string rep = call(withId("exportState", id));
            if (!isOk(rep)) {
                if (!isRefusal(errCode(rep))) { ok = false; why = short_(rep, 80); }
                continue;
            }
            std::string rec;
            mini::find(call(withId("get", id)), "preset", rec);
            if (effectiveCapture(rec) == "deny") denies = false;
            ++done;
            if (!isBase64(str(rep, "state"))) { ok = false; why = "state is not base64 (RFC 4648 section 4)"; }
            if (str(rep, "stateKind").empty()) kind = false;
            const std::string p = str(rep, "portability");
            if (!p.empty() && p != "self-contained" && p != "reference" && p != "requires-content") port = false;
            std::string parr;
            if (mini::find(rep, "parts", parr))
                for (auto& part : elements(parr))
                    if (str(part, "id").empty() || !isBase64(str(part, "state")) || str(part, "stateKind").empty())
                        parts = false;
        }
        if (done == 0 && authNeeded_)
            r_.skip("exportState returns base64 state for sampled ids", "the plugin needs authorizing");
        else
            r_.check("exportState returns base64 state for sampled ids", ok && done > 0,
                     why + (done == 0 ? "(none could be exported)" : ""));
        r_.check("exportState names a stateKind", kind);
        r_.check("exportState portability, if given, is from the vocabulary", port);
        r_.check("exportState parts (composites) each carry id, state and stateKind", parts);
        r_.check("exportState answers denied where the effective policy.capture is deny", denies);
        if (has("current"))
            r_.check("exportState does not switch the loaded preset", currentId() == before, "(" + before + ")");
    }

    void checkReferenceState() {
        if (!has("referenceState")) return;
        if (ids_.empty()) { r_.skip("referenceState checks", "the catalog is empty"); return; }
        std::printf("referenceState (level 2)\n");
        bool ok = true, kind = true, port = true, small = true;
        std::size_t done = 0;
        std::string why;
        const std::string before = has("current") ? currentId() : std::string();
        for (auto& id : sample(4)) {
            const std::string rep = call(withId("referenceState", id));
            if (!isOk(rep)) {
                if (!isRefusal(errCode(rep))) { ok = false; why = short_(rep, 80); }
                continue;
            }
            ++done;
            const std::string st = str(rep, "state");
            if (!isBase64(st)) { ok = false; why = "state is not base64 (RFC 4648 section 4)"; }
            if (st.size() > 8192) small = false;
            if (str(rep, "stateKind").empty()) kind = false;
            if (str(rep, "portability") != "reference") port = false;
        }
        if (done == 0 && authNeeded_)
            r_.skip("referenceState returns base64 state for sampled ids", "the plugin needs authorizing");
        else
            r_.check("referenceState returns base64 state for sampled ids", ok && done > 0,
                     why + (done == 0 ? "(none could be made)" : ""));
        r_.check("referenceState names a stateKind", kind);
        r_.check("referenceState says portability is reference", port);
        r_.check("referenceState state is at most 8192 characters", small);
        if (has("current"))
            r_.check("referenceState does not switch the loaded preset", currentId() == before, "(" + before + ")");
    }

    // Runs last: the load allowance is used up.
    void checkThrottle() {
        if (!has("load") || !opt_.load || !opt_.throttle || loadsPerMinute_ <= 0 || ids_.empty() || authNeeded_)
            return;
        std::printf("throttle\n");
        bool spent = false;
        for (long long i = 0; i < loadsPerMinute_ + 3; ++i)
            if (errCode(call(withId("load", kUnknownId))) == "rate_limited") spent = true;
        r_.check("loads that end in not_found do not use the allowance", !spent);
        std::string limited;
        for (long long i = 0; i < loadsPerMinute_ + 3 && limited.empty(); ++i) {
            const std::string rep = call("{\"op\":\"load\",\"id\":" + quote(ids_.front()) + ",\"discardEdits\":true}");
            if (errCode(rep) == "rate_limited") limited = rep;
        }
        std::string eo, retryRaw;
        const bool hasRetry =
            !limited.empty() && mini::find(limited, "error", eo) && mini::find(eo, "retryAfterMs", retryRaw);
        const bool retryOk = hasRetry && isInteger(retryRaw) && std::atoll(retryRaw.c_str()) > 0;
        r_.check("limits.loadsPerMinute is enforced: rate_limited with a positive integer retryAfterMs",
                 !limited.empty() && retryOk,
                 limited.empty() ? "(never limited)"
                                 : "(retryAfterMs " + (hasRetry ? retryRaw : std::string("missing")) + ")");
        if (limited.empty()) return;
        r_.check("an unknown id is still not_found once the allowance is spent",
                 errCode(call(withId("load", kUnknownId))) == "not_found");
        r_.check("a load without an id is still bad_request once the allowance is spent",
                 errCode(call("{\"op\":\"load\"}")) == "bad_request");
    }
};

inline int runChecks(const Call& call, const Options& opt) {
    Checker checker(call, opt);
    return checker.run();
}
}  // namespace relaycheck

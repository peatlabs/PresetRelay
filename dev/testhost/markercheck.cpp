// SPDX-License-Identifier: Apache-2.0
// Tests the state marker group of relaycheck (plugin/relaycheck/checks.h) against a Catalog and a stand-in for an Audio
// Unit's saved state: no plugin needed. A good marker passes, a missing marker is skipped, and each broken marker fails.
//   clang++ -std=c++17 -I plugin/sdk/cpp -I plugin/relaycheck dev/testhost/markercheck.cpp -o build/markercheck -pthread
#include <cstdio>
#include "checks.h"
using namespace presetrelay;

static int failures = 0;
static void check(const char* name, bool ok, const std::string& detail = "") {
    std::printf("TEST  %s %s %s\n", ok ? "PASS" : "FAIL", name, detail.c_str());
    if (!ok) ++failures;
}

// Runs relaycheck against a Catalog of three presets. `state` turns the Catalog's own marker into what the "saved state"
// holds; it returns present = false for no key.
static int run(const char* stability, const std::function<relaycheck::StateRead(Catalog&)>& state, bool markerOn = true,
               bool withRevision = true) {
    Catalog c("T", "com.test", Access::audition, 100000);
    std::string cur;
    c.idStability = stability;
    c.stateMarker = markerOn;
    c.markerRevision = withRevision;
    c.records = [] { return std::vector<std::string>{"{\"id\":\"a\",\"name\":\"A\"}", "{\"id\":\"b\",\"name\":\"B\"}",
                                                      "{\"id\":\"c\",\"name\":\"C\"}"}; };
    c.revision = [] { return std::string("r1"); };
    c.load = [&](const std::string& id) { cur = id; return LoadOutcome::ok(); };
    c.current = [&] { return CurrentPreset{cur, false, ""}; };
    relaycheck::Options opt;
    opt.throttle = false;
    opt.readState = [&] { return state(c); };
    std::printf("---\n");
    return relaycheck::runChecks([&](const std::string& r) { return c.handleRequest(r); }, opt);
}
static relaycheck::StateRead present(const std::string& json) {
    relaycheck::StateRead r;
    r.available = r.present = true;
    r.json = json;
    return r;
}
static relaycheck::StateRead fromCatalog(Catalog& c) {
    const std::string m = c.stateMarkerJson();
    relaycheck::StateRead r;
    r.available = true;
    r.present = !m.empty();
    r.json = m;
    return r;
}

// Runs relaycheck with a state that reports `name` for the state dictionary and the current preset; returns what the
// run printed through the exit status only (a name finding is a note, never a failure).
static int runName(const std::function<std::string(Catalog&)>& nameOf, int& notes) {
    notes = 0;
    return run("permanent", [&](Catalog& c) {
        auto r = fromCatalog(c);
        const std::string n = nameOf(c);
        r.hasStateName = r.hasPresetName = true;
        r.stateName = r.presetName = n;
        if (n != c.currentPresetName()) ++notes;
        return r;
    });
}

int main() {
    check("the Catalog's own marker passes", run("permanent", fromCatalog) == 0);
    check("per-install passes too", run("per-install", fromCatalog) == 0);
    check("no marker is a skip, not a failure", run("permanent", fromCatalog, false) == 0);
    check("session stability gives no marker, so it passes", run("session", fromCatalog) == 0);
    check("a plugin whose state cannot be read passes", run("permanent", [](Catalog&) { return relaycheck::StateRead(); }) == 0);
    check("a session plugin that writes an id fails",
          run("session", [](Catalog&) { return present("{\"relay\":1,\"id\":\"a\"}"); }) > 0);
    check("a marker that is always the first preset fails (it does not follow the load)",
          run("permanent", [](Catalog&) { return present("{\"relay\":1,\"id\":\"a\"}"); }) > 0);
    check("a marker with an id not in the catalog fails",
          run("permanent", [](Catalog&) { return present("{\"relay\":1,\"id\":\"zz\"}"); }) > 0);
    const auto mutated = [](const std::string& from, const std::string& to) {
        return [from, to](Catalog& c) {
            auto r = fromCatalog(c);
            const auto at = r.json.find(from);
            if (at != std::string::npos) r.json.replace(at, from.size(), to);
            return r;
        };
    };
    check("relay 2 fails", run("permanent", mutated("\"relay\":1", "\"relay\":2")) > 0);
    check("an extra key fails", run("permanent", mutated("\"relay\":1", "\"relay\":1,\"name\":\"A\"")) > 0);
    check("modified that is not a boolean fails", run("permanent", mutated("\"modified\":false", "\"modified\":\"no\"")) > 0);
    check("a marker that is a string fails", run("permanent", [](Catalog&) { return present("\"junk\""); }) > 0);
    check("a marker that is not JSON data fails", run("permanent", [](Catalog&) { return present("\"<not JSON>\""); }) > 0);
    check("a marker of 1 KiB fails", run("permanent", mutated("\"r1\"", "\"" + std::string(1100, 'x') + "\"")) > 0);
    check("a revision of 257 characters fails", run("permanent", mutated("\"r1\"", "\"" + std::string(257, 'x') + "\"")) > 0);
    check("a revision of 256 characters passes", run("permanent", mutated("\"r1\"", "\"" + std::string(256, 'x') + "\"")) == 0);
    check("a marker without a revision (the default) passes", run("permanent", fromCatalog, true, false) == 0);
    check("a marker that disappears after a load fails", run("permanent", [](Catalog& c) {
        static int n = 0;
        auto r = fromCatalog(c);
        if (++n > 1) r.present = false;
        return r;
    }) > 0);
    int notes = 0;
    check("a plugin that reports the preset's name passes", runName([](Catalog& c) { return c.currentPresetName(); }, notes) == 0 && notes == 0);
    check("a plugin that reports Untitled still passes (a note, not a failure)", runName([](Catalog&) { return std::string("Untitled"); }, notes) == 0);
    check("a plugin that reports no name still passes", runName([](Catalog&) { return std::string(); }, notes) == 0);
    std::printf(failures == 0 ? "ALL PASSED\n" : "%d FAILED\n", failures);
    return failures == 0 ? 0 : 1;
}

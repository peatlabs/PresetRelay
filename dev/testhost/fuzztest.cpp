// SPDX-License-Identifier: Apache-2.0
// Fuzz test for the C++ helper's request/record parsing (plugin/sdk/cpp/PresetRelayCatalog.h): mutates valid requests and records in many hostile ways and
// checks that handleRequest never crashes, hangs or returns anything but a valid UTF-8 JSON object. Build with the sanitizers:
//   clang++ -std=c++17 -O1 -g -fsanitize=address,undefined -Iplugin/sdk/cpp dev/testhost/fuzztest.cpp -o build/fuzztest -pthread && build/fuzztest [iterations] [seed]
// Optional third argument: seconds to stop after (default: run all iterations).
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>
#include "PresetRelayCatalog.h"
using namespace presetrelay;

static std::mt19937_64 rng;
static size_t rnd(size_t n) { return n ? static_cast<size_t>(rng() % n) : 0; }

static std::string mutate(std::string s) {
    const int rounds = 1 + static_cast<int>(rnd(4));
    for (int r = 0; r < rounds; ++r) {
        switch (rnd(10)) {
            case 0: if (!s.empty()) s[rnd(s.size())] = static_cast<char>(rnd(256)); break;                      // flip a byte
            case 1: if (!s.empty()) s.erase(rnd(s.size()), 1 + rnd(8)); break;                                   // delete a range
            case 2: if (!s.empty()) { size_t a = rnd(s.size()); s.insert(rnd(s.size()), s.substr(a, 1 + rnd(16))); } break;   // duplicate a range
            case 3: s.insert(rnd(s.size() + 1), std::string(1 + rnd(4), static_cast<char>(rnd(256)))); break;    // insert junk
            case 4: s.resize(rnd(s.size() + 1)); break;                                                          // truncate
            case 5: s.insert(rnd(s.size() + 1), std::string(1 + rnd(5000), "[{"[rnd(2)])); break;                // bracket bombs
            case 6: s.insert(rnd(s.size() + 1), "\"" + std::string(rnd(60) == 0 ? 1 + rnd(70000) : 1 + rnd(300), 'x') + "\""); break;   // long string (sometimes 70 KB)
            case 7: s.insert(rnd(s.size() + 1), "\\u12"); break;                                                 // broken escape
            case 8: s.insert(rnd(s.size() + 1), std::string(1, static_cast<char>(rnd(32)))); break;              // control byte
            default: s.insert(rnd(s.size() + 1), std::string("\"\\"));                                           // stray quote and backslash
        }
    }
    return s;
}

int main(int argc, char** argv) {
    const long iterations = argc > 1 ? std::atol(argv[1]) : 100000;
    rng.seed(argc > 2 ? std::strtoull(argv[2], nullptr, 10) : 20261026);
    std::vector<std::string> requests = {
        "{\"op\":\"hello\",\"v\":1}", "{\"op\":\"list\",\"limit\":3,\"cursor\":\"2\"}", "{\"op\":\"get\",\"id\":\"factory/test/2\"}",
        "{\"op\":\"load\",\"id\":\"factory/test/3\",\"discardEdits\":true,\"async\":true}", "{\"op\":\"current\"}", "{\"op\":\"events\",\"since\":\"3\"}",
        "{\"op\":\"entitled\",\"ids\":[\"a\",\"b\"],\"packs\":[\"p\"]}", "{\"op\":\"collection\",\"id\":\"c1\",\"limit\":1}", "{\"op\":\"collections\"}",
        "{\"op\":\"list\",\"limit\":1,\"cursor\":\"1:r\",\"fields\":[\"tags\",\"id\"]}", "{\"op\":\"referenceState\",\"id\":\"factory/test/2\"}", "{\"op\":\"events\",\"since\":\"abc.1\"}",
        "{\"op\":\"load\",\"id\":\"factory/test/1\",\"async\":true}"};
    std::vector<std::string> goodRecords = {"{\"id\":\"factory/test/1\",\"name\":\"One\"}", "{\"id\":\"factory/test/2\",\"name\":\"Two\",\"tags\":[\"a\"],\"fields\":{\"x\":{\"id\":\"inner\"}}}",
                                           "{\"id\":\"factory/test/3\",\"name\":\"Th\\u00e9\\\"ree\"}"};
    long worst = 0, slowCount = 0;
    const double budget = argc > 3 ? std::atof(argv[3]) : 0.0;
    const auto start = std::chrono::steady_clock::now();
    long done = 0;
    for (long i = 0; i < iterations; ++i, ++done) {
        if (budget > 0 && std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count() > budget) break;
        // a catalog whose records are themselves hostile, answering a hostile request
        std::vector<std::string> records = goodRecords;
        if (rnd(3) == 0) records.push_back(mutate(goodRecords[rnd(goodRecords.size())]));
        Catalog c("Fuzz", "com.fuzz", Access::open, 1000000);
        c.records = [&] { return records; };
        c.collections = [&] { return std::vector<std::string>{mutate("{\"id\":\"c1\",\"name\":\"C\",\"presetIds\":[\"factory/test/2\"]}")}; };
        c.load = [](const std::string&) { return LoadOutcome::ok(); };
        c.current = [] { return CurrentPreset{"factory/test/1", false, ""}; };
        c.entitled = [](const std::vector<std::string>& v) { std::map<std::string, std::string> m; for (auto& s : v) m[s] = "owned"; return m; };
        c.referenceState = [](const std::string&) { ReferenceState r; r.stateBase64 = "UFJSRUYx"; r.stateKind = "k"; r.requiresJson = "[]"; return r; };
        c.supportsAsyncLoad = rnd(2) == 0;
        if (rnd(4) == 0) c.pageMax = 1 + static_cast<int>(rnd(4));
        const std::string req = rnd(8) == 0 ? mutate(std::string(rnd(40), 'x') + requests[rnd(requests.size())]) : (rnd(3) == 0 ? requests[rnd(requests.size())] : mutate(requests[rnd(requests.size())]));   // a third are valid requests against hostile records
        const auto t0 = std::chrono::steady_clock::now();
        if (i % 250 == 0) { std::printf("  ... %ld iterations, slowest request so far %.1f ms\n", i, worst / 1000.0); std::fflush(stdout); }
        const std::string reply = c.handleRequest(req);
        const long us = static_cast<long>(std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0).count());
        if (us > worst) worst = us;
        if (us > 200000) { ++slowCount; std::printf("SLOW (%ld ms) for a request of %zu bytes\n", us / 1000, req.size()); }
        if (!mini::isJsonObject(reply)) { std::printf("BAD REPLY (not a JSON object or not UTF-8) for request of %zu bytes: %.80s\n", req.size(), reply.c_str()); return 1; }
        if (reply.size() > kMaxReplyBytes) { std::printf("REPLY OVER THE CAP\n"); return 1; }
    }
    std::printf("%ld iterations, no crash, no sanitizer report; slowest request %.1f ms; %ld over 200 ms\n", done, worst / 1000.0, slowCount);
    return slowCount == 0 ? 0 : 1;
}

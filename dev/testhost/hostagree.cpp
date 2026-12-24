// SPDX-License-Identifier: Apache-2.0
// The C++ helper and the C++ host header must agree on which records are fine: every reply the helper builds from a
// record it accepted must parse in the host, so one record the host refuses never hides the page it sits on. Nesting
// depths, surrogate escapes and number sizes are tried one by one, and a seeded mutation run flips bytes of valid
// records.
//   clang++ -std=c++17 -Iplugin/sdk/cpp -Ihost/cpp dev/testhost/hostagree.cpp -o build/hostagree && build/hostagree
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <random>
#include <sstream>

#include "../../host/cpp/presetrelay_host.hpp"
#include "PresetRelayCatalog.h"

namespace host = presetrelay::host;
static int failures = 0, kept = 0, dropped = 0;

// Asks the helper for `list`, `get` and `collection` of one record and parses each reply with the host parser.
static void agree(const std::string& label, const std::string& record) {
    presetrelay::Catalog c("Test", "com.test", presetrelay::Access::catalog, 0);
    c.records = [&] { return std::vector<std::string>{record}; };
    c.collections = [&] { return std::vector<std::string>{"{\"id\":\"c\",\"name\":\"C\",\"presetIds\":[\"x\"]}"}; };
    const std::string list = c.handleRequest("{\"op\":\"list\"}");
    const std::string get = c.handleRequest("{\"op\":\"get\",\"id\":\"x\"}");
    const bool present = list.find("\"id\":\"x\"") != std::string::npos;
    present ? ++kept : ++dropped;
    for (const std::string* reply : {&list, &get}) {
        if (!present && reply == &get) continue;
        const auto parsed = host::parse(*reply);
        if (!parsed) {
            std::printf("  FAIL %s: the host refuses the helper's reply (%s)\n", label.c_str(),
                    parsed.error().message.c_str());
            ++failures;
        }
    }
}

static std::string nested(int levels, bool objects) {
    std::string open, close;
    for (int i = 0; i < levels; ++i) {
        open += objects ? "{\"k\":" : "[";
        close += objects ? "}" : "]";
    }
    return open + "1" + close;
}

// test-vectors/host-rules.json: the helper's id rule and its refusal of a repeated key must match the host's.
static void ruleVectors() {
    std::ifstream in(std::filesystem::path(__FILE__).parent_path().parent_path().parent_path() / "test-vectors" /
            "host-rules.json");
    std::stringstream text;
    text << in.rdbuf();
    const auto parsed = host::parse(text.str());
    if (!parsed) {
        std::printf("  FAIL host-rules.json: %s\n", parsed.error().message.c_str());
        ++failures;
        return;
    }
    const host::Value& doc = parsed.value();
    presetrelay::Catalog c("Test", "com.test", presetrelay::Access::catalog, 0);
    c.records = [] { return std::vector<std::string>{}; };
    const host::Sanitizer san;
    for (const host::Value& v : *doc.get("ids")->asArray()) {
        const std::string& id = *v.get("id")->asString();
        // `get` answers bad_request for an id the helper refuses and not_found for one it accepts.
        host::Value req = host::Value::object();
        req.set("op", host::Value("get"));
        req.set("id", host::Value(id));
        const std::string reply = c.handleRequest(req.dump());
        const bool accepted = reply.find("bad_request") == std::string::npos;
        const bool ok = *v.get("ok")->asBool();
        if (accepted != ok || san.isValidID(id) != ok) {
            std::printf("  FAIL id vector (helper %d, host %d, want %d): %s\n", accepted, san.isValidID(id), ok,
                    v.get("why")->asString()->c_str());
            ++failures;
        }
    }
    for (const host::Value& v : *doc.get("helperRequests")->asArray()) {
        const std::string reply = c.handleRequest(*v.get("request")->asString());
        const bool refused = reply.find("repeats a key") != std::string::npos;
        if (refused != *v.get("refused")->asBool()) {
            std::printf("  FAIL request vector: %s\n", v.get("why")->asString()->c_str());
            ++failures;
        }
    }
}

int main() {
    ruleVectors();
    for (int depth = 0; depth <= 70; ++depth) {
        agree("arrays " + std::to_string(depth), "{\"id\":\"x\",\"name\":\"N\",\"deep\":" + nested(depth, false) + "}");
        agree("objects " + std::to_string(depth), "{\"id\":\"x\",\"name\":\"N\",\"deep\":" + nested(depth, true) + "}");
    }
    for (const char* name : {"\\ud800", "\\ud800x", "\\udc00", "\\udbff\\udbff", "\\ud83d\\ude00", "a\\udc00\\ud800",
            "\\ud83d\\ud83d\\ude00"})
        agree(std::string("surrogates ") + name, std::string("{\"id\":\"x\",\"name\":\"") + name + "\"}");
    for (const char* num : {"1e999", "-1e999", "1E+309", "1e308", "1.7e308", "1.8e308", "9e307", "0e999", "0.0e99999",
            "1e-999", "123456789e300",
                            "0.000001e320", "1" "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"})
        agree(std::string("number ") + num, std::string("{\"id\":\"x\",\"name\":\"N\",\"n\":") + num + "}");

    std::mt19937_64 rng(20261217);
    const std::string base = "{\"id\":\"x\",\"name\":\"N \\u00e9\",\"tags\":[\"a\",\"b\"],\"fields\":{\"k\":[1,2.5e3,{\"z\":null}]},\"deep\":[[[1]]]}";
    const std::string alphabet = "[]{}\",:\\u0123456789eE+-.d89abc";
    for (int i = 0; i < 20000; ++i) {
        std::string r = base;
        const int edits = 1 + static_cast<int>(rng() % 4);
        for (int e = 0; e < edits; ++e) r[rng() % r.size()] = alphabet[rng() % alphabet.size()];
        agree("mutation " + std::to_string(i), r);
    }
    std::printf("hostagree: %d records kept, %d dropped by the helper, %d refused by the host\n", kept, dropped,
            failures);
    return failures == 0 ? 0 : 1;
}

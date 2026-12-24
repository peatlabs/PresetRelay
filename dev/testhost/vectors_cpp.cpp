// SPDX-License-Identifier: Apache-2.0
// A PresetRelay implementation built on test-vectors/catalog.fixture.json, answering one JSON request per line on stdin with one reply per line on stdout.
// Build and run from the repository root:
//   clang++ -std=c++17 -O1 -Iplugin/sdk/cpp dev/testhost/vectors_cpp.cpp -o build/vectors_cpp -pthread
//   python3 tools/vectors.py replay build/vectors_cpp test-vectors/catalog.fixture.json
#include <fstream>
#include <iostream>
#include <sstream>
#include "PresetRelayCatalog.h"
using namespace presetrelay;

static std::vector<std::string> elementsOf(const std::string& rawArray) {
    std::vector<std::string> out;
    for (std::size_t i = 1; i < rawArray.size();) {
        i = mini::skipWs(rawArray, i);
        if (i >= rawArray.size() || rawArray[i] == ']') break;
        if (rawArray[i] == ',') { ++i; continue; }
        const auto e = mini::valueEnd(rawArray, i); if (e == std::string::npos || e <= i) break;
        out.push_back(rawArray.substr(i, e - i)); i = e;
    }
    return out;
}

// Replies are one line each, so compact the fixture's pretty-printed records (drop whitespace outside strings).
static std::string compact(const std::string& json) {
    std::string out; bool inString = false, escape = false;
    for (char ch : json) {
        if (inString) { out += ch; if (escape) escape = false; else if (ch == '\\') escape = true; else if (ch == '"') inString = false; }
        else if (ch == '"') { inString = true; out += ch; }
        else if (ch != ' ' && ch != '\n' && ch != '\t' && ch != '\r') out += ch;
    }
    return out;
}

int main(int argc, char** argv) {
    if (argc < 2) { std::cerr << "usage: vectors_cpp catalog.fixture.json\n"; return 2; }
    std::ifstream in(argv[1]); std::stringstream ss; ss << in.rdbuf(); const std::string fx = ss.str();
    std::string raw, pluginObj, limitsObj, accessName, name, id;
    mini::find(fx, "plugin", pluginObj); mini::getString(pluginObj, "name", name); mini::getString(pluginObj, "id", id);
    mini::getString(fx, "access", accessName);
    long long perMinute = 0; if (mini::find(fx, "limits", limitsObj)) mini::getInt(limitsObj, "loadsPerMinute", perMinute);
    Catalog c(name, id, accessFromName(accessName, Access::catalog), static_cast<int>(perMinute));
    std::vector<std::string> presets, collections; std::string entitledObj, rightsObj;
    if (mini::find(fx, "presets", raw)) presets = elementsOf(raw);
    if (mini::find(fx, "collections", raw)) collections = elementsOf(raw);
    mini::find(fx, "entitled", entitledObj); mini::find(fx, "currentRights", rightsObj);
    std::string loaded;
    for (auto& r : presets) r = compact(r);
    for (auto& r : collections) r = compact(r);
    c.records = [&] { return presets; };
    c.collections = [&] { return collections; };
    c.load = [&](const std::string& pid) { loaded = pid; return LoadOutcome::ok(); };
    c.current = [&] { std::string rr; return CurrentPreset{loaded, false, (!loaded.empty() && mini::find(rightsObj, loaded, rr)) ? compact(rr) : std::string()}; };
    c.entitled = [&](const std::vector<std::string>& items) { std::map<std::string, std::string> m; for (auto& it : items) { std::string v; m[it] = mini::getString(entitledObj, it, v) ? v : "owned"; } return m; };
    std::string line;
    while (std::getline(std::cin, line)) { std::cout << c.handleRequest(line) << "\n"; std::cout.flush(); }
}

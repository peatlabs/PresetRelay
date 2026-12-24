// SPDX-License-Identifier: Apache-2.0
// The same implementation as vectors_cpp.cpp, but built on the plain C API (pr_*), so the dialogue in test-vectors/ is
// replayed against it too. One JSON request per line on stdin, one reply per line on stdout. From the repository root:
//   clang++ -std=c++17 -O1 -Iplugin/sdk/cpp -Iplugin/sdk/c plugin/sdk/c/preset_relay.cpp dev/testhost/vectors_c.cpp -o build/vectors_c -pthread
//   python3 tools/vectors.py replay build/vectors_c test-vectors/catalog.fixture.json
#include <fstream>
#include <iostream>
#include <sstream>

#include "PresetRelayCatalog.h"
#include "preset_relay.h"
using namespace presetrelay;

namespace {
std::string gLoaded, gEntitled, gRights;
pr_catalog* gCatalog = nullptr;

std::vector<std::string> elementsOf(const std::string& rawArray) {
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

// Replies are one line each, so compact the fixture's pretty-printed records (drop whitespace outside strings).
std::string compact(const std::string& json) {
    std::string out;
    bool inString = false, escape = false;
    for (char ch : json) {
        if (inString) {
            out += ch;
            if (escape) escape = false;
            else if (ch == '\\') escape = true;
            else if (ch == '"') inString = false;
        } else if (ch == '"') {
            inString = true;
            out += ch;
        } else if (ch != ' ' && ch != '\n' && ch != '\t' && ch != '\r') {
            out += ch;
        }
    }
    return out;
}

std::string arrayOf(const std::vector<std::string>& items) {
    std::string out = "[";
    for (std::size_t i = 0; i < items.size(); ++i) out += (i ? "," : "") + items[i];
    return out + "]";
}

int onLoad(void*, const char* id, char*, std::size_t) {
    gLoaded = id;
    std::string rights;
    const bool has = mini::find(gRights, gLoaded, rights);
    pr_set_current_rights_json(gCatalog, has ? compact(rights).c_str() : nullptr);
    return PR_LOAD_OK;
}

void onCurrent(void*, char* id, std::size_t cap, int* modified) {
    std::snprintf(id, cap, "%s", gLoaded.c_str());
    *modified = 0;
}

int onEntitled(void*, const char* item) {
    std::string v;
    if (!mini::getString(gEntitled, item, v)) return PR_ENTITLED_OWNED;
    return v == "owned" ? PR_ENTITLED_OWNED : v == "not_owned" ? PR_ENTITLED_NOT_OWNED : PR_ENTITLED_UNKNOWN;
}
}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) { std::cerr << "usage: vectors_c catalog.fixture.json\n"; return 2; }
    std::ifstream in(argv[1]);
    std::stringstream ss;
    ss << in.rdbuf();
    const std::string fx = ss.str();
    std::string raw, pluginObj, limitsObj, accessName, name, id;
    mini::find(fx, "plugin", pluginObj);
    mini::getString(pluginObj, "name", name);
    mini::getString(pluginObj, "id", id);
    mini::getString(fx, "access", accessName);
    long long perMinute = 0;
    if (mini::find(fx, "limits", limitsObj)) mini::getInt(limitsObj, "loadsPerMinute", perMinute);
    gCatalog = pr_create(name.c_str(), id.c_str(), static_cast<int>(accessFromName(accessName, Access::catalog)),
            static_cast<int>(perMinute));
    std::vector<std::string> presets, collections;
    if (mini::find(fx, "presets", raw)) presets = elementsOf(raw);
    if (mini::find(fx, "collections", raw)) collections = elementsOf(raw);
    mini::find(fx, "entitled", gEntitled);
    mini::find(fx, "currentRights", gRights);
    for (auto& r : presets) r = compact(r);
    for (auto& r : collections) r = compact(r);
    pr_set_records_json(gCatalog, arrayOf(presets).c_str());
    pr_set_collections_json(gCatalog, arrayOf(collections).c_str());
    pr_set_load(gCatalog, onLoad, nullptr);
    pr_set_current(gCatalog, onCurrent, nullptr);
    pr_set_entitled(gCatalog, onEntitled, nullptr);
    std::string line;
    while (std::getline(std::cin, line)) {
        char* reply = nullptr;
        std::size_t n = 0;
        pr_handle(gCatalog, line.data(), line.size(), &reply, &n);
        std::cout << (reply ? reply : "") << "\n";
        std::cout.flush();
        pr_free(reply);
    }
    pr_destroy(gCatalog);
}

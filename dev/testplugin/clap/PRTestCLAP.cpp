// SPDX-License-Identifier: Apache-2.0
// Minimal CLAP plugin implementing the PresetRelay extension (spec 4.5). Makes no sound. Its whole relay side is the Catalog below.
#include <clap/clap.h>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include "PresetRelayCatalog.h"
#include "preset_relay.h"

// One restricted preset the test user does not own, in the middle of the list so the first and last ids stay loadable.
// PRTEST_LEAK=1 (read once at load) makes the plugin answer ok for it, so relaycheck's protection check has something to catch.
static const char* const kLockedId = "locked/test/1";
static const char* const kLockedPack = "test-locked-pack";
static bool leaking() { static const bool v = std::getenv("PRTEST_LEAK") != nullptr; return v; }

static presetrelay::Catalog& catalog() {   // ONE per process
    static presetrelay::Catalog* c = [] {
        auto* cat = new presetrelay::Catalog("PRTestCLAP", "com.presetrelay.prtestclap", presetrelay::Access::audition, 30);
        static std::string current; static bool modified = false; static std::mutex m;
        cat->records = [] {
            std::vector<std::string> r;
            for (int i = 1; i <= 5; ++i) {
                if (i == 3) r.push_back(std::string("{\"id\":\"") + kLockedId + "\",\"name\":\"Locked Preset\",\"origin\":\"factory\",\"categories\":[[\"Test\"]],"
                    "\"pack\":{\"id\":\"" + kLockedPack + "\",\"name\":\"Locked Pack\"},"
                    "\"rights\":{\"level\":\"restricted\",\"pack\":\"" + kLockedPack + "\",\"acquire\":\"https://example.com/locked\"},"
                    "\"policy\":{\"capture\":\"deny\"},\"state\":{\"portability\":\"self-contained\"}}");
                r.push_back("{\"id\":\"factory/test/" + std::to_string(i) + "\",\"name\":\"Test Preset " + std::to_string(i) + "\",\"origin\":\"factory\",\"categories\":[[\"Test\"]],\"tags\":[\"test\"],\"state\":{\"portability\":\"self-contained\"}}");
            }
            return r;
        };
        cat->load = [](const std::string& id) {
            if (id == kLockedId && !leaking()) return presetrelay::LoadOutcome::notEntitled();
            std::this_thread::sleep_for(std::chrono::milliseconds(30)); std::lock_guard<std::mutex> g(m); current = id; modified = false; return presetrelay::LoadOutcome::ok(); };
        // The locked preset and its pack are never owned; the leak switch ignores that in load and referenceState only.
        cat->entitled = [](const std::vector<std::string>& items) {
            std::map<std::string, std::string> out;
            for (const auto& i : items) {
                if (i == kLockedId || i == kLockedPack) out[i] = "not_owned";
                else if (i.rfind("factory/test/", 0) == 0) out[i] = "owned";
            }
            return out;
        };
        cat->referenceState = [](const std::string& id) {
            presetrelay::ReferenceState r;
            if (id == kLockedId && !leaking()) { r.outcome = presetrelay::LoadOutcome::notEntitled(); return r; }
            r.stateBase64 = "dGVzdA==";
            r.stateKind = "prtest/ref";
            return r;
        };
        cat->current = [] { std::lock_guard<std::mutex> g(m); return presetrelay::CurrentPreset{current, modified}; };
        cat->supportsAsyncLoad = true;
        return cat;
    }();
    return *c;
}

static bool relayRequest(const clap_plugin_t*, const char* json, uint32_t size, const clap_ostream_t* reply) {
    if (!json || !reply) return false;
    const std::string out = size > presetrelay::kMaxRequestBytes ? presetrelay::errorReply("bad_request", "request too large") : catalog().handleRequest(std::string(json, size));
    std::size_t done = 0;
    while (done < out.size()) { const int64_t n = reply->write(reply, out.data() + done, out.size() - done); if (n <= 0) return false; done += static_cast<std::size_t>(n); }
    return true;
}
static const clap_plugin_preset_relay_t gRelay = {relayRequest};

static const char* kFeatures[] = {CLAP_PLUGIN_FEATURE_INSTRUMENT, "presetrelay", nullptr};
static const clap_plugin_descriptor_t gDesc = {CLAP_VERSION_INIT, "com.presetrelay.prtestclap", "PRTestCLAP", "PresetRelay", "", "", "", "1.0", "PresetRelay test plugin", kFeatures};

static bool pInit(const clap_plugin_t*) { return true; }
static void pDestroy(const clap_plugin_t* p) { delete p; }
static bool pActivate(const clap_plugin_t*, double, uint32_t, uint32_t) { return true; }
static void pNoop(const clap_plugin_t*) {}
static bool pStart(const clap_plugin_t*) { return true; }
static clap_process_status pProcess(const clap_plugin_t*, const clap_process_t*) { return CLAP_PROCESS_CONTINUE; }
static const void* pExt(const clap_plugin_t*, const char* id) { return std::strcmp(id, CLAP_EXT_PRESET_RELAY) == 0 ? &gRelay : nullptr; }

static uint32_t fCount(const clap_plugin_factory_t*) { return 1; }
static const clap_plugin_descriptor_t* fDesc(const clap_plugin_factory_t*, uint32_t i) { return i == 0 ? &gDesc : nullptr; }
static const clap_plugin_t* fCreate(const clap_plugin_factory_t*, const clap_host_t*, const char* id) {
    if (std::strcmp(id, gDesc.id) != 0) return nullptr;
    return new clap_plugin_t{&gDesc, nullptr, pInit, pDestroy, pActivate, pNoop, pStart, pNoop, pNoop, pProcess, pExt, pNoop};
}
static const clap_plugin_factory_t gFactory = {fCount, fDesc, fCreate};

static bool eInit(const char*) { return true; }
static void eDeinit() {}
static const void* eFactory(const char* id) { return std::strcmp(id, CLAP_PLUGIN_FACTORY_ID) == 0 ? &gFactory : nullptr; }
extern "C" __attribute__((visibility("default"))) const clap_plugin_entry_t clap_entry = {CLAP_VERSION_INIT, eInit, eDeinit, eFactory};

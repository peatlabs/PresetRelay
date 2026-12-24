// SPDX-License-Identifier: Apache-2.0
// Host test for the PresetRelay VST3 doorway: loads a .vst3, creates its component and edit controller, asks the controller for
// IPresetRelay through queryInterface and runs requests against it.
//   vst3check "/path/Plugin.vst3"
//   vst3check --selftest        exercises Slot and Doorway with a mock handler; needs no plugin
// Build (from dev/testhost/; VST3_SDK is the folder holding pluginterfaces/ and public.sdk/, JUCE ships one):
//   clang++ -std=c++17 -O1 -I../../plugin/sdk/cpp -I../../plugin/sdk/vst3 -I"$VST3_SDK" vst3check.cpp "$VST3_SDK/pluginterfaces/base/funknown.cpp" \
//     "$VST3_SDK/pluginterfaces/base/coreiids.cpp" "$VST3_SDK/public.sdk/source/vst/vstinitiids.cpp" -framework CoreFoundation -o vst3check
#include <CoreFoundation/CoreFoundation.h>
#include <pluginterfaces/base/ibstream.h>
#include <pluginterfaces/base/ipluginbase.h>
#include <pluginterfaces/vst/ivstcomponent.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>
#include <pluginterfaces/vst/ivsthostapplication.h>
#include <pluginterfaces/vst/ivstmessage.h>

#include <chrono>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "PresetRelay_VST3.h"

using namespace Steinberg;
namespace pr = presetrelay::vst3;

static int failures = 0;
static void check(const std::string& name, bool ok, const std::string& detail = "") {
    std::printf("  %s %s %s\n", ok ? "PASS" : "FAIL", name.c_str(), detail.c_str());
    if (!ok) ++failures;
}

class MemStream : public IBStream {
public:
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IBStream::iid)) { *obj = this; return kResultOk; }
        *obj = nullptr; return kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }
    tresult PLUGIN_API read(void* buffer, int32 n, int32* read) override {
        const int32 k = std::min<int32>(n, static_cast<int32>(data.size() - pos));
        std::memcpy(buffer, data.data() + pos, static_cast<size_t>(k)); pos += static_cast<size_t>(k); if (read) *read = k; return kResultOk;
    }
    tresult PLUGIN_API write(void* buffer, int32 n, int32* written) override {
        data.insert(data.end(), static_cast<char*>(buffer), static_cast<char*>(buffer) + n); if (written) *written = n; return kResultOk;
    }
    tresult PLUGIN_API seek(int64, int32, int64*) override { return kNotImplemented; }
    tresult PLUGIN_API tell(int64* p) override { if (p) *p = static_cast<int64>(data.size()); return kResultOk; }
    std::vector<char> data; size_t pos = 0;
};

class HostApp : public Vst::IHostApplication {
public:
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, Vst::IHostApplication::iid)) { *obj = this; return kResultOk; }
        *obj = nullptr; return kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }
    tresult PLUGIN_API getName(Vst::String128 name) override { const char16_t n[] = u"PresetRelay vst3check"; std::memcpy(name, n, sizeof n); return kResultOk; }
    tresult PLUGIN_API createInstance(TUID, TUID, void** obj) override { *obj = nullptr; return kNotImplemented; }
};

static std::string call(pr::IPresetRelay* b, const std::string& req, tresult* rc = nullptr) {
    MemStream out;
    const tresult r = b->request(req.data(), static_cast<int32>(req.size()), &out);
    if (rc) *rc = r;
    // drop whitespace outside strings so the checks below do not depend on how the plugin formats its JSON
    std::string raw(out.data.begin(), out.data.end()), compact;
    bool inStr = false, esc = false;
    for (char c : raw) {
        if (inStr) { compact += c; if (esc) esc = false; else if (c == '\\') esc = true; else if (c == '"') inStr = false; }
        else if (c == '"') { inStr = true; compact += c; }
        else if (c != ' ' && c != '\n' && c != '\t' && c != '\r') compact += c;
    }
    return compact;
}
static bool has(const std::string& s, const char* needle) { return s.find(needle) != std::string::npos; }
static size_t count(const std::string& s, const char* needle) { size_t n = 0, p = 0; while ((p = s.find(needle, p)) != std::string::npos) { ++n; p += std::strlen(needle); } return n; }
static std::string field(const std::string& s, const char* key) {   // first "key":"value" string value
    const std::string k = std::string("\"") + key + "\":\"";
    const auto p = s.find(k); if (p == std::string::npos) return {};
    const auto e = s.find('"', p + k.size()); return s.substr(p + k.size(), e - p - k.size());
}

// A Handler that answers from a table of behaviours, for the self test.
class MockHandler : public presetrelay::Handler {
public:
    std::atomic<int> mode{0};   // 0 hello, 1 empty reply, 2 throws, 3 slow
    std::atomic<int> running{0};
    std::string handleRequest(const std::string&) override {
        ++running;
        struct Done { std::atomic<int>& r; ~Done() { --r; } } done{running};
        if (mode == 1) return std::string();
        if (mode == 2) throw std::runtime_error("boom");
        if (mode == 3) std::this_thread::sleep_for(std::chrono::milliseconds(3000));
        return "{\"ok\":true,\"relay\":1}";
    }
};

static int selfTest() {
    auto handler = std::make_shared<MockHandler>();
    auto slot = std::make_shared<pr::Slot>(handler.get());
    void* obj = nullptr;
    check("a null obj is refused", pr::query(slot, pr::kInterfaceId, nullptr) == kInvalidArgument);
    TUID other = INLINE_UID(0x12345678, 0x12345678, 0x12345678, 0x12345678);
    check("an unrelated id is kNoInterface", pr::query(slot, other, &obj) == kNoInterface && obj == nullptr);
    check("no slot is kNoInterface", pr::query(nullptr, pr::kInterfaceId, &obj) == kNoInterface);
    check("the interface id gives a doorway", pr::query(slot, pr::kInterfaceId, &obj) == kResultOk && obj != nullptr);
    auto* relay = static_cast<pr::IPresetRelay*>(obj);
    void* again = nullptr;
    check("queryInterface on the doorway: null obj refused, FUnknown id answered", relay->queryInterface(pr::kInterfaceId, nullptr) == kInvalidArgument && relay->queryInterface(pr::kFUnknownId, &again) == kResultOk);
    if (again) static_cast<pr::IPresetRelay*>(again)->release();
    MemStream out;
    check("a null stream, a null request and a negative size are kInvalidArgument", relay->request("{}", 2, nullptr) == kInvalidArgument && relay->request(nullptr, 2, &out) == kInvalidArgument && relay->request("{}", -1, &out) == kInvalidArgument);
    tresult rc = kResultOk;
    check("hello is answered", has(call(relay, R"({"op":"hello"})", &rc), "\"relay\":1") && rc == kResultOk);
    handler->mode = 1;
    check("an empty reply becomes a failed error", has(call(relay, R"({"op":"hello"})"), "\"failed\""));
    handler->mode = 2;
    check("a handler that throws becomes a failed error and nothing crosses the interface", has(call(relay, R"({"op":"hello"})"), "\"failed\""));
    handler->mode = 0;
    check("an oversized request is bad_request", has(call(relay, "{\"op\":\"get\",\"id\":\"" + std::string(70 * 1024, 'x') + "\"}"), "bad_request"));

    handler->mode = 3;
    std::thread slow([&] { call(relay, R"({"op":"hello"})"); });
    while (handler->running == 0) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    const auto t0 = std::chrono::steady_clock::now();
    slot->clear();
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
    check("clear waits for the request in flight, but only a bounded time", ms >= 1500 && ms < 2900, std::to_string(ms) + " ms");
    slow.join();
    handler->mode = 0;
    check("after clear the doorway reports the plugin gone", (call(relay, R"({"op":"hello"})", &rc), rc == kResultFalse));
    const auto t1 = std::chrono::steady_clock::now();
    slot->clear();
    check("clear with nothing in flight returns at once", std::chrono::steady_clock::now() - t1 < std::chrono::milliseconds(100));
    relay->release();

    auto handler2 = std::make_shared<MockHandler>();
    auto slot2 = std::make_shared<pr::Slot>(handler2.get());
    void* obj2 = nullptr;
    pr::query(slot2, pr::kInterfaceId, &obj2);
    auto* relay2 = static_cast<pr::IPresetRelay*>(obj2);
    std::atomic<int> okReplies{0};
    std::vector<std::thread> ts;
    for (int i = 0; i < 4; ++i) ts.emplace_back([&] { for (int k = 0; k < 50; ++k) if (has(call(relay2, R"({"op":"hello"})"), "\"relay\":1")) ++okReplies; });
    for (auto& t : ts) t.join();
    check("concurrent requests are all answered", okReplies == 200, std::to_string(okReplies.load()));
    relay2->release();
    std::printf(failures == 0 ? "ALL PASSED\n" : "%d FAILED\n", failures);
    return failures == 0 ? 0 : 1;
}

int main(int argc, char** argv) {
    if (argc >= 2 && std::strcmp(argv[1], "--selftest") == 0) return selfTest();
    if (argc < 2) { std::fprintf(stderr, "usage: vst3check /path/Plugin.vst3 | --selftest\n"); return 2; }
    CFStringRef path = CFStringCreateWithCString(nullptr, argv[1], kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, path, kCFURLPOSIXPathStyle, true);
    CFBundleRef bundle = CFBundleCreate(nullptr, url);
    if (!bundle || !CFBundleLoadExecutable(bundle)) { std::fprintf(stderr, "cannot load bundle\n"); return 2; }
    using BundleEntry = bool (*)(CFBundleRef);
    using GetFactory = IPluginFactory* (*)();
    if (auto entry = reinterpret_cast<BundleEntry>(CFBundleGetFunctionPointerForName(bundle, CFSTR("bundleEntry")))) entry(bundle);
    auto getFactory = reinterpret_cast<GetFactory>(CFBundleGetFunctionPointerForName(bundle, CFSTR("GetPluginFactory")));
    if (!getFactory) { std::fprintf(stderr, "no GetPluginFactory\n"); return 2; }
    IPluginFactory* factory = getFactory();
    HostApp host;
    TUID componentCid{};
    bool found = false;
    for (int32 i = 0; i < factory->countClasses() && !found; ++i) {
        PClassInfo info;
        if (factory->getClassInfo(i, &info) == kResultOk && std::strcmp(info.category, "Audio Module Class") == 0) { std::memcpy(componentCid, info.cid, sizeof(TUID)); found = true; }
    }
    check("the module has an audio effect class", found);
    if (!found) return 1;
    Vst::IComponent* component = nullptr;
    check("component created", factory->createInstance(componentCid, Vst::IComponent::iid, reinterpret_cast<void**>(&component)) == kResultOk && component);
    if (!component) return 1;
    component->initialize(&host);
    TUID controllerCid{};
    Vst::IEditController* controller = nullptr;
    if (component->getControllerClassId(controllerCid) == kResultOk)
        factory->createInstance(controllerCid, Vst::IEditController::iid, reinterpret_cast<void**>(&controller));
    else component->queryInterface(Vst::IEditController::iid, reinterpret_cast<void**>(&controller));
    check("edit controller created", controller != nullptr);
    if (!controller) return 1;
    controller->initialize(&host);
    // a real host connects the two halves; JUCE's controller finds its processor through that connection
    Vst::IConnectionPoint *cpComp = nullptr, *cpCtrl = nullptr;
    component->queryInterface(Vst::IConnectionPoint::iid, reinterpret_cast<void**>(&cpComp));
    controller->queryInterface(Vst::IConnectionPoint::iid, reinterpret_cast<void**>(&cpCtrl));
    if (cpComp && cpCtrl) { cpComp->connect(cpCtrl); cpCtrl->connect(cpComp); }
    check("component and controller connected", cpComp && cpCtrl);

    pr::IPresetRelay* relay = nullptr;
    const tresult q = controller->queryInterface(pr::kInterfaceId, reinterpret_cast<void**>(&relay));
    check("the edit controller answers the PresetRelay interface", q == kResultOk && relay);
    pr::IPresetRelay* onComponent = nullptr;
    check("the component does not (the doorway is on the controller)", component->queryInterface(pr::kInterfaceId, reinterpret_cast<void**>(&onComponent)) != kResultOk);
    TUID other = INLINE_UID(0x12345678, 0x12345678, 0x12345678, 0x12345678);
    void* none = nullptr;
    check("an unrelated interface id is refused", controller->queryInterface(other, &none) != kResultOk);
    if (!relay) return 1;

    const std::string hello = call(relay, R"({"op":"hello","v":1})");
    check("hello returns an integer relay", has(hello, "\"relay\":1"), "(" + hello.substr(0, 90) + "...)");
    check("hello names the plugin and a level", has(hello, "\"plugin\"") && !field(hello, "access").empty(), "(access " + field(hello, "access") + ")");
    // list pages to the end
    size_t listed = 0; std::string cursor; int pages = 0; std::string firstId;
    for (; pages < 100000;) {
        std::string rq = R"({"op":"list","limit":500)"; if (!cursor.empty()) rq += ",\"cursor\":\"" + cursor + "\""; rq += "}";
        const std::string r = call(relay, rq);
        if (!has(r, "\"ok\":true")) break;
        if (firstId.empty()) firstId = field(r, "id");
        listed += count(r, "\"origin\":"); ++pages;   // one origin per record
        cursor = field(r, "next"); if (cursor.empty()) break;
    }
    check("list pages through the catalog", listed > 0 && pages >= 1, "(" + std::to_string(listed) + " records in " + std::to_string(pages) + " pages)");
    const std::string got = call(relay, "{\"op\":\"get\",\"id\":\"" + firstId + "\"}");
    check("get returns the first listed id", has(got, "\"ok\":true") && has(got, firstId.c_str()));
    check("get of an unknown id is not_found", has(call(relay, R"({"op":"get","id":"nope/nope"})"), "not_found"));
    const std::string loaded = call(relay, "{\"op\":\"load\",\"id\":\"" + firstId + "\"}");
    check("load of the first id succeeds", has(loaded, "\"ok\":true"), "(" + loaded.substr(0, 120) + ")");
    tresult rc = kResultOk;
    const std::string big = call(relay, "{\"op\":\"get\",\"id\":\"" + std::string(70 * 1024, 'x') + "\"}", &rc);
    check("an oversized request is refused as bad_request", has(big, "bad_request"));
    check("no op is bad_request", has(call(relay, "{}"), "bad_request") || has(call(relay, "{}"), "unsupported"));
    relay->release();
    controller->terminate(); component->terminate();
    std::printf(failures == 0 ? "ALL PASSED\n" : "%d FAILED\n", failures);
    std::fflush(stdout);
    _exit(failures == 0 ? 0 : 1);   // do not run plugin teardown (some plugins abort during unload)
}

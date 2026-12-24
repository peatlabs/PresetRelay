// SPDX-License-Identifier: Apache-2.0
// relaycheck <plugin> [--no-load] [--no-throttle] [--wait seconds] [--log file]
// Opens a .vst3, .clap, .component (Audio Unit v2) or an .app / .appex holding an Audio Unit v3 extension the way a
// host would, speaks that format's doorway and runs the format-independent checks in checks.h.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "PresetRelay.h"
#include "checks.h"

#if __has_include(<pluginterfaces/base/funknown.h>)
#define RELAYCHECK_VST3 1
#include <pluginterfaces/base/ibstream.h>
#include <pluginterfaces/base/ipluginbase.h>
#include <pluginterfaces/vst/ivstcomponent.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>
#include <pluginterfaces/vst/ivsthostapplication.h>
#include <pluginterfaces/vst/ivstmessage.h>
#include "PresetRelay_VST3.h"
#endif
#if __has_include(<clap/clap.h>)
#define RELAYCHECK_CLAP 1
#include <clap/clap.h>
#include "preset_relay.h"
#endif

using relaycheck::Call;
using relaycheck::Options;

static const char* const kBadRequest = "{\"ok\":false,\"error\":{\"code\":\"bad_request\"}}";

static NSString* ns(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()]; }
static std::string cs(NSString* s) { return s ? std::string([s UTF8String]) : std::string(); }
static NSDictionary* jsonObject(const std::string& s) {
    NSData* d = [NSData dataWithBytes:s.data() length:s.size()];
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}
static std::string jsonString(id o) {
    if (!o) return std::string();
    NSData* d = [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingWithoutEscapingSlashes error:nil];
    return d ? std::string(static_cast<const char*>(d.bytes), d.length) : std::string();
}
static uint32_t fourCC(NSString* s) {
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) v = (v << 8) | (i < (int)s.length ? [s characterAtIndex:i] & 0xFF : ' ');
    return v;
}
static bool hasSuffix(const std::string& path, const std::string& suffix) {
    std::string p = path;
    while (p.size() > 1 && p.back() == '/') p.pop_back();
    return p.size() >= suffix.size() && p.compare(p.size() - suffix.size(), suffix.size(), suffix) == 0;
}

static bool auDescriptionFromPlist(NSString* plistPath, AudioComponentDescription& desc) {
    NSDictionary* info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    NSArray* comps = info[@"AudioComponents"];
    if (!comps) comps = info[@"NSExtension"][@"NSExtensionAttributes"][@"AudioComponents"];
    if (![comps count]) return false;
    NSDictionary* c = comps[0];
    desc = {fourCC(c[@"type"]), fourCC(c[@"subtype"]), fourCC(c[@"manufacturer"]), 0, 0};
    return true;
}

static NSString* infoPlistFor(NSString* base) {
    NSString* plist = [base stringByAppendingPathComponent:@"Contents/Info.plist"];
    if (![base hasSuffix:@".app"]) return plist;
    NSString* dir = [base stringByAppendingPathComponent:@"Contents/PlugIns"];
    for (NSString* p in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil])
        if ([p hasSuffix:@".appex"])
            return [[dir stringByAppendingPathComponent:p] stringByAppendingPathComponent:@"Contents/Info.plist"];
    return plist;
}

// The top-level key "PresetRelay" of the state dictionary AUAudioUnit.fullState returns (spec E.4), plus its "name" and
// the current preset name (spec E.5), as relaycheck::StateRead.
static relaycheck::StateRead readMarkerState(AUAudioUnit* au) {
    relaycheck::StateRead r;
    @try {
        NSDictionary<NSString*, id>* state = au.fullState;
        if (!state) { r.why = "fullState is nil"; return r; }
        r.available = true;
        id nm = state[@"name"];
        if ([nm isKindOfClass:[NSString class]]) { r.hasStateName = true; r.stateName = cs(nm); }
        NSString* pn = au.currentPreset.name;
        if (pn) { r.hasPresetName = true; r.presetName = cs(pn); }
        id v = state[@"PresetRelay"];
        if (!v) return r;
        r.present = true;
        r.json = [NSJSONSerialization isValidJSONObject:@[v]] ? jsonString(v) : std::string();
        if (r.json.empty()) r.json = "\"<not JSON>\"";
    } @catch (NSException* e) {
        r.available = false;
        r.why = cs(e.reason);
    }
    return r;
}

// Audio Unit v2 runs in-process on the main run loop (spec 4.3); v3 uses the message channel.
static int checkAudioUnit(const std::string& path, bool isV2, const Options& opt) {
    NSString* plist = infoPlistFor(ns(path));
    AudioComponentDescription desc{};
    if (!auDescriptionFromPlist(plist, desc)) {
        std::fprintf(stderr, "cannot read AudioComponents from %s\n", cs(plist).c_str());
        return 2;
    }
    if (isV2) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // An AVAudioUnit gives both the Audio Unit v2 handle for the property and AUAudioUnit.fullState for the
            // state.
            __block AVAudioUnit* unit = nil;
            __block bool done = false;
            [AVAudioUnit instantiateWithComponentDescription:desc
                                                     options:kAudioComponentInstantiation_LoadInProcess
                                           completionHandler:^(AVAudioUnit* u, NSError*) { unit = u; done = true; }];
            while (!done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
            AudioComponentInstance inst = unit ? unit.audioUnit : nullptr;
            if (!inst) {
                std::fprintf(stderr, "cannot instantiate the Audio Unit (is it installed in "
                                     "~/Library/Audio/Plug-Ins/Components?)\n");
                exit(2);
            }
            Options withState = opt;
            AUAudioUnit* au = unit.AUAudioUnit;
            withState.readState = [au] { return readMarkerState(au); };
            Call call = [&](const std::string& req) -> std::string {
                NSDictionary* d = jsonObject(req);
                if (!d) return kBadRequest;   // the property carries dictionaries, so malformed JSON cannot be sent
                CFDictionaryRef cf = (__bridge CFDictionaryRef)d;
                if (AudioUnitSetProperty(inst, presetrelay::kAUPropertyID, kAudioUnitScope_Global, 0, &cf,
                                         sizeof(cf)) != noErr)
                    return std::string();
                CFDictionaryRef out = nullptr;
                UInt32 sz = sizeof(out);
                if (AudioUnitGetProperty(inst, presetrelay::kAUPropertyID, kAudioUnitScope_Global, 0, &out, &sz) !=
                        noErr || !out)
                    return std::string();
                return jsonString((__bridge_transfer NSDictionary*)out);
            };
            std::printf("Audio Unit v2 (property %u), in-process. This tests the copy the system has registered with "
                        "this identity, not necessarily the path given; install your build first.\n",
                        presetrelay::kAUPropertyID);
            const int rc = relaycheck::runChecks(call, withState);
            std::fflush(stdout);
            _exit(rc == 0 ? 0 : 1);   // skip plugin teardown
        });
        CFRunLoopRun();
        return 2;
    }
    __block int result = 2;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [AVAudioUnit instantiateWithComponentDescription:desc
                                             options:kAudioComponentInstantiation_LoadOutOfProcess
                                   completionHandler:^(AVAudioUnit* unit, NSError* err) {
        if (!unit) {
            std::fprintf(stderr, "cannot instantiate the Audio Unit v3 (is the app installed and its extension "
                                 "registered?): %s\n", cs(err.localizedDescription).c_str());
            dispatch_semaphore_signal(done);
            return;
        }
        id<AUMessageChannel> ch = [unit.AUAudioUnit messageChannelFor:@"presetrelay.v1"];
        Call call = [&](const std::string& req) -> std::string {
            NSDictionary* d = jsonObject(req);
            return d ? jsonString([ch callAudioUnit:d]) : std::string(kBadRequest);
        };
        std::printf("Audio Unit v3 (message channel \"presetrelay.v1\"), out of process\n");
        Options withState = opt;
        AUAudioUnit* au = unit.AUAudioUnit;
        withState.readState = [au] { return readMarkerState(au); };
        result = relaycheck::runChecks(call, withState) == 0 ? 0 : 1;
        dispatch_semaphore_signal(done);
    }];
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW))
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    return result;
}

#ifdef RELAYCHECK_VST3
using namespace Steinberg;
namespace pr = presetrelay::vst3;
namespace {
class MemStream : public IBStream {
public:
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) || FUnknownPrivate::iidEqual(iid, IBStream::iid)) {
            *obj = this;
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }
    tresult PLUGIN_API read(void*, int32, int32*) override { return kNotImplemented; }
    tresult PLUGIN_API write(void* b, int32 n, int32* w) override {
        data.append(static_cast<char*>(b), static_cast<size_t>(n));
        if (w) *w = n;
        return kResultOk;
    }
    tresult PLUGIN_API seek(int64, int32, int64*) override { return kNotImplemented; }
    tresult PLUGIN_API tell(int64* p) override {
        if (p) *p = static_cast<int64>(data.size());
        return kResultOk;
    }
    std::string data;
};
class HostApp : public Vst::IHostApplication {
public:
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) override {
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid) ||
            FUnknownPrivate::iidEqual(iid, Vst::IHostApplication::iid)) {
            *obj = this;
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() override { return 1; }
    uint32 PLUGIN_API release() override { return 1; }
    tresult PLUGIN_API getName(Vst::String128 n) override {
        const char16_t s[] = u"relaycheck";
        std::memcpy(n, s, sizeof s);
        return kResultOk;
    }
    tresult PLUGIN_API createInstance(TUID, TUID, void** o) override {
        *o = nullptr;
        return kNotImplemented;
    }
};
}  // namespace

static int checkVST3(const std::string& path, const Options& opt) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, (__bridge CFStringRef)ns(path), kCFURLPOSIXPathStyle,
                true);
        CFBundleRef bundle = CFBundleCreate(nullptr, url);
        if (!bundle || !CFBundleLoadExecutable(bundle)) {
            std::fprintf(stderr, "cannot load the VST3 bundle\n");
            exit(2);
        }
        if (auto entry = reinterpret_cast<bool (*)(CFBundleRef)>(
                CFBundleGetFunctionPointerForName(bundle, CFSTR("bundleEntry"))))
            entry(bundle);
        auto getFactory = reinterpret_cast<IPluginFactory* (*)()>(
            CFBundleGetFunctionPointerForName(bundle, CFSTR("GetPluginFactory")));
        if (!getFactory) {
            std::fprintf(stderr, "no GetPluginFactory\n");
            exit(2);
        }
        IPluginFactory* factory = getFactory();
        static HostApp host;
        TUID cid{};
        bool found = false;
        for (int32 i = 0; i < factory->countClasses() && !found; ++i) {
            PClassInfo info;
            if (factory->getClassInfo(i, &info) == kResultOk && std::strcmp(info.category, "Audio Module Class") == 0) {
                std::memcpy(cid, info.cid, sizeof(TUID));
                found = true;
            }
        }
        Vst::IComponent* comp = nullptr;
        Vst::IEditController* ctrl = nullptr;
        if (!found || factory->createInstance(cid, Vst::IComponent::iid,
                reinterpret_cast<void**>(&comp)) != kResultOk ||
            !comp) {
            std::fprintf(stderr, "no audio component\n");
            exit(2);
        }
        comp->initialize(&host);
        TUID ccid{};
        if (comp->getControllerClassId(ccid) == kResultOk)
            factory->createInstance(ccid, Vst::IEditController::iid, reinterpret_cast<void**>(&ctrl));
        else
            comp->queryInterface(Vst::IEditController::iid, reinterpret_cast<void**>(&ctrl));
        if (!ctrl) {
            std::fprintf(stderr, "no edit controller\n");
            exit(2);
        }
        ctrl->initialize(&host);
        Vst::IConnectionPoint *a = nullptr, *b = nullptr;
        comp->queryInterface(Vst::IConnectionPoint::iid, reinterpret_cast<void**>(&a));
        ctrl->queryInterface(Vst::IConnectionPoint::iid, reinterpret_cast<void**>(&b));
        if (a && b) {
            a->connect(b);
            b->connect(a);
        }
        pr::IPresetRelay* relay = nullptr;
        if (ctrl->queryInterface(pr::kInterfaceId, reinterpret_cast<void**>(&relay)) != kResultOk || !relay) {
            std::printf("FAIL  the edit controller does not answer the PresetRelay interface (spec 4.4)\n");
            std::fflush(stdout);
            _exit(1);
        }
        Call call = [&](const std::string& req) {
            MemStream out;
            if (relay->request(req.data(), static_cast<int32>(req.size()), &out) != kResultOk) return std::string();
            return out.data;
        };
        std::printf("VST3 (IPresetRelay on the edit controller), in-process\n");
        const int r = relaycheck::runChecks(call, opt);
        std::fflush(stdout);
        _exit(r == 0 ? 0 : 1);   // skip plugin teardown: some plugins abort while unloading
    });
    CFRunLoopRun();
    return 2;
}
#endif

#ifdef RELAYCHECK_CLAP
namespace {
struct Sink {
    clap_ostream_t stream;
    std::string data;
};
int64_t sinkWrite(const clap_ostream_t* st, const void* buf, uint64_t n) {
    static_cast<Sink*>(st->ctx)->data.append(static_cast<const char*>(buf), static_cast<size_t>(n));
    return static_cast<int64_t>(n);
}
const void* noExtension(const clap_host_t*, const char*) { return nullptr; }
void hostRequestNoop(const clap_host_t*) {}
}  // namespace

static int checkCLAP(const std::string& path, const Options& opt) {
    CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, (__bridge CFStringRef)ns(path), kCFURLPOSIXPathStyle, true);
    CFBundleRef bundle = CFBundleCreate(nullptr, url);
    if (!bundle || !CFBundleLoadExecutable(bundle)) {
        std::fprintf(stderr, "cannot load the CLAP bundle\n");
        return 2;
    }
    auto* entry = static_cast<const clap_plugin_entry_t*>(CFBundleGetDataPointerForName(bundle, CFSTR("clap_entry")));
    if (!entry || !entry->init(path.c_str())) {
        std::fprintf(stderr, "no usable clap_entry\n");
        return 2;
    }
    auto* factory = static_cast<const clap_plugin_factory_t*>(entry->get_factory(CLAP_PLUGIN_FACTORY_ID));
    if (!factory || factory->get_plugin_count(factory) == 0) {
        std::fprintf(stderr, "no plugin in the factory\n");
        return 2;
    }
    static const clap_host_t host = {CLAP_VERSION_INIT, nullptr, "relaycheck", "PresetRelay", "", "1.0",
                                     noExtension, hostRequestNoop, hostRequestNoop, hostRequestNoop};
    const clap_plugin_descriptor_t* desc = factory->get_plugin_descriptor(factory, 0);
    const clap_plugin_t* plugin = factory->create_plugin(factory, &host, desc->id);
    if (!plugin || !plugin->init(plugin)) {
        std::fprintf(stderr, "cannot create the plugin\n");
        return 2;
    }
    bool advertised = false;
    for (const char* const* f = desc->features; f && *f; ++f)
        if (std::strcmp(*f, CLAP_PLUGIN_FEATURE_PRESET_RELAY) == 0) advertised = true;
    auto* ext = static_cast<const clap_plugin_preset_relay_t*>(plugin->get_extension(plugin, CLAP_EXT_PRESET_RELAY));
    if (!ext) {
        std::printf("FAIL  the plugin does not return the \"presetrelay/1\" extension (spec 4.5)\n");
        return 1;
    }
    Sink sink;
    sink.stream.ctx = &sink;
    sink.stream.write = sinkWrite;
    Call call = [&](const std::string& req) {
        sink.data.clear();
        if (!ext->request(plugin, req.data(), static_cast<uint32_t>(req.size()), &sink.stream)) return std::string();
        return sink.data;
    };
    std::printf("CLAP (extension \"presetrelay/1\"), in-process%s\n",
                advertised ? "; advertises the \"presetrelay\" feature"
                           : "; does not list the \"presetrelay\" feature in its descriptor");
    const int r = relaycheck::runChecks(call, opt);
    std::fflush(stdout);
    _exit(r == 0 ? 0 : 1);
}
#endif

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc < 2) {
            std::fprintf(stderr, "usage: relaycheck <plugin.vst3 | plugin.clap | plugin.component | App.app | "
                                 "Ext.appex> [--no-load] [--no-throttle] [--wait seconds] [--log file]\n");
            return 2;
        }
        const std::string path = argv[1];
        Options opt;
        for (int i = 2; i < argc; ++i) {
            if (!std::strcmp(argv[i], "--no-load")) opt.load = false;
            else if (!std::strcmp(argv[i], "--no-throttle")) opt.throttle = false;
            else if (!std::strcmp(argv[i], "--wait") && i + 1 < argc) opt.waitSeconds = std::atoi(argv[++i]);
            else if (!std::strcmp(argv[i], "--log") && i + 1 < argc) opt.logPath = argv[++i];
            else { std::fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
        }
        std::printf("relaycheck %s\n", path.c_str());
        if (hasSuffix(path, ".component")) return checkAudioUnit(path, true, opt);
        if (hasSuffix(path, ".app") || hasSuffix(path, ".appex")) return checkAudioUnit(path, false, opt);
#ifdef RELAYCHECK_VST3
        if (hasSuffix(path, ".vst3")) return checkVST3(path, opt);
#endif
#ifdef RELAYCHECK_CLAP
        if (hasSuffix(path, ".clap")) return checkCLAP(path, opt);
#endif
        std::fprintf(stderr, "unsupported plugin type (or relaycheck was built without that format's SDK headers)\n");
        return 2;
    }
}

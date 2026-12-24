// SPDX-License-Identifier: Apache-2.0
// Minimal AUv2 "plugin" that implements the PresetRelay property doorway (spec 4.3). It produces no sound.
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <string.h>

enum { kPCProperty = 1346457454 };

typedef struct {
    AudioComponentPlugInInterface iface;
    AudioComponentInstance ci;
    Float64 sampleRate; UInt32 maxFrames; Boolean inited;
    AudioStreamBasicDescription fmt;
    CFDictionaryRef response;
} Inst;

static CFDictionaryRef makeResponse(CFDictionaryRef req) {
    CFStringRef keys[3] = { CFSTR("ok"), CFSTR("relay"), CFSTR("echoedOp") };
    CFStringRef op = req ? (CFStringRef)CFDictionaryGetValue(req, CFSTR("op")) : NULL;
    int one = 1; CFNumberRef n1 = CFNumberCreate(NULL, kCFNumberIntType, &one);
    const void *vals[3] = { kCFBooleanTrue, n1, op ? op : CFSTR("none") };
    CFDictionaryRef d = CFDictionaryCreate(NULL, (const void **)keys, vals, 3,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(n1); return d;
}

static OSStatus Open(void *self, AudioComponentInstance ci) {
    Inst *i = (Inst *)self; i->ci = ci; i->sampleRate = 44100; i->maxFrames = 1156;
    memset(&i->fmt, 0, sizeof i->fmt);
    i->fmt.mSampleRate = 44100; i->fmt.mFormatID = kAudioFormatLinearPCM;
    i->fmt.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    i->fmt.mBytesPerPacket = 4; i->fmt.mFramesPerPacket = 1; i->fmt.mBytesPerFrame = 4;
    i->fmt.mChannelsPerFrame = 2; i->fmt.mBitsPerChannel = 32;
    i->response = makeResponse(NULL); return noErr;
}
static OSStatus Close(void *self) { Inst *i = self; if (i->response) CFRelease(i->response); free(i); return noErr; }

static OSStatus Initialize(void *self) { ((Inst *)self)->inited = true; return noErr; }
static OSStatus Uninitialize(void *self) { ((Inst *)self)->inited = false; return noErr; }

static OSStatus GetPropertyInfo(void *self, AudioUnitPropertyID id, AudioUnitScope s, AudioUnitElement e,
                                UInt32 *size, Boolean *w) {
    switch (id) {
    case kPCProperty: *size = sizeof(CFPropertyListRef); *w = true; return noErr;
    case kAudioUnitProperty_StreamFormat: *size = sizeof(AudioStreamBasicDescription); *w = true; return noErr;
    case kAudioUnitProperty_SampleRate: *size = sizeof(Float64); *w = true; return noErr;
    case kAudioUnitProperty_MaximumFramesPerSlice: *size = sizeof(UInt32); *w = true; return noErr;
    case kAudioUnitProperty_ElementCount: *size = sizeof(UInt32); *w = false; return noErr;
    case kAudioUnitProperty_ParameterList: *size = 0; *w = false; return noErr;
    case kAudioUnitProperty_Latency: case kAudioUnitProperty_TailTime: *size = sizeof(Float64); *w = false; return noErr;
    case kAudioUnitProperty_FactoryPresets: return kAudioUnitErr_InvalidProperty;
    default: return kAudioUnitErr_InvalidProperty;
    }
}
static OSStatus GetProperty(void *self, AudioUnitPropertyID id, AudioUnitScope s, AudioUnitElement e,
                            void *data, UInt32 *size) {
    Inst *i = self;
    switch (id) {
    case kPCProperty: { CFRetain(i->response); *(CFPropertyListRef *)data = i->response; *size = sizeof(CFPropertyListRef); return noErr; }
    case kAudioUnitProperty_StreamFormat: *(AudioStreamBasicDescription *)data = i->fmt; *size = sizeof i->fmt; return noErr;
    case kAudioUnitProperty_SampleRate: *(Float64 *)data = i->sampleRate; *size = sizeof(Float64); return noErr;
    case kAudioUnitProperty_MaximumFramesPerSlice: *(UInt32 *)data = i->maxFrames; *size = sizeof(UInt32); return noErr;
    case kAudioUnitProperty_ElementCount: *(UInt32 *)data = (s == kAudioUnitScope_Output) ? 1 : 0; *size = sizeof(UInt32); return noErr;
    case kAudioUnitProperty_Latency: case kAudioUnitProperty_TailTime: *(Float64 *)data = 0; *size = sizeof(Float64); return noErr;
    default: return kAudioUnitErr_InvalidProperty;
    }
}
static OSStatus SetProperty(void *self, AudioUnitPropertyID id, AudioUnitScope s, AudioUnitElement e,
                            const void *data, UInt32 size) {
    Inst *i = self;
    switch (id) {
    case kPCProperty: {  // request in, response stored for the next get
        CFPropertyListRef req = *(CFPropertyListRef const *)data;
        CFDictionaryRef r = makeResponse(CFGetTypeID(req) == CFDictionaryGetTypeID() ? req : NULL);
        CFRelease(i->response); i->response = r; return noErr; }
    case kAudioUnitProperty_StreamFormat: i->fmt = *(const AudioStreamBasicDescription *)data; return noErr;
    case kAudioUnitProperty_SampleRate: i->sampleRate = *(const Float64 *)data; return noErr;
    case kAudioUnitProperty_MaximumFramesPerSlice: i->maxFrames = *(const UInt32 *)data; return noErr;
    default: return kAudioUnitErr_InvalidProperty;
    }
}
static OSStatus AddPL(void *s, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p, void *u) { return noErr; }
static OSStatus RemovePL(void *s, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p) { return noErr; }
static OSStatus RemovePL2(void *s, AudioUnitPropertyID i, AudioUnitPropertyListenerProc p, void *u) { return noErr; }
static OSStatus GetParam(void *s, AudioUnitParameterID p, AudioUnitScope sc, AudioUnitElement e, AudioUnitParameterValue *v) { *v = 0; return kAudioUnitErr_InvalidParameter; }
static OSStatus SetParam(void *s, AudioUnitParameterID p, AudioUnitScope sc, AudioUnitElement e, AudioUnitParameterValue v, UInt32 o) { return kAudioUnitErr_InvalidParameter; }
static OSStatus Render(void *s, AudioUnitRenderActionFlags *f, const AudioTimeStamp *t, UInt32 bus, UInt32 n, AudioBufferList *io) {
    for (UInt32 b = 0; io && b < io->mNumberBuffers; b++) memset(io->mBuffers[b].mData, 0, io->mBuffers[b].mDataByteSize);
    return noErr; }
static OSStatus Reset(void *s, AudioUnitScope sc, AudioUnitElement e) { return noErr; }
static OSStatus Notify(void *s, AURenderCallback p, void *u) { return noErr; }

static AudioComponentMethod Lookup(SInt16 sel) {
    switch (sel) {
    case kAudioUnitInitializeSelect: return (AudioComponentMethod)Initialize;
    case kAudioUnitUninitializeSelect: return (AudioComponentMethod)Uninitialize;
    case kAudioUnitGetPropertyInfoSelect: return (AudioComponentMethod)GetPropertyInfo;
    case kAudioUnitGetPropertySelect: return (AudioComponentMethod)GetProperty;
    case kAudioUnitSetPropertySelect: return (AudioComponentMethod)SetProperty;
    case kAudioUnitAddPropertyListenerSelect: return (AudioComponentMethod)AddPL;
    case kAudioUnitRemovePropertyListenerSelect: return (AudioComponentMethod)RemovePL;
    case kAudioUnitRemovePropertyListenerWithUserDataSelect: return (AudioComponentMethod)RemovePL2;
    case kAudioUnitGetParameterSelect: return (AudioComponentMethod)GetParam;
    case kAudioUnitSetParameterSelect: return (AudioComponentMethod)SetParam;
    case kAudioUnitRenderSelect: return (AudioComponentMethod)Render;
    case kAudioUnitResetSelect: return (AudioComponentMethod)Reset;
    case kAudioUnitAddRenderNotifySelect: case kAudioUnitRemoveRenderNotifySelect: return (AudioComponentMethod)Notify;
    default: return NULL;
    }
}

void *PCFactory(const AudioComponentDescription *desc) {
    Inst *i = calloc(1, sizeof(Inst));
    i->iface.Open = Open; i->iface.Close = Close; i->iface.Lookup = Lookup; i->iface.reserved = NULL;
    return i;
}

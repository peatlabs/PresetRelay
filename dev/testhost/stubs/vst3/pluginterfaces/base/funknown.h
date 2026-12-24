// SPDX-License-Identifier: Apache-2.0
// Just enough of the VST3 SDK's funknown.h for PresetRelay_VST3.h to compile; the real SDK is not needed for the single-file route test.
#pragma once
#include <cstdint>

#define PLUGIN_API
#define INLINE_UID(l1, l2, l3, l4)                                                                                               \
    {                                                                                                                            \
        char((l1 >> 24) & 0xFF), char((l1 >> 16) & 0xFF), char((l1 >> 8) & 0xFF), char(l1 & 0xFF), char((l2 >> 24) & 0xFF),     \
            char((l2 >> 16) & 0xFF), char((l2 >> 8) & 0xFF), char(l2 & 0xFF), char((l3 >> 24) & 0xFF), char((l3 >> 16) & 0xFF),   \
            char((l3 >> 8) & 0xFF), char(l3 & 0xFF), char((l4 >> 24) & 0xFF), char((l4 >> 16) & 0xFF), char((l4 >> 8) & 0xFF),   \
            char(l4 & 0xFF)                                                                                                      \
    }

namespace Steinberg {
using int32 = std::int32_t;
using uint32 = std::uint32_t;
using tresult = int32;
using TUID = char[16];
enum { kResultOk = 0, kNoInterface = -1, kInvalidArgument = 2, kResultFalse = 1, kInternalError = 5, kOutOfMemory = 6 };

class FUnknown {
public:
    virtual tresult PLUGIN_API queryInterface(const TUID iid, void** obj) = 0;
    virtual uint32 PLUGIN_API addRef() = 0;
    virtual uint32 PLUGIN_API release() = 0;
    virtual ~FUnknown() = default;
};
}  // namespace Steinberg

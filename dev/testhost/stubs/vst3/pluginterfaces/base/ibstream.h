// SPDX-License-Identifier: Apache-2.0
// Just enough of the VST3 SDK's ibstream.h for PresetRelay_VST3.h to compile.
#pragma once
#include "funknown.h"

namespace Steinberg {
class IBStream : public FUnknown {
public:
    virtual tresult PLUGIN_API write(void* buffer, int32 numBytes, int32* numBytesWritten) = 0;
};
}  // namespace Steinberg

#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# <windows.h> defines function-like macros min and max unless NOMINMAX is set. Each C++ header here must compile with them
# defined: every call is written (std::max)(...), and numeric_limits<T>::max is called as (std::numeric_limits<T>::max)().
# The test includes the standard headers a file names first (as a real program would), then defines the macros, then the file.
# Usage: dev/testhost/windows-macros-test.sh   (from anywhere; writes under build/testhost/winmacros)
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/build/testhost/winmacros"
mkdir -p "$out"

for file in host/cpp/presetrelay_host.hpp plugin/sdk/cpp/PresetRelay.h plugin/sdk/cpp/PresetRelayCatalog.h \
            plugin/single/PresetRelay.hpp plugin/sdk/vst3/PresetRelay_VST3.h plugin/sdk/c/preset_relay.cpp; do
    name=$(basename "$file")
    {
        grep -h '^#include <' "$root/$file" | sort -u
        echo '#define min(a, b) ((a) < (b) ? (a) : (b))'
        echo '#define max(a, b) ((a) > (b) ? (a) : (b))'
        echo "#include \"$root/$file\""
    } > "$out/$name.cpp"
    clang++ -std=c++17 -Wall -Wextra -fsyntax-only \
        -I"$root/plugin/sdk/cpp" -I"$root/plugin/sdk/c" -I"$root/plugin/sdk/vst3" -I"$root/plugin/single" \
        -I"$root/host/cpp" -I"$root/dev/testhost/stubs/vst3" "$out/$name.cpp"
    echo "$name: compiles with min and max defined as macros"
done

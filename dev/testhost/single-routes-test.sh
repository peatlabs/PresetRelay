#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The single-file route (plugin/single/PresetRelay.hpp alone, no plugin/sdk/cpp on the include path) works for the doorways that
# name the helper header: VST3 builds and answers, and the JUCE Audio Unit hook's include block is off without PRESETRELAY_JUCE_HOOK
# and finds the helper and the glue with it.
# Usage: dev/testhost/single-routes-test.sh   (from anywhere; writes under build/testhost/single)
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/build/testhost/single"
mkdir -p "$out"

clang++ -std=c++17 -Wall -Wextra -Wpedantic -O1 -I"$root/plugin/single" -I"$root/plugin/sdk/vst3" -I"$root/dev/testhost/stubs/vst3" \
    "$root/dev/testhost/single_routes.cpp" -o "$out/single_routes" -pthread
"$out/single_routes"

# The two routes can meet in one translation unit (a maker who copies both): the include guards make the second a no-op.
printf '#include "PresetRelay.hpp"\n#include "PresetRelay.h"\n#include "PresetRelayCatalog.h"\nint main() { return 0; }\n' > "$out/both.cpp"
clang++ -std=c++17 -Wall -Wextra -I"$root/plugin/single" -I"$root/plugin/sdk/cpp" "$out/both.cpp" -o "$out/both"
printf '#include "PresetRelayCatalog.h"\n#include "PresetRelay.hpp"\nint main() { return 0; }\n' > "$out/both2.cpp"
clang++ -std=c++17 -Wall -Wextra -I"$root/plugin/single" -I"$root/plugin/sdk/cpp" "$out/both2.cpp" -o "$out/both2"
echo "single file and multi-file headers in one file: ok"

# Both patches: take the include block the hook adds (from its comment to the line before <mutex>). With the single file on the
# path but PRESETRELAY_JUCE_HOOK undefined the block must add nothing. With the define the helper and the Audio Unit glue must be
# visible afterwards.
for patch in "$root"/plugin/sdk/juce/juce6-au-hook.patch "$root"/plugin/sdk/juce/juce8-au-hook.patch; do
    name=$(basename "$patch" .patch)
    {
        awk '/^\+\/\/ PresetRelay hook/ { on = 1 } /^\+ #include <mutex>/ { on = 0 } on { sub(/^\+/, ""); print }' "$patch"
        echo '#endif'
    } > "$out/$name-hook.inc"
    {
        cat "$out/$name-hook.inc"
        echo '#if defined(PRESETRELAY_WITH_AU) || defined(PRESETRELAY_CORE_H)'
        echo '#error "the hook is on without PRESETRELAY_JUCE_HOOK"'
        echo '#endif'
    } > "$out/$name-off.mm"
    clang++ -std=c++17 -x objective-c++ -fsyntax-only -I"$root/plugin/single" "$out/$name-off.mm"
    echo "$name: without PRESETRELAY_JUCE_HOOK the hook is off"
    {
        cat "$out/$name-hook.inc"
        echo '#if !defined(PRESETRELAY_WITH_AU)'
        echo '#error "the hook did not pick up the single-file helper"'
        echo '#endif'
        echo 'static_assert(sizeof(&presetrelay::cfToJson) > 0, "the Audio Unit glue is missing");'
        echo 'static_assert(sizeof(presetrelay::Handler) > 0, "the helper is missing");'
    } > "$out/$name-block.mm"
    clang++ -std=c++17 -x objective-c++ -fsyntax-only -DPRESETRELAY_JUCE_HOOK=1 -I"$root/plugin/single" "$out/$name-block.mm"
    echo "$name: with PRESETRELAY_JUCE_HOOK=1 the include block finds the single file"
done

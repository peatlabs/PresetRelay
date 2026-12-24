// SPDX-License-Identifier: Apache-2.0
// The single-file route for VST3: PresetRelay.hpp and PresetRelay_VST3.h together, with plugin/sdk/cpp NOT on the include path.
// Built by dev/testhost/single-routes-test.sh against stub VST3 headers.
#include <cstdio>
#include <memory>

#include "PresetRelay.hpp"
#include "PresetRelay_VST3.h"

int main() {
    presetrelay::Catalog catalog("Single", "com.test.single", presetrelay::Access::audition);
    catalog.records = [] { return std::vector<std::string>{"{\"id\":\"a\",\"name\":\"A\"}"}; };
    auto slot = std::make_shared<presetrelay::vst3::Slot>(&catalog);
    bool alive = false;
    const std::string reply = slot->call("{\"op\":\"hello\"}", alive);
    slot->clear();
    const bool ok = alive && reply.find("\"ok\":true") != std::string::npos && reply.find("\"presets\":1") != std::string::npos;
    std::printf("single-file VST3 route: %s\n", ok ? "ok" : "FAILED");
    return ok ? 0 : 1;
}

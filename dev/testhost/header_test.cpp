// SPDX-License-Identifier: Apache-2.0
// Tests the reference header helpers: the throttle (sliding window, retry hint), UTF-8 handling and the error reply
// builder.
//   clang++ -std=c++17 -I plugin/sdk/cpp dev/testhost/header_test.cpp -o build/header_test && build/header_test
#include <PresetRelay.h>
#include <cassert>
#include <iostream>
using namespace presetrelay;
using clk = std::chrono::steady_clock;

int main() {
    // Throttle: 3 per minute
    Throttle t(3);
    const auto t0 = clk::now();
    assert(t.tryUse(t0) == 0);
    assert(t.tryUse(t0 + std::chrono::seconds(1)) == 0);
    assert(t.tryUse(t0 + std::chrono::seconds(2)) == 0);
    int wait = t.tryUse(t0 + std::chrono::seconds(3));
    // oldest use leaves the window at t0+60s: about 57 s from now
    assert(wait > 0 && wait <= 57000);
    assert(t.tryUse(t0 + std::chrono::seconds(3)) > 0);       // a refused call records nothing, still refused
    // the uses at t0 and t0+1 have left the window; only t0+2 remains
    assert(t.tryUse(t0 + std::chrono::seconds(61)) == 0);
    assert(t.tryUse(t0 + std::chrono::seconds(61)) == 0);     // so there is room for two more
    assert(t.tryUse(t0 + std::chrono::seconds(61)) > 0);      // and then it is full again (t0+2, t0+61, t0+61)
    // No limit
    Throttle unlimited(0);
    for (int i = 0; i < 1000; ++i) assert(unlimited.tryUse() == 0);
    // Access levels
    assert(atLeast(Access::open, Access::audition) && !atLeast(Access::catalog, Access::audition));
    assert(accessFromName("insight") == Access::insight &&
            accessFromName("nonsense", Access::catalog) == Access::catalog);
    // Error reply
    assert(errorReply("rate_limited", "slow \"down\"", 1500) ==
           "{\"ok\":false,\"error\":{\"code\":\"rate_limited\",\"message\":\"slow \\\"down\\\"\",\"retryAfterMs\":1500}}");
    assert(errorReply("busy", "x").find("retryAfterMs") == std::string::npos);
    // AU property id: the one definition
    static_assert(kAUPropertyID == 1346457454u, "the AU property id is fixed");
    // UTF-8: invalid bytes become U+FFFD, valid text passes through, escapes are JSON
    assert(validUtf8("caf\xC3\xA9 \xF0\x9F\x98\x80") && !validUtf8("\xFF") && !validUtf8("\xC3") &&
            !validUtf8("\xC0\xAF") && !validUtf8("\xED\xA0\x80") && !validUtf8("\xF4\x90\x80\x80"));
    assert(jsonEscape("a\xFF" "b") == "a\xEF\xBF\xBD" "b");
    assert(jsonEscape("\xE2\x82") == "\xEF\xBF\xBD\xEF\xBF\xBD");   // a truncated sequence: one replacement per byte
    assert(jsonEscape("q\"\\\n\t\x01") == "q\\\"\\\\\\n\\t\\u0001");
    assert(validUtf8(errorReply("failed", "bad \xFF text")));
    // Limits
    assert(kMaxRequestBytes == 64 * 1024 && kMaxReplyBytes == 16 * 1024 * 1024);
    std::cout << "header_test: all passed\n";
    return 0;
}

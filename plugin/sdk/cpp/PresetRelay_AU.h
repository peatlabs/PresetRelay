// SPDX-License-Identifier: Apache-2.0
// Objective-C++ glue for an AU wrapper: converts the CFPropertyList a host passes to and from the JSON a Handler uses.
// Neither function throws or raises: input that is not a JSON-compatible dictionary gives "{}" (which a Handler answers
// with bad_request) or nullptr.
#ifndef PRESETRELAY_AU_H
#define PRESETRELAY_AU_H
#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <string>

namespace presetrelay {
// The version namespace keeps two plugins built with different helper versions from sharing (and mixing up) inline
// symbols. Change it when a class layout or signature changes.
inline namespace v1 {

inline std::string cfToJson(CFPropertyListRef plist) {
    if (plist == nullptr) return "{}";
    @try {
        id obj = (__bridge id)plist;
        if (![obj isKindOfClass:[NSDictionary class]] || ![NSJSONSerialization isValidJSONObject:obj]) return "{}";
        NSData* d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        return d ? std::string((const char*)d.bytes, d.length) : std::string("{}");
    } @catch (...) {
        return "{}";
    }
}

// Returns a +1 retained CFPropertyList (a dictionary), or nullptr.
inline CFPropertyListRef jsonToCF(const std::string& json) {
    @try {
        NSData* d = [NSData dataWithBytes:json.data() length:json.size()];
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        return [obj isKindOfClass:[NSDictionary class]] ? CFRetain((__bridge CFTypeRef)obj) : nullptr;
    } @catch (...) {
        return nullptr;
    }
}

// The value for the top-level state key "PresetRelay" (spec E.4): a +1 retained dictionary built from
// Handler::stateMarkerJson(), or nullptr when the text is empty or not a JSON object. A wrapper adds the key only when
// this is not nullptr, and releases the result.
inline CFPropertyListRef markerToCF(const std::string& json) {
    if (json.empty()) return nullptr;
    return jsonToCF(json);
}

}  // namespace v1
}  // namespace presetrelay
#endif  // PRESETRELAY_AU_H

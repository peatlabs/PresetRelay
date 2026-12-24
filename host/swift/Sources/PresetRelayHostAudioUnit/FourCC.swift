// SPDX-License-Identifier: Apache-2.0
import AudioToolbox
import Foundation

/// Four-character codes as text. Codes with bytes outside printable ASCII are written as `0x` plus 8 hex digits.
public enum FourCC {
    public static func value(_ text: String) -> UInt32? {
        if text.hasPrefix("0x"), text.count == 10 { return UInt32(text.dropFirst(2), radix: 16) }
        let bytes = Array(text.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    public static func string(_ value: UInt32) -> String {
        let bytes = (0..<4).map { UInt8((value >> UInt32(24 - 8 * $0)) & 0xFF) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return String(format: "0x%08X", value) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func description(type: String, sub: String, manufacturer: String) -> AudioComponentDescription? {
        guard let t = value(type), let s = value(sub), let m = value(manufacturer) else { return nil }
        return AudioComponentDescription(
            componentType: t, componentSubType: s, componentManufacturer: m,
            componentFlags: 0, componentFlagsMask: 0)
    }
}

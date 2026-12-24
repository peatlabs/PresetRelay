// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Typed reads from untrusted JSON dictionaries; a wrong type reads as nil.
enum JSON {
    /// True when the value nests at most `maxDepth` levels and holds at most `maxNodes` values of any kind. Bounds the
    /// memory and time a reply made of tiny or deeply nested items can cost. Counts a container's children before it
    /// visits them and stops at the first violation, without copying arrays; the byte scan (`bytesWithinLimits`) is the
    /// check that runs before parsing.
    static func isWithinLimits(_ root: Any, maxDepth: Int = 64, maxNodes: Int = 3_000_000) -> Bool {
        var nodes = 1
        func walk(_ v: Any, _ depth: Int) -> Bool {
            if let n = v as? NSNumber { return n.doubleValue.isFinite }  // -1e999 parses as -infinity
            if let d = v as? NSDictionary {
                if depth >= maxDepth { return false }
                nodes += d.count
                if nodes > maxNodes { return false }
                var ok = true
                d.enumerateKeysAndObjects { _, x, stop in
                    if !walk(x, depth + 1) { ok = false; stop.pointee = true }
                }
                return ok
            }
            if let a = v as? NSArray {
                if depth >= maxDepth { return false }
                nodes += a.count
                if nodes > maxNodes { return false }
                var ok = true
                a.enumerateObjects { x, _, stop in
                    if !walk(x, depth + 1) { ok = false; stop.pointee = true }
                }
                return ok
            }
            return true
        }
        return walk(root, 0)
    }

    /// Approximate encoded size of a parsed value, or nil once it passes `limit` bytes. Stops at the first excess.
    static func encodedSize(_ root: Any, limit: Int) -> Int? {
        var total = 0
        func walk(_ v: Any, _ depth: Int) -> Bool {
            if depth > 64 { return false }
            if let d = v as? NSDictionary {
                total += 2 + d.count
                var ok = true
                d.enumerateKeysAndObjects { k, x, stop in
                    total += ((k as? String)?.utf8.count ?? 0) + 3
                    if total > limit || !walk(x, depth + 1) { ok = false; stop.pointee = true }
                }
                return ok
            }
            if let a = v as? NSArray {
                total += 2 + a.count
                if total > limit { return false }
                var ok = true
                a.enumerateObjects { x, _, stop in
                    if !walk(x, depth + 1) { ok = false; stop.pointee = true }
                }
                return ok
            }
            if let s = v as? String { total += s.utf8.count + 2 } else { total += 8 }
            return total <= limit
        }
        return walk(root, 0) && total <= limit ? total : nil
    }

    /// Checks nesting and value count of JSON text without parsing it: one pass over the bytes, no allocation per value.
    /// False when it nests more than `maxDepth` levels or holds more than `maxNodes` values (object keys are not
    /// values), so a reply made of tiny items is refused before `JSONSerialization` turns it into objects. Text that is
    /// not well-formed JSON may pass here; the parser then refuses it.
    static func bytesWithinLimits(_ data: Data, maxDepth: Int = 64, maxNodes: Int = 3_000_000) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            var inObject = [Bool](repeating: false, count: maxDepth + 2)  // per level: object or array
            var depth = 0
            var nodes = 0
            var expectValue = true
            var i = 0
            let n = raw.count
            while i < n {
                let c = raw[i]
                switch c {
                case 0x20, 0x09, 0x0A, 0x0D: break
                case 0x22:  // string: skip to the closing quote
                    if expectValue { nodes += 1; expectValue = false }
                    i += 1
                    while i < n && raw[i] != 0x22 { i += raw[i] == 0x5C ? 2 : 1 }
                case 0x7B, 0x5B:  // { [
                    if expectValue { nodes += 1 }
                    depth += 1
                    if depth > maxDepth { return false }
                    inObject[depth] = c == 0x7B
                    expectValue = c == 0x5B
                case 0x7D, 0x5D:  // } ]
                    if depth > 0 { depth -= 1 }
                    expectValue = false
                case 0x2C:  // ,
                    expectValue = depth > 0 && !inObject[depth]
                case 0x3A:  // :
                    expectValue = true
                default:  // number, true, false, null
                    if expectValue { nodes += 1; expectValue = false }
                }
                if nodes > maxNodes { return false }
                i += 1
            }
            return true
        }
    }

    /// Parses JSON text. A repeated object key keeps the LAST value, as the C++ host does; `JSONSerialization` keeps
    /// the first. The text is rewritten without the earlier copies before it is parsed. nil when it is not valid JSON.
    /// Used for text read from files; a reply that arrives as a dictionary has been parsed already.
    static func object(from data: Data) -> Any? {
        let source = [UInt8](data)
        var i = 0
        let rewritten = LastKeyWins.value(source, &i, depth: 0)
        while i < source.count, [0x20, 0x09, 0x0A, 0x0D].contains(source[i]) { i += 1 }
        guard let text = rewritten, i == source.count else { return nil }  // malformed, or text after the value
        return try? JSONSerialization.jsonObject(with: Data(text))
    }

    static func isBool(_ v: Any) -> Bool {
        #if canImport(Darwin)
        if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() }
        return false
        #else
        return type(of: v) == Bool.self
        #endif
    }

    /// A boolean; the integers 0 and 1 count (spec 5).
    static func bool(_ v: Any?) -> Bool? {
        guard let v else { return nil }
        if isBool(v) { return (v as? NSNumber)?.boolValue ?? (v as? Bool) }
        if let i = int(v), i == 0 || i == 1 { return i == 1 }
        return nil
    }

    static func int(_ v: Any?) -> Int? {
        guard let v, !isBool(v) else { return nil }
        if let i = v as? Int { return i }
        // 2^53 is the largest integer a Double holds exactly.
        if let d = v as? Double, d == d.rounded(), abs(d) <= 9_007_199_254_740_992 { return Int(d) }
        return nil
    }

    static func string(_ v: Any?) -> String? { v as? String }
    static func dict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
    static func array(_ v: Any?) -> [Any]? { v as? [Any] }
}

/// Byte-level copy of a JSON value that drops all but the last of a repeated object key. Keys compare after
/// escapes are decoded (`"a"` and `"\u0061"` are the same key).
private enum LastKeyWins {
    static let maxDepth = 128

    private static func skipSpace(_ b: [UInt8], _ i: inout Int) {
        while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
    }

    /// The end of the string that starts at `i` (past the closing quote), or nil.
    private static func stringEnd(_ b: [UInt8], _ i: Int) -> Int? {
        var j = i + 1
        while j < b.count {
            if b[j] == 0x22 { return j + 1 }
            j += b[j] == 0x5C ? 2 : 1
        }
        return nil
    }

    private static func decodedKey(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        guard raw.contains(0x5C) else { return Array(raw) }
        let wrapped = [0x5B, 0x22] + raw + [0x22, 0x5D]
        if let array = try? JSONSerialization.jsonObject(with: Data(wrapped)) as? [String], let key = array.first {
            return Array(key.utf8)
        }
        return Array(raw)
    }

    /// The value starting at `i`, copied; nil when the text is malformed or nests deeper than `maxDepth`.
    static func value(_ b: [UInt8], _ i: inout Int, depth: Int) -> [UInt8]? {
        guard depth <= maxDepth else { return nil }
        skipSpace(b, &i)
        guard i < b.count else { return nil }
        switch b[i] {
        case 0x22:
            guard let end = stringEnd(b, i) else { return nil }
            defer { i = end }
            return Array(b[i..<end])
        case 0x5B:
            var out: [UInt8] = [0x5B]
            i += 1
            skipSpace(b, &i)
            if i < b.count, b[i] == 0x5D { i += 1; return out + [0x5D] }
            while true {
                guard let item = value(b, &i, depth: depth + 1) else { return nil }
                out += item
                skipSpace(b, &i)
                guard i < b.count else { return nil }
                if b[i] == 0x2C { out.append(0x2C); i += 1; continue }
                if b[i] == 0x5D { i += 1; return out + [0x5D] }
                return nil
            }
        case 0x7B:
            var members: [(key: [UInt8], text: [UInt8])] = []
            i += 1
            skipSpace(b, &i)
            if i < b.count, b[i] == 0x7D { i += 1; return [0x7B, 0x7D] }
            while true {
                skipSpace(b, &i)
                guard i < b.count, b[i] == 0x22, let keyEnd = stringEnd(b, i) else { return nil }
                let rawKey = b[i..<keyEnd]
                i = keyEnd
                skipSpace(b, &i)
                guard i < b.count, b[i] == 0x3A else { return nil }
                i += 1
                guard let item = value(b, &i, depth: depth + 1) else { return nil }
                members.append((decodedKey(rawKey.dropFirst().dropLast()), Array(rawKey) + [0x3A] + item))
                skipSpace(b, &i)
                guard i < b.count else { return nil }
                if b[i] == 0x2C { i += 1; continue }
                if b[i] == 0x7D { i += 1; break }
                return nil
            }
            var seen = Set<[UInt8]>()
            var kept: [[UInt8]] = []
            for m in members.reversed() where seen.insert(m.key).inserted { kept.append(m.text) }
            return [0x7B] + Array(kept.reversed().joined(separator: [0x2C])) + [0x7D]
        default:
            let start = i
            while i < b.count, ![0x2C, 0x5D, 0x7D, 0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 }
            return i > start ? Array(b[start..<i]) : nil
        }
    }
}

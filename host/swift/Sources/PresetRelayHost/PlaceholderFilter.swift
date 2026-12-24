// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Tells a real preset list from MIDI program slots (spec 6.3, host/guide/HOSTING.md, "Placeholder preset lists").
/// A port of host/tools/placeholders.py: same names, same whitespace folding, same thresholds.
public enum PlaceholderFilter {
    private static let exact: Set<String> = [
        "untitled", "default", "init", "initial", "empty", "none", "no preset", "new", "new patch", "new program",
        "new performance", "basic", "program", "preset", "patch",
    ]
    private static let wordNumber = try! NSRegularExpression(
        pattern:
            #"^(prog|program|preset|patch|slot|user|bank|set list slot|program ?change|midi program)\s*[-_#]?\s*\d+$"#)
    private static let midiDescription = try! NSRegularExpression(
        pattern: #"^(program change )?midi channel \d+ program \d+$"#)

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Whitespace trimmed, folded to lower case, runs of whitespace collapsed to one space.
    private static func folded(_ name: String) -> String {
        name.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Empty, digits only, a stock word, `<...>`, a word with a number, a MIDI description, or `programchan...`.
    public static func isGeneric(_ name: String) -> Bool {
        let n = folded(name)
        if n.isEmpty || exact.contains(n) || n.hasPrefix("programchan") { return true }
        if n.unicodeScalars.allSatisfy({ $0.properties.numericType == .decimal || $0.properties.numericType == .digit })
        {
            return true
        }
        if n.hasPrefix("<"), n.hasSuffix(">"), !n.dropFirst().dropLast().contains(">") { return true }
        return matches(wordNumber, n) || matches(midiDescription, n)
    }

    /// True when the first 32 names are fewer than 2, at least 90% generic, or at least 90% one string.
    public static func isPlaceholderList(_ names: [String]) -> Bool {
        let head = Array(names.prefix(32))
        if head.count < 2 { return true }
        let generic = head.filter(isGeneric).count
        var counts: [String: Int] = [:]
        for n in head { counts[n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: 0] += 1 }
        let limit = 0.9 * Double(head.count)
        return Double(generic) >= limit || Double(counts.values.max() ?? 0) >= limit
    }
}

// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Cleans everything a plugin returns before the host stores or shows it (spec 8, HOSTING.md section 4).
/// Wrong types and unknown enumeration values read as absent or `.unspecified`; nothing here rejects a whole reply.
public struct Sanitizer: Sendable {
    public let caps: HostCaps

    /// Keep each record as received in `Preset.raw`. False by default: a kept record costs several times its wire size.
    public let keepRaw: Bool

    public init(caps: HostCaps = .reference, keepRaw: Bool = false) {
        self.caps = caps
        self.keepRaw = keepRaw
    }

    private static let bidi: Set<UInt32> = [
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069, 0x200E, 0x200F,
    ]

    /// Characters with no visible form that can hide or reorder text: every format character (category Cf: zero-width
    /// space, word joiner, soft hyphen, invisible operators, annotation anchors, byte order mark, tags and the rest)
    /// except the joiners U+200C and U+200D, which scripts and emoji need; the Hangul fillers; the braille blank; the
    /// combining grapheme joiner; the Mongolian variation selectors; the object replacement character.
    private static func isInvisible(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        if v == 0x200C || v == 0x200D { return false }
        switch v {
        case 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0x034F, 0x180B...0x180F, 0xFFFC: return true
        default: return u.properties.generalCategory == .format
        }
    }

    /// Most combining marks kept in a row; more only stack up into an unreadable column.
    private static let maxMarkRun = 4

    /// Removes control characters and bidirectional controls, turns tabs, line breaks and the Unicode line and
    /// paragraph separators into spaces, drops invisible characters, trims, and keeps at most `limit` characters.
    public func text(_ s: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var marks = 0
        // A scalar prefix bounds the work on a huge string; a character is rarely more than a few scalars.
        for u in s.unicodeScalars.prefix(limit * 8 + 64) {
            if Sanitizer.bidi.contains(u.value) || Sanitizer.isInvisible(u) { continue }
            let category = u.properties.generalCategory
            if category == .nonspacingMark || category == .enclosingMark {
                marks += 1
                if marks > Sanitizer.maxMarkRun { continue }
            } else {
                marks = 0
            }
            switch category {
            case .control:
                if u == "\t" || u == "\n" || u == "\r" || u.value == 0x85 { out.append(" ") }
            case .lineSeparator, .paragraphSeparator:
                out.append(" ")
            default:
                out.append(u)
            }
        }
        let trimmed = String(out).trimmingCharacters(in: .whitespaces)
        return Sanitizer.scalarPrefix(trimmed, limit)
    }

    /// The first `limit` Unicode scalars. Why scalars, not characters: the C++ host counts code points, and the two
    /// must keep the same text.
    static func scalarPrefix(_ s: String, _ limit: Int) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.prefix(limit)))
    }

    /// True when both strings hold the same scalars (`==` on `String` would treat canonically equal text as equal).
    static func sameScalars(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }

    /// True when the text has a letter, digit, punctuation mark or symbol, so a name is something a person can read.
    func hasVisible(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                .decimalNumber, .letterNumber, .otherNumber, .connectorPunctuation, .dashPunctuation, .openPunctuation,
                .closePunctuation, .initialPunctuation, .finalPunctuation, .otherPunctuation, .mathSymbol,
                .currencySymbol, .modifierSymbol, .otherSymbol:
                return true
            default: return false
            }
        }
    }

    /// An id is 1 to 512 UTF-8 bytes with no NUL, no control character (C0, DEL, C1), no line or paragraph separator,
    /// no bidirectional control and no invisible character (see `text`). Ids are never altered: one that breaks a rule
    /// makes the record invalid.
    public func isValidID(_ s: String) -> Bool {  // same rule as `prIsValidID` in the Swift helper
        let n = s.utf8.count
        guard n >= 1 && n <= caps.idBytes else { return false }
        for u in s.unicodeScalars {
            switch u.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            default: break
            }
            if Sanitizer.bidi.contains(u.value) || Sanitizer.isInvisible(u) { return false }
        }
        return true
    }

    /// The link as cleaned text if it is an `https` URL with a public-looking host name and no user information
    /// (`https://brand.com@other` would read as the wrong site); otherwise nil. The C++ host applies the same rules.
    /// Refused: other schemes, spaces and the characters ` " < > \\ ^ ` { | }`, anything `text` would change, user
    /// information, and a host that is not ASCII letters, digits and hyphens in at least two labels (of 1 to 63
    /// characters, no hyphen at either end, 253 in all, one trailing dot ignored), that ends in `localhost`,
    /// `local` or `internal`, or whose last label is all digits or `0x` and hex digits (an IPv4 address in any
    /// spelling); an IPv6 literal. A port must be 1 to 65535. The whole link, percent-decoded, follows the text rules
    /// too. A host shows the link, never fetches it, and shows the host name.
    public func httpsLink(_ v: Any?) -> String? {
        guard let s = JSON.string(v), s.utf8.count <= 2048 else { return nil }
        let bytes = Array(s.utf8)
        guard bytes.count > 8, Sanitizer.sameScalars(text(s, limit: 2048), s),
            String(decoding: bytes[0..<8], as: UTF8.self).lowercased() == "https://"
        else { return nil }
        let forbidden = Set(" \"<>\\^`{|}".utf8)
        guard !bytes.contains(where: { forbidden.contains($0) }) else { return nil }
        let rest = bytes[8...]
        let end = rest.firstIndex(where: { $0 == 0x2F || $0 == 0x3F || $0 == 0x23 }) ?? rest.endIndex
        let authority = rest[rest.startIndex..<end]
        guard !authority.contains(0x40), Sanitizer.isPublicAuthority(authority) else { return nil }
        guard let decoded = Sanitizer.percentDecoded(bytes), Sanitizer.sameScalars(text(decoded, limit: 2048), decoded)
        else { return nil }
        return s
    }

    /// `%XX` sequences replaced by their bytes (a `%` without two hex digits stays); nil when the result is not UTF-8.
    private static func percentDecoded(_ bytes: [UInt8]) -> String? {
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                out.append(h * 16 + l)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    /// The authority of a link names a public host: ASCII labels, at least two, not a local name, not an IP address.
    static func isPublicAuthority(_ authority: ArraySlice<UInt8>) -> Bool {
        if authority.contains(0x5B) { return false }  // IPv6 literal
        var host = authority
        if let colon = authority.firstIndex(of: 0x3A) {
            let port = authority[(colon + 1)...]
            guard !port.isEmpty, port.count <= 5, port.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return false }
            let number = port.reduce(0) { $0 * 10 + Int($1 - 0x30) }
            guard number >= 1 && number <= 65535 else { return false }
            host = authority[..<colon]
        }
        if host.last == 0x2E { host = host.dropLast() }
        guard !host.isEmpty, host.count <= 253 else { return false }
        let lower = host.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
        let labels = lower.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63, label.first != 0x2D, label.last != 0x2D,
                label.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D })
            else { return false }
        }
        let last = String(decoding: labels[labels.count - 1], as: UTF8.self)
        if last == "localhost" || last == "local" || last == "internal" { return false }
        let digits = last.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        let hexed = last.utf8.count > 2 && last.hasPrefix("0x") && last.utf8.dropFirst(2).allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
        }
        return !digits && !hexed
    }

    /// A record's `location.uri`: a relative path in the plugin's content folder (spec 5.2): no scheme, no leading
    /// slash, no `..`.
    func locationURI(_ v: Any?) -> String? {
        guard let s = JSON.string(v) else { return nil }
        let t = text(s, limit: 1024)
        guard !t.isEmpty, t == s, !t.hasPrefix("/"), !t.hasPrefix("~"), !t.contains("\\"), !t.contains(":"),
            !t.split(separator: "/").contains("..")
        else { return nil }
        return t
    }

    // MARK: enumerations and blocks

    func word<E: RawRepresentable>(_ v: Any?, _ type: E.Type, _ fallback: E) -> E where E.RawValue == String {
        guard let s = JSON.string(v), let e = E(rawValue: s) else { return fallback }
        return e
    }

    func rights(_ v: Any?) -> Rights? {
        guard let d = JSON.dict(v) else { return nil }
        var r = Rights()
        r.level = word(d["level"], RightsLevel.self, .unspecified)
        r.license = JSON.string(d["license"]).map { text($0, limit: caps.nameChars) }.flatMap { $0.isEmpty ? nil : $0 }
        if let p = JSON.string(d["pack"]), isValidID(p) { r.pack = p }
        r.terms = httpsLink(d["terms"])
        r.acquire = httpsLink(d["acquire"])
        return r
    }

    func policy(_ v: Any?) -> Policy? {
        guard let d = JSON.dict(v) else { return nil }
        var p = Policy()
        p.analysis = word(d["analysis"], Permission.self, .unspecified)
        p.ai = word(d["ai"], Permission.self, .unspecified)
        p.training = word(d["training"], Permission.self, .unspecified)
        p.capture = word(d["capture"], Permission.self, .unspecified)
        p.share = word(d["share"], Permission.self, .unspecified)
        p.render = word(d["render"], Permission.self, .unspecified)
        return p
    }

    /// An integer from 0 to 600000; anything else is absent.
    static func startupMs(_ v: Any?) -> Int? { JSON.int(v).flatMap { (0...600_000).contains($0) ? $0 : nil } }

    func authorization(_ v: Any?) -> Authorization? {
        guard let d = JSON.dict(v), let s = JSON.string(d["state"]), let state = AuthState(rawValue: s) else {
            return nil
        }
        return Authorization(state: state, reason: JSON.string(d["reason"]).map { AuthReason(rawValue: $0) ?? .other })
    }

    func requirements(_ v: Any?) -> [Requirement] {
        (JSON.array(v) ?? []).prefix(caps.listItems).compactMap { item in
            guard let d = JSON.dict(item), let n = JSON.string(d["name"]) else { return nil }
            let kind = JSON.string(d["kind"]).flatMap {
                ["file", "pack", "plugin", "hardware"].contains($0) ? $0 : nil
            }
            return Requirement(
                kind: kind, name: text(n, limit: caps.nameChars),
                hash: JSON.string(d["hash"]).map { text($0, limit: 128) })
        }
    }

    func stateInfo(_ d: [String: Any]) -> (Portability, [Requirement]) {
        (word(d["portability"], Portability.self, .unspecified), requirements(d["requires"]))
    }

    // MARK: records

    enum Outcome {
        case preset(Preset)
        case dropped(WritableKeyPath<DropCounts, Int>)
    }

    /// Validates one record: needs an object with a valid id and a name. The drop reason is returned otherwise.
    func record(_ v: Any) -> Outcome {
        guard let d = JSON.dict(v) else { return .dropped(\.malformed) }
        guard let id = JSON.string(d["id"]), isValidID(id) else { return .dropped(\.invalidID) }
        guard let rawName = JSON.string(d["name"]) else { return .dropped(\.missingName) }
        let name = text(rawName, limit: caps.nameChars)
        if !hasVisible(name) { return .dropped(\.missingName) }

        var p = Preset(id: id, name: name, raw: keepRaw ? d : [:])
        func line(_ key: String, _ limit: Int) -> String? {
            guard let s = JSON.string(d[key]) else { return nil }
            let t = text(s, limit: limit)
            return t.isEmpty ? nil : t
        }
        p.description = line("description", caps.descriptionChars)
        p.creator = line("creator", caps.nameChars)
        p.bank = line("bank", caps.nameChars)
        if let pk = JSON.dict(d["pack"]) {
            p.pack = PackRef(
                id: JSON.string(pk["id"]).flatMap { isValidID($0) ? $0 : nil },
                name: JSON.string(pk["name"]).map { text($0, limit: caps.nameChars) },
                version: JSON.string(pk["version"]).map { text($0, limit: 64) })
        }
        p.origin = word(d["origin"], Origin.self, .unspecified)
        p.kind = word(d["kind"], RecordKind.self, .unspecified)
        p.uses = (JSON.array(d["uses"]) ?? []).prefix(caps.listItems).compactMap {
            JSON.string($0).flatMap { isValidID($0) ? $0 : nil }
        }
        p.available = JSON.bool(d["available"]) ?? true
        if !p.available { p.unavailableReason = line("unavailableReason", 200) }
        p.tags = Array(
            (JSON.array(d["tags"]) ?? []).compactMap { JSON.string($0) }
                .map { text($0, limit: caps.tagChars) }.filter { !$0.isEmpty }.prefix(caps.tags))
        p.categories = Array(
            (JSON.array(d["categories"]) ?? []).compactMap { path -> [String]? in
                guard let items = JSON.array(path) else { return nil }
                let levels = items.prefix(caps.categoryDepth).compactMap { JSON.string($0) }
                    .map { text($0, limit: caps.tagChars) }.filter { !$0.isEmpty }
                return levels.isEmpty ? nil : levels
            }.prefix(caps.categoryPaths))
        p.fields = fields(d["fields"])
        p.rights = rights(d["rights"])
        p.policy = policy(d["policy"])
        if let st = JSON.dict(d["state"]) { (p.portability, p.requires) = stateInfo(st) }
        if let loc = JSON.dict(d["location"]) {
            p.location = Location(
                kind: JSON.string(loc["kind"]).flatMap { ["file", "db", "internal"].contains($0) ? $0 : nil },
                uri: locationURI(loc["uri"]))
        }
        p.previewAudio = httpsLink(JSON.dict(d["preview"])?["audio"])
        if let pr = JSON.dict(d["program"]) {
            func midi(_ k: String) -> Int? { JSON.int(pr[k]).flatMap { (0...127).contains($0) ? $0 : nil } }
            p.program = Program(msb: midi("msb"), lsb: midi("lsb"), pc: midi("pc"))
        }
        return .preset(p)
    }

    /// Values are strings or arrays of strings; scalars become text, nested objects are ignored (spec 5.4).
    func fields(_ v: Any?) -> [String: [String]] {
        guard let d = JSON.dict(v) else { return [:] }
        var out: [String: [String]] = [:]
        for key in d.keys.sorted() {
            if out.count >= caps.fieldKeys { break }
            let k = text(key, limit: caps.tagChars)
            if k.isEmpty { continue }
            let items: [Any] = JSON.array(d[key]) ?? [d[key] as Any]
            let values = items.prefix(caps.fieldValues).compactMap { scalarText($0) }
                .map { text($0, limit: caps.fieldValueChars) }.filter { !$0.isEmpty }
            if !values.isEmpty { out[k] = values }
        }
        return out
    }

    private func scalarText(_ v: Any) -> String? {
        if let s = JSON.string(v) { return s }
        if let b = JSON.bool(v), JSON.isBool(v) { return b ? "true" : "false" }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    // MARK: hello

    func hello(_ r: [String: Any]) -> Hello? {
        guard let relay = JSON.int(r["relay"]) else { return nil }
        let pl = JSON.dict(r["plugin"]) ?? [:]
        var info = PluginInfo(
            name: text(JSON.string(pl["name"]) ?? "", limit: caps.nameChars),
            id: text(JSON.string(pl["id"]) ?? "", limit: caps.nameChars))
        info.version = JSON.string(pl["version"]).map { text($0, limit: 64) }
        info.kind = word(pl["kind"], PluginKind.self, .unspecified)
        info.accessibilityProfile = JSON.int(pl["accessibilityProfile"]).flatMap { $0 >= 1 ? $0 : nil }
        info.startupMs = Self.startupMs(pl["startupMs"])
        for (format, value) in JSON.dict(pl["identity"]) ?? [:] {
            guard let fields = JSON.dict(value) else { continue }
            let strings = fields.compactMapValues { JSON.string($0).map { text($0, limit: 128) } }
            if !strings.isEmpty { info.identity[text(format, limit: 16)] = strings }
        }
        let lim = JSON.dict(r["limits"]) ?? [:]
        let timeout = JSON.int(lim["timeoutMs"]).flatMap { $0 >= 1 ? min($0, 60_000) : nil }
        let limits = Limits(
            timeoutMs: timeout ?? HostDefaults.reference.timeoutMs,
            pageMax: JSON.int(lim["pageMax"]).flatMap { $0 >= 1 ? $0 : nil },
            loadsPerMinute: JSON.int(lim["loadsPerMinute"]).flatMap { $0 >= 1 ? $0 : nil },
            loadMode: JSON.string(lim["loadMode"]) == "async" ? .async : .sync)
        let ops = Set(
            (JSON.array(r["ops"]) ?? []).prefix(caps.listItems).compactMap { JSON.string($0) }
                .map { text($0, limit: 128) })
        let packs = (JSON.array(r["packs"]) ?? []).prefix(caps.packs).compactMap { item -> Pack? in
            guard let d = JSON.dict(item), let id = JSON.string(d["id"]), isValidID(id) else { return nil }
            return Pack(
                id: id, name: JSON.string(d["name"]).map { text($0, limit: caps.nameChars) },
                rights: rights(d["rights"]), policy: policy(d["policy"]))
        }
        let defs = (JSON.array(r["fieldDefs"]) ?? []).prefix(caps.listItems).compactMap { item -> FieldDef? in
            guard let d = JSON.dict(item), let k = JSON.string(d["key"]) else { return nil }
            return FieldDef(
                key: text(k, limit: caps.tagChars),
                label: JSON.string(d["label"]).map { text($0, limit: caps.nameChars) },
                type: JSON.string(d["type"]).flatMap {
                    ["string", "string[]", "number", "bool", "enum"].contains($0) ? $0 : nil
                },
                values: (JSON.array(d["values"]) ?? []).prefix(caps.listItems).compactMap { JSON.string($0) }
                    .map { text($0, limit: caps.fieldValueChars) },
                wellKnown: JSON.bool(d["wellKnown"]) ?? false)
        }
        return Hello(
            relay: relay, plugin: info, access: word(r["access"], Access.self, .catalog), ops: ops,
            revision: Sanitizer.scalarPrefix(JSON.string(r["revision"]) ?? "", 512),
            building: JSON.bool(r["building"]) ?? false,
            presetCount: JSON.int(JSON.dict(r["counts"])?["presets"]).flatMap { $0 >= 0 ? $0 : nil },
            idStability: word(r["idStability"], IDStability.self, .permanent), limits: limits,
            policy: policy(r["policy"]), packs: Array(packs), fieldDefs: Array(defs),
            authorization: authorization(r["authorization"]))
    }

    // MARK: collections, current, events, state

    func collection(_ v: Any?) -> PresetCollection? {
        guard let d = JSON.dict(v), let id = JSON.string(d["id"]), isValidID(id),
            let name = JSON.string(d["name"])
        else { return nil }
        let n = text(name, limit: caps.nameChars)
        if !hasVisible(n) { return nil }
        var c = PresetCollection(id: id, name: n)
        c.kind = word(d["kind"], CollectionKind.self, .unspecified)
        c.description = JSON.string(d["description"]).map { text($0, limit: caps.descriptionChars) }
        c.modified = JSON.string(d["modified"]).map { text($0, limit: 64) }
        return c
    }

    func current(_ r: [String: Any]) -> Current {
        Current(
            id: JSON.string(r["id"]).flatMap { isValidID($0) ? $0 : nil },
            modified: JSON.bool(r["modified"]) ?? true,
            rights: rights(r["rights"]), authorization: authorization(r["authorization"]))
    }

    func event(_ v: Any, error: ([String: Any]) -> RelayError) -> RelayEvent? {
        guard let d = JSON.dict(v), let type = JSON.string(d["type"]) else { return nil }
        let id = JSON.string(d["id"]).flatMap { isValidID($0) ? $0 : nil }
        switch type {
        case "presetChanged": return id.map { .presetChanged(id: $0) }
        case "loaded": return id.map { .loaded(id: $0) }
        case "loadFailed":
            guard let id, let e = JSON.dict(d["error"]) else { return nil }
            return .loadFailed(id: id, error: error(e))
        case "catalogChanged":
            return JSON.string(d["revision"]).map { .catalogChanged(revision: text($0, limit: 512)) }
        case "authorizationChanged":
            return JSON.string(d["state"]).flatMap { AuthState(rawValue: $0) }.map { .authorizationChanged($0) }
        default: return nil
        }
    }

    /// Standard base64 with padding and no line breaks (spec 6.4); nil when malformed or empty.
    func base64(_ v: Any?, maxChars: Int) -> Data? {
        guard let s = JSON.string(v), !s.isEmpty, s.utf8.count <= maxChars, s.utf8.count % 4 == 0 else { return nil }
        let ok = s.utf8.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39)
                || $0 == 0x2B || $0 == 0x2F || $0 == 0x3D
        }
        var body = Substring(s)
        var pad = 0
        while body.last == "=" { body.removeLast(); pad += 1 }
        guard ok, pad <= 2, !body.contains("=") else { return nil }
        return Data(base64Encoded: s)
    }
}

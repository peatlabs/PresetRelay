// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost

/// Text for a terminal: control, format, separator and bidirectional characters come out as `\u{...}` escapes, so
/// nothing a plugin, a worker or a file name wrote can move the cursor, set the title or reorder a line.
func terminalSafe(_ s: String) -> String {
    var out = ""
    for u in s.unicodeScalars {
        switch u.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate:
            out += "\\u{" + String(u.value, radix: 16) + "}"
        default:
            out.unicodeScalars.append(u)
        }
    }
    return out
}

/// Output of the scan: one JSON document, or a short table.
enum Report {
    static func json(results: [PluginResult], notAsked: [ScanTarget], options o: Options) -> Data {
        var doc: [String: Any] = [
            "tool": "presetrelay-scan",
            "plugins": results.map { plugin($0, options: o) },
            "notAsked": notAsked.map { t -> [String: Any] in
                var d = t.identity
                if case .notAsked(let why) = t.verdict { d["reason"] = why }
                return d
            },
        ]
        doc["summary"] = [
            "asked": results.count,
            "ok": results.filter { $0.status == .ok }.count,
            "failed": results.filter { $0.status == .failed }.count,
            "notParticipating": results.filter { $0.status == .notParticipating }.count,
            "notAsked": notAsked.count,
            "presets": results.reduce(0) { $0 + ($1.listing?.presets.count ?? 0) },
        ]
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return ((try? JSONSerialization.data(withJSONObject: doc, options: options)) ?? Data("{}".utf8))
            + Data("\n".utf8)
    }

    static func plugin(_ r: PluginResult, options o: Options) -> [String: Any] {
        var d: [String: Any] = [
            "plugin": r.target.identity, "status": r.status.rawValue,
            "seconds": (r.seconds * 100).rounded() / 100,
        ]
        if let info = r.target.discovery {
            var disc: [String: Any] = ["relay": info.relay, "access": info.access.rawValue, "kind": info.kind.rawValue]
            if let n = info.startupMs { disc["startupMs"] = n }
            d["discovery"] = disc
        }
        if let e = r.error { d["error"] = e }
        if let h = r.hello { d["hello"] = hello(h) }
        if let l = r.listing {
            d["counts"] = [
                "presets": l.presets.count, "pages": l.pages, "restarts": l.restarts, "truncated": l.truncated,
                "revision": l.revision,
            ]
            d["drops"] = drops(l.drops)
            if o.includePresets { d["presets"] = l.presets.map(preset) }
        }
        return d
    }

    static func hello(_ h: Hello) -> [String: Any] {
        var limits: [String: Any] = ["timeoutMs": h.limits.timeoutMs, "loadMode": "\(h.limits.loadMode)"]
        if let v = h.limits.pageMax { limits["pageMax"] = v }
        if let v = h.limits.loadsPerMinute { limits["loadsPerMinute"] = v }
        var d: [String: Any] = [
            "relay": h.relay, "access": h.access.rawValue, "ops": h.ops.sorted(), "revision": h.revision,
            "idStability": h.idStability.rawValue, "building": h.building, "limits": limits, "packs": h.packs.count,
            "plugin": compact([
                "name": h.plugin.name, "id": h.plugin.id, "version": h.plugin.version,
                "kind": h.plugin.kind.rawValue, "startupMs": h.plugin.startupMs,
            ]),
        ]
        if let a = h.authorization {
            d["authorization"] = compact(["state": a.state.rawValue, "reason": a.reason?.rawValue])
        }
        if let n = h.presetCount { d["presetCount"] = n }
        return d
    }

    static func drops(_ c: DropCounts) -> [String: Int] {
        [
            "invalidId": c.invalidID, "missingName": c.missingName, "malformed": c.malformed, "duplicate": c.duplicate,
            "overLimit": c.overLimit, "total": c.total,
        ]
    }

    /// The cleaned record only; `raw` stays out so nothing unchecked is printed.
    static func preset(_ p: Preset) -> [String: Any] {
        var d: [String: Any] = [
            "id": p.id, "name": p.name, "available": p.available, "origin": p.origin.rawValue,
            "kind": p.kind.rawValue,
        ]
        d["description"] = p.description
        d["creator"] = p.creator
        d["bank"] = p.bank
        d["unavailableReason"] = p.unavailableReason
        d["previewAudio"] = p.previewAudio
        if !p.tags.isEmpty { d["tags"] = p.tags }
        if !p.categories.isEmpty { d["categories"] = p.categories }
        if !p.fields.isEmpty { d["fields"] = p.fields }
        if let pack = p.pack { d["pack"] = compact(["id": pack.id, "name": pack.name, "version": pack.version]) }
        if let r = p.rights {
            d["rights"] = compact([
                "level": r.level.rawValue, "license": r.license, "pack": r.pack, "terms": r.terms,
                "acquire": r.acquire,
            ])
        }
        if !p.requires.isEmpty {
            d["requires"] = p.requires.map { compact(["kind": $0.kind, "name": $0.name, "hash": $0.hash]) }
        }
        if let l = p.location { d["location"] = compact(["kind": l.kind, "uri": l.uri]) }
        return compact(d)
    }

    private static func compact(_ d: [String: Any?]) -> [String: Any] {
        d.compactMapValues { $0 }
    }

    // MARK: table

    static func table(results: [PluginResult], notAsked: [ScanTarget]) -> String {
        var rows: [[String]] = [["plugin", "status", "relay/access", "presets", "dropped", "time"]]
        var notes: [String] = []
        for r in results {
            var level = r.hello.map { "\($0.relay)/\($0.access.rawValue)" } ?? "-"
            if r.hello?.authorization?.state == .limited { level += " limited" }
            rows.append([
                terminalSafe(r.target.name), r.status.rawValue, level,
                r.listing.map { grouped($0.presets.count) } ?? "-",
                r.listing.map { grouped($0.drops.total) } ?? "-", String(format: "%.1fs", r.seconds),
            ])
            if let e = r.error { notes.append("\(terminalSafe(r.target.name)): \(terminalSafe(e))") }
        }
        var widths = rows[0].map { $0.count }
        for row in rows { for (i, c) in row.enumerated() { widths[i] = max(widths[i], c.count) } }
        var out = rows.map { row in
            row.enumerated().map { i, c in
                let pad = String(repeating: " ", count: widths[i] - c.count)
                return i >= 3 && i <= 4 ? pad + c : c + pad
            }.joined(separator: "  ")
        }
        out.insert(String(repeating: "-", count: out[0].count), at: 1)
        if !notes.isEmpty { out += [""] + notes }
        if !notAsked.isEmpty { out += ["", "\(notAsked.count) plugin(s) not asked (see --list-plugins, --ask-all)"] }
        return out.joined(separator: "\n") + "\n"
    }

    static func pluginList(asked: [ScanTarget], notAsked: [ScanTarget]) -> String {
        var out = asked.map { t in
            [terminalSafe(t.name), "\(t.type ?? "-")/\(t.sub ?? "-")/\(t.mfr ?? "-")", terminalSafe(t.path ?? "-")]
                .joined(separator: "\t")
        }
        if !notAsked.isEmpty { out.append("\(notAsked.count) plugin(s) would not be asked") }
        return out.joined(separator: "\n") + "\n"
    }

    private static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}

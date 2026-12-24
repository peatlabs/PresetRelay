// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost
import PresetRelayHostProcess

/// One plugin the scan considers, with the decision about asking it.
struct ScanTarget {
    enum Verdict {
        case ask
        case notAsked(String)
    }

    let name: String
    let type: String?
    let sub: String?
    let mfr: String?
    let path: String?
    let discovery: DiscoveryInfo?
    var verdict: Verdict
    /// On the `--clean-exit` list: its worker ends with a normal exit.
    var cleanExit = false
    /// Bundle file name without the extension, as used on skip lists.
    var bundleName: String? {
        path.map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".component", with: "") }
    }

    var identity: [String: Any] {
        var d: [String: Any] = ["name": name]
        if let type { d["type"] = type }
        if let sub { d["sub"] = sub }
        if let mfr { d["mfr"] = mfr }
        if let path { d["path"] = path }
        return d
    }
}

enum Targets {
    static let defaultTypes: Set<String> = ["aumu", "aumf", "aufx", "aumx"]

    /// The plugins to consider and what to do with each: `--plugin` selects, the skip list and the discovery
    /// information decide (ScanPolicy), `--ask-all` and `--plugin` count as the user asking.
    static func build(_ o: Options, skip: Set<String>, cleanExit: Set<String> = []) throws -> [ScanTarget] {
        let installed = PluginLocator.installed(types: o.types ?? (o.plugins.isEmpty ? defaultTypes : nil))
        var chosen: [ScanTarget] = []
        if o.plugins.isEmpty {
            chosen = installed.map { target(from: $0) }
        } else {
            for query in o.plugins {
                let found = try select(query, from: installed)
                for t in found where !chosen.contains(where: { $0.name == t.name && $0.path == t.path }) {
                    chosen.append(t)
                }
            }
        }
        let policy = ScanPolicy(askUndiscovered: o.askAll || !o.plugins.isEmpty, skip: skip)
        return chosen.map { t in
            var t = t
            let ids = [t.name, t.bundleName, t.path.flatMap { Discovery.bundleIdentifier(URL(fileURLWithPath: $0)) }]
                .compactMap { $0 }
            t.cleanExit = ids.contains(where: { cleanExit.contains($0) })
            switch policy.decision(identifiers: ids, discovery: t.discovery) {
            case .ask: t.verdict = .ask
            case .skipListed: t.verdict = .notAsked("on the skip list")
            case .notParticipating: t.verdict = .notAsked("discovery information names another major version")
            case .notDiscovered: t.verdict = .notAsked("no discovery information (use --ask-all or --plugin)")
            }
            return t
        }
    }

    private static func target(from p: InstalledPlugin) -> ScanTarget {
        let info = p.path.flatMap { Discovery.info(inBundle: URL(fileURLWithPath: $0)) }
        return ScanTarget(
            name: p.name, type: p.type, sub: p.sub, mfr: p.mfr, path: p.path, discovery: info,
            verdict: .ask)
    }

    private static func select(_ query: String, from installed: [InstalledPlugin]) throws -> [ScanTarget] {
        if query.contains("/") || query.hasSuffix(".component") {
            let path = (query as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw UsageError(message: "no such bundle: \(query)")
            }
            if let known = installed.first(where: { $0.path.map { samePath($0, path) } ?? false }) {
                return [target(from: known)]
            }
            let info = Discovery.info(inBundle: URL(fileURLWithPath: path))
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return [ScanTarget(name: name, type: nil, sub: nil, mfr: nil, path: path, discovery: info, verdict: .ask)]
        }
        let needle = query.lowercased()
        let hits = installed.filter { p in
            p.name.lowercased() == needle || p.path.map { bundleBase($0).lowercased() == needle } == true
        }
        let found =
            hits.isEmpty
            ? installed.filter { p in
                p.name.lowercased().contains(needle)
                    || p.path.map { bundleBase($0).lowercased().contains(needle) } == true
            }
            : hits
        guard !found.isEmpty else { throw UsageError(message: "no installed plugin matches \"\(query)\"") }
        return found.map { target(from: $0) }
    }

    private static func bundleBase(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }
}

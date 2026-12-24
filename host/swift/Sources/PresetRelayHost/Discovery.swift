// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What a plugin advertises without being loaded (spec 3.3).
public struct DiscoveryInfo: Sendable, Equatable {
    public enum Source: Sendable, Equatable { case discoveryFile, infoPlist, clapFeature }

    public var relay: Int
    public var access: Access
    public var kind: PluginKind
    /// Relative path to a manifest, as given; resolve it with `Discovery.manifestURL`.
    public var manifest: String?
    /// Typical time to instantiate the plugin in milliseconds; nil when absent or invalid.
    public var startupMs: Int?
    public var source: Source

    /// Only major version 1 takes part (spec 10).
    public var takesPart: Bool { relay == 1 }
}

/// A level-1 manifest (spec 4.1), validated and cleaned.
public struct Manifest: @unchecked Sendable {
    public var plugin: PluginInfo
    public var revision: String
    public var presets: [Preset]
    public var collections: [PresetCollection]
    public var packs: [Pack]
    public var policy: Policy?
    public var fieldDefs: [FieldDef]
    public var drops: DropCounts
    /// Member ids that name no preset, removed from their collection.
    public var danglingMembers: Int
}

public enum ManifestError: Error, Equatable {
    case unreadable
    case tooLarge
    case notJSON
    case notParticipating
    case invalid(String)
}

/// Where manifests are looked up under Application Support (spec 4.1, items 2 and 3).
public struct ManifestRoots: Sendable {
    public var system: URL
    public var user: URL

    public init(system: URL, user: URL) {
        self.system = system
        self.user = user
    }

    public static var standard: ManifestRoots {
        ManifestRoots(
            system: URL(fileURLWithPath: "/Library/Application Support/PresetRelay", isDirectory: true),
            user: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/PresetRelay", isDirectory: true))
    }
}

public enum Discovery {
    public static let maxFileBytes = 16 * 1024 * 1024
    private static let sanitizer = Sanitizer()

    /// Reads discovery information from a bundle: `Contents/Resources/PresetRelay/discovery.json`, then the
    /// `PresetRelay` key of `Contents/Info.plist`. Nothing is loaded or run.
    public static func info(inBundle bundle: URL) -> DiscoveryInfo? {
        let file = resources(bundle).appendingPathComponent("discovery.json")
        if let data = read(file), let json = JSON.object(from: data),
            let info = parse(json, source: .discoveryFile)
        {
            return info
        }
        if let plist = infoPlist(bundle), let info = parse(plist["PresetRelay"] as Any, source: .infoPlist) {
            return info
        }
        return nil
    }

    /// The same object from either source; nil when it is not an object with an integer `relay`.
    public static func parse(_ value: Any, source: DiscoveryInfo.Source) -> DiscoveryInfo? {
        guard let d = JSON.dict(value), let relay = JSON.int(d["relay"]) else { return nil }
        let manifest = JSON.string(d["manifest"]).flatMap { safeRelative($0) ? $0 : nil }
        return DiscoveryInfo(
            relay: relay, access: sanitizer.word(d["access"], Access.self, .catalog),
            kind: sanitizer.word(d["kind"], PluginKind.self, .unspecified), manifest: manifest,
            startupMs: Sanitizer.startupMs(d["startupMs"]), source: source)
    }

    /// CLAP: a plain scan of the plugin binary for the feature string `presetrelay`. A hint only; `hello` decides.
    public static func clapAdvertises(_ binary: URL) -> Bool {
        guard let data = try? Data(contentsOf: binary, options: .alwaysMapped) else { return false }
        return data.range(of: Data("presetrelay".utf8)) != nil
    }

    public static func bundleIdentifier(_ bundle: URL) -> String? {
        (infoPlist(bundle)?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Manifest candidates in the spec's order: the bundle's own, then the system and user folders named by the
    /// bundle identifier. `discovery.manifest` replaces the bundle's default name.
    public static func manifestURLs(
        bundle: URL, bundleID: String?, discovery: DiscoveryInfo? = nil,
        roots: ManifestRoots = .standard
    ) -> [URL] {
        var out = [resources(bundle).appendingPathComponent(discovery?.manifest ?? "manifest.json")]
        if let id = bundleID, safeRelative(id) {
            out.append(roots.system.appendingPathComponent(id).appendingPathComponent("manifest.json"))
            out.append(roots.user.appendingPathComponent(id).appendingPathComponent("manifest.json"))
        }
        return out
    }

    /// The first manifest that reads and validates, searching the places in `manifestURLs`; failing that, any
    /// manifest under the Application Support roots whose `plugin.identity.au` equals `au`.
    public static func manifest(
        bundle: URL, discovery: DiscoveryInfo? = nil, au: [String: String]? = nil,
        roots: ManifestRoots = .standard
    ) -> Manifest? {
        let id = bundleIdentifier(bundle)
        for url in manifestURLs(bundle: bundle, bundleID: id, discovery: discovery, roots: roots) {
            if let m = try? readManifest(at: url) { return m }
        }
        guard let au else { return nil }
        for root in [roots.system, roots.user] {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for dir in dirs.sorted(by: { $0.path < $1.path }) {
                if let m = try? readManifest(at: dir.appendingPathComponent("manifest.json")),
                    m.plugin.identity["au"] == au
                {
                    return m
                }
            }
        }
        return nil
    }

    public static func readManifest(at url: URL) throws -> Manifest {
        guard let data = read(url, limit: maxFileBytes + 1) else { throw ManifestError.unreadable }
        if data.count > maxFileBytes { throw ManifestError.tooLarge }
        guard JSON.bytesWithinLimits(data) else {
            throw ManifestError.invalid("nests too deeply or holds too many values")
        }
        guard let json = JSON.object(from: data), let doc = JSON.dict(json) else {
            throw ManifestError.notJSON
        }
        return try parseManifest(doc)
    }

    /// Spec 4.1 and `tools/manifest.py check`: `relay` is 1; `plugin` has a name and an id; `presets` is a non-empty
    /// list. Records that break the rules are dropped and counted; collection members that name no preset are removed.
    public static func parseManifest(_ doc: [String: Any], caps: HostCaps = .reference) throws -> Manifest {
        let s = Sanitizer(caps: caps)
        guard JSON.isWithinLimits(doc) else { throw ManifestError.invalid("nests too deeply or holds too many values") }
        guard let relay = JSON.int(doc["relay"]), relay == 1 else { throw ManifestError.notParticipating }
        guard let plugin = JSON.dict(doc["plugin"]), let name = JSON.string(plugin["name"]),
            let pid = JSON.string(plugin["id"]), !s.text(name, limit: caps.nameChars).isEmpty, !pid.isEmpty
        else { throw ManifestError.invalid("plugin needs a name and an id") }
        guard let items = JSON.array(doc["presets"]), !items.isEmpty else {
            throw ManifestError.invalid("presets must be a non-empty list")
        }
        var shell = doc
        shell["ok"] = true
        shell["ops"] = ["hello", "list", "get"]
        shell["access"] = "catalog"
        shell["revision"] = JSON.string(doc["revision"]) ?? "manifest"
        shell["limits"] = nil
        shell["counts"] = nil
        guard let hello = s.hello(shell) else { throw ManifestError.invalid("plugin description") }

        var presets: [Preset] = []
        var ids = Set<String>()
        var drops = DropCounts()
        for item in items {
            if presets.count >= caps.presets { drops.overLimit += 1; continue }
            switch s.record(item) {
            case .dropped(let reason): drops[keyPath: reason] += 1
            case .preset(let p): if ids.insert(p.id).inserted { presets.append(p) } else { drops.duplicate += 1 }
            }
        }
        var dangling = 0
        let collections = (JSON.array(doc["collections"]) ?? []).prefix(caps.collections).compactMap {
            item -> PresetCollection? in
            guard var c = s.collection(item) else { return nil }
            let members = (JSON.array(JSON.dict(item)?["presetIds"]) ?? []).compactMap { JSON.string($0) }
            c.presetIds = members.filter { ids.contains($0) }
            dangling += members.count - c.presetIds.count
            return c
        }
        return Manifest(
            plugin: hello.plugin, revision: hello.revision, presets: presets, collections: Array(collections),
            packs: hello.packs, policy: hello.policy, fieldDefs: hello.fieldDefs, drops: drops,
            danglingMembers: dangling)
    }

    // MARK: files

    private static func resources(_ bundle: URL) -> URL {
        let inContents = bundle.appendingPathComponent("Contents/Resources/PresetRelay", isDirectory: true)
        if FileManager.default.fileExists(atPath: inContents.path) { return inContents }
        return bundle.appendingPathComponent("PresetRelay", isDirectory: true)
    }

    private static func infoPlist(_ bundle: URL) -> [String: Any]? {
        for path in ["Contents/Info.plist", "Info.plist"] {
            if let data = read(bundle.appendingPathComponent(path)),
                let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            {
                return plist
            }
        }
        return nil
    }

    /// Reads at most `limit` bytes of a regular file.
    private static func read(_ url: URL, limit: Int = 1024 * 1024) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: limit)
    }

    /// A relative path inside the bundle: no scheme, no leading slash, no `..`.
    private static func safeRelative(_ p: String) -> Bool {
        !p.isEmpty && !p.hasPrefix("/") && !p.contains("\\") && !p.contains(":") && !p.contains("\0")
            && !p.split(separator: "/").contains("..")
    }
}

/// Decides whether a plugin is loaded to be asked (spec 3.3, HOSTING.md step 1).
public struct ScanPolicy: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Load it and ask `hello`.
        case ask
        /// On the skip list: never loaded without the user; discovery files and manifests still work.
        case skipListed
        /// Its discovery information names a major version this host does not implement.
        case notParticipating
        /// No discovery information, and the user has not turned scanning on.
        case notDiscovered
    }

    /// True when the user enabled scanning or asked for this plugin.
    public var askUndiscovered: Bool
    /// Bundle identifiers, bundle names or plugin names that must not be loaded unattended.
    public var skip: Set<String>

    public init(askUndiscovered: Bool = false, skip: Set<String> = []) {
        self.askUndiscovered = askUndiscovered
        self.skip = skip
    }

    public func decision(identifiers: [String], discovery: DiscoveryInfo?) -> Decision {
        if identifiers.contains(where: { skip.contains($0) }) { return .skipListed }
        if let d = discovery { return d.takesPart ? .ask : .notParticipating }
        return askUndiscovered ? .ask : .notDiscovered
    }

    /// One identifier per line; blank lines and lines starting with `#` are ignored.
    public static func parseSkipList(_ text: String) -> Set<String> {
        Set(
            text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") })
    }
}

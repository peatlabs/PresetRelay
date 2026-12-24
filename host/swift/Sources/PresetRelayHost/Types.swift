// SPDX-License-Identifier: Apache-2.0
import Foundation

public enum Access: String, Sendable { case catalog, audition, insight, open }
public enum PluginKind: String, Sendable { case instrument, effect, midiEffect = "midi-effect", other, unspecified }
public enum IDStability: String, Sendable { case permanent, perInstall = "per-install", session }
public enum LoadMode: Sendable { case sync, async }
public enum Origin: String, Sendable { case factory, pack, user, cloud, unspecified }
public enum RecordKind: String, Sendable { case single, composite, unspecified }
public enum RightsLevel: String, Sendable { case free, restricted, `private`, unspecified }
public enum Permission: String, Sendable { case allow, ask, deny, unspecified }
public enum Portability: String, Sendable {
    case selfContained = "self-contained", reference, requiresContent = "requires-content", unspecified
}
public enum Entitlement: String, Sendable { case owned, notOwned = "not_owned", unknown }
public enum AuthState: String, Sendable { case ok, needed, limited }
public enum AuthReason: String, Sendable {
    case expired, notActivated = "not_activated", offline, revoked, other, trial, demo
}

public struct Authorization: Sendable, Equatable {
    public var state: AuthState
    public var reason: AuthReason?
}

/// Rights block (spec 7). `acquire`, `terms` are https links to show, never to fetch.
public struct Rights: Sendable, Equatable {
    public var level: RightsLevel = .unspecified
    public var license: String?
    public var pack: String?
    public var terms: String?
    public var acquire: String?
}

/// Policy (spec 3.4). An absent key is `.unspecified`.
public struct Policy: Sendable, Equatable {
    public var analysis: Permission = .unspecified
    public var ai: Permission = .unspecified
    public var training: Permission = .unspecified
    public var capture: Permission = .unspecified
    public var share: Permission = .unspecified
    public var render: Permission = .unspecified

    public init() {}

    /// Keys this policy states win; the others come from `outer`.
    public func over(_ outer: Policy) -> Policy {
        func pick(_ a: Permission, _ b: Permission) -> Permission { a == .unspecified ? b : a }
        var p = Policy()
        p.analysis = pick(analysis, outer.analysis)
        p.ai = pick(ai, outer.ai)
        p.training = pick(training, outer.training)
        p.capture = pick(capture, outer.capture)
        p.share = pick(share, outer.share)
        p.render = pick(render, outer.render)
        return p
    }
}

public struct PluginInfo: Sendable, Equatable {
    public var name: String
    public var id: String
    public var version: String?
    public var kind: PluginKind = .unspecified
    /// Format name (`au`, `vst3`, `clap`) to its identity fields.
    public var identity: [String: [String: String]] = [:]
    public var accessibilityProfile: Int?
    /// Typical time to instantiate the plugin in milliseconds (0 to 600000); nil when absent or invalid (spec 3.3).
    public var startupMs: Int?
}

public struct Pack: Sendable, Equatable {
    public var id: String
    public var name: String?
    public var rights: Rights?
    public var policy: Policy?
}

public struct FieldDef: Sendable, Equatable {
    public var key: String
    public var label: String?
    public var type: String?
    public var values: [String] = []
    public var wellKnown = false
}

public struct Limits: Sendable, Equatable {
    public var timeoutMs: Int
    public var pageMax: Int?
    /// Nil when the plugin sets no limit (absent or 0).
    public var loadsPerMinute: Int?
    public var loadMode: LoadMode = .sync
}

/// A `hello` reply, cleaned. The `authorization` snapshot is returned to the caller and never cached (spec 8).
public struct Hello: Sendable {
    public var relay: Int
    public var plugin: PluginInfo
    public var access: Access
    /// The authority for what may be called; `access` is only a summary.
    public var ops: Set<String>
    public var revision: String
    public var building: Bool
    public var presetCount: Int?
    public var idStability: IDStability
    public var limits: Limits
    public var policy: Policy?
    public var packs: [Pack]
    public var fieldDefs: [FieldDef]
    public var authorization: Authorization?

    /// Rights of a preset: its own, else its pack's (`rights.pack` before `pack.id`); stated keys only.
    public func rights(for preset: Preset) -> Rights? {
        guard let id = preset.rights?.pack ?? preset.pack?.id,
            let packRights = packs.first(where: { $0.id == id })?.rights
        else { return preset.rights }
        guard var own = preset.rights else { return packRights }
        if own.level == .unspecified { own.level = packRights.level }
        own.license = own.license ?? packRights.license
        own.pack = own.pack ?? packRights.pack
        own.terms = own.terms ?? packRights.terms
        own.acquire = own.acquire ?? packRights.acquire
        return own
    }

    /// Policy per key: the narrowest scope that states the key wins (preset, pack, plugin).
    public func policy(for preset: Preset) -> Policy {
        let id = preset.rights?.pack ?? preset.pack?.id
        let pack = packs.first(where: { $0.id == id })?.policy
        return (preset.policy ?? Policy()).over(pack ?? Policy()).over(policy ?? Policy())
    }
}

public struct PackRef: Sendable, Equatable {
    public var id: String?
    public var name: String?
    public var version: String?
}

public struct Location: Sendable, Equatable {
    public var kind: String?
    /// An https link or a path relative to the plugin's content folder.
    public var uri: String?
}

public struct Program: Sendable, Equatable {
    public var msb: Int?
    public var lsb: Int?
    public var pc: Int?
}

public struct Requirement: Sendable, Equatable {
    public var kind: String?
    public var name: String
    public var hash: String?
}

/// A preset record after cleaning. `raw` is the record as received: untrusted, never show or follow it.
public struct Preset: @unchecked Sendable {
    public var id: String
    public var name: String
    public var description: String?
    public var creator: String?
    public var pack: PackRef?
    public var bank: String?
    public var origin: Origin = .unspecified
    public var kind: RecordKind = .unspecified
    public var uses: [String] = []
    public var available = true
    /// Why the preset is unavailable: kept only when `available` is false, cleaned and cut to 200 characters.
    public var unavailableReason: String?
    public var tags: [String] = []
    public var categories: [[String]] = []
    public var fields: [String: [String]] = [:]
    public var rights: Rights?
    public var policy: Policy?
    public var portability: Portability = .unspecified
    public var requires: [Requirement] = []
    public var location: Location?
    public var previewAudio: String?
    public var program: Program?
    public var raw: [String: Any] = [:]
}

public struct DropCounts: Sendable, Equatable {
    public var invalidID = 0
    public var missingName = 0
    public var malformed = 0
    public var duplicate = 0
    public var overLimit = 0
    public var total: Int { invalidID + missingName + malformed + duplicate + overLimit }

    public init() {}

    mutating func add(_ o: DropCounts) {
        invalidID += o.invalidID; missingName += o.missingName; malformed += o.malformed
        duplicate += o.duplicate; overLimit += o.overLimit
    }
}

/// A complete listing. A listing that fails part-way throws instead of returning part of the catalog.
public struct Listing: @unchecked Sendable {
    public var presets: [Preset]
    public var revision: String
    public var drops: DropCounts
    /// True when a cap (pages, presets, or the caller's maximum) ended the listing before the last page.
    public var truncated: Bool
    public var pages: Int
    public var restarts: Int
}

public enum CollectionKind: String, Sendable { case factory, user, smart, unspecified }

public struct PresetCollection: Sendable, Equatable {
    public var id: String
    public var name: String
    public var kind: CollectionKind = .unspecified
    public var description: String?
    public var modified: String?
    /// Empty in a `collections` reply; filled by `collection(id:)`.
    public var presetIds: [String] = []
}

public struct Current: Sendable, Equatable {
    public var id: String?
    /// True when absent: loading another preset may discard the user's edits.
    public var modified: Bool
    public var rights: Rights?
    public var authorization: Authorization?
}

public enum RelayEvent: Sendable, Equatable {
    case presetChanged(id: String)
    case loaded(id: String)
    case loadFailed(id: String, error: RelayError)
    case catalogChanged(revision: String)
    case authorizationChanged(AuthState)
}

public struct EventBatch: Sendable, Equatable {
    public var events: [RelayEvent]
    public var next: String
}

public enum Verification: Sendable, Equatable {
    /// `current.id` equals the loaded id.
    case verified
    /// The plugin offers no `current`, or it kept answering without an id.
    case unverified
    /// `current` named another id for the whole polling window.
    case mismatch
    /// An async load whose `loaded` event has not arrived.
    case pending
}

public struct LoadResult: Sendable, Equatable {
    public var verification: Verification
    public var current: Current?
}

/// Reply of `referenceState` and `exportState`; `state` is decoded from base64.
public struct StateBlob: Sendable, Equatable {
    public var state: Data
    public var stateKind: String
    public var portability: Portability
    public var requires: [Requirement]
    /// `exportState` of a composite.
    public var parts: [StatePart]
}

public struct StatePart: Sendable, Equatable {
    public var id: String
    public var state: Data
    public var stateKind: String
}

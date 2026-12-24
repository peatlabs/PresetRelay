// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import AudioToolbox
import Foundation
import PresetRelayHost

/// Asks an Audio Unit instance the host already runs. It never loads, unloads, initializes, allocates render
/// resources or reconfigures the plugin, never owns it and never sits in the audio path: it only sends the read-only
/// requests in `allowedOps` (spec 4.3 and 8) through the plugin's own doorway.
///
/// A host calls it from its own isolation (any task or thread); the plugin call itself runs on the main thread,
/// so the main run loop must be running. A call stuck inside the plugin is the plugin's, not this library's: `send`
/// still returns `RelayError.timeout`, which is why the default limit is short (2 s). Treat a timeout or an error as
/// "unknown", and do not retry in a loop.
public final class AttachedAudioUnitTransport: RelayTransport, @unchecked Sendable {
    /// The only ops sent to an attached instance. Anything else throws without touching the plugin.
    public static let allowedOps: Set<String> = ["hello", "current", "events"]

    /// Longest wait for one call, in seconds. A larger `timeout` passed to `send` is cut to this.
    public let timeout: TimeInterval
    public let name: String?
    private let resolve: () -> (([String: Any]) throws -> [String: Any])?

    /// For an `AVAudioUnit` the host runs. Held weakly. Works for AU v3 (message channel) and for AU v2 loaded in the
    /// host's process (custom property). A v2 plugin the host loaded out of process answers `.notParticipating`
    /// without being called: Apple's bridge does not forward custom properties.
    public convenience init(_ unit: AVAudioUnit, timeout: TimeInterval = 2) {
        let isV3 = Self.isV3(unit.auAudioUnit)
        self.init(name: unit.auAudioUnit.componentName, timeout: timeout) { [weak unit] in
            guard let unit = unit else { return nil }
            switch Self.route(isV3: isV3, loadedInProcess: unit.auAudioUnit.isLoadedInProcess) {
            case .channel: return Self.caller(Self.channelDoor(unit.auAudioUnit))
            case .property: return Self.caller(.property(unit.audioUnit))
            case .refused: return { _ in throw RelayError.notParticipating }
            }
        }
    }

    /// Which doorway an attached instance can be asked through.
    enum Route: Equatable {
        case channel, property, refused
    }

    /// A v3 extension is asked through its message channel; a v2 plugin only through the property, and only when it
    /// is loaded in the host's own process.
    static func route(isV3: Bool, loadedInProcess: Bool) -> Route {
        if isV3 { return .channel }
        return loadedInProcess ? .property : .refused
    }

    /// For an `AUAudioUnit` the host runs. Held weakly. Reaches only the v3 message channel: a v2 plugin behind an
    /// `AUAudioUnit` answers `.notParticipating`; pass its `AVAudioUnit` or `AudioUnit` instead.
    public convenience init(_ unit: AUAudioUnit, timeout: TimeInterval = 2) {
        self.init(name: unit.componentName, timeout: timeout) { [weak unit] in
            guard let unit = unit else { return nil }
            return Self.caller(Self.channelDoor(unit))
        }
    }

    /// For a raw v2 `AudioUnit` (its custom property). The handle is not retained and cannot be checked for
    /// liveness or for in-process loading: the host must not call after disposing the instance, and must not use it
    /// for a plugin it loaded out of process (the call fails). Prefer the `AVAudioUnit` initializer.
    public convenience init(_ unit: AudioUnit, timeout: TimeInterval = 2) {
        nonisolated(unsafe) let unit = unit
        self.init(name: nil, timeout: timeout) { Self.caller(.property(unit)) }
    }

    /// `resolve` runs on the main thread and returns nil when the instance is gone. Tests supply a fake here.
    init(name: String?, timeout: TimeInterval, resolve: @escaping () -> (([String: Any]) throws -> [String: Any])?) {
        self.name = name
        self.timeout = timeout
        self.resolve = resolve
    }

    public func send(_ request: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let op = request["op"] as? String
        guard let op, Self.allowedOps.contains(op) else {
            throw RelayError.transport("op not allowed on an attached instance: \(op ?? "(none)")")
        }
        let resolve = self.resolve
        nonisolated(unsafe) let request = request
        return try await AudioUnitTransport.onMain(timeout: min(timeout, self.timeout)) {
            guard let call = resolve() else { throw RelayError.transport("instance is gone") }
            return try call(request)
        }
    }

    private static func caller(_ door: AudioUnitTransport.Door) -> ([String: Any]) throws -> [String: Any] {
        { try AudioUnitTransport.perform(door, $0) }
    }

    private static func channelDoor(_ unit: AUAudioUnit) -> AudioUnitTransport.Door {
        if #available(macOS 13.0, *) {
            let channel: AUMessageChannel? = unit.messageChannel(for: AudioUnitTransport.channelName)
            return .channel(channel)
        }
        return .channel(nil)
    }

    private static func isV3(_ unit: AUAudioUnit) -> Bool {
        AudioUnitTransport.isExtension(flags: unit.componentDescription.componentFlags)
    }
}

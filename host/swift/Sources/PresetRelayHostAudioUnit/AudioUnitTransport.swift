// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import AudioToolbox
import Foundation
import PresetRelayHost

/// Which plugin to instantiate.
public enum AudioUnitTarget {
    case description(AudioComponentDescription)
    /// A `.component` bundle; its first `AudioComponents` entry is used. The system must have it registered.
    case component(path: String)

    func resolve() throws -> AudioComponentDescription {
        switch self {
        case .description(let d): return d
        case .component(let path):
            let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
            guard let info = NSDictionary(contentsOf: plist),
                let first = (info["AudioComponents"] as? [[String: Any]])?.first,
                let type = first["type"] as? String, let sub = first["subtype"] as? String,
                let mfr = first["manufacturer"] as? String,
                let d = FourCC.description(type: type, sub: sub, manufacturer: mfr)
            else { throw RelayError.transport("no AudioComponents entry in \(path)") }
            return d
        }
    }
}

/// Talks to one Audio Unit: the v2 custom property (in-process only, spec 4.3) or the v3 message channel (4.2).
/// Every call runs on the main thread, one at a time. A call stuck in the plugin keeps the main thread busy: `send`
/// still returns `.timeout`, but only a helper process (`WorkerTransport`) can recover from that.
public final class AudioUnitTransport: RelayTransport, @unchecked Sendable {
    public static let propertyID: AudioUnitPropertyID = 1346457454
    public static let channelName = "presetrelay.v1"

    enum Door {
        case property(AudioUnit)
        case channel(Any?)  // an AUMessageChannel (macOS 13+) or nil
    }

    private let unit: AVAudioUnit
    private let door: Door
    public let name: String?
    /// `"au3"` for the message channel, `"au2"` for the custom property (the doorway names of the ready line).
    public var doorway: String {
        if case .channel = door { return "au3" }
        return "au2"
    }

    private init(unit: AVAudioUnit, door: Door) {
        self.unit = unit
        self.door = door
        name = unit.auAudioUnit.componentName
    }

    /// True for an Audio Unit v3 extension, which the system flags in the component's description.
    public static func isExtension(flags: UInt32) -> Bool {
        flags & AudioComponentFlags.isV3AudioUnit.rawValue != 0
    }

    /// How to instantiate: a v3 extension out of process (forced in-process it may never finish its catalog), a v2
    /// component in process (only there does the custom property answer). Chosen per component, never globally.
    public static func loadOptions(flags: UInt32) -> AudioComponentInstantiationOptions {
        isExtension(flags: flags) ? .loadOutOfProcess : .loadInProcess
    }

    /// Instantiates the plugin and allocates render resources (some plugins list presets only afterwards).
    /// Starts on the main queue, so the main run loop must be running; the calling thread never waits for it.
    /// Calls `completion` on the main queue.
    public static func open(
        _ target: AudioUnitTarget, timeout: TimeInterval = 60,
        completion: @escaping (Result<AudioUnitTransport, RelayError>) -> Void
    ) {
        // Why: a plugin whose init needs the main thread would deadlock if it were created on any other thread.
        DispatchQueue.main.async { openOnMain(target, timeout: timeout, completion: completion) }
    }

    /// A plugin that asks its host for tempo or transport state gets 120 bpm in 4/4, stopped, instead of nothing:
    /// some plugins list different presets, or none, without a musical context.
    private static func giveHostContext(_ unit: AUAudioUnit) {
        unit.musicalContextBlock = { tempo, numerator, denominator, beat, sampleOffset, downbeat in
            tempo?.pointee = 120
            numerator?.pointee = 4
            denominator?.pointee = 4
            beat?.pointee = 0
            sampleOffset?.pointee = 0
            downbeat?.pointee = 0
            return true
        }
        unit.transportStateBlock = { flags, samplePosition, cycleStart, cycleEnd in
            flags?.pointee = []
            samplePosition?.pointee = 0
            cycleStart?.pointee = 0
            cycleEnd?.pointee = 0
            return true
        }
    }

    private static func openOnMain(
        _ target: AudioUnitTarget, timeout: TimeInterval,
        completion: @escaping (Result<AudioUnitTransport, RelayError>) -> Void
    ) {
        let desc: AudioComponentDescription
        do { desc = try target.resolve() } catch {
            completion(.failure(error as? RelayError ?? .transport("\(error)")))
            return
        }
        var probe = AudioComponentDescription(
            componentType: desc.componentType, componentSubType: desc.componentSubType,
            componentManufacturer: desc.componentManufacturer,
            componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &probe) else {
            completion(.failure(.transport("Audio Unit is not registered")))
            return
        }
        var found = AudioComponentDescription()
        AudioComponentGetDescription(comp, &found)
        let isV3 = isExtension(flags: found.componentFlags)
        let lock = NSLock()
        var done = false
        let finish: (Result<AudioUnitTransport, RelayError>) -> Void = { result in
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            completion(result)
        }
        if timeout.isFinite {
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                DispatchQueue.main.async { finish(.failure(.timeout)) }
            }
        }
        AVAudioUnit.instantiate(with: probe, options: loadOptions(flags: found.componentFlags)) {
            unit, error in
            DispatchQueue.main.async {
                guard let unit = unit else {
                    finish(.failure(.transport("instantiation failed: \(error?.localizedDescription ?? "unknown")")))
                    return
                }
                giveHostContext(unit.auAudioUnit)
                try? unit.auAudioUnit.allocateRenderResources()
                finish(.success(AudioUnitTransport(unit: unit, door: makeDoor(unit, isV3: isV3))))
            }
        }
    }

    public static func open(_ target: AudioUnitTarget, timeout: TimeInterval = 60) async throws -> AudioUnitTransport {
        try await withCheckedThrowingContinuation { cont in
            open(target, timeout: timeout) { cont.resume(with: $0.mapError { $0 as Error }) }
        }
    }

    private static func makeDoor(_ unit: AVAudioUnit, isV3: Bool) -> Door {
        guard isV3 else { return .property(unit.audioUnit) }
        if #available(macOS 13.0, *) {
            let channel: AUMessageChannel? = unit.auAudioUnit.messageChannel(for: channelName)
            return .channel(channel)
        }
        return .channel(nil)
    }

    /// One request and its reply. Call on the main thread only.
    public func callOnMain(_ request: [String: Any]) throws -> [String: Any] {
        try Self.perform(door, request)
    }

    /// One request through one doorway, on the main thread. Shared with `AttachedAudioUnitTransport`.
    static func perform(_ door: Door, _ request: [String: Any]) throws -> [String: Any] {
        dispatchPrecondition(condition: .onQueue(.main))
        switch door {
        case .channel(let channel):
            guard #available(macOS 13.0, *), let channel = channel as? AUMessageChannel else {
                throw RelayError.notParticipating
            }
            guard let reply = channel.callAudioUnit?(request) else {
                throw RelayError.transport("channel returned no reply")
            }
            var out: [String: Any] = [:]
            for (k, v) in reply { if let key = k as? String { out[key] = v } }
            return out
        case .property(let au):
            var cf = request as CFDictionary
            let set = withUnsafePointer(to: &cf) {
                AudioUnitSetProperty(
                    au, Self.propertyID, kAudioUnitScope_Global, 0, $0, UInt32(MemoryLayout<CFDictionary>.size))
            }
            if set == kAudioUnitErr_InvalidProperty || set == kAudioUnitErr_PropertyNotWritable {
                throw RelayError.notParticipating
            }
            guard set == noErr else { throw RelayError.transport("property set failed (\(set))") }
            var out: Unmanaged<CFDictionary>?
            var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
            let got = AudioUnitGetProperty(au, Self.propertyID, kAudioUnitScope_Global, 0, &out, &size)
            guard got == noErr, let dict = out?.takeRetainedValue() as? [String: Any] else {
                throw RelayError.transport("property get failed (\(got))")
            }
            return dict
        }
    }

    /// Runs the call on the main queue, which serializes requests. Returns `.timeout` after `timeout` seconds even
    /// if the plugin is still busy; a request that has not started by then is dropped.
    public func send(_ request: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        try await Self.onMain(timeout: timeout) { try self.callOnMain(request) }
    }

    /// Runs `work` on the main queue and resumes the caller after `timeout` seconds at the latest.
    static func onMain(
        timeout: TimeInterval, _ work: @escaping () throws -> [String: Any]
    ) async throws -> [String: Any] {
        nonisolated(unsafe) let work = work
        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var finished = false
            let resume: (Result<[String: Any], Error>) -> Bool = { result in
                lock.lock(); defer { lock.unlock() }
                guard !finished else { return false }
                finished = true
                cont.resume(with: result)
                return true
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { _ = resume(.failure(RelayError.timeout)) }
            DispatchQueue.main.async {
                lock.lock(); let skip = finished; lock.unlock()
                if skip { return }
                _ = resume(Result { try work() })
            }
        }
    }
}

// SPDX-License-Identifier: Apache-2.0
// Helpers shared by the Swift host tests: four-character codes, in-process instantiation and the AU property doorway.
// Compile it together with a test, e.g. `swiftc -O dev/testhost/Support.swift dev/testhost/referencetest.swift -o <out>`.
import AVFoundation
import AudioToolbox

/// The AU property id of the PresetRelay doorway. Equals `presetrelay::kAUPropertyID` in plugin/sdk/cpp/PresetRelay.h.
let kAUPropertyID: AudioUnitPropertyID = 1346457454

/// "aumu" -> 0x61756D75.
func cc(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

func componentDescription(type: String, sub: String, manufacturer: String) -> AudioComponentDescription {
    AudioComponentDescription(componentType: cc(type), componentSubType: cc(sub), componentManufacturer: cc(manufacturer), componentFlags: 0, componentFlagsMask: 0)
}

/// Instantiates a plugin and waits up to `timeout` seconds. nil on failure.
func instantiate(_ desc: AudioComponentDescription, options: AudioComponentInstantiationOptions = [.loadInProcess], timeout: TimeInterval = 60) -> AVAudioUnit? {
    var out: AVAudioUnit?
    let sem = DispatchSemaphore(value: 0)
    AVAudioUnit.instantiate(with: desc, options: options) { u, _ in out = u; sem.signal() }
    _ = sem.wait(timeout: .now() + timeout)
    return out
}

/// One request/reply over the AU property doorway. nil if either property call fails.
func call(_ au: AudioUnit, _ req: [String: Any]) -> [String: Any]? {
    var cf = req as CFDictionary
    guard withUnsafePointer(to: &cf, { AudioUnitSetProperty(au, kAUPropertyID, kAudioUnitScope_Global, 0, $0, UInt32(MemoryLayout<CFDictionary>.size)) }) == noErr else { return nil }
    var out: Unmanaged<CFDictionary>?
    var sz = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
    guard AudioUnitGetProperty(au, kAUPropertyID, kAudioUnitScope_Global, 0, &out, &sz) == noErr else { return nil }
    return out?.takeRetainedValue() as? [String: Any]
}

/// The error code of a reply, "ok" for a success, "nil" for no reply.
func code(_ r: [String: Any]?) -> String {
    if let c = (r?["error"] as? [String: Any])?["code"] as? String { return c }
    return (r?["ok"] as? Bool ?? (r?["ok"] as? Int == 1)) ? "ok" : "nil"
}

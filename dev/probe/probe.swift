// SPDX-License-Identifier: Apache-2.0
// Probe: how do installed Audio Units answer the PresetRelay doorways (property and message channel)?
// Build: swiftc -O dev/probe/probe.swift -o build/probe
//   probe list                      -> one component per line: type sub mfr | name
//   probe one <type> <sub> <mfr> <inproc|outproc>  -> one JSON line of findings
import AVFoundation
import AudioToolbox

let channelName = "presetrelay.v1"
let customIDs: [AudioUnitPropertyID] = [1346457454, 1346457455, 1346457456]  // the property id and the next two

func fourCC(_ s: String) -> UInt32 { UInt32(s, radix: 16) ?? 0 }
func textCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
func str(_ v: UInt32) -> String {
    String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .macOSRoman) ?? "????"
}

let args = CommandLine.arguments
if args.count >= 2, args[1] == "list" {
    var d = AudioComponentDescription()
    // optional 3rd argument: component type as 4 characters (default aumu = instruments). Effects: aufx, aumf (MIDI-controlled effects).
    let wanted = args.count >= 3 ? args[2] : "aumu"
    d.componentType = textCC(wanted)
    for c in AVAudioUnitComponentManager.shared().components(matching: d) {
        let x = c.audioComponentDescription
        print("\(String(x.componentType,radix:16)) \(String(x.componentSubType,radix:16)) \(String(x.componentManufacturer,radix:16)) | \(c.manufacturerName) | \(c.name) | v2=\(c.hasMIDIInput)")
    }
    exit(0)
}

guard args.count >= 6, args[1] == "one" else {
    FileHandle.standardError.write(Data("usage: probe list [type] | probe one <type> <sub> <mfr> <inproc|outproc>\n".utf8))
    exit(2)
}
var desc = AudioComponentDescription(componentType: fourCC(args[2]), componentSubType: fourCC(args[3]),
                                     componentManufacturer: fourCC(args[4]), componentFlags: 0, componentFlagsMask: 0)
let opts: AudioComponentInstantiationOptions = args[5] == "outproc" ? [.loadOutOfProcess] : [.loadInProcess]
var out: [String: Any] = ["mode": args[5]]
let sem = DispatchSemaphore(value: 0)
AVAudioUnit.instantiate(with: desc, options: opts) { unit, err in
    defer { sem.signal() }
    guard let unit else { out["error"] = "\(err?.localizedDescription ?? "nil")"; return }
    let au = unit.auAudioUnit
    out["channel"] = au.messageChannel(for: channelName) != nil
    out["factoryPresetsV3"] = au.factoryPresets?.count ?? -1
    out["userPresets"] = au.supportsUserPresets
    // v2-style property doorway
    let inst = unit.audioUnit
    var found: [Int] = []
    for id in customIDs {
        var size: UInt32 = 0, writable: DarwinBoolean = false
        if AudioUnitGetPropertyInfo(inst, id, kAudioUnitScope_Global, 0, &size, &writable) == noErr { found.append(Int(id)) }
    }
    out["customPropsAnswering"] = found
    // Real relay test: only a valid `hello` (dictionary with an integer `relay`) counts.
    var valid = "none"
    if args[5] == "inproc" {
        var req = ["op": "hello", "v": 1] as CFDictionary
        let st = withUnsafePointer(to: &req) { AudioUnitSetProperty(inst, 1346457454, kAudioUnitScope_Global, 0, $0, UInt32(MemoryLayout<CFDictionary>.size)) }
        var res: Unmanaged<CFDictionary>?
        var rsz = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        if st == noErr, AudioUnitGetProperty(inst, 1346457454, kAudioUnitScope_Global, 0, &res, &rsz) == noErr,
           let d = res?.takeRetainedValue() as? [String: Any], d["relay"] is Int { valid = "property" }
    } else if let raw = (au as AnyObject).perform(NSSelectorFromString("messageChannelFor:"), with: channelName),
              let ch = raw.takeUnretainedValue() as? AUMessageChannel,
              let d = ch.callAudioUnit?(["op": "hello", "v": 1]) as? [String: Any], d["relay"] is Int { valid = "channel" }
    out["validConnector"] = valid
    var size: UInt32 = 0, w: DarwinBoolean = false
    let st = AudioUnitGetPropertyInfo(inst, kAudioUnitProperty_FactoryPresets, kAudioUnitScope_Global, 0, &size, &w)
    out["factoryPresetsV2Status"] = Int(st)
}
if sem.wait(timeout: .now() + 20) == .timedOut { out["error"] = "timeout" }
let data = try! JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
exit(0)

// SPDX-License-Identifier: Apache-2.0
// Tiny host: instantiate the test AU (type aumu / PCt1 / PCnx) in a given mode and exercise the property doorway.
import AVFoundation
import AudioToolbox

let desc = componentDescription(type: "aumu", sub: "PCt1", manufacturer: "PCnx")
let mode = CommandLine.arguments.dropFirst().first ?? "inproc"
let opts: AudioComponentInstantiationOptions = mode == "outproc" ? [.loadOutOfProcess] : [.loadInProcess]
let sem = DispatchSemaphore(value: 0)
AVAudioUnit.instantiate(with: desc, options: opts) { unit, err in
    defer { sem.signal() }
    guard let unit else { print("\(mode): instantiate failed: \(String(describing: err))"); return }
    let au = unit.audioUnit
    let id = kAUPropertyID
    var size: UInt32 = 0, w: DarwinBoolean = false
    let info = AudioUnitGetPropertyInfo(au, id, kAudioUnitScope_Global, 0, &size, &w)
    print("\(mode): getPropertyInfo status=\(info) size=\(size)")
    var req: CFDictionary = ["op": "hello"] as CFDictionary
    let st = withUnsafePointer(to: &req) {
        AudioUnitSetProperty(au, id, kAudioUnitScope_Global, 0, $0, UInt32(MemoryLayout<CFDictionary>.size))
    }
    var out: Unmanaged<CFDictionary>?
    var sz = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
    let gt = AudioUnitGetProperty(au, id, kAudioUnitScope_Global, 0, &out, &sz)
    print("\(mode): set status=\(st) get status=\(gt) value=\(String(describing: out?.takeRetainedValue()))")
    // messageChannel(for:) is imported as non-optional but may return nil; perform() avoids the non-optional bridge.
    let ch = (unit.auAudioUnit as AnyObject).perform(NSSelectorFromString("messageChannelFor:"), with: "presetrelay.v1")
    print("\(mode): messageChannel returned \(ch == nil ? "nil" : "an object")")
}
if sem.wait(timeout: .now() + 20) == .timedOut { print("timeout") }

// SPDX-License-Identifier: Apache-2.0
// Does "load a preset, then read AUAudioUnit.fullState" capture it, and does that state restore on a fresh instance?
//   statetest <type> <sub> <mfr> <idA> <idB>      (4cc codes as text)
import AVFoundation
import AudioToolbox
let a = CommandLine.arguments
guard a.count >= 6 else { print("usage"); exit(2) }
let desc = AudioComponentDescription(componentType: cc(a[1]), componentSubType: cc(a[2]), componentManufacturer: cc(a[3]), componentFlags: 0, componentFlagsMask: 0)
func instantiate() -> AVAudioUnit? { instantiate(desc) }
func blob(_ state: [String: Any]?) -> Data? {
    guard let state else { return nil }
    return try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
}

func keyDiff(_ x: [String: Any]?, _ y: [String: Any]?) -> [String] {
    guard let x, let y else { return ["(nil)"] }
    var diffs: [String] = []
    for k in Set(x.keys).union(y.keys).sorted() {
        let bx = try? PropertyListSerialization.data(fromPropertyList: [k: x[k] as Any], format: .binary, options: 0)
        let by = try? PropertyListSerialization.data(fromPropertyList: [k: y[k] as Any], format: .binary, options: 0)
        if bx != by { diffs.append(k) }
    }
    return diffs
}
guard let u1 = instantiate(), let u2 = instantiate() else { print("instantiate failed"); exit(1) }
let au1 = u1.audioUnit, au2 = u2.audioUnit
let initial = u1.auAudioUnit.fullState
print("two reads, no change, differing keys:", keyDiff(initial, u1.auAudioUnit.fullState))
print("load A ok:", (call(au1, ["op": "get", "id": a[4]])?["ok"] as? Bool) ?? (call(au1, ["op": "get", "id": a[4]])?["ok"] as? Int ?? -1))
print("keys of fullState:", (initial ?? [:]).keys.sorted())
_ = call(au1, ["op": "load", "id": a[4]])
let stateA = u1.auAudioUnit.fullState
_ = call(au1, ["op": "load", "id": a[5]])
let stateB = u1.auAudioUnit.fullState
let bA = blob(stateA), bB = blob(stateB), bI = blob(initial)
print("sizes  initial:", bI?.count ?? -1, " A:", bA?.count ?? -1, " B:", bB?.count ?? -1)
print("A differs from B:", bA != bB, "  A differs from initial:", bA != bI)
// restore A onto a fresh instance, read it back
u2.auAudioUnit.fullState = stateA
let back = u2.auAudioUnit.fullState
print("A restored onto a fresh instance, reads back identical:", blob(back) == bA)
// a second capture of A through the relay exportState, to compare with the fullState route
if let exported = call(au1, ["op": "exportState", "id": a[4]]) { print("exportState(A) kind:", exported["stateKind"] ?? "?", " bytes(base64):", (exported["state"] as? String)?.count ?? -1) }

print("differing keys A vs B:", keyDiff(stateA, stateB))
print("differing keys A vs restored-readback:", keyDiff(stateA, back))
// the way the app does it: attach to an engine, run, set, wait
let engine = AVAudioEngine(); engine.attach(u2); engine.connect(u2, to: engine.mainMixerNode, format: nil)
try? engine.start(); u2.auAudioUnit.fullState = stateB; Thread.sleep(forTimeInterval: 0.6)
print("B restored in a running engine; differing keys vs B:", keyDiff(stateB, u2.auAudioUnit.fullState))
engine.stop()

// Functional check: compare the live parameter values instead of the state bytes.
func paramValues(_ u: AVAudioUnit) -> [String: Float] {
    var out: [String: Float] = [:]
    for p in u.auAudioUnit.parameterTree?.allParameters ?? [] { out[p.identifier] = p.value }
    return out
}
func diffCount(_ x: [String: Float], _ y: [String: Float]) -> (Int, Int) {
    var n = 0
    for (k, v) in x where abs((y[k] ?? .nan) - v) > 0.0001 { n += 1 }
    return (n, x.count)
}
guard let v1 = instantiate(), let v2 = instantiate(), let v3 = instantiate() else { exit(1) }
_ = call(v1.audioUnit, ["op": "load", "id": a[4]]); Thread.sleep(forTimeInterval: 1.0)
let afterLoadA = paramValues(v1)
_ = call(v3.audioUnit, ["op": "load", "id": a[5]]); Thread.sleep(forTimeInterval: 1.0)
let afterLoadB = paramValues(v3)
print("params differing between preset A and preset B (so the check is meaningful):", diffCount(afterLoadA, afterLoadB))
let capturedA = v1.auAudioUnit.fullState
v2.auAudioUnit.fullState = capturedA; Thread.sleep(forTimeInterval: 1.0)
print("fresh instance after restoring A's captured fullState vs A loaded via relay (differing params, total):", diffCount(afterLoadA, paramValues(v2)))

// SPDX-License-Identifier: Apache-2.0
// Integration test for the Audio Unit state marker (spec Appendix E.4) in an installed plugin. Opt-in: `make marker-
// test`.   markertest [<type> <sub> <mfr>] [--allow-no-marker]      default: aumu ODIN WAWA 1. load a preset through the
// relay, read fullState: the key "PresetRelay" names it (relay 1, valid id, nothing else but    modified and revision,
// under 1 KiB), and it follows a second load. 2. restore the saved state with the marker removed, with junk marker
// values, and with a marker naming a different valid    preset: each restore must succeed and give the preset the state
// itself holds, never the marker's, and the next fullState    must carry neither the junk nor the stale marker.
// --allow-no-marker: a plugin that writes no marker passes step 1 with a skip (the restore checks still run).
// An Audio Unit v3 app extension cannot be loaded in process, so this test does not cover one: the message says so.
// --expect-name: also require the preset's name (spec E.5) in the state dictionary's "name" and in the current preset
// after a load, and after a second load; off by default so a plugin that does not report it keeps passing.
import AVFoundation
import AudioToolbox

var args = Array(CommandLine.arguments.dropFirst())
let allowNone = args.contains("--allow-no-marker")
let expectName = args.contains("--expect-name")
args.removeAll { $0 == "--allow-no-marker" || $0 == "--expect-name" }
guard args.isEmpty || args.count == 3 else {
    print("usage: markertest [<type> <sub> <mfr>] [--allow-no-marker] [--expect-name]")
    exit(2)
}
let desc = args.isEmpty ? componentDescription(type: "aumu", sub: "ODIN", manufacturer: "WAWA")
                        : componentDescription(type: args[0], sub: args[1], manufacturer: args[2])

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("  \(ok ? "PASS" : "FAIL")  \(name) \(detail)")
    if !ok { failures += 1 }
}
func skip(_ name: String, _ why: String) { print("  skip  \(name) (\(why))") }

/// A plugin that builds its catalog after start answers `busy` until `hello` stops saying `building`.
func waitUntilReady(_ u: AVAudioUnit) {
    for _ in 0..<120 {
        if let h = call(u.audioUnit, ["op": "hello", "v": 1]), h["building"] as? Bool != true { return }
        Thread.sleep(forTimeInterval: 1)
    }
    print("the catalog is still building after 120 s"); exit(2)
}
func fresh() -> AVAudioUnit {
    guard let u = instantiate(desc) else {
        var d = desc
        if AudioComponentFindNext(nil, &d) != nil {
            print("the Audio Unit is installed but cannot be loaded in this process. An Audio Unit v3 app extension runs out of "
                  + "process, and this test reaches the relay through the Audio Unit v2 property doorway, so it cannot test one.")
        } else {
            print("no Audio Unit with this type, subtype and manufacturer is installed (check the arguments, or rescan with "
                  + "killall AudioComponentRegistrar)")
        }
        exit(2)
    }
    waitUntilReady(u)
    return u
}
func params(_ u: AVAudioUnit) -> [String: Float] {
    var out: [String: Float] = [:]
    for p in u.auAudioUnit.parameterTree?.allParameters ?? [] { out[p.identifier] = p.value }
    return out
}
func differing(_ x: [String: Float], _ y: [String: Float]) -> Int {
    x.reduce(0) { $0 + (abs((y[$1.key] ?? .nan) - $1.value) > 0.0001 ? 1 : 0) }
}
func settle() { Thread.sleep(forTimeInterval: 1.0) }
func currentId(_ u: AVAudioUnit) -> String? { call(u.audioUnit, ["op": "current"])?["id"] as? String }

/// Why `m` is not a valid marker, or nil when it is.
func markerFault(_ m: Any) -> String? {
    guard let d = m as? [String: Any] else { return "not a dictionary" }
    let known: Set<String> = ["relay", "id", "modified", "revision"]
    if let k = d.keys.first(where: { !known.contains($0) }) { return "unknown key \(k)" }
    guard (d["relay"] as? Int) == 1 else { return "relay is not 1" }
    guard let id = d["id"] as? String, !id.isEmpty, id.utf8.count <= 512, !id.contains("\0") else { return "bad id" }
    if let v = d["modified"], !(v is Bool) { return "modified is not a boolean" }
    if let v = d["revision"] {
        guard let r = v as? String, !r.isEmpty, r.count <= 256 else { return "bad revision" }
    }
    if let data = try? JSONSerialization.data(withJSONObject: d), data.count >= 1024 { return "\(data.count) bytes" }
    return nil
}

let probe = fresh()
guard let first = call(probe.audioUnit, ["op": "list", "limit": 200]), let recs = first["presets"] as? [[String: Any]],
      recs.count >= 2 else { print("the plugin does not answer list with at least two presets"); exit(2) }
let ids = recs.compactMap { $0["id"] as? String }
let idA = ids[0]

// The control: the state of preset A restored unchanged on an instance that holds another preset.
func holdingOther(_ other: String) -> AVAudioUnit {
    let u = fresh()
    _ = call(u.audioUnit, ["op": "load", "id": other, "discardEdits": true]); settle()
    return u
}
func restore(_ u: AVAudioUnit, _ state: [String: Any]) -> OSStatus {
    var cf = state as CFDictionary
    let size = UInt32(MemoryLayout<CFDictionary>.size)
    let st = withUnsafePointer(to: &cf) {
        AudioUnitSetProperty(u.audioUnit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, $0, size)
    }
    settle()
    return st
}

print("state marker, \(desc.componentType.fourCC) \(desc.componentSubType.fourCC) \(desc.componentManufacturer.fourCC)")
// Choose a second preset that really sounds different (a different parameter set), so a wrong restore shows.
let u1 = fresh()
_ = call(u1.audioUnit, ["op": "load", "id": idA, "discardEdits": true]); settle()
let paramsA = params(u1)
var idB = "", paramsB: [String: Float] = [:]
for cand in ids.dropFirst().prefix(12) {
    let u = holdingOther(cand)
    let p = params(u)
    if differing(paramsA, p) > 0 { idB = cand; paramsB = p; break }
}
guard !idB.isEmpty, let stateA = u1.auAudioUnit.fullState else { print("cannot find two presets that differ"); exit(2) }
print("presets: A \(idA), B \(idB)")

print("marker in the saved state")
if let m = stateA["PresetRelay"] {
    let fault = markerFault(m)
    check("the marker follows the rules (spec E.4)", fault == nil, "(\(fault ?? "ok"): \(m))")
    check("the marker names the loaded preset", ((m as? [String: Any])?["id"] as? String) == idA && currentId(u1) == idA)
    let u = holdingOther(idB)
    if let sb = u.auAudioUnit.fullState?["PresetRelay"] as? [String: Any] {
        check("the marker follows a second load", sb["id"] as? String == idB, "(\(sb["id"] ?? "nil"))")
    } else {
        check("the marker follows a second load", false, "(no marker after the load)")
    }
} else if allowNone {
    skip("marker in fullState", "the plugin writes no marker; optional")
} else {
    check("the plugin writes a marker after a load", false,
          "(no PresetRelay key; use --allow-no-marker for a plugin without one)")
}

if expectName {
    print("preset name (spec E.5)")
    func nameOf(_ id: String) -> String {
        ((recs.first { ($0["id"] as? String) == id })?["name"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func checkName(_ label: String, _ u: AVAudioUnit, _ id: String) {
        let want = nameOf(id)
        let sn = ((u.auAudioUnit.fullState?["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pn = (u.auAudioUnit.currentPreset?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        check("\(label): the state dictionary name is the preset's name", !want.isEmpty && sn == want, "(want \(want), got \(sn))")
        check("\(label): the current preset name is the preset's name", !want.isEmpty && pn == want, "(want \(want), got \(pn))")
    }
    checkName("after a load", u1, idA)
    checkName("after another load", holdingOther(idB), idB)
}

print("restore ignores the marker")
let u0 = holdingOther(idB)
check("control: restoring A's state unchanged succeeds", restore(u0, stateA) == noErr)
let control = params(u0)
check("control: the preset is A's and not B's", differing(control, paramsB) > 0 && differing(control, paramsA) == 0,
      "(vs A: \(differing(control, paramsA)), vs B: \(differing(control, paramsB)))")

let stale: [String: Any] = ["relay": 1, "id": idB, "revision": "stale-revision"]
let variants: [(String, [String: Any])] = {
    var removed = stateA; removed.removeValue(forKey: "PresetRelay")
    func with(_ v: Any) -> [String: Any] { var s = stateA; s["PresetRelay"] = v; return s }
    return [("marker removed", removed),
            ("marker is a string", with("junk marker")),
            ("marker is an array", with([1, "two", ["three": 3]] as [Any])),
            ("marker has the wrong relay", with(["relay": 2, "id": idB] as [String: Any])),
            ("marker is a dictionary with an id that is not text", with(["relay": 1, "id": 42] as [String: Any])),
            ("marker names a different valid preset", with(stale))]
}()
for (name, state) in variants {
    let u = holdingOther(idB)
    let status = restore(u, state)
    check("\(name): the restore succeeds", status == noErr, "(status \(status))")
    let p = params(u)
    check("\(name): the preset is what the state holds, not what the marker says",
          differing(p, control) == 0, "(differing from the control: \(differing(p, control)))")
    let after = u.auAudioUnit.fullState ?? [:]
    let m = after["PresetRelay"]
    let clean = m == nil || (markerFault(m!) == nil && (m as? [String: Any])?["id"] as? String == idA)
    check("\(name): the next fullState holds neither the junk nor the stale marker", clean,
          "(\(m.map { "\($0)" } ?? "no marker"))")
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)

extension UInt32 {
    var fourCC: String { String(decoding: [24, 16, 8, 0].map { UInt8((self >> $0) & 0xFF) }, as: UTF8.self) }
}

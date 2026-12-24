// SPDX-License-Identifier: Apache-2.0
// PresetRelay test host (macOS). Loads an AU in-process and talks to it over the AU property doorway.
//   testhost <type4cc> <sub4cc> <mfr4cc> [presetIdToLoad]
import AVFoundation
import AudioToolbox

let a = CommandLine.arguments
guard a.count >= 4 else { print("usage: testhost type sub mfr [presetId]"); exit(2) }
let desc = componentDescription(type: a[1], sub: a[2], manufacturer: a[3])
let sem = DispatchSemaphore(value: 0)
AVAudioUnit.instantiate(with: desc, options: [.loadInProcess]) { unit, err in
    defer { sem.signal() }
    guard let unit else { print("instantiate failed: \(String(describing: err))"); return }
    let au = unit.audioUnit
    guard let hello = call(au, ["op": "hello", "v": 1]), hello["relay"] != nil else { print("NOT a relay plugin"); return }
    print("hello:", hello)
    var all: [[String: Any]] = []
    var cursor: String?
    while true {
        var listRequest: [String: Any] = ["op": "list", "v": 1, "limit": 100]
        if let cursor { listRequest["cursor"] = cursor }
        guard let r = call(au, listRequest),
              let p = r["presets"] as? [[String: Any]] else { break }
        all += p
        guard let next = r["next"] as? String else { break }
        cursor = next
    }
    print("list: \(all.count) presets; first 3:", all.prefix(3).map { $0["id"] ?? "?" })
    let target = a.count > 4 ? a[4] : (all.first?["id"] as? String ?? "")
    if let g = call(au, ["op": "get", "id": target]) { print("get:", g) }
    if let e = call(au, ["op": "exportState", "id": target]), let s = e["state"] as? String {
        print("exportState: \(s.count) base64 chars, kind=\(e["stateKind"] ?? "?")")
    } else { print("exportState failed") }
    print("load:", call(au, ["op": "load", "id": target]) ?? "failed")
    print("current:", call(au, ["op": "current"]) ?? "failed")
    if let c = call(au, ["op": "collections"])?["collections"] as? [[String: Any]] {
        print("collections: \(c.count):", c.prefix(4).map { $0["name"] ?? "?" })
        if let id = c.first?["id"], let one = call(au, ["op": "collection", "id": id])?["collection"] as? [String: Any] {
            print("collection \(id): \((one["presetIds"] as? [Any])?.count ?? 0) ids")
        }
    }
    if let organ = all.first(where: { ($0["rights"] as? [String: Any])?["level"] as? String == "restricted" }) {
        print("restricted preset:", organ["id"] ?? "?", "pack:", (organ["rights"] as? [String: Any])?["pack"] ?? "?")
        print("entitled:", call(au, ["op": "entitled", "packs": ["odin-demo-organ", "other"], "ids": [organ["id"] as? String ?? ""]])?["entitled"] ?? "?")
    }
    if let seq = all.first(where: { $0["audition"] != nil }) { print("audition hint:", seq["name"] ?? "?", seq["audition"] ?? "?") }
    print("bad id:", call(au, ["op": "get", "id": "nope"]) ?? "failed")
}
if sem.wait(timeout: .now() + 60) == .timedOut { print("timeout") }

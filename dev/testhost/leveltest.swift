// SPDX-License-Identifier: Apache-2.0
// Tests access levels, plugin-enforced throttling and policy (spec 3.1, 3.2, 3.4) against a plugin that supports the
// PRESETRELAY_ACCESS / PRESETRELAY_LOADS_PER_MINUTE test switches (the Odin 2 and Surge XT forks).
//   leveltest <type> <sub> <mfr> <level> <loadsPerMinute> <presetId> [<policyDeniedPresetId>]
import AVFoundation
import AudioToolbox
let a = CommandLine.arguments
guard a.count >= 7 else { print("usage: leveltest type sub mfr level loadsPerMinute presetId [deniedId]"); exit(2) }
setenv("PRESETRELAY_ACCESS", a[4], 1); setenv("PRESETRELAY_LOADS_PER_MINUTE", a[5], 1)
let desc = AudioComponentDescription(componentType: cc(a[1]), componentSubType: cc(a[2]), componentManufacturer: cc(a[3]), componentFlags: 0, componentFlagsMask: 0)
let unit = instantiate(desc)
guard let u = unit else { print("instantiate failed"); exit(1) }
func call(_ req: [String: Any]) -> [String: Any]? { call(u.audioUnit, req) }
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "  PASS" : "  FAIL", name, detail); if !ok { failures += 1 } }

let hello = call(["op": "hello", "v": 1]) ?? [:]
let ops = (hello["ops"] as? [String]) ?? []
let limits = hello["limits"] as? [String: Any]
print("level requested:", a[4], " reported:", hello["access"] ?? "?", " ops:", ops.joined(separator: ","), " loadsPerMinute:", limits?["loadsPerMinute"] ?? "none")
check("hello reports the access level", (hello["access"] as? String) == a[4])
check("plugin kind and identity present", ((hello["plugin"] as? [String: Any])?["kind"] != nil) && ((hello["plugin"] as? [String: Any])?["identity"] != nil))
let level = ["catalog": 1, "audition": 2, "insight": 3, "open": 4][a[4]] ?? 4
check("load offered only from level 2", ops.contains("load") == (level >= 2))
check("exportState offered only at level 4", ops.contains("exportState") == (level >= 4))
if level < 2 {
    check("load at catalog level is unsupported", code(call(["op": "load", "id": a[6]])) == "unsupported")
} else {
    let limit = Int(a[5]) ?? 0
    var okCount = 0, limited = 0, retry = 0
    for _ in 0..<(limit > 0 ? limit + 3 : 6) {
        let r = call(["op": "load", "id": a[6]])
        if code(r) == "ok" { okCount += 1 } else if code(r) == "rate_limited" { limited += 1; retry = ((r?["error"] as? [String: Any])?["retryAfterMs"] as? Int) ?? 0 }
    }
    if limit > 0 {
        check("exactly \(limit) loads allowed in the window", okCount == limit, "(got \(okCount))")
        check("the rest are rate_limited with a sane retryAfterMs", limited == 3 && retry > 0 && retry <= 60000, "(limited \(limited), retryAfterMs \(retry))")
        check("hello states the limit", (limits?["loadsPerMinute"] as? Int) == limit)
    } else {
        check("no limit: every load succeeds", okCount == 6 && limited == 0)
    }
    if level >= 4 {
        let exp = call(["op": "exportState", "id": a[6]])
        check("exportState works at level 4", code(exp) == "ok" && exp?["state"] != nil)
        if a.count >= 8 { check("a preset whose policy says capture:deny is refused", code(call(["op": "exportState", "id": a[7]])) == "denied") }
    } else {
        check("exportState below level 4 is unsupported", code(call(["op": "exportState", "id": a[6]])) == "unsupported")
    }
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)

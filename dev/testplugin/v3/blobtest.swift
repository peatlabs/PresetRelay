// SPDX-License-Identifier: Apache-2.0
// Probes the size caps through the AUv3 test extension, in and out of process: replies up to the 16 MiB cap arrive,
// larger ones become a `failed` error reply, and a request over 64 KiB is `bad_request`.
import AVFoundation
import AudioToolbox

let desc = componentDescription(type: "aumu", sub: "PCt3", manufacturer: "PCnx")
var failures = 0
func check(_ mode: String, _ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  PASS" : "  FAIL", mode, name, detail); if !ok { failures += 1 }
}
func errorCode(_ r: [AnyHashable: Any]?) -> String? { (r?["error"] as? [String: Any])?["code"] as? String }

for (mode, opts) in [("outproc", AudioComponentInstantiationOptions.loadOutOfProcess), ("inproc", .loadInProcess)] {
    guard let unit = instantiate(desc, options: opts, timeout: 240) else { check(mode, "instantiate", false); continue }
    let ch = unit.auAudioUnit.messageChannel(for: "presetrelay.v1")
    for mb in [1, 4, 8, 15] {
        let t = Date()
        let n =
            (ch.callAudioUnit?(["op": "vendor.test.bytes", "bytes": mb * 1024 * 1024])["blob"] as? Data)?.count ?? -1
        check(mode, "\(mb) MB reply arrives", n == mb * 1024 * 1024, "in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
    }
    check(
        mode, "a reply over 16 MiB is failed",
        errorCode(ch.callAudioUnit?(["op": "vendor.test.bytes", "bytes": 32 * 1024 * 1024])) == "failed")
    check(
        mode, "a request over 64 KiB is bad_request",
        errorCode(ch.callAudioUnit?(["op": "hello", "pad": Data(count: 70 * 1024)])) == "bad_request")
    check(
        mode, "a 16 MB request is bad_request",
        errorCode(ch.callAudioUnit?(["op": "hello", "pad": Data(count: 16 * 1024 * 1024)])) == "bad_request")
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

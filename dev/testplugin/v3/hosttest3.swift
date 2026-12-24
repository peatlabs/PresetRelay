// SPDX-License-Identifier: Apache-2.0
// Conformance-style host test for the AUv3 test extension (the Swift reference): runs in-process and out-of-process.
import AVFoundation
import AudioToolbox

let desc = componentDescription(type: "aumu", sub: "PCt3", manufacturer: "PCnx")
var failures = 0
func check(_ mode: String, _ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  PASS" : "  FAIL", mode, name, detail); if !ok { failures += 1 }
}
for (mode, opts) in [("outproc", AudioComponentInstantiationOptions.loadOutOfProcess), ("inproc", .loadInProcess)] {
    let sem = DispatchSemaphore(value: 0)
    AVAudioUnit.instantiate(with: desc, options: opts) { unit, err in
        defer { sem.signal() }
        guard let unit else { check(mode, "instantiate", false, "\(String(describing: err))"); return }
        func call(_ req: [AnyHashable: Any], channel: String = "presetrelay.v1") -> [AnyHashable: Any]? {
            unit.auAudioUnit.messageChannel(for: channel).callAudioUnit?(req)
        }
        let hello = call(["op": "hello", "v": 1])
        check(mode, "hello returns an integer relay", (hello?["relay"] as? Int) == 1)
        check(
            mode, "hello states level and ops",
            (hello?["access"] as? String) == "audition" && ((hello?["ops"] as? [String]) ?? []).contains("load"))
        var ids: [String] = [], cursor: String?, pages = 0
        while true {
            var rq: [AnyHashable: Any] = ["op": "list", "limit": 2]; if let cursor { rq["cursor"] = cursor }
            guard let r = call(rq), let p = r["presets"] as? [[String: Any]] else { break }
            ids += p.compactMap { $0["id"] as? String }; pages += 1
            guard let n = r["next"] as? String else { break }; cursor = n
        }
        check(
            mode, "list pages to the end, no duplicates", ids.count == 5 && Set(ids).count == 5 && pages == 3,
            "(\(ids.count) ids, \(pages) pages)")
        check(
            mode, "get returns the same id",
            ((call(["op": "get", "id": ids.first ?? ""])?["preset"] as? [String: Any])?["id"] as? String) == ids.first)
        check(
            mode, "get of an unknown id is not_found",
            ((call(["op": "get", "id": "nope"])?["error"] as? [String: Any])?["code"] as? String) == "not_found")
        let l1 = call(["op": "load", "id": ids[1]]); let c1 = call(["op": "current"])
        check(
            mode, "load then current agree", l1?["ok"] as? Bool == true && (c1?["id"] as? String) == ids[1],
            "(load \(String(describing: l1)), current \(String(describing: c1)))")
        // spec 7.1: current reports the rights of a protected preset that is loaded, and none for a free one
        _ = call(["op": "load", "id": ids[4], "discardEdits": true])
        check(
            mode, "current reports rights for the restricted preset",
            ((call(["op": "current"])?["rights"] as? [String: Any])?["level"] as? String) == "restricted")
        _ = call(["op": "load", "id": ids[1], "discardEdits": true])
        check(mode, "and reports none after a free preset is loaded", call(["op": "current"])?["rights"] == nil)
        // live-instance protection: edits are not thrown away unless the host says so
        _ = call(["op": "entitled", "ids": ["__edit__"]])  // test hook: the user edits the loaded preset
        check(mode, "current reports modified", (call(["op": "current"])?["modified"] as? Bool) == true)
        let refused = (call(["op": "load", "id": ids[2]])?["error"] as? [String: Any])?["code"] as? String
        check(
            mode, "load that would discard edits is refused as unsaved", refused == "unsaved",
            "(\(String(describing: refused)))")
        check(
            mode, "discardEdits:true loads it",
            call(["op": "load", "id": ids[2], "discardEdits": true])?["ok"] as? Bool == true
                && (call(["op": "current"])?["modified"] as? Bool) == false)
        // asynchronous load: pending now, loaded event later
        check(
            mode, "hello declares async loads and id stability",
            ((hello?["limits"] as? [String: Any])?["loadMode"] as? String) == "async"
                && (hello?["idStability"] as? String) == "permanent")
        let evCursor = call(["op": "events"])?["next"] as? String
        let pend = call(["op": "load", "id": ids[3], "async": true])
        check(mode, "async load answers pending", pend?["pending"] as? Bool == true)
        var got = false
        for _ in 0..<30 {
            Thread.sleep(forTimeInterval: 0.1);
            if let ev = call(["op": "events", "since": evCursor ?? "0"])?["events"] as? [[String: Any]],
                ev.contains(where: { ($0["type"] as? String) == "loaded" && ($0["id"] as? String) == ids[3] })
            {
                got = true; break
            }
        }
        check(
            mode, "a loaded event follows and current agrees",
            got && (call(["op": "current"])?["id"] as? String) == ids[3])
        // throttle: the plugin allows 20 loads a minute and one catalog serves the whole process, so both passes share
        // it; exhaust it once, in the last pass
        if mode == "inproc" {
            var limited: [String: Any]?
            for i in 0..<30 {
                let r = call(["op": "load", "id": ids[i % 5]]);
                if let e = r?["error"] as? [String: Any], (e["code"] as? String) == "rate_limited" {
                    limited = e; break
                }
            }
            check(
                mode, "load is rate_limited with retryAfterMs once the limit is reached",
                ((limited?["code"] as? String) == "rate_limited") && ((limited?["retryAfterMs"] as? Int) ?? 0) > 0,
                "(\(String(describing: limited)))")
        }
        check(
            mode, "an operation above the level is unsupported",
            ((call(["op": "exportState", "id": ids[0]])?["error"] as? [String: Any])?["code"] as? String)
                == "unsupported")
        check(
            mode, "no op is bad_request", ((call([:])?["error"] as? [String: Any])?["code"] as? String) == "bad_request"
        )
        check(
            mode, "another channel name does not answer as the relay",
            (call(["op": "hello"], channel: "somethingelse")?["relay"] as? Int) == nil)
    }
    if sem.wait(timeout: .now() + 30) == .timedOut { check(mode, "finished in time", false) }
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

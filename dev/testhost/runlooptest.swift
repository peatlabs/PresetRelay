// SPDX-License-Identifier: Apache-2.0
// Proves the proposed worker design: requests arrive on a background thread and are executed on the MAIN queue while the main
// run loop is alive, so plugins that post work to their message thread (JUCE) keep working.
// Does load -> fullState on two presets, then restores onto a second instance, all via main-queue execution.
import AVFoundation
import AudioToolbox
let a = CommandLine.arguments
guard a.count >= 6 else { print("usage: runlooptest type sub mfr idA idB"); exit(2) }
let desc = AudioComponentDescription(componentType: cc(a[1]), componentSubType: cc(a[2]), componentManufacturer: cc(a[3]), componentFlags: 0, componentFlagsMask: 0)

var units: [AVAudioUnit] = []
for _ in 0..<2 {
    if let u = instantiate(desc) { units.append(u) }
}
guard units.count == 2 else { print("instantiate failed"); exit(1) }

func call(_ u: AVAudioUnit, _ req: [String: Any]) -> [String: Any]? { call(u.audioUnit, req) }
func params(_ u: AVAudioUnit) -> [String: Float] {
    var o: [String: Float] = [:]; for p in u.auAudioUnit.parameterTree?.allParameters ?? [] { o[p.identifier] = p.value }; return o
}
func diff(_ x: [String: Float], _ y: [String: Float]) -> Int { x.reduce(0) { $0 + (abs((y[$1.key] ?? .nan) - $1.value) > 0.0001 ? 1 : 0) } }

// Everything the "worker" does is run on the main queue, requested from a background thread, while the main run loop runs.
// (the main run loop is started at the bottom of this file)
func onMain<T>(_ work: @escaping () -> T) -> T {
    let sem = DispatchSemaphore(value: 0); var result: T!
    DispatchQueue.main.async { result = work(); sem.signal() }
    sem.wait(); return result
}
setvbuf(stdout, nil, _IOLBF, 0)
func step(_ t: String) { print("  step:", t) }
DispatchQueue.global().async {
    let t0 = Date()
    step("hello")
    let helloOK = onMain { call(units[0], ["op": "hello", "v": 1])?["relay"] != nil }
    step("load A")
    let loadA = onMain { call(units[0], ["op": "load", "id": a[4]])?["ok"] }
    Thread.sleep(forTimeInterval: 0.5)   // lets any async work the plugin posted to the main loop run
    step("fullState A")
    let (stateA, pA) = onMain { (units[0].auAudioUnit.fullState, params(units[0])) }
    let jA = (stateA?["jucePluginState"] as? Data)
    step("load B")
    let loadB = onMain { call(units[0], ["op": "load", "id": a[5]])?["ok"] }
    Thread.sleep(forTimeInterval: 0.5)
    let pB = onMain { params(units[0]) }
    let jB = onMain { units[0].auAudioUnit.fullState?["jucePluginState"] as? Data }
    step("restore onto instance 2")
    onMain { units[1].auAudioUnit.fullState = stateA }
    Thread.sleep(forTimeInterval: 0.5)
    let pRestored = onMain { params(units[1]) }
    print("hello ok:", helloOK, " load A:", loadA ?? "nil", " load B:", loadB ?? "nil")
    print("plugin state A vs B differ (meaningful):", jA != jB)
    print("params A vs B differ (meaningful if > 0):", diff(pA, pB), "of", pA.count)
    print("fresh instance restored from A's fullState vs A, differing params:", diff(pA, pRestored), "of", pA.count)
    print(String(format: "elapsed %.1fs; run loop alive the whole time", Date().timeIntervalSince(t0)))
    exit(0)
}
// A real run loop on the main thread: JUCE's message thread IS the main thread, and it waits for it to service posted work.
// (dispatchMain() drains the main queue on a worker thread and never services the message thread -> Odin 2 deadlocks.)
if a.contains("--dispatchMain") { dispatchMain() } else { RunLoop.main.run() }

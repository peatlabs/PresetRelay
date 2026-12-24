// SPDX-License-Identifier: Apache-2.0
// Level 3 (Insight) check on Odin 2: does the `controls` list agree with what the preset actually does?
// For presets whose controls say "mod wheel -> filter cutoff opens/closes", and for presets with no mod wheel routing, render a held note
// with the mod wheel at 0 and at 127 and compare brightness. Also checks `params` (roles) and `events` (pull).
//   insighttest <perClass>
import Accelerate
import AVFoundation
import AudioToolbox
setenv("PRESETRELAY_ACCESS", "insight", 1); setenv("PRESETRELAY_LOADS_PER_MINUTE", "0", 1)
let perClass = Int(CommandLine.arguments.dropFirst().first ?? "8") ?? 8
let desc = AudioComponentDescription(componentType: cc("aumu"), componentSubType: cc("ODIN"), componentManufacturer: cc("WAWA"), componentFlags: 0, componentFlagsMask: 0)
let unit = instantiate(desc)
guard let u = unit, let inst = u as? AVAudioUnitMIDIInstrument else { print("no instrument"); exit(1) }
func call(_ req: [String: Any]) -> [String: Any]? { call(u.audioUnit, req) }
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "  PASS" : "  FAIL", name, detail); if !ok { failures += 1 } }

// MARK: - params and events
let hello = call(["op": "hello", "v": 1]) ?? [:]
check("insight level offers params and events", ((hello["ops"] as? [String]) ?? []).contains("params") && ((hello["ops"] as? [String]) ?? []).contains("events"))
let params = (call(["op": "params"])?["parameters"] as? [[String: Any]]) ?? []
let withRole = params.filter { $0["role"] != nil }
let cutoffs = params.filter { ($0["role"] as? String) == "filter.1.cutoff" }
print("params:", params.count, "parameters,", withRole.count, "with a role; filter.1.cutoff ->", cutoffs.first?["id"] ?? "none", cutoffs.first.map { "range \($0["min"] ?? "?")...\($0["max"] ?? "?")" } ?? "")
check("params lists the plugin's parameters with ranges", params.count > 200 && params.allSatisfy { $0["id"] != nil && $0["min"] != nil && $0["max"] != nil })
check("roles map filter cutoff, resonance, envelope and fx", ["filter.1.cutoff", "filter.1.resonance", "env.amp.attack", "env.filter.release", "fx.delay.time", "output.level"].allSatisfy { r in params.contains { ($0["role"] as? String) == r } })

// MARK: - catalogue and predictions
var ids: [String] = []
var cursor: String?
while true {
    var rq: [String: Any] = ["op": "list", "v": 1, "limit": 500]; if let cursor { rq["cursor"] = cursor }
    guard let r = call(rq), let page = r["presets"] as? [[String: Any]] else { break }
    ids += page.compactMap { $0["id"] as? String }
    guard let n = r["next"] as? String else { break }; cursor = n
}
struct Pred { var id: String; var cutoff: Double; var anyModwheel: Bool; var onlyCutoff: Bool }
var preds: [Pred] = []
for id in ids where !id.contains("/Arps & Sequences/") && !id.contains("/Drums/") && !id.contains("/SFX/") && !id.contains("/Organ/") {
    guard let rec = call(["op": "get", "id": id])?["preset"] as? [String: Any], let controls = rec["controls"] as? [[String: Any]] else { continue }
    var cut = 0.0; var any = false; var only = true
    for c in controls where (c["source"] as? String) == "modwheel" {
        any = true
        if let t = c["target"] as? String, t.hasPrefix("filter."), t.hasSuffix(".cutoff"), let a = c["amount"] as? Double { cut += a } else { only = false }
    }
    preds.append(Pred(id: id, cutoff: cut, anyModwheel: any, onlyCutoff: only))
}
// Only presets whose mod wheel routing is *just* a filter cutoff give a clean test (others also move drive, effects, resonance...).
let opens = preds.filter { $0.onlyCutoff && $0.cutoff > 0.2 }, closes = preds.filter { $0.onlyCutoff && $0.cutoff < -0.2 }, none = preds.filter { !$0.anyModwheel }
print("clean single-purpose cutoff routings:", preds.filter { $0.anyModwheel && $0.onlyCutoff }.count, "of", preds.filter { $0.anyModwheel }.count, "presets with any mod wheel routing")
print("presets examined:", preds.count, " predicted to open filter:", opens.count, " close:", closes.count, " no mod wheel routing:", none.count)
check("controls exist and distinguish presets", !opens.isEmpty && !closes.isEmpty && !none.isEmpty)

// MARK: - render
let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
let engine = AVAudioEngine()
engine.attach(u); engine.connect(u, to: engine.mainMixerNode, format: format)
try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
try engine.start()
let buf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
func render(_ seconds: Double) -> [Float] {
    var out: [Float] = []; var left = Int(seconds * 44100)
    while left > 0 {
        let n = min(left, 4096)
        guard (try? engine.renderOffline(AVAudioFrameCount(n), to: buf)) != nil, let d = buf.floatChannelData?[0] else { break }
        out += Array(UnsafeBufferPointer(start: d, count: Int(buf.frameLength))); left -= n
    }
    return out
}
// brightness = spectral centroid (Hz) of a 16384-sample window from the middle of the sustain
let fftN = 16384, fftLog2 = vDSP_Length(14)
let fftSetup = vDSP_create_fftsetup(fftLog2, FFTRadix(kFFTRadix2))!
func brightness(_ x: [Float]) -> Double {
    guard x.count >= fftN else { return 0 }
    var rms: Float = 0; vDSP_rmsqv(x, 1, &rms, vDSP_Length(x.count)); guard rms > 1e-5 else { return 0 }
    let start = (x.count - fftN) / 2
    var w = [Float](repeating: 0, count: fftN); vDSP_hann_window(&w, vDSP_Length(fftN), Int32(vDSP_HANN_NORM))
    var seg = [Float](repeating: 0, count: fftN); for i in 0..<fftN { seg[i] = x[start + i] * w[i] }
    var re = [Float](repeating: 0, count: fftN / 2), im = [Float](repeating: 0, count: fftN / 2)
    var mags = [Float](repeating: 0, count: fftN / 2)
    re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
        seg.withUnsafeBufferPointer { sp in sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftN / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fftN / 2)) } }
        vDSP_fft_zrip(fftSetup, &split, 1, fftLog2, FFTDirection(FFT_FORWARD))
        vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(fftN / 2))
    } }
    var num = 0.0, den = 0.0
    for k in 1..<(fftN / 2) { let f = Double(k) * 44100.0 / Double(fftN); num += f * Double(mags[k]); den += Double(mags[k]) }
    return den > 0 ? num / den : 0
}
func measure(_ id: String) -> Double? {   // dB change in brightness when the mod wheel goes 0 -> 127
    guard call(["op": "load", "id": id]) != nil else { return nil }
    _ = render(0.3)
    func held(_ wheel: UInt8) -> Double {
        inst.sendController(1, withValue: wheel, onChannel: 0); _ = render(0.1)
        inst.startNote(60, withVelocity: 100, onChannel: 0)
        _ = render(0.6); let sustain = render(0.6)
        inst.stopNote(60, onChannel: 0); _ = render(0.8)
        return brightness(sustain)
    }
    let b0 = held(0), b1 = held(127)
    guard b0 > 0, b1 > 0 else { return nil }
    return log2(b1 / b0)   // octaves of change in the spectral centroid
}
func pick(_ a: [Pred], _ n: Int) -> [Pred] { a.isEmpty ? [] : (0..<min(n, a.count)).map { a[$0 * a.count / min(n, a.count)] } }
var results: [String: [Double]] = ["opens": [], "closes": [], "none": []]
for (label, group) in [("opens", pick(opens, perClass)), ("closes", pick(closes, perClass)), ("none", pick(none, perClass))] {
    for p in group {
        if let d = measure(p.id) { results[label]!.append(d); print(String(format: "  %-6@ %+5.2f oct  %@", label as NSString, d, p.id as NSString)) }
    }
}
func mean(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
print(String(format: "spectral centroid change, wheel 0 -> 127:  predicted OPEN %+.2f oct (n=%d)   predicted CLOSE %+.2f oct (n=%d)   no routing %+.2f oct (n=%d)",
             mean(results["opens"]!), results["opens"]!.count, mean(results["closes"]!), results["closes"]!.count, mean(results["none"]!), results["none"]!.count))
let openOK = results["opens"]!.filter { $0 > 0.15 }.count, closeOK = results["closes"]!.filter { $0 < -0.15 }.count, noneOK = results["none"]!.filter { abs($0) < 0.15 }.count
check("most 'opens' presets get brighter", openOK * 2 >= results["opens"]!.count, "(\(openOK)/\(results["opens"]!.count))")
check("most 'closes' presets get darker", closeOK * 2 >= results["closes"]!.count, "(\(closeOK)/\(results["closes"]!.count))")
check("most presets with no routing stay about the same", noneOK * 2 >= results["none"]!.count, "(\(noneOK)/\(results["none"]!.count))")

// MARK: - events
let first = call(["op": "events"]); let cur = first?["next"] as? String ?? "0"
_ = call(["op": "load", "id": ids[3]]); _ = call(["op": "load", "id": ids[7]])
let ev = (call(["op": "events", "since": cur])?["events"] as? [[String: Any]]) ?? []
check("events reports two loads since the cursor", ev.count == 2 && (ev.last?["id"] as? String) == ids[7], "(\(ev.count) events)")
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

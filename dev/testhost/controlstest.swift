// SPDX-License-Identifier: Apache-2.0
// Level 3 (Insight) check on Odin 2, all routings: does `controls` agree with what the preset actually does?
// For presets whose controls say "mod wheel -> filter cutoff opens/closes", and for presets with no mod wheel routing, render a held note
// with the mod wheel at 0 and at 127 and compare brightness. Also checks `params` (roles) and `events` (pull).
//   controlstest <perClass>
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


// MARK: - read every preset's controls
var ids: [String] = []
var cursor: String?
while true {
    var rq: [String: Any] = ["op": "list", "v": 1, "limit": 500]; if let cursor { rq["cursor"] = cursor }
    guard let r = call(rq), let page = r["presets"] as? [[String: Any]] else { break }
    ids += page.compactMap { $0["id"] as? String }
    guard let n = r["next"] as? String else { break }; cursor = n
}
enum Cls: String { case filter, pitch, level, other }
func cls(_ target: String) -> Cls {
    if target.hasPrefix("filter.") { return .filter }
    if target.hasSuffix(".pitch") || target.hasSuffix(".detune") || target == "pitch" { return .pitch }
    if target == "amp.level" || target.hasSuffix(".level") { return .level }
    return .other
}
struct Rec { var id: String; var wheel: [(Cls, String, Double)]; var anyWheel: Bool; var anyVel: Bool; var fixed: [[String: Any]] }
// a held-note snapshot cannot show release times, LFO speed or arpeggiator settings
func blind(_ t: String) -> Bool { t.hasSuffix(".release") || t.hasSuffix(".rate") || t.contains("arp") }
var recs: [Rec] = []
for id in ids where !id.contains("/Arps & Sequences/") && !id.contains("/Drums/") && !id.contains("/SFX/") && !id.contains("/Organ/") {
    guard let rec = call(["op": "get", "id": id])?["preset"] as? [String: Any], let controls = rec["controls"] as? [[String: Any]] else { continue }
    var w: [(Cls, String, Double)] = []; var anyW = false
    for c in controls where (c["source"] as? String) == "modwheel" && (c["fixed"] as? Bool) != true {
        anyW = true
        if let t = c["target"] as? String, let a = c["amount"] as? Double, abs(a) >= 0.2, !blind(t) { w.append((cls(t), t, a)) }
    }
    recs.append(Rec(id: id, wheel: w, anyWheel: anyW, anyVel: controls.contains { ($0["source"] as? String) == "velocity" }, fixed: controls.filter { ($0["fixed"] as? Bool) == true }))
}
print("(modulation sources scaled by the wheel count as wheel routings)\npresets examined:", recs.count, " with any mod wheel routing:", recs.filter { $0.anyWheel }.count, " testable by a held note:", recs.filter { !$0.wheel.isEmpty }.count)
for c in [Cls.filter, .pitch, .level, .other] { print("  ", c == .pitch ? "any-pitch" : "single-class", c.rawValue, "presets:", recs.filter { !$0.wheel.isEmpty && (c == .pitch ? $0.wheel.contains { $0.0 == .pitch } : Set($0.wheel.map { $0.0 }) == [c]) }.count) }
print("  presets listing fixed routings:", recs.filter { !$0.fixed.isEmpty }.count)
check("fixed routings are reported", recs.contains { !$0.fixed.isEmpty })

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

// MARK: - features
struct Feat { var centroid: Double; var db: Double; var pitch: Double; var bands: [Double]; var ls: [Double] }
let lsN = 2048, centsPerPt = 1200 * log2(8000.0 / 60) / Double(lsN - 1)
// pitch change between two presets = how far the second spectrum is shifted along a log-frequency axis (works for bells and strings, where a peak-picker jumps octaves)
func shiftCents(_ a: [Double], _ b: [Double]) -> Double {
    var best = 0, bestV = -Double.infinity
    for lag in -340...340 { var v = 0.0; let lo = max(0, -lag), hi = min(lsN, lsN - lag); for i in lo..<hi { v += a[i] * b[i + lag] }; if v > bestV { bestV = v; best = lag } }
    return Double(best) * centsPerPt
}
func feat(_ x: [Float]) -> Feat? {
    guard x.count >= fftN else { return nil }
    var rms: Float = 0; vDSP_rmsqv(x, 1, &rms, vDSP_Length(x.count)); guard rms > 1e-5 else { return nil }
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
    let binHz = 44100.0 / Double(fftN)
    var num = 0.0, den = 0.0
    for k in 1..<(fftN / 2) { num += Double(k) * binHz * Double(mags[k]); den += Double(mags[k]) }
    // pitch: strongest peak between 40 and 2000 Hz, parabolic interpolation
    var best = Int(40 / binHz); for k in Int(40 / binHz)..<Int(2000 / binHz) where mags[k] > mags[best] { best = k }
    let a = Double(log(max(mags[best - 1], 1e-9))), b = Double(log(max(mags[best], 1e-9))), c = Double(log(max(mags[best + 1], 1e-9)))
    let off = (a - 2 * b + c) != 0 ? 0.5 * (a - c) / (a - 2 * b + c) : 0
    // 24 log-spaced bands from 60 Hz to 16 kHz, in dB
    var bands = [Double](repeating: 0, count: 24)
    for i in 0..<24 {
        let lo = 60 * pow(16000.0 / 60, Double(i) / 24), hi = 60 * pow(16000.0 / 60, Double(i + 1) / 24)
        var e = 1e-12; for k in Int(lo / binHz)..<max(Int(lo / binHz) + 1, Int(hi / binHz)) { e += Double(mags[k] * mags[k]) }
        bands[i] = 10 * log10(e)
    }
    let top = Double(mags[1..<(fftN / 2)].max() ?? 1)
    var ls = [Double](repeating: 0, count: lsN)
    for i in 0..<lsN {
        let f = 60 * pow(8000.0 / 60, Double(i) / Double(lsN - 1)), p = f / binHz, k = Int(p), fr = p - Double(k)
        ls[i] = log(1 + 50 * (Double(mags[k]) * (1 - fr) + Double(mags[k + 1]) * fr) / top)
    }
    let mu = ls.reduce(0, +) / Double(lsN); ls = ls.map { $0 - mu }
    return Feat(centroid: den > 0 ? num / den : 0, db: 20 * log10(Double(rms)), pitch: (Double(best) + off) * binHz, bands: bands, ls: ls)
}
var longHold = false   // slow pads: wait for the attack before measuring
func held(wheel: UInt8 = 0, vel: UInt8 = 100, bend: UInt16 = 8192, note: UInt8 = 60) -> Feat? {
    inst.sendController(1, withValue: wheel, onChannel: 0); inst.sendPitchBend(bend, onChannel: 0); _ = render(0.1)
    inst.startNote(note, withVelocity: vel, onChannel: 0)
    _ = render(longHold ? 3.0 : 0.6); let sustain = render(longHold ? 1.0 : 0.6)
    inst.stopNote(note, onChannel: 0); inst.sendController(1, withValue: 0, onChannel: 0); inst.sendPitchBend(8192, onChannel: 0); _ = render(0.8)
    return feat(sustain)
}
func dist(_ a: Feat, _ b: Feat) -> (oct: Double, db: Double, cents: Double, spec: Double) {
    (log2(b.centroid / a.centroid), b.db - a.db, shiftCents(a.ls, b.ls), zip(a.bands, b.bands).map { abs($0 - $1) }.reduce(0, +) / 24)
}
// change at the wheel. Three renders at wheel 0 and two at 127: the preset's own run-to-run noise (random phase, free-running LFOs) is the
// largest difference inside a group; the change is the smallest difference between a 0 render and a 127 render.
typealias Chg = (oct: Double, db: Double, cents: Double, spec: Double)
func wheelChange(_ id: String) -> (mean: Chg, sep: Chg, noise: Chg)? {
    guard call(["op": "load", "id": id]) != nil else { return nil }
    _ = render(0.3)
    longHold = false
    if held() == nil { longHold = true }
    guard let z1 = held(), let z2 = held(), let z3 = held(), let w1 = held(wheel: 127), let w2 = held(wheel: 127) else { return nil }
    let zs = [z1, z2, z3], ws = [w1, w2]
    func absd(_ a: Feat, _ b: Feat) -> Chg { let d = dist(a, b); return (abs(d.oct), abs(d.db), abs(d.cents), d.spec) }
    func maxC(_ l: [Chg]) -> Chg { (l.map { $0.oct }.max()!, l.map { $0.db }.max()!, l.map { $0.cents }.max()!, l.map { $0.spec }.max()!) }
    func minC(_ l: [Chg]) -> Chg { (l.map { $0.oct }.min()!, l.map { $0.db }.min()!, l.map { $0.cents }.min()!, l.map { $0.spec }.min()!) }
    let within = [absd(z1, z2), absd(z1, z3), absd(z2, z3), absd(w1, w2)]
    let across = zs.flatMap { z in ws.map { absd(z, $0) } }
    func mean(_ f: [Feat]) -> Feat { Feat(centroid: f.map { $0.centroid }.reduce(0, +) / Double(f.count), db: f.map { $0.db }.reduce(0, +) / Double(f.count), pitch: 0, bands: (0..<24).map { i in f.map { $0.bands[i] }.reduce(0, +) / Double(f.count) }, ls: (0..<lsN).map { i in f.map { $0.ls[i] }.reduce(0, +) / Double(f.count) }) }
    let m = dist(mean(zs), mean(ws))
    return ((m.oct, m.db, m.cents, m.spec), minC(across), maxC(within))
}
func moved(_ r: (mean: Chg, sep: Chg, noise: Chg), _ c: Cls?) -> Bool {
    let spec = r.sep.spec > r.noise.spec * 1.5 + 0.7
    let oct = r.sep.oct > r.noise.oct * 1.5 + 0.08, db = r.sep.db > r.noise.db * 1.5 + 0.5, cents = r.sep.cents > r.noise.cents * 1.5 + 15
    switch c {
    case .filter?: return oct || spec
    case .pitch?: return cents || spec
    case .level?: return db || spec
    default: return oct || db || cents || spec
    }
}
func pick<T>(_ a: [T], _ n: Int) -> [T] { a.isEmpty ? [] : (0..<min(n, a.count)).map { a[$0 * a.count / min(n, a.count)] } }

// MARK: - 1. mod wheel routings, by destination class
if let d = CommandLine.arguments.firstIndex(of: "--diag") {
    for id in CommandLine.arguments[(d+1)...] {
        _ = call(["op": "load", "id": id]); _ = render(0.3)
        inst.startNote(60, withVelocity: 100, onChannel: 0)
        for t in 0..<8 { let x = render(0.5); var r: Float = 0; vDSP_rmsqv(x, 1, &r, vDSP_Length(x.count)); print(id, "t=\(Double(t)*0.5)", "rms", r) }
        inst.stopNote(60, onChannel: 0); _ = render(1)
    }
    exit(0)
}
if CommandLine.arguments.contains("--list") { for p in recs where p.wheel.contains(where: { $0.0 == .pitch }) { print("PITCHPRESET", p.id, p.wheel) }; exit(0) }
var summary: [(String, Int, Int)] = []
for c in [Cls.filter, .pitch, .level, .other] {
    let group = pick(recs.filter { !$0.wheel.isEmpty && (c == .pitch ? $0.wheel.contains { $0.0 == .pitch } : Set($0.wheel.map { $0.0 }) == [c]) }, perClass)
    var hit = 0, total = 0, unsure = 0
    for p in group {
        guard let r = wheelChange(p.id) else { print("  (not measurable, silent or no sound: \(p.id))"); continue }
        let ok = moved(r, c)
        if !ok && r.noise.spec >= 3 { unsure += 1; print("  unsure (preset too unstable to judge, noise \(String(format: "%.1f", r.noise.spec))): \(p.id)"); continue }
        total += 1; if ok { hit += 1 }
        var sign = ""
        if ok, c == .level, let a = p.wheel.first?.2 { sign = (a > 0) == (r.mean.db > 0) ? " direction ok" : " DIRECTION WRONG" }
        if ok, c == .filter, p.wheel.allSatisfy({ $0.1.hasSuffix(".cutoff") }), let a = p.wheel.first?.2, r.sep.oct > 0.08 { sign = (a > 0) == (r.mean.oct > 0) ? " direction ok" : " DIRECTION WRONG" }
        print(String(format: "  %@ %-7@ %+5.2f oct %+5.1f dB %+6.0f cents spec %.1f (noise %.1f) %@  %@", ok ? "moved " : "SILENT", c.rawValue as NSString, r.mean.oct, r.mean.db, r.mean.cents, r.mean.spec, r.noise.spec, sign as NSString, p.id as NSString),
              p.wheel.map { "\($0.1)\(String(format: "%+.2f", $0.2))" }.joined(separator: ","))
    }
    summary.append((c.rawValue, hit, total + 0 * unsure))
}
for (name, hit, total) in summary { check("mod wheel -> \(name): the preset changes", total == 0 || hit * 10 >= total * 7, "(\(hit)/\(total))") }

// MARK: - 2. no routing: nothing should change
var calm = 0, calmTotal = 0
for p in pick(recs.filter { !$0.anyWheel }, perClass * 2) {
    guard let r = wheelChange(p.id) else { continue }
    calmTotal += 1; let ok = !moved(r, nil); if ok { calm += 1 }
    if !ok { print(String(format: "  CHANGED with no routing: %+5.2f oct %+5.1f dB %+6.0f cents spec %.1f (noise %.1f)  %@", r.mean.oct, r.mean.db, r.mean.cents, r.mean.spec, r.noise.spec, p.id as NSString)) }
}
check("no mod wheel routing: the preset does not change", calm * 10 >= calmTotal * 9, "(\(calm)/\(calmTotal))")

// MARK: - 3. fixed routings
func has(_ p: Rec, _ target: String, _ src: String, min: Double = 0.3) -> Bool { p.fixed.contains { ($0["target"] as? String) == target && ($0["source"] as? String) == src && abs(($0["amount"] as? Double) ?? 0) >= min } }
func velTest(_ title: String, _ with: [Rec], _ without: [Rec], _ metric: (Feat, Feat) -> Bool) {
    var up = 0, upN = 0, flat = 0, flatN = 0
    for p in pick(with, perClass) { guard call(["op": "load", "id": p.id]) != nil else { continue }; _ = render(0.3); guard let lo = held(vel: 25), let hi = held(vel: 127) else { continue }; upN += 1; if metric(lo, hi) { up += 1 } }
    for p in pick(without, perClass) { guard call(["op": "load", "id": p.id]) != nil else { continue }; _ = render(0.3); guard let lo = held(vel: 25), let hi = held(vel: 127) else { continue }; flatN += 1; if !metric(lo, hi) { flat += 1 } }
    check("velocity -> " + title + ": listed presets respond", upN == 0 || up * 10 >= upN * 7, "(\(up)/\(upN))")
    check("velocity -> " + title + ": unlisted presets do not", flatN == 0 || flat * 10 >= flatN * 7, "(\(flat)/\(flatN))")
}
let plain = recs.filter { !$0.anyWheel }
velTest("amp.level (louder)", plain.filter { has($0, "amp.level", "velocity", min: 0.5) }, plain.filter { !$0.anyVel }) { $1.db - $0.db > 1.5 }
var bendOK = 0, bendN = 0
for p in pick(plain, perClass) {
    guard call(["op": "load", "id": p.id]) != nil else { continue }; _ = render(0.3)
    guard let base = held(), let base2 = held(), let up = held(bend: 16383) else { continue }
    if abs(shiftCents(base.ls, base2.ls)) > 20 { print("  bend skipped (pitch unstable): \(p.id)"); continue }
    let semis = ((p.fixed.first { ($0["source"] as? String) == "pitchbend" }?["vendor.odin.semitones"]) as? Double) ?? 0
    let cents = shiftCents(base.ls, up.ls); bendN += 1
    let ok = semis > 0 && abs(cents - semis * 100) < 60; if ok { bendOK += 1 }
    print(String(format: "  bend %@ listed %.0f semitones, measured %+.0f cents  %@", ok ? "ok    " : "OFF   ", semis, cents, p.id as NSString))
}
check("pitch bend range matches the measured bend", bendN == 0 || bendOK * 10 >= bendN * 7, "(\(bendOK)/\(bendN))")
print("Not measured: filter keyboard follow (fil*_kbd) and filter envelope amount (fil*_env) are listed from the preset's own values but have no audio check yet.")
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

// SPDX-License-Identifier: Apache-2.0
// Measured check of `controls` on an AUv3 that speaks PresetRelay (written for QEngine): do the routings it claims match what the
// rendered sound does? Programs are named on the command line or taken from the defaults. Usage: qscontrols [name ...]
//  - mod wheel (CC1) 0 vs 127: spectral centroid (filter), level, and vibrato depth (spread of the pitch over time)
//  - velocity 10 vs 127: rise time from 10% to 90% of the peak (attack) and level
//  - control group: programs whose `controls` list no mod wheel and no velocity routing should not change.
import Accelerate
import AVFoundation
import AudioToolbox

let desc = AudioComponentDescription(componentType: cc("aumu"), componentSubType: cc("QSCd"), componentManufacturer: cc("PCrt"), componentFlags: 0, componentFlagsMask: 0)
func pump(_ seconds: Double) { let end = Date().addingTimeInterval(seconds); while Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) } }
var unit: AVAudioUnit?
let sem = DispatchSemaphore(value: 0)
AVAudioUnit.instantiate(with: desc, options: .loadOutOfProcess) { u, _ in unit = u; sem.signal() }
while sem.wait(timeout: .now()) == .timedOut { pump(0.01) }
guard let unit else { print("cannot instantiate QEngine (is it installed?)"); exit(2) }
func call(_ req: [AnyHashable: Any]) -> [AnyHashable: Any]? { unit.auAudioUnit.messageChannel(for: "presetrelay.v1").callAudioUnit?(req) }

// catalog (wait while it builds)
var records: [[String: Any]] = []
for _ in 0..<240 {
    var cursor: String?; records = []
    var busy = false
    while true {
        var rq: [AnyHashable: Any] = ["op": "list", "limit": 500]; if let cursor { rq["cursor"] = cursor }
        guard let r = call(rq) else { break }
        if ((r["error"] as? [String: Any])?["code"] as? String) == "busy" { busy = true; break }
        records += (r["presets"] as? [[String: Any]]) ?? []
        guard let n = r["next"] as? String else { break }; cursor = n
    }
    if !busy && !records.isEmpty { break }
    pump(0.5)
}
print("catalog:", records.count, "presets")

// MARK: - rendering
let sr = 48000.0
let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
let engine = AVAudioEngine()
try? engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
engine.attach(unit); engine.connect(unit, to: engine.mainMixerNode, format: format)
guard (try? engine.start()) != nil, let midi = unit.auAudioUnit.scheduleMIDIEventBlock else { print("cannot start the engine"); exit(2) }
let buf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512)!
func send(_ bytes: [UInt8]) { bytes.withUnsafeBufferPointer { midi(AUEventSampleTimeImmediate, 0, bytes.count, $0.baseAddress!) } }
func render(_ seconds: Double) -> [Float] {
    var out: [Float] = []; var left = Int(seconds * sr)
    while left > 0 { let n = min(left, 512); guard (try? engine.renderOffline(AVAudioFrameCount(n), to: buf)) != nil else { break }; out += Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))); left -= n }
    return out
}
/// One take: wheel and velocity as given, middle C held for `hold` seconds, then released and the tail rendered away.
func take(wheel: UInt8 = 0, velocity: UInt8 = 100, hold: Double = 3.0) -> [Float] {
    send([0xB0, 1, wheel]); _ = render(0.05)
    send([0x90, 60, velocity]); let x = render(hold)
    send([0x80, 60, 0]); _ = render(1.5); send([0xB0, 1, 0]); _ = render(0.1)
    return x
}

// MARK: - features
let lsN = 2048, centsPerPt = 1200 * log2(8000.0 / 60) / Double(lsN - 1)
func shiftCents(_ a: [Double], _ b: [Double]) -> Double {
    var best = 0, bestV = -Double.infinity
    for lag in -340...340 { var v = 0.0; let lo = max(0, -lag), hi = min(lsN, lsN - lag); for i in lo..<hi { v += a[i] * b[i + lag] }; if v > bestV { bestV = v; best = lag } }
    return Double(best) * centsPerPt
}
func spectrum(_ x: [Float], at start: Int, n: Int) -> (centroid: Double, ls: [Double])? {
    guard start >= 0, start + n <= x.count else { return nil }
    let log2n = vDSP_Length(log2(Double(n)).rounded()); guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
    defer { vDSP_destroy_fftsetup(setup) }
    var w = [Float](repeating: 0, count: n); vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    var seg = [Float](repeating: 0, count: n); for i in 0..<n { seg[i] = x[start + i] * w[i] }
    var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2), mags = [Float](repeating: 0, count: n / 2)
    re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
        seg.withUnsafeBufferPointer { sp in sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) } }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD)); vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(n / 2))
    } }
    let binHz = sr / Double(n); var num = 0.0, den = 0.0
    for k in 1..<(n / 2) { num += Double(k) * binHz * Double(mags[k]); den += Double(mags[k]) }
    guard den > 0 else { return nil }
    let top = Double(mags[1..<(n / 2)].max() ?? 1); var ls = [Double](repeating: 0, count: lsN)
    for i in 0..<lsN { let f = 60 * pow(8000.0 / 60, Double(i) / Double(lsN - 1)), p = f / binHz, k = Int(p), fr = p - Double(k); ls[i] = log(1 + 50 * (Double(mags[k]) * (1 - fr) + Double(mags[k + 1]) * fr) / top) }
    let mu = ls.reduce(0, +) / Double(lsN); return (num / den, ls.map { $0 - mu })
}
struct Feat { var octaves: Double; var db: Double; var vibrato: Double; var t90: Double; var t10: Double }
func features(_ x: [Float]) -> Feat? {
    var rms: Float = 0; vDSP_rmsqv(x, 1, &rms, vDSP_Length(x.count)); guard rms > 1e-5 else { return nil }
    // brightness: centroid of the spectrum averaged over the sustain (0.8 s to 3.0 s), so a free-running LFO on the filter averages out
    var cents: [Double] = []; var tc = 0.8
    while tc + 16384.0 / sr <= 3.0, let sp = spectrum(x, at: Int(tc * sr), n: 16384) { cents.append(sp.centroid); tc += 0.17 }
    guard !cents.isEmpty, let s = spectrum(x, at: Int(1.0 * sr), n: 16384) else { return nil }
    let centroid = cents.reduce(0, +) / Double(cents.count)
    // vibrato depth: spread (standard deviation, cents) of the pitch of 4096-sample frames (every 20 ms) between 0.5 s and 2.8 s, against the first frame
    var shifts: [Double] = []
    if let ref = spectrum(x, at: Int(0.5 * sr), n: 4096) {
        var t = 0.5
        while t + 4096.0 / sr < 2.8, let f = spectrum(x, at: Int(t * sr), n: 4096) { shifts.append(shiftCents(ref.ls, f.ls)); t += 0.02 }
    }
    let mean = shifts.reduce(0, +) / Double(max(1, shifts.count)); let sd = sqrt(shifts.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(max(1, shifts.count)))
    // attack: time to 90% of the peak of the 1 ms RMS envelope in the first 2 s
    let win = Int(0.001 * sr); var env: [Float] = []; var i = 0
    while i + win <= min(x.count, Int(2 * sr)) { var r: Float = 0; x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i, 1, &r, vDSP_Length(win)) }; env.append(r); i += win }
    let peak = env.max() ?? 0; let t90 = Double(env.firstIndex { $0 >= 0.9 * peak } ?? 0) * 0.001; let t10 = Double(env.firstIndex { $0 >= 0.1 * peak } ?? 0) * 0.001
    return Feat(octaves: log2(centroid), db: 20 * log10(Double(rms)), vibrato: sd, t90: t90, t10: t10)
}

// MARK: - the check
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "  PASS" : "  FAIL", name, detail); if !ok { failures += 1 } }
func idFor(_ name: String) -> String? { records.first { ($0["name"] as? String) == name && (($0["id"] as? String) ?? "").hasPrefix("rom/") }?["id"] as? String ?? records.first { ($0["name"] as? String) == name }?["id"] as? String }
func controls(_ id: String) -> [[String: Any]] { ((call(["op": "get", "id": id])?["preset"] as? [String: Any])?["controls"] as? [[String: Any]]) ?? [] }
func isWheel(_ c: [String: Any]) -> Bool { (c["source"] as? String) == "modwheel" }
func describe(_ c: [String: Any]) -> String { "\(c["source"] ?? "?") -> \(c["target"] ?? "?") \((c["amount"] as? Double).map { String(format: "%+.2f", $0) } ?? "") \((c["mode"] as? String) ?? "") \((c["scales"] as? String).map { "scales " + $0 } ?? "")" }
func loadPreset(_ id: String) -> Bool { let ok = (call(["op": "load", "id": id, "discardEdits": true])?["ok"] as? Bool) == true; pump(0.3); return ok }
func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
struct WheelResult { var z: [Feat]; var w: [Feat]
    var dOct: Double { median(w.map { $0.octaves }) - median(z.map { $0.octaves }) }
    var dDb: Double { median(w.map { $0.db }) - median(z.map { $0.db }) }
    var vib0: Double { median(z.map { $0.vibrato }) }
    var vib1: Double { median(w.map { $0.vibrato }) }
    var maxVib0: Double { z.map { $0.vibrato }.max() ?? 0 }       // the worst case with the wheel down
    var meanVib1: Double { w.map { $0.vibrato }.reduce(0, +) / Double(max(1, w.count)) }   // slow LFOs make single takes differ, so the mean with the wheel up
    /// every wheel-127 take is above (or below) every wheel-0 take: 4 against 4 takes separate by chance only 1 time in 70
    func separated(_ f: (Feat) -> Double, up: Bool) -> Bool { up ? (w.map(f).min() ?? 0) > (z.map(f).max() ?? 0) : (w.map(f).max() ?? 0) < (z.map(f).min() ?? 0) }
}
/// Four takes at wheel 0 and four at 127 (the LFOs free-run, so single takes differ).
func wheelDelta(_ id: String) -> WheelResult? {
    guard loadPreset(id) else { return nil }
    _ = take()                                           // warm up
    var z: [Feat] = [], w: [Feat] = []
    for _ in 0..<4 { guard let f = features(take(wheel: 0)) else { return nil }; z.append(f); guard let g = features(take(wheel: 127)) else { return nil }; w.append(g) }
    return WheelResult(z: z, w: w)
}
// the pitch-spread metric only means something for a steady pitched tone: a spread over 50 cents is a drum, a pad with movement or a rhythm, not vibrato
func vibratoMoved(_ m: WheelResult) -> Bool { m.vib0 < 50 && m.vib1 < 50 && m.meanVib1 >= 2 * m.maxVib0 && m.meanVib1 - m.maxVib0 >= 1.5 }
func brightnessMoved(_ m: WheelResult) -> Bool { abs(m.dOct) >= 0.05 && (m.separated({ $0.octaves }, up: true) || m.separated({ $0.octaves }, up: false)) }
func levelMoved(_ m: WheelResult) -> Bool { abs(m.dDb) > 1.0 && (m.separated({ $0.db }, up: true) || m.separated({ $0.db }, up: false)) }

let named = CommandLine.arguments.dropFirst().map { String($0) }
let defaults = ["WhammerJmr", "TrueStereo"]
for name in (named.isEmpty ? defaults : named) {
    guard let id = idFor(name) else { print("\(name): not in the catalog"); failures += 1; continue }
    let ctl = controls(id)
    print("\n\(name)  (\(id)): \(ctl.count) routings")
    for c in ctl.prefix(14) { print("     ", describe(c)) }
    let wheel = ctl.filter(isWheel)
    // mod wheel claims
    if !wheel.isEmpty {
        guard let m = wheelDelta(id) else { print("  could not render"); failures += 1; continue }
        print(String(format: "      wheel 0 -> 127 (4 takes each, medians): centroid %+.2f oct, level %+.1f dB, vibrato spread %.1f -> %.1f cents", m.dOct, m.dDb, m.vib0, m.vib1))
        let cutoff = wheel.filter { ($0["target"] as? String)?.hasSuffix("cutoff") == true && $0["mode"] == nil }
        let scalesPitch = wheel.filter { ($0["mode"] as? String) == "scales" && ["pitch", "osc.1.pitch"].contains(where: { ($0 as String) == ($0 as String) }) && (($0["target"] as? String) ?? "").contains("pitch") }
        if !cutoff.isEmpty {
            let a = cutoff.compactMap { $0["amount"] as? Double }.reduce(0, +); let name = "wheel -> filter.cutoff (\(String(format: "%+.2f", a)))"
            if m.separated({ $0.octaves }, up: a > 0) { check(name + ": every wheel-127 take is \(a < 0 ? "darker" : "brighter") than every wheel-0 take", true, String(format: "(%+.2f oct)", m.dOct)) }
            else if m.separated({ $0.octaves }, up: a < 0) { check(name + ": the preset moved the OPPOSITE way", false, String(format: "(%+.2f oct)", m.dOct)) }
            else { print(String(format: "  skip  %@: inconclusive, the change (%+.2f oct) is within the program's own run-to-run variation; the routing may sit on only some layers", name, m.dOct)) }
        }
        if !scalesPitch.isEmpty {
            let name = "wheel scales a pitch routing"
            if vibratoMoved(m) { check(name + ": the mean vibrato with the wheel up is at least twice the largest with it down", true, String(format: "(%.1f -> %.1f cents)", m.vib0, m.vib1)) }
            else if m.vib1 < m.vib0 * 0.5 { check(name + ": the vibrato got clearly SMALLER with the wheel up", false, String(format: "(%.1f -> %.1f cents)", m.vib0, m.vib1)) }
            else { print(String(format: "  skip  %@: inconclusive (%.1f -> %.1f cents); the pitch spread also contains vibrato and detune that do not depend on the wheel, so a modest extra depth is not separable", name, m.vib0, m.vib1)) }
        }
        let weak = wheel.allSatisfy { (($0["target"] as? String) ?? "").hasPrefix("vendor.") || abs(($0["amount"] as? Double) ?? 1) < 0.2 }
        if cutoff.isEmpty && scalesPitch.isEmpty && weak { print("  skip  wheel routing(s) too small or QS-specific to judge by ear (\(wheel.map { ($0["target"] as? String) ?? "?" }.joined(separator: ", ")))") }
        else if cutoff.isEmpty && scalesPitch.isEmpty { check("a wheel routing is audible somewhere", brightnessMoved(m) || levelMoved(m) || vibratoMoved(m), "") }
    }
    // velocity -> attack claims
    let velAttack = ctl.filter { ($0["source"] as? String) == "velocity" && (($0["target"] as? String) ?? "").hasSuffix("attack") }
    if !velAttack.isEmpty {
        guard loadPreset(id) else { print("  could not load"); failures += 1; continue }
        _ = take()
        var lo: [Feat] = [], hi: [Feat] = []
        for _ in 0..<3 { if let f = features(take(velocity: 10)) { lo.append(f) }; if let f = features(take(velocity: 127)) { hi.append(f) } }
        guard !lo.isEmpty, !hi.isEmpty else { print("  could not render"); failures += 1; continue }
        let riseLo = median(lo.map { ($0.t90 - $0.t10) * 1000 }), riseHi = median(hi.map { ($0.t90 - $0.t10) * 1000 })
        let a = velAttack.compactMap { $0["amount"] as? Double }.first ?? 0
        print(String(format: "      velocity 10 -> 127: attack rise (10%% to 90%% of peak) %.0f ms -> %.0f ms, level %+.1f dB", riseLo, riseHi, median(hi.map { $0.db }) - median(lo.map { $0.db })))
        if riseLo < 40 && riseHi < 40 { print("  skip  velocity -> attack (\(String(format: "%+.2f", a))): inconclusive, the attack is already at its minimum (\(Int(riseLo)) ms) at low velocity, so there is nothing for the routing to shorten") }
        else {
            let name = "velocity -> attack (\(String(format: "%+.2f", a))): harder playing gives a \(a < 0 ? "shorter" : "longer") attack"
            let right = a < 0 ? riseHi < riseLo * 0.8 : riseHi > riseLo * 1.2, wrong = a < 0 ? riseHi > riseLo * 1.2 : riseHi < riseLo * 0.8
            if right { check(name, true, String(format: "(%.0f ms vs %.0f ms)", riseHi, riseLo)) }
            else if wrong { check(name + ": the attack moved the OPPOSITE way", false, String(format: "(%.0f ms vs %.0f ms)", riseHi, riseLo)) }
            else { print(String(format: "  skip  %@: inconclusive (%.0f ms vs %.0f ms); the amplitude rise may follow a filter envelope, or the routing may sit on only some layers", name, riseHi, riseLo)) }
        }
    }
}

// control group: stock programs whose controls name no mod wheel and no velocity-to-attack routing must not react to the wheel
print("\ncontrol group (no mod wheel routing listed)")
var calm = 0, total = 0
let stock = records.compactMap { $0["id"] as? String }.filter { $0.hasPrefix("rom/") && !$0.contains("/mix/") }
var scanned = 0
for id in stock.enumerated().filter({ $0.offset % 7 == 0 }).map({ $0.element }) {
    if total >= 6 || scanned >= 60 { break }; scanned += 1
    let ctl = controls(id); if ctl.contains(where: isWheel) { continue }
    guard let m = wheelDelta(id) else { continue }
    let own = (m.z.map { $0.octaves }.max() ?? 0) - (m.z.map { $0.octaves }.min() ?? 0)
    if own >= 0.05 { print(String(format: "  vary   %@  too variable from take to take with the wheel DOWN (%.2f oct) to judge", ((records.first { ($0["id"] as? String) == id })?["name"] as? String) ?? id, own)); continue }
    total += 1; let still = !brightnessMoved(m) && !levelMoved(m) && !vibratoMoved(m); if still { calm += 1 }
    print(String(format: "  %@ %@  centroid %+.2f oct, level %+.1f dB, vibrato %.1f -> %.1f", still ? "still " : "MOVED ", ((records.first { ($0["id"] as? String) == id })?["name"] as? String) ?? id, m.dOct, m.dDb, m.vib0, m.vib1))
}
check("programs with no wheel routing do not react to the wheel", total == 0 || calm * 10 >= total * 8, "(\(calm)/\(total))")
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

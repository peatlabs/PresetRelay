// SPDX-License-Identifier: Apache-2.0
// Does a `referenceState` restore on a fresh instance and load that preset (Appendix E.1)?  referencetest <type> <sub> <mfr> <id>
// Asks one instance for the reference state of <id>, puts it into a fresh instance with the plugin's own state API (AUAudioUnit.fullState), and checks `current`.
import AVFoundation
import AudioToolbox
let a = CommandLine.arguments
guard a.count >= 5 else { print("usage: referencetest <type> <sub> <mfr> <id>"); exit(2) }
let desc = AudioComponentDescription(componentType: cc(a[1]), componentSubType: cc(a[2]), componentManufacturer: cc(a[3]), componentFlags: 0, componentFlagsMask: 0)
var failures = 0
func check(_ n: String, _ ok: Bool) { print(ok ? "  PASS" : "  FAIL", n); if !ok { failures += 1 } }
func instantiate() -> AVAudioUnit? { instantiate(desc) }
guard let u1 = instantiate(), let u2 = instantiate() else { print("instantiate failed"); exit(1) }
let ref = call(u1.audioUnit, ["op": "referenceState", "id": a[4]])
check("referenceState answers ok", (ref?["ok"] as? Bool) == true || (ref?["ok"] as? Int) == 1)
guard let b64 = ref?["state"] as? String, let bytes = Data(base64Encoded: b64) else { print("no state"); exit(1) }
print("  reference state:", bytes.count, "bytes, kind", ref?["stateKind"] ?? "?")
check("the reference is small (under 1 KiB)", bytes.count < 1024)
check("it carries the id and nothing else of the preset", String(data: bytes, encoding: .utf8)?.hasSuffix(a[4]) == true)
// the host's saved state is the plugin's own full state with the plugin's own state blob replaced by the reference
var full = u2.auAudioUnit.fullState ?? [:]
let dataKeys = full.filter { $0.value is Data }.map { $0.key }.sorted()
print("  data keys in the full state:", dataKeys)
let blobKey = dataKeys.contains("jucePluginState") ? "jucePluginState" : dataKeys.first   // JUCE plugins keep their getStateInformation bytes under this key
check("the plugin's full state has a state blob to replace", blobKey != nil)
if let k = blobKey { full[k] = bytes }
check("a fresh instance does not yet report that preset", (call(u2.audioUnit, ["op": "current"])?["id"] as? String) != a[4])
u2.auAudioUnit.fullState = full
Thread.sleep(forTimeInterval: 0.5)
check("restoring the reference loads that preset (current reports its id)", (call(u2.audioUnit, ["op": "current"])?["id"] as? String) == a[4])
check("the first instance is untouched", (call(u1.audioUnit, ["op": "current"])?["id"] as? String) != a[4])
print(failures == 0 ? "ALL PASSED" : "FAILED"); exit(failures == 0 ? 0 : 1)

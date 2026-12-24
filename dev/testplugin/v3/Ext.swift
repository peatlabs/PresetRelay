// SPDX-License-Identifier: Apache-2.0
// Minimal AUv3 extension implementing the PresetRelay message channel (spec 4.2). Makes no sound.
import AVFoundation
import AudioToolbox
import CoreAudioKit

// Five fixed presets at the "audition" level with a load throttle: the shape to copy. Replace `presets` with your own
// data and keep ids stable. PRCatalog does the protocol. One catalog for the whole process, so the throttle is shared
// by every instance.
let pcCatalog: PRCatalog = {
    var presets: [[String: Any]] = []
    for n in 1...5 {
        var record: [String: Any] = [
            "id": "factory/test/\(n)", "name": "Test Preset \(n)", "origin": "factory", "tags": ["test"],
        ]
        record["categories"] = [["Test", n % 2 == 0 ? "Even" : "Odd"]]
        record["state"] = ["portability": "self-contained"]
        // the one protected preset: `current` reports its rights (spec 7.1)
        if n == 5 { record["rights"] = ["level": "restricted", "pack": "demo"] }
        presets.append(record)
    }
    let state = NSLock()
    var currentID: String?, modified = false
    let c = PRCatalog(name: "PRTestAUv3", id: "com.presetrelay.prtestauv3", access: .audition, loadsPerMinute: 20)
    c.supportsAsyncLoad = true
    c.records = { presets }
    c.load = { id in
        Thread.sleep(forTimeInterval: 0.05)  // stands in for applying the preset
        state.lock(); currentID = id; modified = false; state.unlock()
        return .ok
    }
    c.current = {
        state.lock(); defer { state.unlock() }; return (currentID, modified)
    }
    c.currentRights = {
        state.lock(); defer { state.unlock() };
        return currentID == "factory/test/5" ? ["level": "restricted", "pack": "demo"] : nil
    }
    // Test hook: asking `entitled` about the id "__edit__" marks the loaded preset as edited.
    c.entitled = { items in
        if items.contains("__edit__") { state.lock(); modified = true; state.unlock() }
        return Dictionary(items.map { ($0, "owned") }, uniquingKeysWith: { a, _ in a })
    }
    // Test hook: `vendor.test.bytes` answers with that many zero bytes, to probe the reply cap.
    c.intercept = { r in
        guard (r["op"] as? String) == "vendor.test.bytes", let n = r["bytes"] as? Int else { return nil }
        return ["ok": true, "blob": Data(count: n)]
    }
    return c
}()

public final class PRTestAUv3: AUAudioUnit {
    private var ins: AUAudioUnitBusArray!
    private var outs: AUAudioUnitBusArray!
    public override init(
        componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []
    ) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        outs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: fmt)])
        ins = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [])
    }
    public override var inputBusses: AUAudioUnitBusArray { ins }
    public override var outputBusses: AUAudioUnitBusArray { outs }
    public override var internalRenderBlock: AUInternalRenderBlock { { _, _, _, _, _, _, _ in noErr } }
    public override func messageChannel(for channelName: String) -> any AUMessageChannel {
        channelName == PresetRelay.channelName
            ? PresetRelayChannel(handler: pcCatalog) : super.messageChannel(for: channelName)
    }
}

@objc(PRTestAUv3Factory)
public final class PRTestAUv3Factory: NSObject, AUAudioUnitFactory, NSExtensionRequestHandling {
    public func beginRequest(with context: NSExtensionContext) {}
    public func createAudioUnit(with desc: AudioComponentDescription) throws -> AUAudioUnit {
        try PRTestAUv3(componentDescription: desc, options: [])
    }
}

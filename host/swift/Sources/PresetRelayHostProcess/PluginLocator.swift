// SPDX-License-Identifier: Apache-2.0
import AudioToolbox
import Foundation

/// An installed Audio Unit as the system lists it. Nothing is instantiated to get this.
public struct InstalledPlugin: Equatable {
    /// "Maker: Name" as registered.
    public let name: String
    /// Four-character codes as text (`0x` plus hex digits when not printable ASCII).
    public let type: String
    public let sub: String
    public let mfr: String
    /// The `.component` bundle for v2 plugins; nil for Audio Unit v3 extensions and unmatched entries.
    public let path: String?
    public let isV3: Bool
}

public enum PluginLocator {
    /// All registered Audio Units, or only those whose type is in `types` (for example `["aumu"]`).
    public static func installed(types: Set<String>? = nil) -> [InstalledPlugin] {
        let paths = componentPaths()
        var out: [InstalledPlugin] = []
        var any = AudioComponentDescription()
        var comp: AudioComponent? = AudioComponentFindNext(nil, &any)
        while let c = comp {
            var d = AudioComponentDescription()
            AudioComponentGetDescription(c, &d)
            let type = fourCC(d.componentType), sub = fourCC(d.componentSubType), mfr = fourCC(d.componentManufacturer)
            if types == nil || types!.contains(type) {
                var cfName: Unmanaged<CFString>?
                AudioComponentCopyName(c, &cfName)
                out.append(
                    InstalledPlugin(
                        name: (cfName?.takeRetainedValue() as String?) ?? "\(mfr) \(sub)",
                        type: type, sub: sub, mfr: mfr, path: paths["\(type)/\(sub)/\(mfr)"],
                        isV3: d.componentFlags & AudioComponentFlags.isV3AudioUnit.rawValue != 0))
            }
            comp = AudioComponentFindNext(c, &any)
        }
        return out
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = (0..<4).map { UInt8((v >> UInt32(24 - 8 * $0)) & 0xFF) }
        return bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F })
            ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08X", v)
    }

    /// "type/sub/mfr" -> bundle path, read from the Info.plist of every `.component` in the standard folders.
    private static func componentPaths() -> [String: String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var map: [String: String] = [:]
        for dir in ["/Library/Audio/Plug-Ins/Components", "\(home)/Library/Audio/Plug-Ins/Components"] {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".component") {
                let bundle = "\(dir)/\(name)"
                guard let info = NSDictionary(contentsOfFile: "\(bundle)/Contents/Info.plist"),
                    let list = info["AudioComponents"] as? [[String: Any]]
                else { continue }
                for entry in list {
                    if let t = entry["type"] as? String, let s = entry["subtype"] as? String,
                        let m = entry["manufacturer"] as? String
                    {
                        map["\(t)/\(s)/\(m)"] = bundle
                    }
                }
            }
        }
        return map
    }
}

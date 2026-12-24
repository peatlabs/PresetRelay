// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("presetrelay-scan: \(message)\nTry --help.\n".utf8))
    exit(2)
}

func write(_ data: Data) { FileHandle.standardOutput.write(data) }

let options: Options
do { options = try Options.parse(Array(CommandLine.arguments.dropFirst())) } catch let e as UsageError {
    fail(e.message)
}
if options.showHelp {
    write(Data((Options.help + "\n").utf8))
    exit(0)
}

var skip: Set<String> = []
if let file = options.skipFile {
    guard let text = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
        fail("cannot read skip file \(file)")
    }
    skip = ScanPolicy.parseSkipList(text)
}

var cleanExit: Set<String> = []
if let file = options.cleanExitFile {
    guard let text = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
        fail("cannot read clean-exit file \(file)")
    }
    cleanExit = ScanPolicy.parseSkipList(text)
}

let targets: [ScanTarget]
do { targets = try Targets.build(options, skip: skip, cleanExit: cleanExit) } catch let e as UsageError {
    fail(e.message)
}
let asked = targets.filter { if case .ask = $0.verdict { return true } else { return false } }
let notAsked = targets.filter { if case .notAsked = $0.verdict { return true } else { return false } }

if options.listPlugins {
    if options.json {
        let doc: [String: Any] = ["asked": asked.map { $0.identity }, "notAsked": notAsked.map { $0.identity }]
        write((try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])) ?? Data())
        write(Data("\n".utf8))
    } else {
        write(Data(Report.pluginList(asked: asked, notAsked: notAsked).utf8))
    }
    exit(0)
}

let results = await Scan.run(targets, options: options)
if options.json {
    write(Report.json(results: results, notAsked: notAsked, options: options))
} else {
    write(Data(Report.table(results: results, notAsked: notAsked).utf8))
}
exit(0)

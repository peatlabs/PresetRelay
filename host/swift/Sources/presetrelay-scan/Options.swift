// SPDX-License-Identifier: Apache-2.0
import Foundation

struct UsageError: Error { let message: String }

/// Command line of `presetrelay-scan`. `help` below is the one place every flag is described.
struct Options {
    var plugins: [String] = []
    var listPlugins = false
    var askAll = false
    var skipFile: String?
    var cleanExitFile: String?
    var parallel = 1
    var json = false
    var includePresets = false
    var maxPresets: Int?
    var timeout: TimeInterval = 30
    var types: Set<String>?
    var worker: String?
    var showHelp = false

    static let help = """
        presetrelay-scan: ask installed Audio Units for their PresetRelay preset lists.

        usage: presetrelay-scan [options]

        Each plugin is asked in its own disposable worker process, one after the other. Without --ask-all and without
        --plugin only plugins whose bundle advertises PresetRelay (PresetRelay/discovery.json or the PresetRelay key
        of Info.plist) are loaded; the rest are listed as not asked.

        options:
          --plugin <name|path>   Ask this plugin only (repeatable). A name is matched case-insensitively against the
                                 registered name and the bundle file name; a path names a .component bundle. A plugin
                                 named here is asked even without discovery information.
          --ask-all              Load and ask every installed plugin, also those without discovery information.
          --skip <file>          File with one plugin name, bundle name or bundle identifier per line (# comments).
                                 Listed plugins are never loaded, not even with --plugin or --ask-all.
          --clean-exit <file>    File with one plugin name, bundle name or bundle identifier per line (# comments).
                                 Listed plugins are asked by a worker that ends with a normal exit, so the plugin's
                                 destructors and atexit handlers run; all others end with _exit (the default).
          --types <list>         Audio Unit types to consider, comma separated (default aumu,aumf,aufx,aumx; with
                                 --plugin every type).
          --list-plugins         Print the plugins that would be asked and exit; nothing is loaded.
          --parallel <N>         Ask up to N plugins at the same time (default 1).
          --timeout <S>          Seconds allowed for one request (default 30). Loading a plugin may take up to
                                 the larger of 60 and S seconds.
          --presets              Include the sanitized presets in the output (JSON only).
          --max-presets <N>      Stop listing a plugin after N presets (default: all, at most 200,000).
          --json                 Print one JSON document. The default is a short table.
          --worker <path>        The presetrelay-worker executable (default: the one next to this program).
          -h, --help             Show this text.

        exit status: 0 when the scan ran, also when single plugins failed (see each plugin's status);
                     2 on a usage error, with the reason on stderr.
        """

    static func parse(_ args: [String]) throws -> Options {
        var o = Options()
        var i = 0
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else { throw UsageError(message: "\(flag) needs a value") }
            return args[i]
        }
        func number(_ flag: String, min: Int) throws -> Int {
            let text = try value(flag)
            guard let n = Int(text), n >= min else { throw UsageError(message: "\(flag) needs an integer >= \(min)") }
            return n
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "-h", "--help": o.showHelp = true
            case "--plugin": o.plugins.append(try value(a))
            case "--ask-all": o.askAll = true
            case "--skip": o.skipFile = try value(a)
            case "--clean-exit": o.cleanExitFile = try value(a)
            case "--types":
                let list = try value(a).split(separator: ",").map { String($0) }
                guard !list.isEmpty, list.allSatisfy({ $0.utf8.count == 4 }) else {
                    throw UsageError(message: "--types needs four-character codes separated by commas")
                }
                o.types = Set(list)
            case "--list-plugins": o.listPlugins = true
            case "--parallel": o.parallel = try number(a, min: 1)
            case "--timeout":
                guard let s = Double(try value(a)), s > 0, s <= 3600 else {
                    throw UsageError(message: "--timeout needs a number of seconds between 0 and 3600")
                }
                o.timeout = s
            case "--presets": o.includePresets = true
            case "--max-presets": o.maxPresets = try number(a, min: 1)
            case "--json": o.json = true
            case "--worker": o.worker = try value(a)
            default: throw UsageError(message: "unknown option \(a)")
            }
            i += 1
        }
        if o.includePresets && !o.json { throw UsageError(message: "--presets needs --json") }
        return o
    }
}

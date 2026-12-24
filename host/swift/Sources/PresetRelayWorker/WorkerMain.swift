// SPDX-License-Identifier: Apache-2.0
import AppKit
import Foundation
import PresetRelayHost
import PresetRelayHostAudioUnit

/// The helper process: loads one plugin and serves the line protocol of `WorkerWire` on stdin and stdout.
/// Arguments: `--au <type> <sub> <mfr>` or `--component <path>`, optionally with `--exit-mode fast|clean`.
public enum WorkerMain {
    static let idleLimit: TimeInterval = 60
    /// How long the plugin may take to instantiate before the worker gives up.
    static let loadBackstop: TimeInterval = 60
    /// With `--exit-mode clean`: how long the plugin's destructors and atexit handlers may run before `_exit`.
    static let cleanExitBackstop: TimeInterval = 5
    /// How long the worker waits for the plugin's own hello before sending the ready line without it.
    static let helloWait: TimeInterval = 5

    // Written once before the run loop starts; read by the signal handler and the main thread only.
    nonisolated(unsafe) private static var out: Int32 = -1
    nonisolated(unsafe) private static var lastActivity = Date()
    nonisolated(unsafe) private static var transport: AudioUnitTransport?
    nonisolated(unsafe) private static var loadSettled = false
    nonisolated(unsafe) private static var exitMode = WorkerWire.ExitMode.fast
    nonisolated(unsafe) private static var leaving = false
    private static let loadLock = NSLock()
    private static let leaveLock = NSLock()

    /// Every exit goes through here. `fast` (default) uses `_exit`, which skips atexit handlers and static
    /// destructors: some plugins abort or fault while tearing down in a process that never showed their UI, which
    /// only makes crash reports. `clean` flushes and calls `exit`, so those destructors and handlers run; a timer
    /// still ends the process with `_exit` if the teardown hangs. Never returning from main.
    private static func leave(_ code: Int32) -> Never {
        fflush(stdout)
        fflush(stderr)
        guard exitMode == .clean else { _exit(code) }
        leaveLock.lock()
        if leaving {
            // Another thread is already in `exit`; its backstop ends the process.
            leaveLock.unlock()
            while true { sleep(60) }
        }
        leaving = true
        leaveLock.unlock()
        Thread.detachNewThread {
            usleep(UInt32(cleanExitBackstop * 1_000_000))
            _exit(code)
        }
        exit(code)
    }

    /// True for the first caller only: the load result and the backstop must not both write a ready line.
    private static func settleLoad() -> Bool {
        loadLock.lock(); defer { loadLock.unlock() }
        if loadSettled { return false }
        loadSettled = true
        return true
    }

    public static func run(arguments: [String] = CommandLine.arguments) -> Never {
        guard let (mode, rest) = WorkerWire.extractExitMode(Array(arguments.dropFirst())), let target = parse(rest)
        else {
            fputs(
                "usage: presetrelay-worker [--exit-mode fast|clean] --au <type> <sub> <mfr> | --component <path>\n",
                stderr)
            leave(64)
        }
        exitMode = mode
        out = dup(1)
        dup2(2, 1)
        signal(SIGPIPE, SIG_IGN)
        // SIGTRAP: Swift runtime traps and plugin asserts raise it.
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP] { signal(sig, crashed) }
        // `.prohibited` (not `.accessory`), before any plugin loads: the helper can never get a menu bar or window.
        NSApplication.shared.setActivationPolicy(.prohibited)

        // Why: a plugin that never finishes instantiating (a v3 extension stuck forced in-process, a licence
        // dialog) must not leave the host waiting for a ready line.
        DispatchQueue.global().asyncAfter(deadline: .now() + loadBackstop) {
            guard settleLoad() else { return }
            write(WorkerWire.failedReadyLine("plugin did not load within \(Int(loadBackstop)) s"))
            leave(3)
        }
        AudioUnitTransport.open(target, timeout: .infinity) { result in
            guard settleLoad() else { return }
            switch result {
            case .failure(let e):
                write(WorkerWire.failedReadyLine("\(e)"))
                leave(3)
            case .success(let t):
                transport = t
                lastActivity = Date()
                sendReady(t)
            }
        }
        // The timer also keeps the loop alive; dispatchMain() would deadlock plugins that hop to the main thread.
        let timer = Timer(timeInterval: 5, repeats: true) { _ in
            if Date().timeIntervalSince(lastActivity) > idleLimit {
                write(WorkerWire.byeLine())
                leave(0)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    /// Asks the plugin's hello right after instantiation (off the main thread, so the main queue stays free for
    /// the plugin) and sends it with the ready line; if it fails or is late the ready line goes out without it.
    private static func sendReady(_ t: AudioUnitTransport) {
        Task {
            let hello = try? await t.send(
                ["op": "hello", "v": 1, "host": ["name": "presetrelay-worker", "version": "1"]], timeout: helloWait)
            write(WorkerWire.readyLine(plugin: t.name, doorway: t.doorway, hello: hello))
            lastActivity = Date()
            Thread.detachNewThread { readRequests() }
        }
    }

    static func parse(_ args: [String]) -> AudioUnitTarget? {
        switch args.first {
        case "--au":
            guard args.count == 4, let d = FourCC.description(type: args[1], sub: args[2], manufacturer: args[3]) else {
                return nil
            }
            return .description(d)
        case "--component":
            return args.count == 2 ? .component(path: args[1]) : nil
        default:
            return nil
        }
    }

    private static func readRequests() {
        var lines = LineBuffer(limit: WorkerWire.maxRequestBytes)
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(0, &chunk, chunk.count)
            if n <= 0 { leave(0) }  // stdin closed: the host is done with this worker
            guard let batch = lines.append(Data(chunk[0..<n])) else { leave(65) }
            for line in batch { DispatchQueue.main.async { handle(line) } }
        }
    }

    private static func handle(_ line: Data) {
        lastActivity = Date()
        defer { lastActivity = Date() }
        guard let req = WorkerWire.parseRequest(line) else {
            write(WorkerWire.errorLine(id: nil, "malformed request line"))
            return
        }
        do {
            let reply = try transport!.callOnMain(req.request as? [String: Any] ?? [:])
            write(WorkerWire.replyLine(id: req.id, reply))
        } catch {
            write(WorkerWire.errorLine(id: req.id, "\(error)"))
        }
    }

    private static func write(_ data: Data) {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Foundation.write(out, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { leave(0) }
                sent += n
            }
        }
    }

    private static let crashed: @convention(c) (Int32) -> Void = { _ in
        let note = "presetrelay-worker: the plugin crashed\n"
        _ = note.withCString { Foundation.write(2, $0, strlen($0)) }
        _exit(70)  // not `leave`: fflush is not async-signal-safe
    }
}

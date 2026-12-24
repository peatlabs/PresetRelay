// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost
import PresetRelayHostProcess

/// What asking one plugin produced.
struct PluginResult {
    enum Status: String { case ok, failed, notParticipating = "not-participating" }

    let target: ScanTarget
    var status: Status = .ok
    var error: String?
    var hello: Hello?
    var listing: Listing?
    var seconds: TimeInterval = 0
}

/// Every request goes out with the scan's own timeout, whatever the plugin's limits say.
private struct FixedTimeout: RelayTransport {
    let inner: RelayTransport
    let seconds: TimeInterval

    func send(_ request: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        try await inner.send(request, timeout: seconds)
    }

    // Why: without the forward the scan would ignore the hello the worker already fetched.
    func prefetchedHello() async -> [String: Any]? { await inner.prefetchedHello() }
}

enum Scan {
    /// Starts a worker for the plugin, runs `hello` and `listAll`, and always stops the worker again.
    static func ask(_ target: ScanTarget, options o: Options) async -> PluginResult {
        let started = Date()
        var result = await askOnce(target, options: o)
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    private static func askOnce(_ target: ScanTarget, options o: Options) async -> PluginResult {
        var result = PluginResult(target: target)
        let transport: WorkerTransport
        do {
            transport = try makeTransport(target, options: o)
        } catch {
            result.status = .failed
            result.error = describe(error)
            return result
        }
        defer { transport.shutdown() }
        let client = RelayClient(
            transport: FixedTimeout(inner: transport, seconds: o.timeout),
            hostName: "presetrelay-scan")
        do {
            result.hello = try await client.hello()
            result.listing = try await client.listAll(maxPresets: o.maxPresets)
        } catch RelayError.notParticipating {
            result.status = .notParticipating
        } catch {
            result.status = .failed
            result.error = describe(error)
        }
        return result
    }

    private static func makeTransport(_ t: ScanTarget, options o: Options) throws -> WorkerTransport {
        let worker = o.worker.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let ready = max(Startup.startLimit(startupMs: t.discovery?.startupMs), o.timeout)
        let mode: WorkerWire.ExitMode = t.cleanExit ? .clean : .fast
        if let type = t.type, let sub = t.sub, let mfr = t.mfr {
            return try WorkerTransport(
                target: .audioUnit(type: type, sub: sub, mfr: mfr), workerExecutable: worker,
                readyTimeout: ready, exitMode: mode)
        }
        guard let path = t.path else { throw RelayError.transport("no way to load this plugin") }
        return try WorkerTransport(
            target: .component(path: path), workerExecutable: worker, readyTimeout: ready, exitMode: mode)
    }

    /// One line for people; any control or format character is shown as an escape.
    static func describe(_ error: Error) -> String { terminalSafe(describeRaw(error)) }

    private static func describeRaw(_ error: Error) -> String {
        switch error {
        case RelayError.timeout: return "timed out"
        case RelayError.notParticipating: return "not participating"
        case RelayError.transport(let m): return "transport: \(m)"
        case RelayError.protocolViolation(let m): return "protocol: \(m)"
        case RelayError.plugin(let code, let message, _):
            return "plugin error \(code)" + (message.map { ": \($0)" } ?? "")
        default: return "\(error)"
        }
    }

    /// Asks the targets marked `.ask`, at most `parallel` at a time; results keep the order of `targets`.
    /// A heavy plugin (`startupMs` over 5000 in its discovery information) is asked alone, after the others.
    static func run(_ targets: [ScanTarget], options o: Options) async -> [PluginResult] {
        let asked = targets.filter { if case .ask = $0.verdict { return true } else { return false } }
        var results = [PluginResult?](repeating: nil, count: asked.count)
        func note(_ r: PluginResult) {
            if !o.json { FileHandle.standardError.write(Data("asked \(terminalSafe(r.target.name))\n".utf8)) }
        }
        let heavy = asked.indices.filter { Startup.isHeavy(startupMs: asked[$0].discovery?.startupMs) }
        let light = asked.indices.filter { !heavy.contains($0) }
        await withTaskGroup(of: (Int, PluginResult).self) { group in
            var next = 0
            func launch() {
                guard next < light.count else { return }
                let i = light[next]
                next += 1
                group.addTask { (i, await ask(asked[i], options: o)) }
            }
            for _ in 0..<min(o.parallel, light.count) { launch() }
            while let (i, r) = await group.next() {
                results[i] = r
                note(r)
                launch()
            }
        }
        for i in heavy {
            let r = await ask(asked[i], options: o)
            results[i] = r
            note(r)
        }
        return results.compactMap { $0 }
    }
}

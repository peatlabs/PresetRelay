// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost

/// Asks one plugin through a disposable `presetrelay-worker` process (HOSTING.md section 1).
/// Requests go one at a time. A timeout, a closed pipe or an oversized reply ends the worker for good: later calls
/// throw without retrying. A worker that exits by itself when idle is started again on the next request.
public final class WorkerTransport: RelayTransport, @unchecked Sendable {
    public enum Target {
        case audioUnit(type: String, sub: String, mfr: String)
        case component(path: String)

        var arguments: [String] {
            switch self {
            case .audioUnit(let t, let s, let m): return ["--au", t, s, m]
            case .component(let p): return ["--component", p]
            }
        }
    }

    static let maxLineBytes = 16 * 1024 * 1024 + 4096

    private let executable: URL
    private let arguments: [String]
    private let readyTimeout: TimeInterval
    private let killGrace: TimeInterval
    private let idleShutdown: TimeInterval
    private let gate = Gate()
    private let lock = NSLock()
    private var session: Session?
    private var failure: String?
    private var nextID = 1
    private var idleItem: DispatchWorkItem?

    /// Runs `executable` with `arguments`; it must speak the worker protocol (see `WorkerWire`).
    /// The worker is started on the first request. `readyTimeout` covers plugin loading.
    public init(
        executable: URL, arguments: [String], readyTimeout: TimeInterval = 60, killGrace: TimeInterval = 2,
        idleShutdown: TimeInterval = 45
    ) {
        self.executable = executable
        self.arguments = arguments
        self.readyTimeout = readyTimeout
        self.killGrace = killGrace
        self.idleShutdown = idleShutdown
    }

    /// Uses `workerExecutable`, or the `presetrelay-worker` next to the running executable.
    /// `exitMode` is how the worker ends its process: `.fast` (default, `_exit`) or `.clean` (a normal `exit`, so the
    /// plugin's destructors and atexit handlers run; HOSTING.md section 1).
    public convenience init(
        target: Target, workerExecutable: URL? = nil, readyTimeout: TimeInterval = 60,
        exitMode: WorkerWire.ExitMode = .fast
    ) throws {
        guard let exe = workerExecutable ?? Self.siblingWorker() else {
            throw RelayError.transport("presetrelay-worker not found next to the running executable")
        }
        self.init(
            executable: exe, arguments: Self.workerArguments(target: target, exitMode: exitMode),
            readyTimeout: readyTimeout)
    }

    /// The worker's command line: the exit mode flag only when it is not the default, then the target.
    static func workerArguments(target: Target, exitMode: WorkerWire.ExitMode) -> [String] {
        (exitMode == .fast ? [] : ["--exit-mode", exitMode.rawValue]) + target.arguments
    }

    public static func siblingWorker() -> URL? {
        let dir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .deletingLastPathComponent()
        let url = dir.appendingPathComponent("presetrelay-worker")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// The running worker's process id, if any.
    public var processIdentifier: Int32? {
        lock.lock(); defer { lock.unlock() }
        return session?.process.processIdentifier
    }

    /// The hello the running worker sent with its ready line, if it did and `prefetchedHello()` has not taken it.
    public var readyHello: [String: Any]? {
        lock.lock(); let s = session; lock.unlock()
        return s?.readyHello
    }

    /// `"au2"` or `"au3"` when the running worker's ready line named its doorway.
    public var doorway: String? {
        lock.lock(); let s = session; lock.unlock()
        return s?.doorway
    }

    /// Starts the worker if needed, waits for its ready line and hands over its hello once (nil when it sent none
    /// or the start failed; the next `send` reports the failure).
    public func prefetchedHello() async -> [String: Any]? {
        await gate.acquire()
        defer { gate.release() }
        cancelIdle()
        guard let (session, _) = try? startedSession() else { return nil }
        do { try await session.ready.wait(timeout: readyTimeout) } catch { return nil }
        scheduleIdle(session)
        return session.takeHello()
    }

    public func send(_ request: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        await gate.acquire()
        defer { gate.release() }
        cancelIdle()
        let (session, id) = try startedSession()
        do { try await session.ready.wait(timeout: readyTimeout) } catch { throw fail(session, error) }
        guard let body = try? JSONSerialization.data(withJSONObject: request) else {
            throw RelayError.protocolViolation("request is not JSON")
        }
        var line = Data("{\"id\":\(id),\"request\":".utf8)
        line.append(body)
        line.append(contentsOf: [0x7D, 0x0A])
        let slot = Slot<[String: Any]>()
        session.expect(id: id, slot: slot)
        guard session.write(line) else { throw fail(session, RelayError.transport("worker pipe closed")) }
        do {
            let reply = try await slot.wait(timeout: timeout)
            scheduleIdle(session)
            return reply
        } catch let e as WorkerError {
            throw e.error
        } catch {
            throw fail(session, error)
        }
    }

    /// Stops the worker now and ends the transport.
    public func shutdown() {
        lock.lock()
        let s = session
        session = nil
        failure = failure ?? "shut down"
        lock.unlock()
        s?.kill(grace: killGrace)
    }

    private func startedSession() throws -> (Session, Int) {
        lock.lock(); defer { lock.unlock() }
        if let failure = failure { throw RelayError.transport("worker failed: \(failure)") }
        if let s = session, s.closed { session = nil }
        if session == nil {
            do { session = try Session(executable: executable, arguments: arguments) } catch {
                failure = "cannot start: \(error.localizedDescription)"
                throw RelayError.transport(failure!)
            }
        }
        defer { nextID += 1 }
        return (session!, nextID)
    }

    private func fail(_ s: Session, _ error: Error) -> Error {
        let e = (error as? RelayError) ?? RelayError.transport("\(error)")
        let tail = s.stderrTail()
        lock.lock()
        failure = "\(e)" + (tail.isEmpty ? "" : ": \(tail)")
        if session === s { session = nil }
        lock.unlock()
        s.kill(grace: killGrace)
        if case .transport(let m) = e, !tail.isEmpty { return RelayError.transport("\(m): \(tail)") }
        return e
    }

    private func cancelIdle() {
        lock.lock(); idleItem?.cancel(); idleItem = nil; lock.unlock()
    }

    /// After a quiet period the worker is told to leave by closing its stdin; it is not a failure.
    private func scheduleIdle(_ s: Session) {
        let item = DispatchWorkItem { [weak self, weak s] in
            guard let self = self, let s = s else { return }
            self.lock.lock()
            if self.session === s { self.session = nil }
            self.lock.unlock()
            s.retire(grace: self.killGrace)
        }
        lock.lock(); idleItem = item; lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + idleShutdown, execute: item)
    }
}

struct WorkerError: Error { let error: RelayError }

/// First result wins; used for ready lines, replies and timeouts.
final class Slot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var waiter: CheckedContinuation<T, Error>?

    func fulfill(_ r: Result<T, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = r
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(with: r)
    }

    func wait(timeout: TimeInterval) async throws -> T {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { self.fulfill(.failure(RelayError.timeout)) }
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let r = result { lock.unlock(); cont.resume(with: r) } else { waiter = cont; lock.unlock() }
        }
    }
}

/// Serializes requests without blocking a thread.
final class Gate {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if busy { waiters.append(cont); lock.unlock() } else { busy = true; lock.unlock(); cont.resume() }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false; lock.unlock()
        } else {
            let w = waiters.removeFirst(); lock.unlock(); w.resume()
        }
    }
}

/// One spawned worker with its pipes and reader threads.
final class Session {
    let process = Process()
    let ready = Slot<Void>()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let lock = NSLock()
    private var pending: (id: Int, slot: Slot<[String: Any]>)?
    private var tail = Data()
    private var isClosed = false
    private var saidBye = false
    private var retired = false
    private var hello: [String: Any]?
    private var doorwayName: String?
    private let readerDone = DispatchSemaphore(value: 0)

    var readyHello: [String: Any]? { lock.lock(); defer { lock.unlock() }; return hello }
    var doorway: String? { lock.lock(); defer { lock.unlock() }; return doorwayName }

    func takeHello() -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        defer { hello = nil }
        return hello
    }

    var closed: Bool { lock.lock(); defer { lock.unlock() }; return isClosed }

    init(executable: URL, arguments: [String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { [weak self] _ in
            guard let self = self else { return }
            _ = self.readerDone.wait(timeout: .now() + 0.5)
            self.closeUp()
        }
        try process.run()
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let outFD = stdout.fileHandleForReading.fileDescriptor, errFD = stderr.fileHandleForReading.fileDescriptor
        Thread.detachNewThread { [self] in readLines(outFD) }
        Thread.detachNewThread { [self] in drainStderr(errFD) }
    }

    func expect(id: Int, slot: Slot<[String: Any]>) {
        lock.lock(); pending = (id, slot); lock.unlock()
    }

    func write(_ data: Data) -> Bool {
        let fd = stdin.fileHandleForWriting.fileDescriptor
        return data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Foundation.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    /// The last bytes the worker wrote to stderr as plain text: the plugin can print anything there.
    func stderrTail() -> String {
        lock.lock(); defer { lock.unlock() }
        return Sanitizer().text(String(decoding: tail, as: UTF8.self), limit: 2048)
    }

    /// SIGTERM, then SIGKILL after `grace` if the process is still there.
    func kill(grace: TimeInterval) {
        lock.lock(); retired = true; lock.unlock()
        try? stdin.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [process] in
            if process.isRunning { Foundation.kill(pid, SIGKILL) }
        }
    }

    /// Asks the worker to leave by closing stdin; kills it if it stays.
    func retire(grace: TimeInterval) {
        lock.lock(); retired = true; lock.unlock()
        try? stdin.fileHandleForWriting.close()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [process] in
            if process.isRunning { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
                if process.isRunning { Foundation.kill(pid, SIGKILL) }
            }
        }
    }

    private func readLines(_ fd: Int32) {
        var buffer = LineBuffer(limit: WorkerTransport.maxLineBytes)
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            guard let lines = buffer.append(Data(chunk[0..<n])) else {
                failPending(.protocolViolation("worker line over 16 MiB"))
                kill(grace: 1)
                break
            }
            lines.forEach(handle)
        }
        readerDone.signal()
        if !process.isRunning { closeUp() }
    }

    private func drainStderr(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            lock.lock()
            tail.append(contentsOf: chunk[0..<n])
            if tail.count > 2048 { tail = tail.suffix(2048) }
            lock.unlock()
        }
    }

    private func handle(_ line: Data) {
        guard WorkerWire.lineWithinLimits(line) else {
            failPending(.protocolViolation("worker line nests too deeply or holds too many values"))
            kill(grace: 1)
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let ok = obj["ready"] as? Bool {
            lock.lock()
            hello = obj["hello"] as? [String: Any]
            doorwayName = obj["doorway"] as? String
            lock.unlock()
            ready.fulfill(
                ok
                    ? .success(())
                    : .failure(RelayError.transport(Self.plainText(obj["error"] as? String, "plugin did not load"))))
        } else if obj["bye"] != nil {
            lock.lock(); saidBye = true; lock.unlock()
        } else if let id = obj["id"] as? Int {
            lock.lock()
            let slot = pending?.id == id ? pending?.slot : nil
            if slot != nil { pending = nil }
            lock.unlock()
            if let reply = obj["reply"] as? [String: Any] {
                slot?.fulfill(.success(reply))
            } else if let message = obj["error"] as? String {
                let e: RelayError =
                    message == "notParticipating"
                    ? .notParticipating : .transport(Self.plainText(message, "worker error"))
                slot?.fulfill(.failure(WorkerError(error: e)))
            } else {
                slot?.fulfill(.failure(RelayError.protocolViolation("worker line has neither reply nor error")))
            }
        }
    }

    /// Text from the worker, which carries what the plugin printed: cleaned, one line, 500 characters at most.
    private static func plainText(_ s: String?, _ fallback: String) -> String {
        let t = Sanitizer().text(s ?? "", limit: 500)
        return t.isEmpty ? fallback : t
    }

    private func failPending(_ e: RelayError) {
        lock.lock(); let slot = pending?.slot; pending = nil; lock.unlock()
        slot?.fulfill(.failure(e))
        ready.fulfill(.failure(e))
    }

    /// The pipe is closed or the process is gone: a request still waiting has failed.
    private func closeUp() {
        lock.lock()
        let first = !isClosed
        isClosed = true
        let leaving = saidBye || retired
        lock.unlock()
        guard first else { return }
        let status = process.isRunning ? "" : " (status \(process.terminationStatus))"
        failPending(.transport(leaving ? "worker left" : "worker exited unexpectedly\(status)"))
    }
}

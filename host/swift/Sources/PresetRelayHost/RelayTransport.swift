// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Carries one request to one plugin instance and returns its reply.
/// An implementation sends requests one at a time per instance and never retries on its own.
public protocol RelayTransport: Sendable {
    func send(_ request: [String: Any], timeout: TimeInterval) async throws -> [String: Any]
    /// The `hello` reply a helper sent along with its ready line, once; nil when there is none.
    func prefetchedHello() async -> [String: Any]?
}

extension RelayTransport {
    // Why: only a helper process can hand over a hello early; every other transport just answers requests.
    public func prefetchedHello() async -> [String: Any]? { nil }
}

/// Failures a host handles; plugin error replies are mapped to `.plugin`.
public enum RelayError: Error, Equatable {
    case notParticipating
    case timeout
    case transport(String)
    case protocolViolation(String)
    case plugin(code: String, message: String?, retryAfterMs: Int?)
}

extension RelayError {
    /// The plugin's error code for `.plugin`, else nil.
    public var pluginCode: String? {
        if case .plugin(let code, _, _) = self { return code }
        return nil
    }
}

/// Sleeping and the current time, replaceable so tests need no real waiting.
public struct RelayClock: Sendable {
    public var sleep: @Sendable (TimeInterval) async -> Void
    public var now: @Sendable () -> Date

    public init(sleep: @escaping @Sendable (TimeInterval) async -> Void, now: @escaping @Sendable () -> Date) {
        self.sleep = sleep
        self.now = now
    }

    public static let system = RelayClock(
        sleep: { seconds in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        },
        now: { Date() })
}

// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Helper-process side of the host/helper protocol: one JSON object per line.
/// In: `{"id":N,"request":{...}}`. Out: `{"ready":true,"plugin":"...","doorway":"au2"|"au3","hello":{...}}`
/// (`doorway` and `hello` are optional), `{"id":N,"reply":{...}}`, `{"id":N,"error":"..."}` or `{"bye":"idle"}`.
public enum WorkerWire {
    /// How the helper ends its process. `fast`: `_exit`, no static destructors or atexit handlers. `clean`: a normal
    /// `exit`, so the plugin's destructors and atexit handlers run (with a backstop timer).
    public enum ExitMode: String, Sendable, Equatable, CaseIterable {
        case fast, clean
    }

    /// Takes `--exit-mode fast|clean` out of the helper's arguments. nil when the flag has no value or an unknown
    /// one; `fast` when it is absent. The last occurrence wins.
    public static func extractExitMode(_ args: [String]) -> (mode: ExitMode, rest: [String])? {
        var mode = ExitMode.fast
        var rest: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "--exit-mode" {
                guard i + 1 < args.count, let m = ExitMode(rawValue: args[i + 1]) else { return nil }
                mode = m
                i += 2
            } else {
                rest.append(args[i])
                i += 1
            }
        }
        return (mode, rest)
    }

    public static let maxReplyBytes = 16 * 1024 * 1024
    public static let maxRequestBytes = 1024 * 1024

    /// False when a line of JSON nests deeper than 64 levels or holds more than 3,000,000 values. Checked on the bytes,
    /// before any parse, on both sides of the pipe.
    public static func lineWithinLimits(_ line: Data) -> Bool { JSON.bytesWithinLimits(line) }

    public struct Request: Equatable {
        public let id: Int
        public let request: NSDictionary
    }

    /// nil when the line is not an object with an integer `id` and an object `request`.
    public static func parseRequest(_ line: Data) -> Request? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let id = obj["id"] as? Int, let req = obj["request"] as? NSDictionary
        else { return nil }
        return Request(id: id, request: req)
    }

    public static func readyLine(plugin: String?, doorway: String? = nil, hello: [String: Any]? = nil) -> Data {
        var object: [String: Any] = ["ready": true, "plugin": plugin ?? ""]
        if let doorway = doorway { object["doorway"] = doorway }
        // Why: a hello that cannot be written as JSON or would not fit a reply is left out; the host asks itself.
        if let hello = hello, let safe = jsonSafe(hello) as? [String: Any], JSONSerialization.isValidJSONObject(safe),
            let size = try? JSONSerialization.data(withJSONObject: safe).count, size <= maxReplyBytes
        {
            object["hello"] = safe
        }
        return line(object)
    }

    public static func failedReadyLine(_ message: String) -> Data { line(["ready": false, "error": message]) }
    public static func byeLine() -> Data { line(["bye": "idle"]) }
    public static func errorLine(id: Int?, _ message: String) -> Data {
        line(id.map { ["id": $0, "error": message] } ?? ["error": message])
    }

    /// The reply line, or an error line when the reply is over 16 MiB or cannot be written as JSON.
    public static func replyLine(id: Int, _ reply: [String: Any]) -> Data {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonSafe(reply)) else {
            return errorLine(id: id, "reply is not JSON")
        }
        var out = Data("{\"id\":\(id),\"reply\":".utf8)
        out.append(data)
        out.append(contentsOf: [0x7D, 0x0A])
        if out.count > maxReplyBytes { return errorLine(id: id, "reply too large") }
        return lineWithinLimits(out) ? out : errorLine(id: id, "reply nests too deeply or holds too many values")
    }

    private static func line(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    /// Replaces what JSON cannot hold: Data becomes base64, Date ISO 8601, NaN and infinity null.
    static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let d as [String: Any]: return d.mapValues(jsonSafe)
        case let a as [Any]: return a.map(jsonSafe)
        case let s as String: return s
        case let n as NSNumber:
            return n.doubleValue.isFinite ? n : NSNull()
        case let d as Data: return d.base64EncodedString()
        case let d as Date: return ISO8601DateFormatter().string(from: d)
        case is NSNull: return NSNull()
        case let s as NSSet: return s.allObjects.map(jsonSafe)
        default: return "\(value)"
        }
    }
}

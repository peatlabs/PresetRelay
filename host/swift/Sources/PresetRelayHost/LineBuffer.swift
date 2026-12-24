// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Splits a byte stream into lines; a line longer than `limit` makes `append` return nil.
public struct LineBuffer {
    private var buffer = Data()
    private let limit: Int

    public init(limit: Int) { self.limit = limit }

    public mutating func append(_ bytes: Data) -> [Data]? {
        var lines: [Data] = []
        var rest = bytes[...]
        while let nl = rest.firstIndex(of: 0x0A) {  // only new bytes are scanned
            buffer.append(rest[rest.startIndex..<nl])
            lines.append(buffer)
            buffer = Data()
            rest = rest[(nl + 1)...]
        }
        buffer.append(contentsOf: rest)
        return buffer.count > limit ? nil : lines
    }
}

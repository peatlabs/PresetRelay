// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Limits applied to everything a plugin returns (spec 8, HOSTING.md section 4).
public struct HostCaps: Sendable, Equatable {
    public var requestBytes = 64 * 1024
    public var replyBytes = 16 * 1024 * 1024
    /// One record's approximate encoded size; a larger record is dropped and counted.
    public var recordBytes = 1024 * 1024
    /// All records received in one listing; past it the listing stops, `truncated`.
    public var listingBytes = 64 * 1024 * 1024
    public var idBytes = 512
    public var nameChars = 200
    public var descriptionChars = 2000
    public var tags = 32
    public var tagChars = 64
    public var categoryPaths = 8
    public var categoryDepth = 6
    public var fieldKeys = 32
    public var fieldValues = 32
    public var fieldValueChars = 200
    public var pages = 500
    public var presets = 200_000
    public var stateChars = 8192
    public var packs = 1_000
    public var collections = 5_000
    public var events = 1_000
    /// Entries in short lists such as `uses`, `requires`, `ops` and `fieldDefs`.
    public var listItems = 256
    public var messageChars = 500

    public init() {}
    public static let reference = HostCaps()
}

/// Values used when a plugin gives none (spec 6, HOSTING.md section 3).
public struct HostDefaults: Sendable, Equatable {
    public var timeoutMs = 30_000
    public var retryAfterMs = 60_000
    /// Longest `rate_limited` wait the client sleeps through inside one call; longer waits are returned to the caller.
    public var maxRetryWaitMs = 300_000
    /// Ceiling for a plugin's `retryAfterMs`; a larger value is read as this one.
    public var retryAfterCeilingMs = 600_000
    /// Wall-clock budget for one whole listing, `collections` or `collection` call, waits and restarts included.
    public var listingDeadline: TimeInterval = 600
    /// Wall-clock budget for waiting on one asynchronous load.
    public var loadDeadline: TimeInterval = 120
    public var pageLimit = 500
    public var helloRetryInterval: TimeInterval = 1.5
    public var helloRetryBudget: TimeInterval = 60
    public var listingRestarts = 3
    /// `rate_limited` refusals tolerated inside one listing before it stops.
    public var listingRateLimits = 3
    public var loadPollInterval: TimeInterval = 0.1
    public var loadPollBudget: TimeInterval = 2
    public var loadWindow: TimeInterval = 60
    /// Seconds a helper gets to start a plugin when the plugin states no `startupMs` (HOSTING.md section 1).
    public var startLimit: TimeInterval = 60

    public init() {}
    public static let reference = HostDefaults()
}

/// Start limit and heavy-plugin rules driven by `startupMs` (spec 3.3, HOSTING.md section 1).
public enum Startup {
    /// A plugin whose `startupMs` is over this runs alone.
    public static let heavyMs = 5000

    /// Seconds a helper may take to start the plugin: at least twice `startupMs`, never below the default limit.
    public static func startLimit(startupMs: Int?, defaults: HostDefaults = .reference) -> TimeInterval {
        max(defaults.startLimit, 2 * Double(startupMs ?? 0) / 1000)
    }

    /// True when the plugin takes long enough to start that a host runs it one at a time.
    public static func isHeavy(startupMs: Int?) -> Bool { (startupMs ?? 0) > heavyMs }
}

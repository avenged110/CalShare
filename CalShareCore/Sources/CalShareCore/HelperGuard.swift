// MARK: - HelperGuard.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// What the helper needs to know about its own past runs, kept in a small file, so that launchd's
// immediate restarts always help and never make things worse.

import Foundation

public struct HelperGuard: Codable, Sendable, Equatable, Loggable {
    public static let logTag = "[HelperGuard]"

    /// When runs that didn't end as they should have were noticed.
    var failures: [Date] = []
    /// Whether the last run ended as it should have.
    var endedCleanly = true
    /// When the helper last restarted itself because the server stopped responding.
    var forcedRestart: Date?
    /// Set by such a restart, for the next run to report.
    var wasForced = false

    /// Which build all of this is about: an update may well have fixed it.
    var build: Data?

    /// Failures this close together count as in a row.
    static let window: TimeInterval = 600
    /// Restarts right away for this many; after that, longer and longer waits.
    static let freeRestarts = 3
    static let longestPause: TimeInterval = 300

    public init() {}
    private init(build: Data?) { self.build = build }

    /// Notes the start of a run. Returns how long to wait before starting the server, which is
    /// nothing unless the last few runs all failed, and whether the last was ended for not
    /// responding.
    public mutating func begin(as own: Data? = CodeIdentity.own, at now: Date = Date()) -> (pause: TimeInterval, wasForced: Bool) {
        if build != own { self = HelperGuard(build: own) }
        // A clock that was wrong for a while mustn't leave failures in the future.
        failures.removeAll { now.timeIntervalSince($0) > Self.window || $0 > now }
        if !endedCleanly { failures.append(now) } else { failures.removeAll() }
        endedCleanly = false
        let forced = wasForced
        wasForced = false
        let extra = failures.count - Self.freeRestarts
        return (extra > 0 ? min(Self.longestPause, 15 * pow(2, Double(min(extra, 10) - 1))) : 0, forced)
    }

    public mutating func endCleanly() { endedCleanly = true }

    /// Whether the helper may restart itself for not responding: at most hourly, since when it
    /// didn't help the last time, it's not likely to now.
    public mutating func mayForceRestart(at now: Date = Date()) -> Bool {
        if let last = forcedRestart, last <= now, now.timeIntervalSince(last) < 3_600 { return false }
        forcedRestart = now
        wasForced = true
        return true
    }

    public static func load(from url: URL) -> HelperGuard {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(HelperGuard.self, from: $0) } ?? HelperGuard()
    }

    public func save(to url: URL) {
        do { try JSONEncoder().encode(self).write(to: url, options: .atomic) } catch { log("Couldn't save the history of restarts: \(error)", level: .warning) }
    }

    /// For the debug log, before `begin` changes it.
    public var summary: String {
        "the last run \(endedCleanly ? "ended normally" : "didn't end normally")\(wasForced ? ", because the helper restarted itself" : ""); "
            + "failures within ten minutes: \(failures.count)\(build != nil && build != CodeIdentity.own ? "; a different build ran last" : "")"
    }
}

// MARK: - Snapshot.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// What the Supervisor tells the dashboard: the state of each component, and everything else its
// pages show.

import Foundation

public enum HealthState: String, Sendable, Codable, Comparable {
    /// `notice`: working, with something worth knowing; never a problem.
    case ok, working, off, notice, warning, error

    var rank: Int { switch self { case .ok: 0; case .off: 1; case .notice: 2; case .working: 3; case .warning: 4; case .error: 5 } }
    public static func < (lhs: HealthState, rhs: HealthState) -> Bool { lhs.rank < rhs.rank }
}

public enum FixAction: String, Sendable, Codable {
    case restartServer, useNextFreePort, reissueCertificate, backupNow, restartBonjour, repairDatabase, clearLockouts, checkNetworkAccess
    /// Points devices at the .local name, after the IP address they used went away.
    case useLocalName
    /// Dismisses the notice that the IP address changed.
    case acknowledgeAddressChange
    /// Runs the large-transfer test now.
    case testDelivery
    /// Clears the problems shown on the Sync Reliability card.
    case dismissFaults
    /// Handled by the app, which can ask macOS (and the user) to trust the authority.
    case trustOnThisMac
}

public struct ComponentHealth: Sendable, Codable, Identifiable, Equatable {
    public var id: String
    public var title: String
    public var symbol: String
    public var state: HealthState
    public var summary: String
    public var detail: String?
    public var fix: FixAction?
    public var fixTitle: String?

    public init(id: String, title: String, symbol: String, state: HealthState, summary: String,
                detail: String? = nil, fix: FixAction? = nil, fixTitle: String? = nil) {
        self.id = id; self.title = title; self.symbol = symbol; self.state = state
        self.summary = summary; self.detail = detail; self.fix = fix; self.fixTitle = fixTitle
    }

    /// Every component the Supervisor reports, in its order, as it reads before the first
    /// report: the dashboard lays these out at once and fills them in as reports arrive.
    public static let placeholders: [ComponentHealth] = [
        ("server", "Calendar & Contacts Server", "server.rack"),
        ("setup", "Device Setup & Discovery", "qrcode"),
        ("certificate", "Secure Connection", "lock.shield"),
        ("access", "Network Access", "network.badge.shield.half.filled"),
        ("delivery", "Sync Reliability", "arrow.down.circle.dotted"),
        ("network", "Network Name", "network"),
        ("database", "Database", "cylinder.split.1x2"),
        ("backups", "Backups", "clock.arrow.circlepath"),
        ("accounts", "Accounts & Sign-In", "person.2"),
    ].map { ComponentHealth(id: $0.0, title: $0.1, symbol: $0.2, state: .working, summary: "Starting…") }

    /// A report for one of these components, under the title and symbol it has above.
    static func card(_ id: String, state: HealthState, summary: String, detail: String? = nil,
                     fix: FixAction? = nil, fixTitle: String? = nil) -> ComponentHealth {
        let place = placeholders.first { $0.id == id }
        assert(place != nil, "There's no component “\(id)”")
        return ComponentHealth(id: id, title: place?.title ?? id, symbol: place?.symbol ?? "questionmark", state: state,
                               summary: summary, detail: detail, fix: fix, fixTitle: fixTitle)
    }
}

public struct ActivityEvent: Sendable, Codable, Identifiable, Equatable {
    public enum Level: String, Sendable, Codable { case info, success, warning, error }
    public private(set) var id = UUID()
    public var date: Date
    public var level: Level
    public var message: String

    init(date: Date, level: Level, message: String) { self.date = date; self.level = level; self.message = message }
}

public struct CollectionSummary: Sendable, Codable, Equatable, Identifiable {
    public var id: Int64
    public var kind: CollectionKind
    public var displayName: String
    public var color: String
    public var components: [String]
    public var itemCount: Int
    /// The accounts this is shared with.
    public var shares: [CollectionShare] = []
    /// Set when this belongs to another account that shares it with this one.
    public var membership: ShareMembership?

    public var isRemindersList: Bool { kind == .calendar && components == ["VTODO"] }
}

public struct AccountSummary: Sendable, Codable, Equatable, Identifiable {
    public var id: String { username }
    public var username: String
    public var displayName: String
    public var createdAt: Date
    public var collections: [CollectionSummary]
    /// Other accounts' calendars and reminders lists that this account has access to.
    public var sharedCollections: [CollectionSummary] = []

    /// The name to show for the account.
    public var name: String { displayName.isEmpty ? username : displayName }
}

public struct SupervisorSnapshot: Sendable, Codable, Equatable {
    public var configuration = ServerConfiguration()
    public var health: [ComponentHealth] = []
    public var network = NetworkSnapshot(localHostName: "", computerName: "", addresses: [])
    public var httpsPort: UInt16?
    public var httpPort: UInt16?
    public var deviceHostname = ""
    public var hostnameChoices: [String] = []
    public var authorityFingerprint = ""
    /// The names the authority may vouch for; a remote hostname outside them needs a new one.
    public var authorityPermittedNames: [String] = []
    public var certificateNames: [String] = []
    public var certificateExpiry: Date?
    public var accounts: [AccountSummary] = []
    public var statistics = StoreStatistics()
    public var backups: [BackupRecord] = []
    public var events: [ActivityEvent] = []
    public var requests: [RequestLogEntry] = []
    public var clients: [ClientRecord] = []
    public var lockedOutAddresses: [String] = []
    /// Setup links used so far; a page showing one replaces it when this changes.
    public var enrollmentUses = 0
    /// Whether this Mac's own trust settings accept the server certificate, the way
    /// Calendar and Contacts check it; nil until certificates exist.
    public var trustedOnThisMac: Bool?

    public init() {}

    public var overallState: HealthState { health.map(\.state).max() ?? .working }

    /// Whether a client connected from this Mac itself.
    public func isThisMac(_ client: ClientRecord) -> Bool { network.isLocal(client.remoteAddress) }

    /// Calendar, Reminders, or Contacts on this Mac, as opposed to another Mac.
    public var thisMacClients: [ClientRecord] { clients.filter { $0.platform.hasPrefix("macOS") && isThisMac($0) } }

    /// Calendar, Reminders, or Contacts on any other Mac.
    public var otherMacClients: [ClientRecord] { clients.filter { $0.platform.hasPrefix("macOS") && !isThisMac($0) } }

    /// iPhones and iPads. Only remote addresses count: Reminders on a Mac describes itself
    /// as iOS, which can't always be corrected (see `identifyingMacReminders`), and an
    /// iPhone is never this Mac.
    public var mobileClients: [ClientRecord] {
        clients.filter { ($0.platform.hasPrefix("iOS") || $0.platform.hasPrefix("iPadOS")) && !isThisMac($0) }
    }
}

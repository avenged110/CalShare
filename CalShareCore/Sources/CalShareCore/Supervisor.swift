// MARK: - Supervisor.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Owns every moving part — storage, certificates, both listeners, Bonjour, backups — keeps
// each one healthy, and describes their state for the dashboard.
//
// Self-healing, in one place:
//   • Listeners that fail are restarted with exponential backoff (2 s … 5 min).
//   • A periodic self-probe makes a real HTTPS request to the server; two misses in a row
//     restart it.
//   • The server certificate is reissued when it nears expiry or when the Mac's names or
//     addresses change. Devices trust the authority, so they never notice.
//   • A damaged database is mended by rebuilding its indexes, when that's all it is.
//     Otherwise it's set aside and the newest verified backup restored, along with whatever
//     newer items can still be read from the damaged file (Salvage.swift). It's checked at
//     launch, daily, and whenever a storage error or a bad backup suggests damage.
//   • A database that can't be saved to, or whose file was moved, is reopened; one that
//     can't be read is never taken for one that's empty or damaged.
//   • Settings and the certificate authority are each kept twice; a damaged or missing file
//     is recovered from its copy.
//   • Requests that never finish, a listener that never comes up, and a full disk are
//     noticed by the regular checks, since none of them causes an error by itself.
//   • Accounts missing their default address book get it back.
//   • Problems no component owns — cut-off responses, unexpected errors, stalled requests,
//     a device re-downloading the same listing — are kept for a day and shown on the Sync
//     Reliability card, so the dashboard never reads healthy while devices miss data. A burst
//     of them restarts the server, at most once an hour.
//   • Error-level log messages from anywhere in the app (Logger's observer) become faults
//     too, so an error nobody wired to a card still shows.
//   • A watchdog on its own queue notices when this one stops responding, which would
//     otherwise freeze the dashboard on its last, possibly healthy, report.
//   • A 2 MB test transfer checks every few minutes that the server sends large responses
//     whole; two failures in a row
//     restart the server.

import Foundation
import Network
import Security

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
    public var dataDirectory: URL?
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
    public var serverURL: String { httpsPort.map { "https://\(deviceHostname):\($0)/" } ?? "" }
}

public struct CalSharePaths: Sendable {
    public var base: URL
    public var database: URL { base.appendingPathComponent("calshare.sqlite") }
    /// Where a backup is made ready before it replaces the database.
    var stagedDatabase: URL { base.appendingPathComponent("calshare.sqlite.restoring") }
    public var configuration: URL { base.appendingPathComponent("config.json") }
    /// The devices that have signed in, so they are still known after a relaunch.
    var configurationCopy: URL { ConfigurationStore(url: configuration).copyURL }
    var authorityCopy: URL { base.appendingPathComponent("\(CertificateStore.copyName).json") }
    public var clients: URL { base.appendingPathComponent("clients.json") }
    public var backups: URL { base.appendingPathComponent("Backups", isDirectory: true) }
    public var certificates: URL { base.appendingPathComponent("Certificates", isDirectory: true) }
    public var damaged: URL { base.appendingPathComponent("Damaged", isDirectory: true) }

    public init(base: URL) { self.base = base }

    /// The sandbox container's Application Support folder itself: the container already
    /// belongs to CalShare alone, so a folder of its own would only add a level.
    public static var standard: CalSharePaths {
        CalSharePaths(base: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!)
    }

    /// Whether this process has a container. Without one, `standard` is the folder every
    /// application shares, where nothing here may be created, moved, or deleted; a mistake in
    /// signing is enough for that, so both applications check before touching anything.
    public static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    /// The helper's: a folder of its own, so data handed over by an older version becomes the
    /// helper's in one step (see DataHandover.swift).
    public static var helper: CalSharePaths { CalSharePaths(base: standard.base.appendingPathComponent("Data", isDirectory: true)) }

    /// Everything CalShare keeps in `base`. The folder also holds macOS's own links
    /// (AddressBook, iCloud…), so erasing removes these and nothing else.
    var ownedItems: [URL] {
        [database, URL(fileURLWithPath: database.path + "-wal"), URL(fileURLWithPath: database.path + "-shm"), stagedDatabase,
         configuration, configurationCopy, authorityCopy, clients, backups, certificates, damaged]
    }

    /// Moves the data of earlier versions up out of `base/CalShare/`. Runs before anything
    /// opens a file. Folders present in both places are merged; a file already at the new
    /// location is left alone, and anything left over stays in the old folder.
    func migrateFromLegacyFolder() {
        Self.merge(base.appendingPathComponent("CalShare", isDirectory: true), into: base)
    }

    private static func merge(_ source: URL, into destination: URL) {
        let files = FileManager.default
        guard let items = try? files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent != ".DS_Store" {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            // Resource values rather than fileExists(atPath:isDirectory:) and its ObjCBool
            // pointer; resolving first follows a link the way fileExists does.
            if let existing = try? target.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]) {
                if existing.isDirectory == true { merge(item, into: target) }
            } else {
                try? files.moveItem(at: item, to: target)
            }
        }
        let remaining = (try? files.contentsOfDirectory(atPath: source.path))?.filter { $0 != ".DS_Store" } ?? []
        if remaining.isEmpty { try? files.removeItem(at: source) }
    }
}

public enum AccountError: Error, CustomStringConvertible {
    case weakPassword
    case unusablePassword
    case store(StoreError)
    case notReady

    public var description: String {
        switch self {
        case .weakPassword: "Use a password of at least 8 characters."
        case .unusablePassword: "The password contains a line break or another character that can't be typed on a device, or is longer than 256 characters."
        case .store(let error): error.description
        case .notReady: "The server is still starting. Try again in a moment."
        }
    }
}

/// A restore or deletion refused because the backup taken first failed.
public struct SafetyBackupError: Error, CustomStringConvertible {
    /// What would have happened: "restored", "deleted".
    public var undone: String
    public var reason: String

    public var description: String { "The current data couldn't be backed up first, so nothing was \(undone). (\(reason))" }
}

/// Why a port change was refused. The ports in use are left as they were.
public enum PortChangeError: Error, CustomStringConvertible {
    case reserved(UInt16)
    case same(UInt16)
    case inUse(UInt16)

    public var description: String {
        switch self {
        case .reserved(let port): "Port \(port) is reserved by macOS. Choose a port from 1024 to 65535."
        case .same(let port): "The secure port and the setup port can't both be \(port)."
        case .inUse(let port): "Port \(port) is already in use by another application."
        }
    }
}

public final class Supervisor: @unchecked Sendable, Loggable {
    public static let logTag = "[Supervisor]"

    public struct Options: Sendable {
        public var advertiseBonjour = true
        public var watchNetwork = true
        public var maintenanceInterval: TimeInterval = 300
        public var manageProcessActivity = true
        /// How long the Supervisor may go without responding before the watchdog reports
        /// it. Its longest legitimate work (a backup, a restore, a new certificate) takes
        /// seconds.
        public var stallThreshold: TimeInterval = 60
        /// How long the authority must look about to expire before it's replaced; see `ensureCertificates`.
        var clockGrace: TimeInterval = 3_600
        /// The room left on the disk that holds a folder; nil if it can't be told.
        var freeSpace: @Sendable (URL) -> Int64? = Supervisor.freeSpace
        /// How long a request may take before it's reported as stuck.
        var overdueThreshold: TimeInterval = 60
        public init() {}
    }

    public let paths: CalSharePaths
    public let options: Options
    private let queue = DispatchQueue(label: "CalShare.Supervisor")
    /// Self-probes wait on network round trips; they run here so `queue`, which every
    /// dashboard call goes through, is never held up by one.
    private let probeQueue = DispatchQueue(label: "CalShare.Supervisor.Probe")
    private var probeInFlight = false
    private var probeWaiters: [@Sendable () -> Void] = []
    private var trustCheck: (date: Date, trusted: Bool)?
    /// For the debug log.
    private var lastTrust: Bool?
    /// When each device was last written to `paths.clients`.
    private var savedClients: [String: Date] = [:]

    // Everything below is touched only on `queue`, except where a Locked box says otherwise.
    private var configuration = ServerConfiguration()
    private let configurationStore: ConfigurationStore
    private(set) public var store: Store?
    private var authenticator: Authenticator?
    private(set) public var davHandler: DAVHandler?
    private var enrollment: EnrollmentHandler!
    private var httpsServer: HTTPServer?
    private var httpServer: HTTPServer?
    private let bonjour = BonjourAdvertiser()
    private var watcher: NetworkWatcher?
    private var maintenanceTimer: DispatchSourceTimer?
    private var accessTimer: DispatchSourceTimer?
    private var authority: CertificateMaterial?
    private var serverCertificate: CertificateMaterial?
    private let certificateStore: CertificateStore
    private let backups: BackupManager
    private var network = NetworkEnvironment.snapshot()
    private var restartAttempts: [String: Int] = [:]
    private var probeFailures = 0
    /// Problems noticed while serving; see Faults.swift.
    private var faults = FaultLedger()
    private var repeats = RepeatDetector()
    /// The last large-transfer test: when, over which address, and why it failed, if it did.
    private var deliveryTest: (date: Date, host: String, failure: String?)?
    private var deliveryFailures = 0
    private var deliveryInFlight = false
    private var deliveryWaiters: [@Sendable () -> Void] = []
    /// Set at launch and on network changes, so a test follows the next reachability check.
    private var deliveryTestDue = true
    /// When the server was last restarted because of faults; restarts are at most hourly.
    private var lastFaultRestart: Date?
    /// Admits the large-transfer test, and nothing else, to its endpoint.
    private let deliveryToken = UUID().uuidString
    /// When each fault message was last noted, so one repeating in a loop is noted once a minute.
    private var faultSeen: [String: Date] = [:]
    /// The watchdog's view of `queue`; touched only under its lock.
    private struct WatchdogState { var pingSent: UInt64?; var stalledSince: Date?; var timer: DispatchSourceTimer? }
    private let watchdog = Locked(WatchdogState())
    private let watchdogQueue = DispatchQueue(label: "CalShare.Supervisor.Watchdog")
    /// Whether the server answered on this Mac's network address, the way a device reaches
    /// it; nil until checked or while there is no network address.
    private var networkAccessible: Bool?
    private var databaseHealth: (HealthState, String, String?) = (.working, "Opening…", nil)
    private var certificateHealth: (HealthState, String, String?) = (.working, "Preparing…", nil)
    /// The IP address change shown on the Network Name card while devices use the .local
    /// name, until dismissed.
    private var addressChange: (from: String, to: String)?
    private var lastBackupAttempt: Date?
    private var lastBackupError: String?
    private var lastStorageCheck: Date?
    private var lastFullCheck: Date?
    private var diskIsLow = false
    /// For the debug log.
    private var freeSpace: Int64?
    private var requestCounts = (all: 0, failed: 0)
    /// Settings that couldn't be written; maintenance tries again.
    private var settingsUnsaved = false
    /// When the authority first looked about to expire, on a clock that only moves forward.
    private var authorityExpiring: UInt64?
    private var lastRevalidation: UInt64?
    private var setupProbeFailures = 0
    /// Since when each listener has been starting.
    private var startingSince: [String: Date] = [:]
    private var reportedOverdue: Set<Date> = []
    /// The last message for each recurring problem, so one retried every few minutes is
    /// written to the Activity log once rather than filling it.
    private var reported: [String: String] = [:]
    private var running = false
    private var startedAt: UInt64?
    private var activity: (any NSObjectProtocol)?

    private let dirty = Locked(false)
    private let eventLog = Locked<[ActivityEvent]>([])
    private let requestLog = Locked<[RequestLogEntry]>([])
    private let snapshotCache = Locked<SupervisorSnapshot?>(nil)
    private let notifyPending = Locked(false)
    /// Called (on a background queue, coalesced) whenever anything the dashboard shows changes.
    public let onUpdate = Locked<(@Sendable () -> Void)?>(nil)
    /// Called on the watchdog's queue when the Supervisor stops responding (with when it
    /// stopped) and when it responds again (nil). Nothing that waits on the Supervisor may
    /// run here: it is the one report that has to get out while the Supervisor is stuck.
    public let onStall = Locked<(@Sendable (Date?) -> Void)?>(nil)
    /// When the Supervisor stopped responding, while it hasn't; never waits on it.
    public var stalledSince: Date? { watchdog.current.stalledSince }

    public init(paths: CalSharePaths = .standard, options: Options = Options()) {
        self.paths = paths
        self.options = options
        paths.migrateFromLegacyFolder()
        configurationStore = ConfigurationStore(url: paths.configuration)
        certificateStore = CertificateStore(directory: paths.certificates, copyDirectory: paths.base)
        backups = BackupManager(directory: paths.backups)
        enrollment = EnrollmentHandler(
            profileProvider: { [weak self] username in self?.profileData(for: username, password: nil) },
            authorityProvider: { [weak self] in self?.queue.sync { self?.authority?.certificateDER } },
            secureEndpoint: { [weak self] in
                guard let self else { return (8443, "localhost") }
                return self.queue.sync { (self.activeHTTPSPort ?? self.configuration.httpsPort, self.deviceHostname) }
            })
        enrollment.onEnrollment.withLock { handler in
            handler = { [weak self] username, address in self?.record(.info, "A device at \(address) downloaded the setup profile for “\(username)”.") }
        }
    }

    // MARK: Events

    public func record(_ level: ActivityEvent.Level, _ message: String) {
        eventLog.withLock { events in
            events.insert(ActivityEvent(date: Date(), level: level, message: message), at: 0)
            if events.count > 300 { events.removeLast(events.count - 300) }
        }
        log(message, level: level == .error ? .error : level == .warning ? .warning : .info)
        changed()
    }

    private func recordOnce(_ key: String, _ level: ActivityEvent.Level, _ message: String) {
        guard reported[key] != message else { return }
        reported[key] = message
        record(level, message)
    }

    /// Coalesces bursts of changes into one update notification.
    private func changed() {
        let shouldSchedule = notifyPending.withLock { pending -> Bool in
            if pending { return false }
            pending = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.notifyPending.withLock { $0 = false }
            self.onUpdate.current?()
        }
    }

    // MARK: Lifecycle

    public func start() {
        startWatchdog()
        queue.async { [self] in
            guard !running else { return }
            running = true
            startedAt = DispatchTime.now().uptimeNanoseconds
            Self.raiseFileLimit()
            Self.current.withLock { $0 = self }
            try? FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let (loaded, recovery) = configurationStore.load()
            configuration = loaded
            if let recovery { record(.warning, recovery) }
            log("Settings: \(configuration.summary())")
            network = NetworkEnvironment.snapshot()
            log("Network: \(network.summary)")
            migrateAutomaticIdentity()
            trackLANAddress()
            // Closing the database removes its log, so one still here means CalShare didn't
            // quit normally, and may have changes that no backup has.
            let unfinished = ((try? FileManager.default.attributesOfItem(atPath: paths.database.path + "-wal"))?[.size] as? Int ?? 0) > 0
            openStore()
            if unfinished {
                record(.info, "CalShare Helper didn't quit normally last time (it crashed, was force quit, or the Mac lost power). \(databaseHealth.0 == .ok ? "Its data is intact." : "")")
            }
            if unfinished || !isLatestBackupCurrent { dirty.withLock { $0 = true } }
            updateDiskSpace()
            ensureCertificates()
            startServers()
            advertise()
            updateProcessActivity()
            if options.watchNetwork {
                watcher = NetworkWatcher { [weak self] in
                    guard let self else { return }
                    self.queue.async { self.networkChanged() }
                }
                watcher?.start()
            }
            scheduleMaintenance()
            log("Started. \(status)")
            scheduleNetworkAccessCheck()
            if options.watchNetwork { scheduleNetworkAccessTimer() }
            record(.info, "CalShare Helper started.")
        }
    }

    public func stop() { stop(backingUp: true) }

    private func stop(backingUp: Bool) {
        let stalled = stalledSince != nil
        // Before the queue, which a final backup can hold for a while: that's a stop, not a stall.
        stopWatchdog()
        log("Stopping\(stalled ? ", though it isn't responding" : "")")
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            defer { done.signal() }
            guard running else { return }
            log(status)
            running = false
            Self.current.withLock { if $0 === self { $0 = nil } }
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
            accessTimer?.cancel()
            accessTimer = nil
            watcher?.stop()
            watcher = nil
            bonjour.stop()
            httpsServer?.stop()
            httpServer?.stop()
            httpsServer = nil
            httpServer = nil
            saveClients()
            if backingUp, dirty.current, let store {
                do { try backups.create(from: store, kind: "auto") } catch { log("The backup before stopping failed: \(error)", level: .warning) }
            }
            store?.checkpoint()
            store?.close()
            store = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
        }
        // A Supervisor that's stuck would keep CalShare from quitting, which is the way out of
        // that. Every change is already on disk, so nothing is lost by not waiting.
        let finished = if stalled { done.wait(timeout: .now() + 5) == .success } else { { done.wait(); return true }() }
        log(finished ? "Stopped" : "Stopped waiting for it")
    }

    #if DEBUG
    /// Stops everything without a final backup and deletes all of CalShare's data: the
    /// database, backups, certificates, and settings. The supervisor stays stopped; the app
    /// quits afterward. For "Reset for Testing", which exists only in debug builds.
    public func eraseAllData() throws {
        stop(backingUp: false)
        enrollment.tokens.withLock { $0.removeAll() }
        for item in paths.ownedItems where FileManager.default.fileExists(atPath: item.path) {
            try FileManager.default.removeItem(at: item)
        }
        log("Erased all data", level: .warning)
    }
    #endif

    /// Runs `body` on the supervisor queue and waits; for the app's settings actions.
    private func sync<R>(_ body: () throws -> R) rethrows -> R { try queue.sync(execute: body) }

    // MARK: Storage

    private func openStore() {
        databaseHealth = (.working, "Opening…", nil)
        let isNew = !FileManager.default.fileExists(atPath: paths.database.path)
        log("Opening the database (\(isNew ? "there is none yet" : databaseSizes))")
        // Never an empty database in place of a missing one while a backup has the data:
        // every device would sync to it and delete its own copy.
        if isNew, mayHaveBackup {
            recoverDatabase(reason: "its file was missing")
            return
        }
        do {
            let store = try Store(url: paths.database)
            do {
                if try !store.quickCheck() {
                    guard store.rebuildIndexes() else { throw SQLiteError(code: 11, message: "The integrity check failed") }
                    noteRebuilt()
                }
                // Devices may still hold tokens from a database that used to be here.
                if isNew { try store.renewSyncEpoch() }
            } catch {
                store.close()
                throw error
            }
            install(store)
            databaseHealth = (.ok, "Healthy", nil)
            reported["database"] = nil
            log("Database open: \(store.statistics()), generation “\(store.syncEpoch)”")
            checkSaving()
        } catch let error as SQLiteError where error.isCorruption {
            recoverDatabase(reason: error.description)
        } catch {
            databaseHealth = (.error, "Could not open the database", "\(error)")
            recordOnce("database", .error, "The database could not be opened: \(error). CalShare will retry.")
        }
    }

    /// For the debug log.
    private var databaseSizes: String {
        ["", "-wal"].map { suffix in
            let size = (try? FileManager.default.attributesOfItem(atPath: paths.database.path + suffix))?[.size] as? Int64
            return (suffix.isEmpty ? "" : "log ") + (size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "none")
        }.joined(separator: ", ")
    }

    private func noteRebuilt() {
        dirty.withLock { $0 = true }
        record(.success, "Part of the database was damaged and has been rebuilt; nothing was lost. Each device syncs again in full.")
    }

    /// Makes sure changes can be saved, after opening the database or an error. Devices can
    /// still read from one that can't be saved to, so it stays in use either way.
    @discardableResult
    private func checkSaving() -> Bool {
        guard let store else { return false }
        do {
            do { try store.checkWritable() } catch let error as SQLiteError where error.isReadOnly {
                // Usually permissions, as after being copied back from another disk. They
                // count when the file is opened, so it's opened again.
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.base.path)
                for suffix in ["", "-wal", "-shm"] { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.database.path + suffix) }
                let again = try Store(url: paths.database)
                do { try again.checkWritable() } catch { again.close(); throw error }
                store.close()
                install(again)
                record(.success, "The database was read-only; it can be saved to again.")
            }
            return true
        } catch {
            let full = (error as? SQLiteError)?.isDiskFull == true
            databaseHealth = (.error, full ? Self.diskFull : Self.databaseReadOnly,
                              full ? "Changes from devices can't be saved until there's room on this Mac's disk. Free up some space."
                                   : "Changes from devices can't be saved: \(error). CalShare will retry.")
            recordOnce("database", .error, full ? "The disk is full, so changes can't be saved." : "Changes can't be saved to the database: \(error). CalShare will retry.")
            return false
        }
    }

    /// Whether the newest backup has everything the database does. After a quit whose last
    /// backup failed, nothing else would tell.
    private var isLatestBackupCurrent: Bool {
        guard let store, let latest = backups.latest, let copy = try? SQLiteConnection(url: latest.url, readOnly: true) else { return true }
        defer { copy.close() }
        guard let there = Store.contentsMark(copy), let here = Store.contentsMark(store.db) else { return true }
        return there == here
    }

    private func install(_ store: Store) {
        self.store = store
        store.onChange.withLock { handler in
            handler = { [weak self] in self?.dirty.withLock { $0 = true }; self?.changed() }
        }
        let authenticator = Authenticator(store: store)
        authenticator.onLockout.withLock { handler in handler = { [weak self] message in self?.record(.warning, message) } }
        self.authenticator = authenticator
        let handler = DAVHandler(store: store, authenticator: authenticator)
        // Devices seen before a relaunch (or by the handler this one replaces) are still known.
        let known = davHandler?.clients.current ?? loadClients()
        handler.clients.withLock { $0 = known }
        handler.onUnreadableResource.withLock { callback in
            callback = { [weak self] message in
                guard let self else { return }
                self.queue.async { self.fault(.unreadableData, message) }
            }
        }
        handler.onRequest.withLock { callback in
            callback = { [weak self] entry in
                guard let self else { return }
                self.requestLog.withLock { log in
                    log.insert(entry, at: 0)
                    if log.count > 200 { log.removeLast(log.count - 200) }
                }
                self.queue.async { self.requestFinished(entry) }
                self.changed()
            }
        }
        davHandler = handler
        // Self-heal: every account keeps at least one address book.
        for user in (try? store.users()) ?? [] where ((try? store.collections(ownerID: user.id, kind: .addressBook)) ?? []).isEmpty {
            _ = try? store.createCollection(ownerID: user.id, kind: .addressBook, uri: "contacts", displayName: "Contacts")
            record(.warning, "Recreated the missing address book for “\(user.username)”.")
        }
    }

    /// Sets the damaged database aside and restores the newest backup that verifies.
    ///
    /// The replacement is made ready first, and if it can't be, or the damaged file can't be
    /// set aside, nothing is replaced and maintenance tries again: an empty database is only
    /// for when there is no usable backup, because devices sync to whatever is here.
    private func recoverDatabase(reason: String) {
        log("Recovering the database: \(reason)", level: .warning)
        store?.close()
        store = nil
        var restored: BackupRecord?
        var failure: (any Error)?
        var salvaged = 0
        do {
            for candidate in try backups.records() {
                let verdict = BackupManager.verdict(on: candidate.url)
                log("Backup \(candidate.url.lastPathComponent) is \(verdict)")
                switch verdict {
                case .damaged: continue
                // Not the same as having none: it may be readable again in a moment.
                case .unreadable: failure = failure ?? SQLiteError(code: 10, message: "\(candidate.url.lastPathComponent) can't be read"); continue
                case .good: break
                }
                do {
                    salvaged = try stage(candidate, salvaging: true)
                    restored = candidate
                    break
                } catch {
                    failure = error
                }
            }
        } catch {
            failure = error
        }
        if restored == nil, let failure {
            databaseHealth = (.error, "Couldn't restore a backup", "The database can't be used (\(reason)), and restoring a backup failed: \(failure). CalShare will retry.")
            recordOnce("database", .error, "The database can't be used (\(reason)), and restoring a backup failed: \(failure). CalShare will retry.")
            return
        }
        var fromDamaged = (accounts: 0, items: 0)
        do {
            let folder = try setDatabaseAside()
            if let folder {
                record(.error, "The database was damaged (\(reason)). It was moved aside to Damaged/\(folder).")
            } else {
                record(.error, "The database couldn't be used: \(reason).")
            }
            if restored != nil { try FileManager.default.moveItem(at: paths.stagedDatabase, to: paths.database) }
            let store = try Store(url: paths.database)
            // A fresh database reuses collection IDs and counters too.
            if restored == nil {
                if let folder { fromDamaged = Salvage.everything(in: paths.damaged.appendingPathComponent("\(folder)/\(paths.database.lastPathComponent)"), into: store) }
                try store.renewSyncEpoch()
            }
            install(store)
            reported["database"] = nil
            dirty.withLock { $0 = $0 || salvaged > 0 || fromDamaged.accounts > 0 }
        } catch {
            databaseHealth = (.error, "Could not replace the database", "\(error)")
            recordOnce("database", .error, "The database could not be replaced: \(error). CalShare will retry.")
            return
        }
        if let restored {
            let when = DateFormatter.localizedString(from: restored.date, dateStyle: .medium, timeStyle: .short)
            let newer = salvaged == 0 ? "" : " \(salvaged) newer item\(salvaged == 1 ? " was" : "s were") recovered from the damaged file."
            databaseHealth = (.warning, "Restored from backup", "Recovered automatically from the backup taken \(when).\(newer) Each device syncs again in full to match it.")
            record(.success, "Restored the database from the backup taken \(when).\(newer)")
        } else if fromDamaged.accounts > 0 {
            let found = "\(fromDamaged.accounts) account\(fromDamaged.accounts == 1 ? "" : "s") and \(fromDamaged.items) item\(fromDamaged.items == 1 ? "" : "s")"
            databaseHealth = (.warning, Self.databaseSalvaged, "No usable backup was found, so \(found) were recovered from the damaged file. Some may be missing; check your calendars and contacts.")
            record(.warning, "No usable backup was found; recovered \(found) from the damaged file.")
        } else {
            databaseHealth = (.error, Self.databaseEmptied, "No usable backup was found. Before you create an account with the old name, copy what you want to keep on a device out of its CalShare account: once it syncs, the device matches the server and removes its own copies.")
            record(.error, "No usable backup was found; started a new, empty database.")
        }
    }

    /// Copies a backup next to the database and gives it a new token generation, so that
    /// moving it into place is all that's left: every device must sync afresh against it.
    /// With `salvaging`, it also gets the newer items the database being replaced still has;
    /// returns how many.
    @discardableResult
    private func stage(_ record: BackupRecord, salvaging: Bool = false) throws -> Int {
        var salvaged = 0
        let staged = paths.stagedDatabase
        func discard() {
            try? FileManager.default.removeItem(at: staged)
            BackupManager.removeSidecars(of: staged)
        }
        discard()
        do {
            try FileManager.default.copyItem(at: record.url, to: staged)
            let store = try Store(url: staged)
            defer { store.close() }
            if salvaging, FileManager.default.fileExists(atPath: paths.database.path) {
                salvaged = Salvage.newerItems(in: paths.database, than: record.date, into: store)
            }
            try store.renewSyncEpoch()
            // Everything has to be in the one file that gets moved.
            try store.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        } catch {
            discard()
            throw error
        }
        BackupManager.removeSidecars(of: staged)
        return salvaged
    }

    /// Moves the database's files to a folder of their own in Damaged, and returns the
    /// folder's name; nil when there was no database.
    private func setDatabaseAside() throws -> String? {
        let files = FileManager.default
        let sources = ["", "-wal", "-shm"].map { URL(fileURLWithPath: paths.database.path + $0) }.filter { files.fileExists(atPath: $0.path) }
        guard !sources.isEmpty else { return nil }
        var stamp = Int(Date().timeIntervalSince1970)
        while files.fileExists(atPath: paths.damaged.appendingPathComponent("\(stamp)").path) { stamp += 1 }
        let name = "\(stamp)"
        let folder = paths.damaged.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for source in sources { try files.moveItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent)) }
        return name
    }

    private static let databaseUnchecked = "Couldn't be checked"
    public static let databaseReadOnly = "Changes can't be saved"
    /// The Database card's summaries that need words of their own in a notification.
    public static let diskFull = "The disk is full"
    public static let diskAlmostFull = "Disk almost full"
    public static let databaseEmptied = "Started with an empty database"
    public static let databaseSalvaged = "Recovered without a backup"

    /// The database failed in use, but nothing says its file is damaged. An error, so that
    /// the card offers Check & Repair.
    private func databaseCheckFailed(_ error: any Error) {
        databaseHealth = (.error, Self.databaseUnchecked, "\(error)")
    }

    /// Whether there is, or may be, a backup: one that can't be read right now counts.
    private var mayHaveBackup: Bool {
        guard let records = try? backups.records() else { return true }
        return records.contains { BackupManager.verdict(on: $0.url) != .damaged }
    }

    /// Whether there is a backup to go back to.
    private var hasUsableBackup: Bool { backups.list().contains { BackupManager.verify($0.url) } }

    /// Check & Repair on the Database card.
    private func repairDatabase() {
        do {
            if let store, store.isInPlace, try store.integrityCheck() || rebuilt(store) {
                // Also clears what the card said about an earlier recovery.
                databaseHealth = (.ok, "Healthy", nil)
                updateDiskSpace()
                guard checkSaving() else { return }
                record(.success, "The database checked out fine; no repair was needed.")
                return
            }
        } catch {
            // Opening it afresh clears most errors that aren't damage.
            reopenDatabase()
            if store != nil { return }
        }
        if store?.isInPlace == false { reopenDatabase(); return }
        httpsServer?.stop()
        httpsServer = nil
        if store == nil {
            openStore()
            // It still can't be opened, and trying again hasn't helped: go back to a backup.
            if store == nil, hasUsableBackup { recoverDatabase(reason: "repair requested") }
        } else {
            recoverDatabase(reason: "repair requested")
        }
        startServers()
    }

    private func rebuilt(_ store: Store) -> Bool {
        guard store.rebuildIndexes() else { return false }
        noteRebuilt()
        return true
    }

    /// Whether `date` was less than `seconds` ago. One in the future, from before the clock was put
    /// right, isn't: it would hold off whatever this guards until the clock caught up.
    private static func isWithin(_ seconds: TimeInterval, _ date: Date?) -> Bool {
        date.map { (0..<seconds).contains(Date().timeIntervalSince($0)) } ?? false
    }

    /// Closes the database and opens it again, recovering it if need be. The server is
    /// replaced along with it, because its handler belongs to the one that was closed.
    private func reopenDatabase() {
        httpsServer?.stop()
        httpsServer = nil
        store?.close()
        store = nil
        openStore()
        startServers()
    }

    /// Finds out what a storage error meant, and mends what it can. A device's retries can
    /// bring many at once, so they share a check; maintenance follows up on what's left.
    private func storageErrorObserved() {
        if Self.isWithin(15, lastStorageCheck) { return }
        checkStorage(reason: "integrity check failed while serving", trigger: "a storage error while serving")
    }

    /// `reason` is what a failed check is put down to; `trigger`, for the log, is why it runs at all.
    private func checkStorage(reason: String, trigger: String? = nil, thoroughly: Bool = false) {
        guard let store, running else { return }
        lastStorageCheck = Date()
        log("Checking the database\(thoroughly ? " thoroughly" : ""): \(trigger ?? reason)")
        // Deleted, moved, or replaced: whatever is there now, or a backup, takes over.
        guard store.isInPlace else {
            recordOnce("moved", .warning, "The database file was moved or replaced while in use; opening it again.")
            reopenDatabase()
            reported["moved"] = nil
            return
        }
        do {
            guard try thoroughly ? store.integrityCheck() : store.quickCheck() else {
                if rebuilt(store) { return }
                httpsServer?.stop()
                httpsServer = nil
                recoverDatabase(reason: reason)
                startServers()
                return
            }
        } catch {
            databaseCheckFailed(error)
            log("Couldn't check the database after a storage error: \(error)", level: .warning)
            // Once at a time: it closes every connection. Maintenance keeps trying.
            reopenDatabase()
            return
        }
        guard checkSaving() else { return }
        if [Self.databaseUnchecked, Self.databaseReadOnly, Self.diskFull].contains(databaseHealth.1) {
            databaseHealth = (.ok, "Healthy", nil)
            reported["database"] = nil
            record(.success, "The database is working again.")
        }
    }

    /// The database's part of a maintenance pass: what no error would bring up by itself.
    private func maintainDatabase() {
        updateDiskSpace()
        guard let store else {
            openStore()
            // A listener left from before the store closed (a restore or recovery that
            // couldn't reopen it) still serves the closed store's handler; replace it.
            if self.store != nil { httpsServer?.stop(); httpsServer = nil }
            return
        }
        let daily = lastFullCheck.map { Date().timeIntervalSince($0) > 86_400 || $0 > Date() } ?? true
        let unreadable = (try? store.users()) == nil
        guard daily || unreadable || !store.isInPlace || databaseHealth.0 == .error else { return }
        if daily { lastFullCheck = Date() }
        let trigger = unreadable ? "it couldn't be read" : !store.isInPlace ? "its file was replaced" : daily ? "daily check" : "it had a problem"
        checkStorage(reason: "integrity check failed", trigger: trigger, thoroughly: daily)
    }

    /// Warns before the disk fills up, while there's still time to do something about it.
    private func updateDiskSpace() {
        let size = (try? FileManager.default.attributesOfItem(atPath: paths.database.path))?[.size] as? Int64 ?? 0
        guard let free = options.freeSpace(paths.base) else { return }
        let low = free < max(200_000_000, size * 3)
        freeSpace = free
        if low, !diskIsLow { record(.warning, "This Mac's disk is almost full. Once it is, changes and backups can't be saved.") }
        diskIsLow = low
    }

    static func freeSpace(at folder: URL) -> Int64? {
        // The first counts what macOS would clear out to make room; not every disk has it.
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
        return values == nil ? nil : free
    }

    /// macOS gives an app 256 open files, connections included; a busy moment could use them
    /// up, and then the database, backups, and new connections would all fail together.
    private static func raiseFileLimit() {
        var limit = rlimit()
        guard unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4_096 else { return }
        limit.rlim_cur = min(4_096, limit.rlim_max)
        _ = unsafe setrlimit(RLIMIT_NOFILE, &limit)
    }

    // MARK: Certificates

    private var desiredNames: [String] {
        var names: [String] = []
        if !network.bonjourHostName.isEmpty { names.append(network.bonjourHostName.lowercased()) }
        names += configuration.customHostnames.map { $0.lowercased() }
        names.append("localhost")
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private var desiredAddresses: [String] {
        var seen = Set<String>()
        // Only addresses the authority may vouch for: one outside its constraints would make
        // devices reject the whole certificate.
        return (network.usableAddresses.map(\.address) + ["127.0.0.1", "::1"])
            .filter { NameConstraints.permits(address: $0) && seen.insert($0).inserted }
    }

    private func ensureCertificates(force: Bool = false) {
        do {
            var authorityIsNew = false
            if authority == nil {
                do { authority = try certificateStore.load("authority") } catch let error as CertificateStore.DamagedFile {
                    // Kept, in case it can be put right by hand. A file that merely can't be
                    // read is left alone, and maintenance tries again.
                    try certificateStore.setAside("authority")
                    record(.error, "The certificate authority couldn't be used, so it was set aside: \(error)")
                } catch {
                    authority = certificateStore.recoverAuthority()
                    guard authority != nil else { throw error }
                }
                if authority == nil, let copy = certificateStore.recoverAuthority() {
                    authority = copy
                    record(.success, "Recovered the certificate authority from its copy. Devices keep syncing as they were.")
                }
                if let authority { try? certificateStore.keepCopy(of: authority) }
            }
            var authorityReason: String?
            if let current = authority {
                let now = DispatchTime.now().uptimeNanoseconds
                let expiring = current.notAfter < Date().addingTimeInterval(30 * 86_400)
                authorityExpiring = expiring ? authorityExpiring ?? now : nil
                // Replacing it means setting up every device again, so not on the word of a
                // clock that may be wrong: after a drained battery it can be years off until
                // the Mac is online. There are 30 days to spare.
                if let since = authorityExpiring, Double(now &- since) / 1e9 >= options.clockGrace { authorityReason = "the old one expires soon" }
                // Made before authorities were limited to this Mac's own names.
                else if current.names.isEmpty { authorityReason = "the old one wasn't limited to this Mac's names" }
                else if !desiredNames.allSatisfy({ NameConstraints.permits(name: $0, within: current.names) }) {
                    authorityReason = "a remote hostname was added that the old one doesn't cover"
                }
            }
            if authority == nil || authorityReason != nil {
                let name = "CalShare Local Authority (\(network.computerName.isEmpty ? "Mac" : network.computerName))"
                let created = try CertificateBuilder.makeAuthority(
                    commonName: name, permittedNames: NameConstraints.names(customHostnames: configuration.customHostnames))
                // Saved before it's used: one lost at the next launch would leave every
                // device set up with it unable to connect.
                try certificateStore.save(created, as: "authority")
                authority = created
                try Data(name.utf8).write(to: paths.certificates.appendingPathComponent("authority-name.txt"), options: .atomic)
                authorityIsNew = true
                serverCertificate = nil
                record(.info, "Created a new certificate authority for this Mac\(authorityReason.map { ", because \($0)" } ?? "").")
            }
            guard let authority else { return }
            // From the certificate itself; the file is only a copy, and could be out of step.
            let authorityName = authority.commonName ?? (try? String(contentsOf: paths.certificates.appendingPathComponent("authority-name.txt"), encoding: .utf8))
                ?? "CalShare Local Authority"
            if serverCertificate == nil, !authorityIsNew { serverCertificate = try? certificateStore.load("server") }
            let names = desiredNames
            let addresses = desiredAddresses
            var reason: String?
            if force { reason = "requested" }
            else if let current = serverCertificate {
                if current.notAfter < Date().addingTimeInterval(30 * 86_400) { reason = "it expires soon" }
                else if Set(current.names) != Set(names) { reason = "this Mac's names changed" }
                // Only IPv4 addresses are ever given to devices. IPv6 addresses (temporary ones
                // especially) rotate on their own, and reissuing for them restarts the server
                // and drops every device's connection for nothing.
                else if !Set(addresses.filter { !$0.contains(":") }).isSubset(of: Set(current.addresses)) {
                    reason = "this Mac's network addresses changed"
                }
                else if !CertificateBuilder.evaluate(current, authority: authority, hostname: names.first ?? "localhost") {
                    // At most hourly: if a new one doesn't validate either, the clock is wrong,
                    // and each new one drops every connection.
                    let now = DispatchTime.now().uptimeNanoseconds
                    if lastRevalidation.map({ Double(now &- $0) / 1e9 > 3_600 }) ?? true {
                        lastRevalidation = now
                        reason = "it no longer validates"
                    }
                }
            } else {
                reason = "none existed"
            }
            if let reason {
                let issued = try CertificateBuilder.makeServerCertificate(names: names, addresses: addresses, authority: authority,
                                                                         authorityName: authorityName)
                // Unsaved (on a full disk, say), it still works until CalShare quits, and
                // the next launch makes another. Devices trust the authority, not this.
                do { try certificateStore.save(issued, as: "server") } catch { log("Couldn't save the server certificate: \(error)", level: .warning) }
                serverCertificate = issued
                // This Mac's trust was checked against the old certificate (and maybe the old
                // authority), so the dashboard mustn't keep showing that answer.
                trustCheck = nil
                if httpsServer != nil {
                    httpsServer?.stop()
                    httpsServer = nil
                    startServers()
                }
                log("Server certificate for \((names + addresses).joined(separator: ", ")), valid until \(issued.notAfter.formatted(.iso8601))")
                record(.info, "Issued a new server certificate because \(reason).")
            }
            certificateHealth = (.ok, "Valid until \(DateFormatter.localizedString(from: serverCertificate!.notAfter, dateStyle: .medium, timeStyle: .none))",
                                 "Covers \((serverCertificate!.names + serverCertificate!.addresses).joined(separator: ", ")). Renewed automatically.")
            reported["certificate"] = nil
            if !CertificateBuilder.evaluate(serverCertificate!, authority: authority, hostname: names.first ?? "localhost") {
                certificateHealth = (.error, "The certificate isn't valid right now",
                                     "This Mac's date and time are probably wrong. Set them automatically in System Settings › General › Date & Time.")
            }
            if authorityIsNew, (try? store?.users().isEmpty) == false {
                record(.warning, "Devices set up earlier must be set up again, because the certificate authority was replaced: other Macs run the new Terminal command, then every other device installs a fresh setup profile. This Mac only has to trust the new certificate.")
            }
        } catch {
            certificateHealth = (.error, "Could not create certificates", "\(error)")
            recordOnce("certificate", .error, "Certificate creation failed: \(error)")
        }
    }

    // MARK: Servers

    private var activeHTTPSPort: UInt16? {
        if case .ready(let port) = httpsServer?.state.current { return port }
        return nil
    }

    private var activeHTTPPort: UInt16? {
        if case .ready(let port) = httpServer?.state.current { return port }
        return nil
    }

    private func startServers() {
        guard running else { return }
        let identity = serverCertificate.flatMap { CertificateBuilder.identity(for: $0) }
        if httpsServer == nil, davHandler == nil || identity == nil {
            log("The server can't start yet: \(davHandler == nil ? "there's no database" : serverCertificate == nil ? "there's no certificate" : "macOS can't use the certificate's key")", level: .warning)
        }
        if httpsServer == nil, let davHandler, let identity {
            let chain = authority.flatMap { SecCertificateCreateWithData(nil, $0.certificateDER as CFData) }.map { [$0] } ?? []
            let enrollment = self.enrollment!
            let token = deliveryToken
            let server = HTTPServer(name: "HTTPS", port: configuration.httpsPort, identity: identity, chain: chain) { request in
                if request.path == SelfProbe.deliveryPath {
                    return request.headers[SelfProbe.tokenHeader] == token ? SelfProbe.deliveryResponse : .text(404, "Not Found")
                }
                // CalShare's own check, every 20 seconds: answered here, it stays out of the
                // request log, which it would otherwise fill.
                if request.path == "/", request.headers[SelfProbe.tokenHeader] == token { return .text(200, SelfProbe.answer) }
                // Setup links for a Mac that already trusts the authority come here, so the
                // profile can't be tampered with on the way.
                return request.path.hasPrefix("/enroll/") ? enrollment.handle(request) : davHandler.handle(request)
            }
            observe(server, key: "https")
            server.onSendFailure.withLock { callback in
                callback = { [weak self] message in
                    guard let self else { return }
                    self.queue.async { self.fault(.cutOff, message) }
                }
            }
            httpsServer = server
            server.start()
        }
        if httpServer == nil {
            let enrollment = self.enrollment!
            let token = deliveryToken
            let server = HTTPServer(name: "HTTP", port: configuration.httpPort, identity: nil) { request in
                if request.path == "/", request.headers[SelfProbe.tokenHeader] == token { return .text(200, SelfProbe.answer) }
                return enrollment.handle(request)
            }
            server.limits.maxBodyBytes = 64 * 1024
            observe(server, key: "http")
            httpServer = server
            server.start()
        }
    }

    private func observe(_ server: HTTPServer, key: String) {
        server.onStateChange.withLock { handler in
            handler = { [weak self, weak server] state in
                guard let self, let server else { return }
                self.queue.async { self.serverStateChanged(server, key: key, state: state) }
            }
        }
    }

    private func serverStateChanged(_ server: HTTPServer, key: String, state: HTTPServer.State) {
        switch state {
        case .ready:
            if restartAttempts[key, default: 0] > 0 { record(.success, "The \(key.uppercased()) listener recovered.") }
            restartAttempts[key] = 0
            if key == "https" { advertise() }
        case .failed(let message, let addressInUse):
            let isCurrent = (key == "https" ? httpsServer : httpServer) === server
            guard isCurrent, running else { break }
            // Its listener is gone, but connections it accepted are still open; they're
            // closed here, since nothing cancels them once the server is released.
            server.stop()
            if key == "https" { httpsServer = nil } else { httpServer = nil }
            let attempt = restartAttempts[key, default: 0] + 1
            restartAttempts[key] = attempt
            let delay = min(pow(2, Double(attempt)), 300)
            if attempt == 1 || attempt % 5 == 0 {
                record(addressInUse ? .error : .warning,
                       addressInUse ? "Port \(server.requestedPort) is used by another application. Retrying, or choose another port in Settings."
                                    : "The \(key.uppercased()) listener stopped (\(message)). Restarting in \(Int(delay)) s.")
            }
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.startServers() }
        default:
            break
        }
        changed()
    }

    /// A listener that neither comes up nor fails would never be tried again.
    private func checkListeners() {
        for (key, server) in [("https", httpsServer), ("http", httpServer)] {
            guard let server, server.state.current == .starting else { startingSince[key] = nil; continue }
            let since = startingSince[key] ?? Date()
            startingSince[key] = since
            guard Date().timeIntervalSince(since) > 30 else { continue }
            startingSince[key] = nil
            serverStateChanged(server, key: key, state: .failed("it didn't start within 30 s", addressInUse: false))
        }
    }

    /// Reports requests that are still waiting for an answer long after they should be.
    private func checkOverdueRequests() {
        let overdue = httpsServer?.overdueRequests(after: options.overdueThreshold) ?? []
        for item in overdue where !reportedOverdue.contains(item.since) {
            fault(.slowRequest, "\(item.request) has had no answer for over \(Int(options.overdueThreshold)) s.")
        }
        reportedOverdue = Set(overdue.map(\.since))
    }

    /// Runs the checks that otherwise follow a timer, for tests.
    func runChecks() { sync { regularChecks() } }

    private func regularChecks() {
        checkListeners()
        checkOverdueRequests()
        if let store, !store.isInPlace { checkStorage(reason: "its file was replaced") }
    }

    private func restartServers() {
        // Whatever the restart was for, large transfers are checked again soon after.
        deliveryTestDue = true
        httpsServer?.stop()
        httpServer?.stop()
        httpsServer = nil
        httpServer = nil
        restartAttempts = [:]
        startServers()
    }

    // MARK: Bonjour & network

    private func advertise() {
        guard options.advertiseBonjour else { return }
        guard configuration.bonjourEnabled, let port = activeHTTPSPort else { bonjour.stop(); return }
        bonjour.onStatusChange.withLock { handler in handler = { [weak self] in self?.changed() } }
        bonjour.advertise(name: configuration.serverName, port: port)
    }

    private func networkChanged() { networkChanged(to: NetworkEnvironment.snapshot()) }

    /// Puts the Mac on a made-up network, for tests.
    func simulateNetwork(_ snapshot: NetworkSnapshot) { sync { networkChanged(to: snapshot) } }

    private func networkChanged(to latest: NetworkSnapshot) {
        var fresh = latest
        // A name that can't be read for a moment hasn't changed. Taken as a change, it would
        // drop the .local name devices use from the certificate.
        if fresh.localHostName.isEmpty { fresh.localHostName = network.localHostName }
        if fresh.computerName.isEmpty { fresh.computerName = network.computerName }
        guard fresh != network else { return }
        log("Network: \(fresh.summary); was \(network.summary)")
        let oldName = network.bonjourHostName
        network = fresh
        if !oldName.isEmpty, oldName != fresh.bonjourHostName {
            record(.warning, "This Mac's network name changed from \(oldName) to \(fresh.bonjourHostName). Devices using the old name need a new setup profile; this Mac doesn't.")
        }
        trackLANAddress()
        ensureCertificates()
        advertise()
        networkAccessible = nil
        trustCheck = nil
        deliveryTestDue = true
        scheduleNetworkAccessCheck()
        changed()
    }

    /// Settings from versions whose automatic identity was the IP address: devices set up
    /// then were given that address, so it becomes the explicit choice, once.
    private func migrateAutomaticIdentity() {
        guard !configuration.automaticIsLocalName else { return }
        let address = configuration.setupCompleted && configuration.preferredHostname == nil ? network.primaryLANAddress : nil
        applyConfiguration {
            $0.automaticIsLocalName = true
            if let address { $0.preferredHostname = address }
        }
    }

    /// Whether devices are given the .local name.
    private var usesLocalName: Bool { configuration.preferredHostname == nil && !network.bonjourHostName.isEmpty }

    /// The Tailscale name or address devices were given, while Tailscale is disconnected on
    /// this Mac. It works again by itself once Tailscale reconnects.
    private var disconnectedTailscaleHost: String? {
        guard let preferred = configuration.preferredHostname, NetworkSnapshot.isTailscaleHost(preferred),
              network.tailscaleAddress == nil else { return nil }
        return preferred
    }

    /// The Tailscale address devices were given, when this Mac now has a different one.
    private var lostTailscaleAddress: String? {
        guard let preferred = configuration.preferredHostname, NetworkSnapshot.isTailscaleHost(preferred),
              IPAddressBytes.parse(preferred) != nil, network.tailscaleAddress != nil,
              !network.usableAddresses.contains(where: { $0.address == preferred }) else { return nil }
        return preferred
    }

    /// The IP address devices were given, when it is one this Mac no longer has. Every
    /// device set up with it has stopped syncing.
    private var lostDeviceAddress: String? {
        guard let preferred = configuration.preferredHostname, !NetworkSnapshot.isTailscaleHost(preferred), IPAddressBytes.parse(preferred) != nil,
              network.primaryLANAddress != nil, !network.usableAddresses.contains(where: { $0.address == preferred }) else { return nil }
        return preferred
    }

    /// Notices a new local network IP address, and remembers it.
    private func trackLANAddress() {
        guard let current = network.primaryLANAddress else { return }
        let last = configuration.lastLANAddress
        guard last != current else { return }
        if let last {
            if lostDeviceAddress != nil {
                record(.error, "This Mac's IP address changed from \(last) to \(current). Devices set up with \(configuration.preferredHostname ?? last) can't sync until they can reach it again.")
            } else if usesLocalName {
                addressChange = (last, current)
                record(.info, "This Mac's IP address changed from \(last) to \(current). Devices reach it by its .local name, so they keep syncing.")
            }
        }
        applyConfiguration { $0.lastLANAddress = current }
    }

    // MARK: Maintenance

    /// Re-checks the server and network access every 20 seconds. Nothing in macOS announces
    /// that another app's firewall rules changed, so a light probe (one local request) is
    /// the only way to notice promptly, and a server that stops answering is restarted
    /// within a minute. Network path changes still trigger a check of their own.
    private func scheduleNetworkAccessTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            // The watcher follows the route to the Internet, which neither a new name for
            // this Mac nor Tailscale connecting has to change.
            self.networkChanged()
            self.regularChecks()
            self.probe()
            self.saveClients()
        }
        timer.resume()
        accessTimer = timer
    }

    /// Checks network access soon, rather than at the next maintenance pass, once the
    /// listener has had a moment to come up.
    private func scheduleNetworkAccessCheck() {
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.running else { return }
            self.probe()
        }
    }

    private func scheduleMaintenance() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: options.maintenanceInterval, leeway: .seconds(10))
        timer.setEventHandler { [weak self] in self?.maintenance() }
        timer.resume()
        maintenanceTimer = timer
    }

    /// Devices are forgotten after this long without signing in.
    static let clientMemory: TimeInterval = 30 * 86_400

    private func loadClients() -> [String: ClientRecord] {
        guard let data = try? Data(contentsOf: paths.clients),
              let records = try? JSONDecoder().decode([ClientRecord].self, from: data) else {
            if FileManager.default.fileExists(atPath: paths.clients.path) { log("Couldn't read the known devices", level: .warning) }
            return [:]
        }
        let recent = records.filter { Date().timeIntervalSince($0.lastSeen) < Self.clientMemory }
        savedClients = Dictionary(recent.map { ($0.id, $0.lastSeen) }, uniquingKeysWith: max)
        return Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { $0.lastSeen > $1.lastSeen ? $0 : $1 })
    }

    /// Writes the known devices when one is new, or was last written over a minute before
    /// it was seen again. Runs on the queue.
    private func saveClients() {
        guard let handler = davHandler else { return }
        let records = handler.clients.withLock { clients in
            clients = clients.filter { Date().timeIntervalSince($0.value.lastSeen) < Self.clientMemory }
            return Array(clients.values)
        }
        let changed = records.count != savedClients.count || records.contains { record in
            savedClients[record.id].map { record.lastSeen.timeIntervalSince($0) > 60 } ?? true
        }
        guard changed, let data = try? JSONEncoder().encode(records) else { return }
        do {
            try data.write(to: paths.clients, options: .atomic)
            savedClients = Dictionary(records.map { ($0.id, $0.lastSeen) }, uniquingKeysWith: max)
        } catch {
            log("Couldn't save the known devices: \(error)", level: .warning)
        }
    }

    /// Whether Calendar, Reminders, or Contacts on this Mac has signed in within the last
    /// month (devices are remembered across launches).
    private var localMacClientSeen: Bool {
        knownClients(of: davHandler).contains { $0.platform.hasPrefix("macOS") && network.isLocal($0.remoteAddress) }
    }

    /// The devices to show, the most recently seen first.
    private func knownClients(of handler: DAVHandler?) -> [ClientRecord] {
        (handler?.clients.current.values.sorted { $0.lastSeen > $1.lastSeen } ?? []).identifyingMacReminders
    }

    /// Runs a maintenance pass now, for tests.
    func runMaintenance() { sync { maintenance() } }

    private func maintenance() {
        guard running else { return }
        // Macs set up before this was recorded: remember them once they are seen.
        if !configuration.thisMacEnrolled, localMacClientSeen { applyConfiguration { $0.thisMacEnrolled = true } }
        if settingsUnsaved { saveConfiguration() }
        maintainDatabase()
        ensureCertificates()
        // Starts only what isn't running, such as a server that had no certificate at launch.
        startServers()
        if options.advertiseBonjour, configuration.bonjourEnabled, bonjour.isIncomplete { bonjour.stop(); advertise() }
        backupIfNeeded()
        probe()
        testDelivery()
        faults.prune()
        log(status, level: .debug)
        changed()
    }

    /// For the debug log, where one every few minutes also shows when CalShare Helper wasn't running.
    private var status: String {
        let access = networkAccessible.map { $0 ? "reachable" : "blocked" } ?? "not checked"
        return "Up \(Diagnostics.duration(startedAt.map { Double(DispatchTime.now().uptimeNanoseconds &- $0) / 1e9 } ?? 0)), \(Diagnostics.vitals); "
            + "ports \(activeHTTPSPort.map(String.init) ?? "closed") and \(activeHTTPPort.map(String.init) ?? "closed"), "
            + "\(httpsServer?.connectionCount ?? 0) connections, \(requestCounts.all) requests, \(requestCounts.failed) failed; "
            + "failed checks: \(probeFailures) server, \(setupProbeFailures) setup, \(deliveryFailures) transfer; network address \(network.primaryLANAddress ?? "none") \(access); "
            + "Bonjour \(bonjour.status.current.registered) of 2\(bonjour.status.current.error.map { " (\($0))" } ?? ""); "
            + "database \(databaseHealth.1) (\(databaseSizes)), \(dirty.current ? "changed since the last backup" : "backed up"); "
            + "last backup \(backups.latest.map { $0.date.formatted(.iso8601) } ?? "none"); \(freeSpace.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "unknown") free; "
            + "\(faults.faults.count) faults; kept awake: \(configuration.keepAwake)"
    }

    private func backupIfNeeded() {
        guard let store else { return }
        let latest = backups.latest
        let hasData = ((try? store.users()) ?? []).isEmpty == false
        let stale = latest.map { Date().timeIntervalSince($0.date) > 3_600 } ?? true
        guard hasData, stale || lastBackupError != nil, dirty.current || latest == nil else { return }
        performBackup(kind: "auto")
    }

    private func performBackup(kind: String) {
        guard let store else { return }
        lastBackupAttempt = Date()
        do {
            dirty.withLock { $0 = false }
            func prune() { backups.prune(hourly: configuration.hourlyBackupsToKeep, daily: configuration.dailyBackupsToKeep) }
            do { try backups.create(from: store, kind: kind) } catch let error as SQLiteError where error.isDiskFull {
                // Older copies that are due to go may make enough room.
                prune()
                try backups.create(from: store, kind: kind)
            } catch is BackupManager.FailedVerification {
                // A copy is only as sound as the database: that gets mended, then copied again.
                checkStorage(reason: "a backup of it failed verification", thoroughly: true)
                guard let store = self.store else { throw BackupManager.FailedVerification() }
                try backups.create(from: store, kind: kind)
            }
            prune()
            if lastBackupError != nil, kind == "auto" { record(.success, "Backups are working again.") }
            lastBackupError = nil
            reported["backup"] = nil
            if kind != "auto" { record(.success, "Backup created.") }
        } catch {
            dirty.withLock { $0 = true }
            lastBackupError = "\(error)"
            recordOnce("backup", .error, "Backup failed: \(error)")
        }
    }

    /// Makes a real HTTPS request to the server through the loopback interface, trusting
    /// only CalShare's authority, then one on the Mac's network address, the way devices
    /// reach it. A firewall that filters incoming connections (Little Snitch, Lulu, the
    /// macOS firewall) passes loopback but drops the second, which is otherwise invisible
    /// from here. Both run on `probeQueue`; results come back to `queue`.
    private func probe(then waiter: (@Sendable () -> Void)? = nil) {
        if let waiter { probeWaiters.append(waiter) }
        guard !probeInFlight else { return }
        guard running, let port = activeHTTPSPort, let authority else { finishProbeWaiters(); return }
        probeInFlight = true
        let setupPort = activeHTTPPort
        let address = network.primaryLANAddress
        let der = authority.certificateDER
        let token = deliveryToken
        probeQueue.async { [weak self] in
            let loopback = SelfProbe.run(port: port, authorityDER: der, token: token)
            // The second probe means nothing while the server can't answer at all.
            let lan = loopback ? address.map { SelfProbe.run(host: $0, port: port, authorityDER: der, token: token) } : nil
            let setup = setupPort.map { SelfProbe.plain(port: $0, token: token) }
            guard let self else { return }
            if let setupPort, let setup { self.queue.async { self.setupProbeFinished(port: setupPort, answered: setup) } }
            self.queue.async { self.probeFinished(port: port, loopback: loopback, address: address, lan: lan) }
        }
    }

    private func finishProbeWaiters() {
        let waiters = probeWaiters
        probeWaiters = []
        for waiter in waiters { waiter() }
    }

    private func setupProbeFinished(port: UInt16, answered: Bool) {
        guard running, activeHTTPPort == port else { return }
        setupProbeFailures = answered ? 0 : setupProbeFailures + 1
        guard Self.shouldRestart(afterFailures: setupProbeFailures) else { return }
        record(.warning, "The device setup service stopped answering; restarting it.")
        httpServer?.stop()
        httpServer = nil
        startServers()
    }

    /// After 2 failures, 4, 8, and so on, then every half hour: a restart that didn't help is
    /// worth trying again, but less and less often.
    static func shouldRestart(afterFailures failures: Int) -> Bool {
        failures >= 2 && (failures % 90 == 0 || failures < 90 && failures & (failures - 1) == 0)
    }

    private func probeFinished(port: UInt16, loopback: Bool, address: String?, lan: Bool?) {
        probeInFlight = false
        defer { finishProbeWaiters() }
        // A restart or port change while the probe ran makes its answer stale.
        guard running, activeHTTPSPort == port else { changed(); return }
        if loopback {
            if probeFailures >= 2 { record(.success, "The server is answering again.") }
            reported["probe"] = nil
            probeFailures = 0
        } else {
            probeFailures += 1
            log("The server didn't answer CalShare's own check (\(probeFailures) in a row)", level: .warning)
            if Self.shouldRestart(afterFailures: probeFailures) {
                recordOnce("probe", .warning, "The server stopped answering; restarting it.")
                // When restarting alone didn't help, its certificate may be why.
                if probeFailures == 4 { ensureCertificates(force: true) }
                restartServers()
            }
        }
        if let lan, address == network.primaryLANAddress {
            if lan != networkAccessible {
                if !lan {
                    record(.warning, "Other devices can't connect: Something on this Mac is blocking incoming connections to CalShare Helper.")
                } else if networkAccessible == false {
                    record(.success, "Other devices can connect again.")
                }
            }
            networkAccessible = lan
        } else if address == nil {
            networkAccessible = nil
        }
        // The first test waits for this check, so it can go over the network address.
        if deliveryTestDue, loopback { testDelivery() }
        changed()
    }

    // MARK: Faults & delivery

    /// Notes a problem no component owns: it goes in the Activity log and on the Sync
    /// Reliability card, and a burst of ones a restart might clear restarts the server. The
    /// same message again within a minute (something failing in a loop) is noted once.
    private func fault(_ kind: FaultLedger.Kind, _ message: String) {
        let now = Date()
        if Self.isWithin(60, faultSeen[message]) { return }
        faultSeen[message] = now
        if faultSeen.count > 200 { faultSeen = faultSeen.filter { now.timeIntervalSince($0.value) < 60 } }
        faults.add(kind, message, at: now)
        record(.warning, message)
        guard running, kind.restartMayHelp, faults.isBurst(since: lastFaultRestart) else { return }
        restartForFaults("Several responses failed within \(Int(FaultLedger.burstWindow / 60)) minutes")
    }

    // MARK: Logged errors

    /// Hand to `Logger.bootstrap` as its observer: error-level messages logged anywhere in
    /// the app become faults on the running Supervisor.
    public static let logObserver = LogObserver(minimumLevel: .error) { message, _, category, _ in
        current.current?.loggedError(message, category: category)
    }

    /// The running Supervisor, for the log observer; set by `start`, cleared by `stop`.
    private static let current = Locked<Supervisor?>(nil)

    /// Components whose errors already show on their own cards (or come back here as
    /// faults by another route), so they aren't counted twice. This file's own messages
    /// are among them, which also keeps a fault's own log line from coming back as one.
    static let tagsReportedElsewhere: Set<String> = [logTag, HTTPServer.logTag, DAVHandler.logTag, BonjourAdvertiser.logTag]

    func loggedError(_ message: String, category: String?) {
        if let category, Self.tagsReportedElsewhere.contains(category) { return }
        let source = category.map { "\($0) " } ?? ""
        queue.async { [weak self] in self?.fault(.loggedError, "An unexpected error was logged: \(source)\(message)") }
    }

    // MARK: Watchdog

    /// Every 10 seconds, from its own queue, asks `queue` to check in. A check-in still
    /// outstanding after `options.stallThreshold` means the Supervisor is stuck. Time is measured
    /// on the uptime clock, which stops while the Mac sleeps, so waking isn't mistaken for it.
    private func startWatchdog() {
        watchdog.withLock { state in
            guard state.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
            let interval = min(10, options.stallThreshold / 6)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
            timer.setEventHandler { [weak self] in self?.watchdogTick() }
            state = WatchdogState(timer: timer)
            timer.resume()
        }
    }

    private func stopWatchdog() {
        let wasStalled = watchdog.withLock { state -> Bool in
            state.timer?.cancel()
            let stalled = state.stalledSince != nil
            state = WatchdogState()
            return stalled
        }
        if wasStalled { onStall.current?(nil) }
    }

    private func watchdogTick() {
        let now = DispatchTime.now().uptimeNanoseconds
        let threshold = UInt64(options.stallThreshold * 1_000_000_000)
        enum Step { case ping, stalled(Date), none }
        let step = watchdog.withLock { state -> Step in
            guard state.timer != nil else { return .none }
            guard let sent = state.pingSent else { state.pingSent = now; return .ping }
            guard state.stalledSince == nil, now &- sent > threshold else { return .none }
            let since = Date().addingTimeInterval(-Double(now &- sent) / 1_000_000_000)
            state.stalledSince = since
            return .stalled(since)
        }
        switch step {
        case .ping:
            queue.async { [weak self] in self?.watchdogCheckIn() }
        case .stalled(let since):
            log("The Supervisor hasn't responded for \(Int(options.stallThreshold)) s; status shown may be out of date.", level: .error)
            onStall.current?(since)
        case .none:
            break
        }
    }

    /// Holds the Supervisor's queue, for tests of the watchdog.
    func occupyQueue(for seconds: TimeInterval) {
        queue.async { Thread.sleep(forTimeInterval: seconds) }
    }

    private func watchdogCheckIn() {
        let stalledSince = watchdog.withLock { state -> Date? in
            let since = state.stalledSince
            state.pingSent = nil
            state.stalledSince = nil
            return since
        }
        guard let stalledSince else { return }
        record(.warning, "CalShare stopped responding internally for \(Int(Date().timeIntervalSince(stalledSince))) s and has recovered. Problems during that time may not have been reported.")
        onStall.current?(nil)
    }

    /// Restarts the server for faults, at most once an hour: a restart clears a wedged
    /// listener or connection, and repeating it wouldn't clear anything else.
    private func restartForFaults(_ reason: String) {
        if Self.isWithin(3_600, lastFaultRestart) { return log("\(reason), but the server was restarted within the hour", level: .warning) }
        lastFaultRestart = Date()
        record(.warning, "\(reason); restarting the server.")
        restartServers()
    }

    /// Looks at every finished request for signs that a device didn't get what it needed.
    private func requestFinished(_ entry: RequestLogEntry) {
        requestCounts.all += 1
        if entry.status >= 500 { requestCounts.failed += 1 }
        let storage = entry.status == 503 || entry.status == 507
        if storage { storageErrorObserved() }
        let request = "\(entry.method) \(entry.path) from \(entry.remoteAddress)"
        // 501 is the right answer to a method CalShare doesn't have, not a failure of its own.
        if entry.status >= 500, entry.status != 501 {
            fault(storage ? .storage : .serverError, "\(request) failed with status \(entry.status) (\(HTTPResponse.reason(entry.status))).")
        } else if entry.milliseconds > 30_000 {
            fault(.slowRequest, "\(request) took \(entry.milliseconds / 1000) s to answer.")
        }
        if repeats.observe(entry) {
            let size = ByteCountFormatter.string(fromByteCount: Int64(entry.bytes), countStyle: .file)
            fault(.repeatedDownload, "A device at \(entry.remoteAddress) downloaded \(entry.path) (\(size)) \(RepeatDetector.threshold) times in \(Int(RepeatDetector.window / 60)) minutes. It may not be accepting what it receives.")
        }
    }

    /// Downloads a 2 MB response and checks every byte arrived: the whole sending path —
    /// TLS, pieces, idle timers, and any firewall filtering the network address — at the
    /// size that once failed. It goes over the network address once that's known to be
    /// reachable, otherwise over loopback. Either way macOS keeps it inside this Mac, so it
    /// can't catch a stall out on the network itself; cut-off responses and repeated
    /// downloads (requestFinished) are what show those.
    private func testDelivery(then waiter: (@Sendable () -> Void)? = nil) {
        if let waiter { deliveryWaiters.append(waiter) }
        guard !deliveryInFlight else { return }
        guard running, let port = activeHTTPSPort, let authority else { finishDeliveryWaiters(); return }
        deliveryInFlight = true
        deliveryTestDue = false
        let host = networkAccessible == true ? network.primaryLANAddress ?? "127.0.0.1" : "127.0.0.1"
        let der = authority.certificateDER
        let token = deliveryToken
        probeQueue.async { [weak self] in
            let failure = SelfProbe.delivery(host: host, port: port, authorityDER: der, token: token)
            guard let self else { return }
            self.queue.async { self.deliveryFinished(port: port, host: host, failure: failure) }
        }
    }

    private func finishDeliveryWaiters() {
        let waiters = deliveryWaiters
        deliveryWaiters = []
        for waiter in waiters { waiter() }
    }

    private func deliveryFinished(port: UInt16, host: String, failure: String?) {
        deliveryInFlight = false
        defer { finishDeliveryWaiters(); changed() }
        guard running, activeHTTPSPort == port else { return }
        // A test that couldn't reach the server at all is the reachability check's to report.
        if failure != nil, probeFailures > 0 || (host != "127.0.0.1" && networkAccessible == false) { return }
        deliveryTest = (Date(), host, failure)
        guard let failure else {
            if deliveryFailures >= 2 { record(.success, "Large transfers arrive in full again.") }
            deliveryFailures = 0
            return
        }
        deliveryFailures += 1
        log("Delivery test over \(host) failed (\(deliveryFailures)): \(failure)", level: .warning)
        if deliveryFailures == 1 {
            // Once could be a blip; a second try settles it.
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.testDelivery() }
        } else if deliveryFailures == 2 {
            faults.add(.deliveryTest, "A 2 MB test transfer over \(host) didn't arrive intact: \(failure).")
            record(.warning, "A 2 MB test transfer over \(host) didn't arrive intact: \(failure).")
            restartForFaults("Large transfers aren't arriving intact")
        }
    }

    /// Whether macOS itself accepts the server certificate, using this Mac's own trust
    /// settings as Calendar and Contacts do. Checked at most every 30 seconds.
    private func trustedOnThisMac() -> Bool? {
        guard let authority, let serverCertificate else { return nil }
        if let trustCheck, Self.isWithin(30, trustCheck.date) { return trustCheck.trusted }
        let trusted = CertificateBuilder.evaluateWithSystemTrust(serverCertificate, authority: authority, hostname: "localhost")
        if lastTrust != trusted { log("This Mac \(trusted ? "trusts" : "doesn't trust") the certificate") }
        lastTrust = trusted
        trustCheck = (Date(), trusted)
        return trusted
    }

    /// Checks this Mac's trust in the server certificate now, ignoring the cached answer.
    public func checkTrustNow() -> Bool? {
        sync {
            trustCheck = nil
            return trustedOnThisMac()
        }
    }

    /// Forgets the last trust check, after the app has changed this Mac's trust settings.
    public func recheckTrust() {
        queue.async { [self] in
            trustCheck = nil
            changed()
        }
    }

    private func updateProcessActivity() {
        guard options.manageProcessActivity else { return }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        var options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled]
        if configuration.keepAwake { options.insert(.idleSystemSleepDisabled) }
        activity = ProcessInfo.processInfo.beginActivity(options: options, reason: "Serving calendars and contacts")
        log("Keeping this Mac awake: \(configuration.keepAwake)")
    }

    // MARK: Public actions

    /// Verify Data: reads everything the way a device does and checks it against what's
    /// stored (see Verification.swift). Read-only, and run off the Supervisor's queue, so the
    /// server keeps answering devices meanwhile. `completion` runs on a background queue.
    public func verifyData(completion: @escaping @Sendable (Result<VerificationReport, any Error>) -> Void) {
        let (handler, store) = queue.sync { (davHandler, self.store) }
        guard let handler, let store else {
            completion(.failure(VerificationError.notRunning))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Verifier.run(handler: handler, store: store) }
            if case .success(let report) = result {
                let items = "\(report.itemCount) item\(report.itemCount == 1 ? "" : "s") in \(report.results.count) collection\(report.results.count == 1 ? "" : "s")"
                if report.isClean {
                    self?.record(.success, "Verified \(items): everything matches what devices see.")
                } else {
                    self?.record(.warning, "Verify Data found \(report.problemCount) problem\(report.problemCount == 1 ? "" : "s") in \(items).")
                }
            } else if case .failure(let error) = result {
                self?.record(.error, "Verify Data couldn't finish: \(error)")
            }
            completion(result)
        }
    }

    public enum VerificationError: Error, CustomStringConvertible {
        case notRunning
        public var description: String { "The server isn't running." }
    }

    /// Carries out a fix on the Supervisor's queue; `completion` runs (on that queue) once
    /// it has, so a button can show that it is working until then.
    public func perform(_ fix: FixAction, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            var completion = completion
            defer { completion?() }
            switch fix {
            case .restartServer:
                record(.info, "Restarting the server.")
                restartServers()
            case .useNextFreePort:
                // Only a port that can't be used: moving the secure port along with the setup
                // port would disconnect every device for nothing.
                let old = configuration.httpsPort
                let https = activeHTTPSPort != nil ? old : PortFinder.nextFree(after: old, avoiding: [configuration.httpPort])
                let http = activeHTTPPort != nil ? configuration.httpPort : PortFinder.nextFree(after: configuration.httpPort, avoiding: [https])
                applyConfiguration { $0.httpsPort = https; $0.httpPort = http }
                record(https == old ? .info : .warning, "Switched to ports \(https) (secure) and \(http) (setup)."
                       + (https == old ? "" : " Devices already set up need a new setup profile."))
            case .reissueCertificate:
                ensureCertificates(force: true)
            case .backupNow:
                performBackup(kind: "manual")
            case .restartBonjour:
                bonjour.stop()
                advertise()
            case .repairDatabase:
                repairDatabase()
            case .checkNetworkAccess:
                // Done when the probe answers, not when it starts.
                probe(then: completion)
                completion = nil
            case .trustOnThisMac:
                trustCheck = nil
            case .clearLockouts:
                authenticator?.clearLockouts()
                record(.info, "Cleared sign-in lockouts.")
            case .useLocalName:
                applyConfiguration { $0.preferredHostname = nil }
                addressChange = nil
                record(.info, "Devices now reach this Mac at \(deviceHostname). Set up each device again to use it.")
            case .acknowledgeAddressChange:
                addressChange = nil
            case .testDelivery:
                // Done when the test finishes, not when it starts.
                testDelivery(then: completion)
                completion = nil
            case .dismissFaults:
                faults.clear()
            }
            changed()
        }
    }

    public func updateConfiguration(_ mutate: @escaping @Sendable (inout ServerConfiguration) -> Void) {
        queue.async { [self] in applyConfiguration(mutate) }
    }

    private func applyConfiguration(_ mutate: (inout ServerConfiguration) -> Void) {
        let old = configuration
        var new = configuration
        mutate(&new)
        new.customHostnames = new.customHostnames.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter(ServerConfiguration.isValidHostname)
        var seenHostnames = Set<String>()
        new.customHostnames = new.customHostnames.filter { seenHostnames.insert($0).inserted }
        guard new != old else { return }
        log("Settings changed: \(new.summary(since: old))")
        configuration = new
        saveConfiguration()
        if new.httpsPort != old.httpsPort || new.httpPort != old.httpPort { restartServers() }
        if new.customHostnames != old.customHostnames { ensureCertificates() }
        if new.bonjourEnabled != old.bonjourEnabled { advertise() }
        if new.keepAwake != old.keepAwake { updateProcessActivity() }
        changed()
    }

    private func saveConfiguration() {
        do {
            try configurationStore.save(configuration)
            settingsUnsaved = false
        } catch {
            // No card is about settings, so it goes on Sync Reliability; once, not every retry.
            if !settingsUnsaved { fault(.loggedError, "Settings could not be saved: \(error). CalShare will retry.") }
            settingsUnsaved = true
        }
    }

    /// Moves the servers to new ports, first checking that each port that changes can be
    /// opened. Throws, changing nothing, when one can't.
    public func changePorts(https: UInt16, http: UInt16) throws {
        try sync {
            for port in [https, http] where port < 1024 { throw PortChangeError.reserved(port) }
            guard https != http else { throw PortChangeError.same(https) }
            // A port this server holds now is free to it; any other must be free outright.
            let held: Set<UInt16> = [activeHTTPSPort, activeHTTPPort].compactMap { $0 }.reduce(into: []) { $0.insert($1) }
            for port in [https, http] where !held.contains(port) && !PortFinder.isFree(port) {
                throw PortChangeError.inUse(port)
            }
            applyConfiguration { $0.httpsPort = https; $0.httpPort = http }
            record(.info, "Switched to ports \(https) (secure) and \(http) (setup).")
        }
    }

    public var currentConfiguration: ServerConfiguration { sync { configuration } }

    /// What the helper's notifications go by: a snapshot without the parts that read the
    /// whole database, since it's asked for every few seconds whether or not the app is open.
    public func healthReport() -> (configuration: ServerConfiguration, health: [ComponentHealth]) {
        sync { (configuration, health()) }
    }

    // Accounts

    @discardableResult
    public func createAccount(username: String, displayName: String, password: String) throws -> AccountSummary {
        try Self.check(password)
        // Shown on every device, on one line.
        let displayName = displayName.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces).clipped(to: 128)
        guard let store = sync({ store }) else { throw AccountError.notReady }
        do {
            let user = try store.createUser(username: username, displayName: displayName, passwordHash: PasswordHasher.hash(password))
            record(.success, "Created the account “\(user.username)”.")
            queue.async { self.performBackup(kind: "auto") }
            return summary(for: user, in: store)
        } catch let error as StoreError {
            throw AccountError.store(error)
        }
    }

    /// Control characters can come in with pasted text. They can't be typed on a device, and
    /// would make the setup profile that carries the password unreadable.
    private static func check(_ password: String) throws {
        guard password.count >= 8 else { throw AccountError.weakPassword }
        guard password.utf8.count <= 1_024, password.count <= 256,
              password.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw AccountError.unusablePassword }
    }

    /// Whether `password` is the account's password; for building a profile with it.
    public func checkPassword(_ password: String, for username: String) -> Bool {
        guard let store = sync({ store }), let user = try? store.user(named: username) else { return false }
        return PasswordHasher.verify(password, against: user.passwordHash)
    }

    public func setPassword(_ password: String, for username: String) throws {
        try Self.check(password)
        guard let store = sync({ store }), let user = try store.user(named: username) else { throw AccountError.store(.notFound) }
        try store.setPasswordHash(PasswordHasher.hash(password), for: user.id)
        sync { authenticator?.invalidateCache() }
        // Going back to a backup from before this would have every device refused.
        queue.async { self.performBackup(kind: "auto") }
        record(.info, "Changed the password for “\(username)”. Devices will ask for the new one.")
    }

    public func deleteAccount(_ username: String) throws {
        guard let store = sync({ store }), let user = try store.user(named: username) else { throw AccountError.store(.notFound) }
        // Backed up first, as the dashboard promises; if that fails, nothing is deleted.
        if let failure = sync({ performBackup(kind: "pre-delete"); return lastBackupError }) {
            throw SafetyBackupError(undone: "deleted", reason: failure)
        }
        try store.deleteUser(user.id)
        enrollment.revokeTokens(for: username)
        sync { authenticator?.invalidateCache() }
        // The one just taken still has the account.
        queue.async { self.performBackup(kind: "auto") }
        record(.warning, "Deleted the account “\(username)”. A backup was taken first.")
    }

    /// Shares a calendar or reminders list with another account, changes that account's
    /// access, or (nil) stops sharing it.
    public func setShare(of collectionID: Int64, with username: String, access: ShareAccess?) throws {
        guard let store = sync({ store }) else { throw AccountError.notReady }
        guard let user = try store.user(named: username), let collection = try store.collection(id: collectionID) else { throw StoreError.notFound }
        guard try store.setShare(of: collectionID, with: user.id, access: access) else { return }
        let name = collection.displayName.isEmpty ? collection.uri : collection.displayName
        switch access {
        case .edit?: record(.info, "Shared “\(name)” with “\(user.username)”, who can edit it.")
        case .view?: record(.info, "Shared “\(name)” with “\(user.username)” for viewing only.")
        case nil: record(.info, "Stopped sharing “\(name)” with “\(user.username)”.")
        }
    }

    private func summary(for user: User, in store: Store) -> AccountSummary {
        var collections: [CollectionSummary] = []
        func summary(_ collection: DAVCollection, shares: [CollectionShare]) -> CollectionSummary {
            CollectionSummary(id: collection.id, kind: collection.kind, displayName: collection.displayName,
                              color: collection.color, components: collection.components,
                              itemCount: store.resourceCount(collectionID: collection.id),
                              shares: shares, membership: collection.membership)
        }
        for kind in CollectionKind.allCases {
            for collection in (try? store.collections(ownerID: user.id, kind: kind)) ?? [] {
                collections.append(summary(collection, shares: (try? store.shares(of: collection.id)) ?? []))
            }
        }
        return AccountSummary(username: user.username, displayName: user.displayName, createdAt: user.createdAt, collections: collections,
                              sharedCollections: ((try? store.collections(sharedWith: user.id, kind: .calendar)) ?? []).map { summary($0, shares: []) })
    }

    // Devices

    private var deviceHostname: String {
        // A Tailscale address stays the answer while Tailscale is disconnected: a device set up
        // with the .local name instead would only ever sync at home.
        if let preferred = configuration.preferredHostname,
           hostnameChoicesUnsafe.contains(preferred) || disconnectedTailscaleHost != nil { return preferred }
        // The .local name by default: it follows this Mac when the router hands it a new
        // IP address, which would otherwise stop every device from syncing.
        if !network.bonjourHostName.isEmpty { return network.bonjourHostName }
        return network.primaryLANAddress ?? "localhost"
    }

    private var usesLocalNameAvailable: Bool { !network.bonjourHostName.isEmpty }

    private var hostnameChoicesUnsafe: [String] {
        var choices = network.usableAddresses.filter { $0.family == .ipv4 && NameConstraints.permits(address: $0.address) }.map(\.address)
        if !network.bonjourHostName.isEmpty { choices.append(network.bonjourHostName) }
        choices += configuration.customHostnames
        return choices
    }

    /// A setup profile for the account. `forThisMac` builds the one this Mac installs: it
    /// reaches the server at `localhost`, which no firewall filters and no change of
    /// network or address can break, and it leaves the authority out, because the app
    /// trusts it on this Mac directly (a profile can't grant a Mac SSL trust).
    public func profileData(for username: String, password: String?, forThisMac: Bool = false) -> Data? {
        let (authority, hostname, port, name) = sync {
            (self.authority, forThisMac ? "localhost" : deviceHostname, activeHTTPSPort ?? configuration.httpsPort, configuration.serverName)
        }
        guard let authority, let store = sync({ store }), let user = try? store.user(named: username) else { return nil }
        let request = ProfileRequest(username: user.username, displayName: user.displayName, hostname: hostname, port: port,
                                     authorityDER: authority.certificateDER, authorityFingerprint: authority.fingerprint,
                                     serverName: name, password: password, includeAuthority: !forThisMac)
        return try? ProfileBuilder.build(request)
    }

    /// A short-lived setup link. `secure` serves it over HTTPS, for another Mac that has
    /// already trusted the authority; an iPhone or iPad hasn't yet, so it gets plain HTTP.
    public func enrollmentURL(for username: String, secure: Bool = false) -> URL? {
        let (hostname, port) = sync { (deviceHostname, secure ? activeHTTPSPort : activeHTTPPort) }
        guard let port else { return nil }
        let token = enrollment.issueToken(for: username)
        return URL(string: "\(secure ? "https" : "http")://\(EnrollmentHandler.bracketed(hostname)):\(port)/enroll/\(token.token)")
    }

    public var authorityCertificate: Data? { sync { authority?.certificateDER } }

    // Backups

    public func restore(_ record: BackupRecord) throws {
        try sync {
            guard BackupManager.verify(record.url) else { throw SQLiteError(code: 11, message: "That backup failed verification.") }
            // Staged next to the database first, so a failed copy leaves the live database
            // untouched instead of deleted (the next maintenance pass would otherwise open
            // an empty one in its place).
            try stage(record)
            // The current data is backed up first, as the dashboard promises; if that fails,
            // nothing is replaced.
            if store != nil {
                performBackup(kind: "pre-restore")
                if let lastBackupError {
                    try? FileManager.default.removeItem(at: paths.stagedDatabase)
                    throw SafetyBackupError(undone: "restored", reason: lastBackupError)
                }
            }
            httpsServer?.stop(); httpsServer = nil
            store?.checkpoint()
            store?.close()
            store = nil
            // The old database's log must not be replayed into the new file.
            BackupManager.removeSidecars(of: paths.database)
            // One step, so there is never a moment without a database.
            guard unsafe rename(paths.stagedDatabase.path, paths.database.path) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try? FileManager.default.removeItem(at: paths.stagedDatabase)
                openStore()
                startServers()
                throw error
            }
            openStore()
            startServers()
            dirty.withLock { $0 = false }
        }
        let when = DateFormatter.localizedString(from: record.date, dateStyle: .medium, timeStyle: .short)
        self.record(.success, "Restored the backup from \(when). Devices will sync to match it.")
    }

    public func deleteBackup(_ record: BackupRecord) {
        backups.delete(record)
        changed()
    }

    public func export(to folder: URL) throws -> Int {
        guard let store = sync({ store }) else { throw AccountError.notReady }
        return try Exporter.export(store: store, to: folder)
    }

    /// Notes an export once the app has put the files where the user asked.
    public func noteExport(of count: Int, to folder: String) {
        record(.success, "Exported \(count) file\(count == 1 ? "" : "s"), one for each calendar, reminders list, and address book, to \(folder).")
    }

    // MARK: Snapshot

    public func snapshot() -> SupervisorSnapshot {
        var snapshot = sync { () -> SupervisorSnapshot in
            var snapshot = SupervisorSnapshot()
            snapshot.configuration = configuration
            snapshot.network = network
            snapshot.httpsPort = activeHTTPSPort
            snapshot.httpPort = activeHTTPPort
            snapshot.deviceHostname = deviceHostname
            snapshot.hostnameChoices = hostnameChoicesUnsafe
            snapshot.authorityFingerprint = authority?.fingerprint ?? ""
            snapshot.authorityPermittedNames = authority?.names ?? []
            snapshot.certificateNames = (serverCertificate?.names ?? []) + (serverCertificate?.addresses ?? [])
            snapshot.certificateExpiry = serverCertificate?.notAfter
            snapshot.lockedOutAddresses = authenticator?.lockedOutAddresses ?? []
            snapshot.dataDirectory = paths.base
            snapshot.trustedOnThisMac = trustedOnThisMac()
            snapshot.health = health()
            return snapshot
        }
        if let store = sync({ store }) {
            snapshot.statistics = store.statistics()
            snapshot.accounts = ((try? store.users()) ?? []).map { summary(for: $0, in: store) }
        }
        snapshot.backups = backups.list()
        snapshot.events = eventLog.current
        snapshot.enrollmentUses = enrollment.uses.current
        snapshot.requests = requestLog.current
        snapshot.clients = knownClients(of: sync { davHandler })
        return snapshot
    }

    /// The Network Name card's summary while the devices' Tailscale name can't work.
    public static let tailscaleDisconnected = "Tailscale isn't connected"

    private func health() -> [ComponentHealth] {
        var items: [ComponentHealth] = []

        // Server
        let connections = httpsServer?.connectionCount ?? 0
        switch httpsServer?.state.current {
        case .ready(let port)? where probeFailures >= 2:
            items.append(.init(id: "server", title: "Calendar & Contacts Server", symbol: "server.rack", state: .error,
                               summary: "Not answering on port \(port)",
                               detail: "It's open, but CalShare's own checks get no answer. It's restarted automatically, less often each time.",
                               fix: .restartServer, fixTitle: "Restart"))
        case nil where store == nil && databaseHealth.0 == .error:
            items.append(.init(id: "server", title: "Calendar & Contacts Server", symbol: "server.rack", state: .working,
                               summary: "Waiting for the database", detail: "It starts once the database can be opened."))
        case .ready(let port)?:
            items.append(.init(id: "server", title: "Calendar & Contacts Server", symbol: "server.rack", state: .ok,
                               summary: "Running on port \(port)",
                               detail: "\(connections) open connection\(connections == 1 ? "" : "s"). Restarts automatically if it stops.",
                               fix: .restartServer, fixTitle: "Restart"))
        case .failed(let message, let inUse)?:
            items.append(.init(id: "server", title: "Calendar & Contacts Server", symbol: "server.rack", state: .error,
                               summary: inUse ? "Port \(configuration.httpsPort) is in use" : "Stopped", detail: message,
                               fix: inUse ? .useNextFreePort : .restartServer, fixTitle: inUse ? "Use Another Port" : "Restart"))
        default:
            let failing = restartAttempts["https", default: 0] > 0
            items.append(.init(id: "server", title: "Calendar & Contacts Server", symbol: "server.rack",
                               state: failing ? .error : .working,
                               summary: failing ? "Retrying (attempt \(restartAttempts["https", default: 0]))" : "Starting…",
                               detail: failing ? "Port \(configuration.httpsPort) could not be opened." : nil,
                               fix: failing ? .useNextFreePort : nil, fixTitle: failing ? "Use Another Port" : nil))
        }

        items.append(setupHealth())

        // Certificate. Once this Mac syncs with CalShare, it must trust the authority too,
        // or Calendar and Contacts refuse every connection.
        let macUsesServer = configuration.thisMacEnrolled || localMacClientSeen
        if certificateHealth.0 == .ok, trustCheck?.trusted == false, macUsesServer {
            items.append(.init(id: "certificate", title: "Secure Connection", symbol: "lock.shield", state: .error,
                               summary: "Not Trusted on This Mac",
                               detail: "Calendar and Contacts on this Mac refuse the connection until CalShare's certificate authority is trusted.",
                               fix: .trustOnThisMac, fixTitle: "Trust…"))
        } else {
            items.append(.init(id: "certificate", title: "Secure Connection", symbol: "lock.shield", state: certificateHealth.0,
                               summary: certificateHealth.1, detail: certificateHealth.2,
                               fix: .reissueCertificate, fixTitle: "Renew Now"))
        }

        // Network access
        if httpsServer.map({ if case .ready = $0.state.current { true } else { false } }) == true, let lan = network.primaryLANAddress {
            switch networkAccessible {
            case true?:
                items.append(.init(id: "access", title: "Network Access", symbol: "network.badge.shield.half.filled", state: .ok,
                                   summary: "Reachable from other devices",
                                   detail: "The server answers at \(lan), the address other devices on the network use. Checked every 20 seconds from this Mac, so it can't show a problem on the network itself.",
                                   fix: .checkNetworkAccess, fixTitle: "Check Now"))
            case false?:
                items.append(.init(id: "access", title: "Network Access", symbol: "network.badge.shield.half.filled", state: .error,
                                   summary: "Incoming connections are blocked",
                                   detail: "Connections to \(lan) are refused before they reach CalShare, usually by a firewall such as Little Snitch. Allow incoming connections for CalShare Helper; the Devices page has the steps.",
                                   fix: .checkNetworkAccess, fixTitle: "Check Now"))
            case nil:
                items.append(.init(id: "access", title: "Network Access", symbol: "network.badge.shield.half.filled", state: .working,
                                   summary: "Checking…", detail: nil))
            }
        } else if network.primaryLANAddress == nil {
            // Always reported, so the dashboard's cards never shift as one comes and goes.
            items.append(.init(id: "access", title: "Network Access", symbol: "network.badge.shield.half.filled", state: .off,
                               summary: "No local network",
                               detail: network.tailscaleAddress == nil ? "Checked again once this Mac is on a network."
                                   : "This Mac is only on Tailscale, and this check covers the local network."))
        } else {
            items.append(.init(id: "access", title: "Network Access", symbol: "network.badge.shield.half.filled", state: .working,
                               summary: "Waiting for the server…", detail: nil))
        }

        items.append(deliveryHealth())

        // Network name
        let name = deviceHostname
        let lan = network.primaryLANAddress
        if let host = disconnectedTailscaleHost {
            items.append(.init(id: "network", title: "Network Name", symbol: "network", state: .error,
                               summary: Self.tailscaleDisconnected,
                               detail: "Devices use \(host), so they can't sync until Tailscale is connected on this Mac."))
        } else if let lost = lostTailscaleAddress, let current = network.tailscaleAddress {
            items.append(.init(id: "network", title: "Network Name", symbol: "network", state: .error,
                               summary: "Tailscale address changed to \(current)",
                               detail: "Devices use \(lost), so they can't sync. Select the new address under “Server identity” in Settings, then set up each device again."))
        } else if let lost = lostDeviceAddress, let lan {
            // Every device was set up with an address this Mac no longer has.
            items.append(.init(id: "network", title: "Network Name", symbol: "network", state: .error,
                               summary: "IP address changed to \(lan)",
                               detail: "Devices use \(lost), so they can't sync. Reserve \(lost) for this Mac on your router, or switch to the .local name and set up each device again.",
                               fix: usesLocalNameAvailable ? .useLocalName : nil, fixTitle: "Use .local Name"))
        } else if let change = addressChange, usesLocalName {
            items.append(.init(id: "network", title: "Network Name", symbol: "network", state: .notice,
                               summary: "IP address changed to \(change.to)",
                               detail: "Was \(change.from). Devices use \(name), so they keep syncing; anything set up with the old IP address by hand needs the new one.",
                               fix: .acknowledgeAddressChange, fixTitle: "OK"))
        } else {
            items.append(.init(id: "network", title: "Network Name", symbol: "network",
                               state: lan == nil && network.tailscaleAddress == nil ? .warning : .ok,
                               summary: name,
                               detail: lan.map { "This Mac is at \($0) on the local network\(network.tailscaleAddress.map { " and \($0) on Tailscale" } ?? "")." }
                                   ?? network.tailscaleAddress.map { "This Mac is at \($0) on Tailscale, with no local network connection." }
                                   ?? "No local network connection. Other devices can't sync with CalShare until this Mac reconnects to the network."))
        }

        // Database
        if diskIsLow, databaseHealth.0 == .ok {
            items.append(.init(id: "database", title: "Database", symbol: "cylinder.split.1x2", state: .warning, summary: Self.diskAlmostFull,
                               detail: "Once this Mac's disk is full, changes from devices and backups can't be saved. Free up some space.",
                               fix: .repairDatabase, fixTitle: "Check Again"))
        } else {
            items.append(.init(id: "database", title: "Database", symbol: "cylinder.split.1x2", state: databaseHealth.0,
                               summary: databaseHealth.1, detail: databaseHealth.2,
                               fix: databaseHealth.0 == .ok ? nil : .repairDatabase, fixTitle: "Check & Repair"))
        }

        // Backups
        let latest = backups.latest
        if let lastBackupError {
            items.append(.init(id: "backups", title: "Backups", symbol: "clock.arrow.circlepath", state: .error,
                               summary: "Last backup failed", detail: lastBackupError, fix: .backupNow, fixTitle: "Try Again"))
        } else if let latest {
            let stale = Date().timeIntervalSince(latest.date) > 3 * 86_400 && dirty.current
            items.append(.init(id: "backups", title: "Backups", symbol: "clock.arrow.circlepath", state: stale ? .warning : .ok,
                               summary: "Last backup \(latest.date.relative)",
                               detail: "Automatic, hourly while things change. Keeps \(configuration.hourlyBackupsToKeep) hourly and \(configuration.dailyBackupsToKeep) daily copies.",
                               fix: .backupNow, fixTitle: "Back Up Now"))
        } else {
            items.append(.init(id: "backups", title: "Backups", symbol: "clock.arrow.circlepath", state: .off,
                               summary: "No backups yet", detail: "The first backup is taken once there is data to protect.",
                               fix: .backupNow, fixTitle: "Back Up Now"))
        }

        // Accounts
        // Not being able to read the accounts isn't having none.
        guard let userCount = try? store?.users().count else {
            items.append(.init(id: "accounts", title: "Accounts & Sign-In", symbol: "person.2", state: .working, summary: "Waiting for the database"))
            return items
        }
        let lockedOut = authenticator?.lockedOutAddresses ?? []
        items.append(.init(id: "accounts", title: "Accounts & Sign-In", symbol: "person.2", state: userCount == 0 ? .warning : (lockedOut.isEmpty ? .ok : .warning),
                           summary: userCount == 0 ? "No accounts yet" : (lockedOut.isEmpty ? "\(userCount) account\(userCount == 1 ? "" : "s")" : "Blocked \(lockedOut.count) address\(lockedOut.count == 1 ? "" : "es") after failed sign-ins"),
                           detail: lockedOut.isEmpty ? "Passwords are stored as salted PBKDF2 hashes. Repeated failed sign-ins are blocked." : lockedOut.joined(separator: ", "),
                           fix: lockedOut.isEmpty ? nil : .clearLockouts, fixTitle: "Unblock"))
        return items
    }

    /// The Device Setup & Discovery card: the setup service and the Bonjour announcement, which
    /// only devices being set up need. Those already set up sync without either.
    private func setupHealth() -> ComponentHealth {
        func card(_ state: HealthState, _ summary: String, _ detail: String?, _ fix: FixAction? = nil, _ fixTitle: String? = nil) -> ComponentHealth {
            .init(id: "setup", title: "Device Setup & Discovery", symbol: "qrcode", state: state,
                  summary: summary, detail: detail, fix: fix, fixTitle: fixTitle)
        }
        let announces = options.advertiseBonjour && configuration.bonjourEnabled
        let announcement = bonjour.status.current
        let problem = announces ? announcement.error : nil
        guard case .ready(let port)? = httpServer?.state.current else {
            guard restartAttempts["http", default: 0] > 0 else { return card(.working, "Starting…", nil) }
            return card(.warning, "Port \(configuration.httpPort) is unavailable",
                        "Devices can still be set up with “Add to This Mac” or manual settings." + (problem.map { " Bonjour isn't working either: \($0)" } ?? ""),
                        .useNextFreePort, "Use Another Port")
        }
        if let problem {
            return card(.warning, problem,
                        "Applications that search the network for a server won't find CalShare. Devices can still be set up, and those already set up keep syncing.",
                        .restartBonjour, "Retry")
        }
        let serves = "Serves only setup profiles, CalShare's certificate, and discovery redirects, never calendar data."
        guard announces else { return card(.ok, "Ready on port \(port)", serves + " Bonjour is off.") }
        guard announcement.registered >= 2 else { return card(.working, "Announcing with Bonjour…", serves) }
        return card(.ok, "Ready on port \(port)", serves + " Announced with Bonjour as “\(configuration.serverName)”.")
    }

    /// The Sync Reliability card: whether what the server sends reaches devices whole, and
    /// anything else that went wrong that no other card reports.
    private func deliveryHealth() -> ComponentHealth {
        func card(_ state: HealthState, _ summary: String, _ detail: String?, _ fix: FixAction?, _ fixTitle: String?) -> ComponentHealth {
            .init(id: "delivery", title: "Sync Reliability", symbol: "arrow.down.circle.dotted", state: state,
                  summary: summary, detail: detail, fix: fix, fixTitle: fixTitle)
        }
        var ledger = faults
        ledger.prune()
        let recent = ledger.faults
        if let test = deliveryTest, let failure = test.failure, deliveryFailures >= 2 {
            return card(.error, "Large transfers are failing",
                        "A 2 MB test over \(test.host) failed: \(failure). Devices may be missing data without showing an error.",
                        .restartServer, "Restart")
        }
        if let latest = recent.last {
            let count = recent.count
            // Ones that keep coming after the server was restarted for them are past
            // what a restart fixes.
            let persisting = lastFaultRestart.map { restart in recent.lazy.filter { $0.kind.restartMayHelp && $0.date > restart }.count >= FaultLedger.burstCount } ?? false
            return card(persisting ? .error : .warning,
                        "\(count) problem\(count == 1 ? "" : "s") in the last day",
                        "Latest, \(latest.date.relative): \(latest.message)" + (count > 1 ? " The Activity page has the rest." : ""),
                        .dismissFaults, "Dismiss")
        }
        guard activeHTTPSPort != nil else { return card(.working, "Waiting for the server…", nil, nil, nil) }
        guard let test = deliveryTest else { return card(.working, "Testing…", nil, nil, nil) }
        // One failure is retried before it counts.
        if test.failure != nil { return card(.working, "Testing again…", nil, nil, nil) }
        let over = test.host == "127.0.0.1" ? "on this Mac" : "over \(test.host)"
        return card(.ok, "Responses arrive in full",
                    "A 2 MB test transfer \(over) arrived intact \(test.date.relative). Cut-off responses and unexpected errors show here.",
                    .testDelivery, "Test Now")
    }
}

// MARK: - Helpers

public enum PortFinder {
    public static func isFree(_ port: UInt16) -> Bool {
        let socketFD = socket(AF_INET6, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return false }
        defer { close(socketFD) }
        var no: Int32 = 0
        var yes: Int32 = 1
        unsafe setsockopt(socketFD, IPPROTO_IPV6, IPV6_V6ONLY, &no, socklen_t(MemoryLayout<Int32>.size))
        // SO_REUSEADDR ignores connections lingering in TIME_WAIT, but still fails against a live listener.
        unsafe setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_any
        let result = unsafe withUnsafePointer(to: &address) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        return result == 0
    }

    public static func nextFree(after port: UInt16, avoiding: Set<UInt16> = []) -> UInt16 {
        var candidate = port
        for _ in 0..<200 {
            candidate = candidate >= 65_000 ? 8_000 : candidate + 1
            if !avoiding.contains(candidate), isFree(candidate) { return candidate }
        }
        return port
    }
}

/// A synchronous HTTPS GET to the local server that trusts only CalShare's authority.
enum SelfProbe: Loggable {
    static let logTag = "[SelfProbe]"
    static let answer = "CalShare is running."

    /// Asks the setup listener for a sign of life. Straight over TCP: App Transport Security
    /// would refuse it to URLSession.
    static func plain(port: UInt16, token: String, timeout: TimeInterval = 10) -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        let semaphore = DispatchSemaphore(value: 0)
        let ok = Locked(false)
        let reason = Locked("no answer within \(Int(timeout)) s")
        connection.stateUpdateHandler = { if case .failed(let error) = $0 { reason.withLock { $0 = "\(error)" }; semaphore.signal() } }
        connection.start(queue: DispatchQueue(label: "CalShare.SetupProbe"))
        connection.send(content: Data("GET / HTTP/1.1\r\nHost: localhost\r\n\(tokenHeader): \(token)\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        connection.receive(minimumIncompleteLength: 12, maximumLength: 4_096) { data, _, _, _ in
            ok.withLock { $0 = data?.starts(with: Data("HTTP/1.1 200".utf8)) == true }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        if !ok.current { log("Checking the setup service on port \(port) failed: \(reason.current)", level: .warning) }
        return ok.current
    }

    static let deliveryPath = "/.calshare/delivery-test"
    static let tokenHeader = "X-CalShare-Probe"
    /// Larger than the listing that once arrived cut off. Patterned, so a piece that arrives
    /// out of place doesn't match either.
    static let deliveryBody: Data = {
        var state: UInt32 = 0x9E37_79B9
        return Data((0..<(2 * 1024 * 1024)).map { _ in
            state ^= state << 13; state ^= state >> 17; state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
    }()
    static let deliveryResponse = HTTPResponse(status: 200, headers: HTTPHeaders([("Content-Type", "application/octet-stream"),
                                                                                  ("Cache-Control", "no-store")]),
                                               body: deliveryBody)

    /// Downloads the test body; nil when every byte arrived, otherwise what went wrong.
    static func delivery(host: String, port: UInt16, authorityDER: Data, token: String, timeout: TimeInterval = 30) -> String? {
        guard let authority = SecCertificateCreateWithData(nil, authorityDER as CFData),
              let url = URL(string: "https://\(host.contains(":") ? "[\(host)]" : host):\(port)\(deliveryPath)") else { return "the test couldn't be set up" }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration, delegate: Delegate(authority: authority), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: tokenHeader)
        let semaphore = DispatchSemaphore(value: 0)
        let failure = Locked<String?>("it timed out")
        session.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            let expected = deliveryBody.count
            failure.withLock {
                if let error { $0 = error.localizedDescription }
                else if status != 200 { $0 = "status \(status.map(String.init) ?? "none")" }
                else if let data, data.count != expected {
                    $0 = "\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(expected), countStyle: .file)) arrived"
                } else if data != deliveryBody { $0 = "the bytes that arrived didn't match what was sent" }
                else { $0 = nil }
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 1)
        return failure.current
    }

    final class Delegate: NSObject, URLSessionDelegate, @unchecked Sendable {
        let authority: SecCertificate
        init(authority: SecCertificate) { self.authority = authority }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let trust = challenge.protectionSpace.serverTrust else { completionHandler(.cancelAuthenticationChallenge, nil); return }
            SecTrustSetAnchorCertificates(trust, [authority] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    static func run(host: String = "127.0.0.1", port: UInt16, authorityDER: Data, token: String = "", timeout: TimeInterval = 10) -> Bool {
        guard let authority = SecCertificateCreateWithData(nil, authorityDER as CFData),
              let url = URL(string: "https://\(host.contains(":") ? "[\(host)]" : host):\(port)/") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration, delegate: Delegate(authority: authority), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let semaphore = DispatchSemaphore(value: 0)
        let ok = Locked(false)
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: tokenHeader)
        let reason = Locked("no answer within \(Int(timeout)) s")
        session.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            ok.withLock { $0 = status == 200 }
            // The reason macOS gives is under its own error: a refused, reset, or unanswered connection.
            reason.withLock { $0 = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code), \((($0 as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain) \($0.code) \($0.userInfo)" } ?? $0.localizedDescription)" } ?? "status \(status ?? 0)" }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 1)
        if !ok.current { log("Checking \(host):\(port) failed: \(reason.current)", level: .warning) }
        return ok.current
    }
}

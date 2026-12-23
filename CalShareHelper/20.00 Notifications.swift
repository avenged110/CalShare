// MARK: - Notifications.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Notification Center alerts for problems that last. A component that stays at warning or
// error for half a minute posts one notification; it posts again only after it has been
// healthy in between. Brief blips (a listener restarting itself, a network change being
// rechecked) never reach Notification Center. Nothing is posted before setup is finished.
// CalShare Helper posts them, so they arrive whether or not CalShare is open.

import AppKit
import CalShareCore
import UserNotifications

@MainActor
final class ProblemNotifier: NSObject, UNUserNotificationCenterDelegate, Loggable {
    nonisolated static let logTag = "[Notify]"

    /// How long a problem must last before it is worth interrupting someone.
    static let grace: TimeInterval = 30

    /// When each component's current problem began, and whether it has been announced.
    private var problems: [String: (since: SuspendingClock.Instant, notified: Bool)] = [:]
    private var authorizationRequested = false
    var onOpen: (() -> Void)?
    var dashboardIsInFront: (() -> Bool)?

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        Self.logSettings()
    }

    /// Asks for permission once; macOS remembers the answer, so later calls are free.
    func requestAuthorization() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            let message = error.map { "Authorization failed: \($0.localizedDescription)" } ?? "Authorization \(granted ? "granted" : "declined")"
            Self.log(message)
            Self.logSettings()
        }
    }

    /// Posting succeeds even when macOS then shows nothing, so what it allows is logged as well.
    nonisolated private static func logSettings() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            func name(_ setting: UNNotificationSetting) -> String { setting == .enabled ? "on" : setting == .disabled ? "off" : "not supported" }
            let status = switch settings.authorizationStatus {
            case .notDetermined: "not asked yet"
            case .denied: "denied"
            case .authorized: "allowed"
            default: "status \(settings.authorizationStatus.rawValue)"
            }
            log("Notifications: \(status); alerts \(name(settings.alertSetting)), sounds \(name(settings.soundSetting)), Notification Center \(name(settings.notificationCenterSetting))")
        }
    }

    nonisolated private static func add(_ content: UNNotificationContent, as id: String) {
        let title = content.title
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            if let error { log("Couldn't post “\(title)”: \(error)", level: .warning) } else { log("Posted “\(title)” (\(id))") }
        }
    }

    /// Called every few seconds with the latest health.
    func update(_ configuration: ServerConfiguration, _ health: [ComponentHealth]) {
        // Asked for as soon as setup is finished, the moment notifications become useful.
        if configuration.setupCompleted, configuration.notifyAboutProblems { requestAuthorization() }
        Self.isWanted.withLock { $0 = configuration.setupCompleted && configuration.notifyAboutProblems }
        guard configuration.setupCompleted, configuration.notifyAboutProblems else {
            problems = [:]
            return
        }
        // Counts only while the Mac is awake: what lasted through a night's sleep, such as having
        // no network, is usually over a moment after waking.
        let now = SuspendingClock.now
        // The stall is posted straight from the watchdog (`postStall`), not from here.
        let failing = Dictionary(uniqueKeysWithValues: health.filter { $0.state >= HealthState.warning }.map { ($0.id, $0) })
        problems = problems.filter { failing[$0.key] != nil }
        for (id, item) in failing {
            var problem = problems[id] ?? (now, false)
            if !problem.notified, now - problem.since >= .seconds(Self.grace) {
                post(item)
                problem.notified = true
            }
            problems[id] = problem
        }
    }

    nonisolated private static let stallID = "problem.supervisor"
    /// Whether notifications are wanted, as of the last update; readable without the Supervisor.
    nonisolated private static let isWanted = Locked(false)

    /// Posted when the server isn't responding and restarting the helper didn't help. From the
    /// watchdog's side, so it gets out even while the main thread is stuck too. Before setup,
    /// nothing is posted, as with every other problem.
    nonisolated static func postStall() {
        guard isWanted.current else { return }
        let content = UNMutableNotificationContent()
        content.title = "CalShare Helper Isn't Responding"
        content.body = "Devices may not be able to sync, and restarting it didn't help. Restarting this Mac may fix it."
        content.sound = .default
        add(content, as: stallID)
    }

    /// Posted before the server starts, so whether notifications are wanted isn't known yet
    /// except from the saved settings.
    func postRepeatedCrashes() {
        let saved = (try? Data(contentsOf: CalSharePaths.helper.configuration)).flatMap { try? JSONDecoder().decode(ServerConfiguration.self, from: $0) }
        guard let saved, saved.setupCompleted, saved.notifyAboutProblems else { return }
        let content = UNMutableNotificationContent()
        content.title = "CalShare Helper Keeps Quitting"
        content.body = "Devices can't sync while it isn't running. It will keep trying to start again."
        content.sound = .default
        Self.add(content, as: "problem.crashes")
    }

    nonisolated static func withdrawStall() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [stallID])
    }

    private func post(_ item: ComponentHealth) {
        requestAuthorization()
        let content = UNMutableNotificationContent()
        let (title, body) = Self.text(for: item)
        content.title = title
        content.body = body
        content.sound = item.state == .error ? .default : nil
        // One notification per component: a newer one replaces the older.
        Self.add(content, as: "problem.\(item.id)")
    }

    /// A notification says what is wrong and what it means for the devices, briefly. The
    /// specifics (addresses, ports, errors) stay on the dashboard, which the notification opens.
    static func text(for item: ComponentHealth) -> (title: String, body: String) {
        switch item.id {
        case "server":
            ("Calendar & Contacts Server Stopped", "Devices can't sync with CalShare until the server is running again.")
        case "setup" where item.fix == .restartBonjour:
            ("Bonjour Discovery Stopped", "Configured devices will keep syncing, and new ones can still be set up from the Devices page. Applications that search the network won't find CalShare.")
        case "setup":
            ("Device Setup Unavailable", "Other Macs, iPhones, and iPads can't be set up until the setup service is running again.")
        case "certificate" where item.fix == .trustOnThisMac:
            ("Certificate Not Trusted", "Calendar and Contacts on this Mac can't sync with CalShare until its certificate is trusted.")
        case "certificate":
            ("Secure Connection Problem", "Devices can't sync with CalShare until its certificate is fixed.")
        case "access":
            ("Incoming Connections Blocked", "Other devices can't sync with CalShare until incoming connections are allowed.")
        case "delivery" where item.fix == .restartServer:
            ("Devices May Be Missing Data", "Large transfers from CalShare aren't arriving intact, so devices may not have everything.")
        case "delivery":
            ("Problem Noticed", "CalShare noticed a problem that may keep a device from getting everything. CalShare's Dashboard has details.")
        case "network" where item.summary == Supervisor.tailscaleDisconnected:
            ("Tailscale Isn't Connected", "Other devices can't sync with CalShare until Tailscale is connected on this Mac.")
        case "network" where item.state == .error:
            ("This Mac's IP Address Changed", "Other devices can't sync with CalShare until they can reach it again. CalShare's Dashboard shows how to fix it.")
        case "network":
            ("No Local Network Connection", "Other devices can't sync with CalShare until this Mac reconnects to the network.")
        case "database" where item.summary == Supervisor.diskAlmostFull:
            ("Disk Almost Full", "Once this Mac's disk is full, CalShare can't save changes from devices or back them up.")
        case "database" where item.summary == Supervisor.diskFull:
            ("Disk Full", "CalShare can't save changes from devices until there's room on this Mac's disk.")
        case "database" where item.summary == Supervisor.databaseReadOnly:
            ("Changes Can't Be Saved", "Devices can still read from CalShare, but it can't save their changes until the problem is fixed.")
        case "database" where item.summary == Supervisor.databaseEmptied:
            ("Database Lost", "The database couldn't be used and there was no backup. Before setting anything up again, read CalShare's Dashboard.")
        case "database" where item.summary == Supervisor.databaseSalvaged:
            ("Database Recovered", "The database was damaged and there was no backup, so some items may be missing.")
        case "database" where item.state == .warning:
            ("Database Restored from Backup", "Each device syncs again in full to match the restored data.")
        case "database":
            ("Database Problem", "Devices can't sync with CalShare until the database is repaired.")
        case "backups" where item.state == .warning:
            ("Backups Are Out of Date", "CalShare hasn't backed up recent changes in over three days.")
        case "backups":
            ("Backup Failed", "Recent changes aren't backed up yet.")
        case "accounts" where item.fix == .clearLockouts:
            ("Address Blocked", "A device was blocked after repeated failed sign-in attempts.")
        case "accounts":
            ("No Accounts", "Devices can't sync with CalShare until an account is created.")
        default:
            (item.title, item.summary)
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// While the dashboard is in front, it already shows the problem.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let isInFront = await MainActor.run { dashboardIsInFront?() ?? false }
        if isInFront { Self.log("Not shown, as the dashboard is in front: “\(notification.request.content.title)”") }
        return isInFront ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        Self.log("The user opened “\(response.notification.request.content.title)”")
        await MainActor.run { onOpen?() }
    }
}

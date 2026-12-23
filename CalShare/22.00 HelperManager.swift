// MARK: - HelperManager.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// CalShare Helper as the app sees it: a login agent, registered through SMAppService, that runs
// the server whether or not CalShare is open. This keeps it registered, running, and from the
// same copy of CalShare, and hands it the data of versions that had no helper.

import AppKit
import CalShareCore
import Observation
import ServiceManagement

@MainActor
@Observable
final class HelperManager: Loggable {
    nonisolated static let logTag = "[HelperManager]"

    enum State: Equatable {
        case starting, running
        /// It crashed several times and waits until then.
        case paused(until: Date)
        /// Turned off in CalShare's own settings.
        case turnedOff
        /// Turned off in System Settings.
        case needsApproval
        /// CalShare was updated while it was open, and the helper is already the new one.
        case appOutdated
        /// The running helper is another copy's, or an older CalShare is open; if `isOpen`, it has to quit first.
        case otherCopy(isOpen: Bool)
        case failed(String)
        /// It had data before, and now has none. It isn't started with an empty server unasked.
        case dataMissing
    }

    private(set) var state = State.starting
    /// Since when the server hasn't been responding, if it isn't.
    private(set) var stalledSince: Date?
    /// Since when the helper has been running, as it said when it last connected.
    private(set) var runningSince: Date?
    @ObservationIgnored let connection: HelperConnection
    /// Called when the helper took over an older version's data, or left some aside.
    @ObservationIgnored var onHandover: ((DataHandover.Outcome) -> Void)?
    @ObservationIgnored var onShowOverview: (() -> Void)?

    @ObservationIgnored private var working: Task<Void, Never>?
    @ObservationIgnored private var handoverChecked = false
    /// Registering again drops every device's connection for a moment, so if it doesn't help it
    /// isn't done over and over.
    /// On a clock that nobody can set back, or a wrong date could hold this off for years.
    @ObservationIgnored private var nextRepair: ContinuousClock.Instant?
    @ObservationIgnored private var lastRepair: ContinuousClock.Instant?
    @ObservationIgnored private var repairs = 0
    /// A handover that failed copied everything, perhaps onto a full disk, so it waits as well.
    @ObservationIgnored private var nextHandover: ContinuousClock.Instant?
    /// For the debug log.
    @ObservationIgnored private var lastStatus: SMAppService.Status?
    /// Set once CalShare removes the helper as it quits, so that nothing registers it again.
    @ObservationIgnored private var isLeaving = false
    /// The helper this copy came with, read at launch: after an update, the one on disk is newer,
    /// and may not understand this copy.
    @ObservationIgnored private let expected: Data?
    /// Read at launch too: while CalShare is being replaced, what's on disk is unfinished.
    @ObservationIgnored private let isSignedCorrectly: Bool

    nonisolated static let identity = HelperIdentity(app: Bundle.main.bundleIdentifier ?? "app.CalShare")
    nonisolated static let helperURL = Bundle.main.bundleURL.appendingPathComponent(HelperIdentity.bundlePath, isDirectory: true)
    // SMAppService isn't Sendable; made where it's used.
    nonisolated private static var service: SMAppService { .agent(plistName: identity.propertyList) }

    init(onChange: @escaping @Sendable () -> Void, onShowOverview: @escaping @Sendable () -> Void) {
        // Read before an update can replace this copy on disk.
        _ = CodeIdentity.own
        expected = CodeIdentity.uniqueID(at: Self.helperURL)
        isSignedCorrectly = CalSharePaths.isSandboxed && CodeIdentity.isSandboxed(at: Self.helperURL)
        connection = HelperConnection(service: Self.identity.service,
                                      requirement: { CodeIdentity.requirement(for: Self.identity.helper, at: Self.helperURL) },
                                      onChange: onChange, onShowOverview: onShowOverview)
    }

    var isRunning: Bool { state == .running }
    /// Whether the last report may still hold: a server runs, though not one this copy can use.
    var serverMayRun: Bool {
        switch state {
        case .running, .appOutdated, .otherCopy: true
        default: false
        }
    }

    // MARK: Keeping it running

    /// Makes sure the helper runs, is this copy's, and has its data. Calls while one is under
    /// way wait for that one.
    func ensureRunning() async {
        if let working { return await working.value }
        let task = Task { await check() }
        working = task
        await task.value
        working = nil
    }

    private func check() async {
        guard !isLeaving else { return }
        guard Preferences.helperEnabled else { return set(.turnedOff) }
        // macOS runs a quarantined application from a random, temporary place until it's moved,
        // and a login agent registered from there is gone at the next launch.
        guard !Bundle.main.bundlePath.contains("/AppTranslocation/") else {
            return set(.failed("Move CalShare to the Applications folder, then open it from there."))
        }
        guard isSignedCorrectly else {
            return set(.failed("This copy of CalShare wasn't signed correctly. Install it again."))
        }
        switch await status() {
        case .requiresApproval: return set(.needsApproval)
        case .enabled:
            // Patiently: at login everything is slow, and a helper that's only slow is better
            // left alone than restarted.
            switch await greet(timeouts: [5, 15]) {
            case .answered(let hello):
                // Its CalShare was moved here, or is another copy that may be deleted, and the
                // helper would stop with it.
                guard let path = hello.path, !Self.isSameFile(path, Self.helperURL.path), Self.isOnDisk, !Self.anotherCopyIsOpen, mayRepair() else {
                    return await accept(hello)
                }
                log("The helper runs from where CalShare was before; registering it from here")
                await register(again: true)
            case .otherCopy:
                if await Self.isOutdated() { return set(.appOutdated) }
                // Two open copies of CalShare would otherwise replace each other's helper for good.
                guard !Self.anotherCopyIsOpen else { return set(.otherCopy(isOpen: true)) }
                guard mayRepair() else { return set(.otherCopy(isOpen: false)) }
                log("The helper that's running is from another copy; replacing it")
                await register(again: true)
            case .silent:
                guard mayRepair() else { return set(.failed("It isn't answering. CalShare keeps trying to restart it.")) }
                // Registering alone doesn't clear what macOS remembers of a copy that was deleted.
                log("The helper isn't answering; registering it again", level: .warning)
                await register(again: true)
            }
        default: await register(again: false)
        }
    }

    /// At once the first time, then after longer and longer waits, until ten minutes go by
    /// without one.
    private func mayRepair() -> Bool {
        let now = ContinuousClock.now
        if let nextRepair, now < nextRepair { return false }
        if let lastRepair, now - lastRepair > .seconds(600) { repairs = 0 }
        repairs += 1
        lastRepair = now
        nextRepair = now + .seconds(min(600, 15 * pow(2, Double(min(repairs, 6)))))
        return true
    }

    private enum Greeting { case answered(HelperHello), otherCopy, silent }

    private func greet(timeouts: [TimeInterval]) async -> Greeting {
        var starting = 0, attempt = 0
        while attempt < timeouts.count, !isLeaving {
            do {
                let hello = try await connection.hello(timeout: timeouts[attempt])
                log("The helper says: \(hello.phase), \(hello.uniqueID == expected ? "this copy's" : "from another copy")\(hello.path.map { ", at \($0)" } ?? "")\(hello.stalledSince.map { ", server not responding since \($0)" } ?? "")")
                if hello.opensOverview { onShowOverview?() }
                if hello.phase == .starting, hello.uniqueID == expected, starting < 100 {
                    starting += 1
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                return hello.uniqueID == expected ? .answered(hello) : .otherCopy
            } catch HelperError.untrusted {
                return .otherCopy
            } catch is DecodingError {
                // Another version, speaking differently.
                return .otherCopy
            } catch {
                log("No answer from the helper: \(error)", level: .warning)
            }
            attempt += 1
            if attempt < timeouts.count { try? await Task.sleep(for: .seconds(1)) }
        }
        return .silent
    }

    private func register(again: Bool) async {
        // A problem on screen stays until there's something new to say.
        switch state {
        case .failed, .dataMissing, .paused, .otherCopy: break
        default: set(.starting)
        }
        log("Registering CalShare Helper\(again ? " again" : "")")
        guard Self.isOnDisk else { return set(.failed("CalShare was moved or deleted while it was open. Quit it, then open it again.")) }
        connection.close()
        if again {
            do { try await Self.service.unregister() } catch { log("Unregistering failed: \(error)", level: .warning) }
        }
        var reason = "macOS didn't start it."
        // Right after unregistering, this can fail for a moment.
        for attempt in 1...8 {
            // Turned off meanwhile.
            guard Preferences.helperEnabled, !isLeaving else { return set(.turnedOff) }
            do { try await Task.detached { try Self.service.register() }.value } catch {
                reason = error.localizedDescription
                log("Registering failed (\(attempt)): \(error)", level: .warning)
            }
            switch await status() {
            case .requiresApproval: return set(.needsApproval)
            case .enabled:
                switch await greet(timeouts: [5, 5, 5, 10, 15]) {
                case .answered(let hello): return await accept(hello)
                case .otherCopy: return set(.otherCopy(isOpen: false))
                case .silent: return set(.failed("It isn't answering. CalShare will try again."))
                }
            default: try? await Task.sleep(for: .milliseconds(500))
            }
        }
        set(.failed(reason))
    }

    private func accept(_ hello: HelperHello) async {
        stalledSince = hello.stalledSince
        if runningSince != hello.startedAt { runningSince = hello.startedAt }
        if hello.debugLogging != Preferences.loggingEnabled { await matchDebugLogging() }
        if case .paused(let until) = hello.phase { return set(.paused(until: until)) }
        guard hello.phase != .starting else { return set(.failed("It's taking long to start.")) }
        if hello.phase == .awaitingData, Preferences.helperHasServed, !DataHandover.holdsData(.standard) { return set(.dataMissing) }
        // Also when it's serving already: an earlier handover may have been cut short.
        // With another copy open, that waits: nothing the server needs depends on it.
        if hello.phase == .awaitingData || (!handoverChecked && !Self.anotherCopyIsOpen) {
            if hello.phase == .awaitingData, let nextHandover, ContinuousClock.now < nextHandover, case .failed = state { return }
            do {
                // An older version that's still open would go on changing its data.
                guard !Self.anotherCopyIsOpen else { return set(.otherCopy(isOpen: true)) }
                let connection = connection
                let outcome = try await Task.detached { try await DataHandover.run(from: .standard, to: connection, hello: hello) }.value
                handoverChecked = true
                log("Handover: \(outcome)")
                if outcome != .nothing { onHandover?(outcome) }
            } catch {
                log("Handing over the data failed: \(error)", level: .error)
                let reason = HelperError.text(for: error)
                if hello.phase == .awaitingData {
                    nextHandover = .now + .seconds(60)
                    return set(.failed("Your data couldn't be moved to it, and is unchanged where it was. \(reason)"))
                }
                // The server has its data; only tidying up failed, and is tried at the next launch.
                handoverChecked = true
            }
        }
        Preferences.helperHasServed = true
        set(.running)
    }

    /// Lets the server start with nothing, after its data went missing.
    func startOver() { Preferences.helperHasServed = false }

    /// The app's setting is the one that counts; the helper has to be told, as it can't read it.
    /// If it can't be reached, it's told at the next hello.
    func matchDebugLogging() async {
        do { try await connection.setDebugLogging(Preferences.loggingEnabled) } catch { log("Couldn't pass on the debug logging setting: \(error)", level: .warning) }
    }

    /// The user asked, so nothing waits for its turn.
    func tryAgain() async {
        nextRepair = nil
        nextHandover = nil
        await ensureRunning()
    }

    func noteAnswer() { if stalledSince != nil { stalledSince = nil } }

    // MARK: Turning it off

    func setEnabled(_ enabled: Bool) async {
        log("The user turned the helper \(enabled ? "on" : "off")")
        Preferences.helperEnabled = enabled
        if enabled { return await tryAgain() }
        // Ends a wait for an answer that would hold this up.
        connection.close()
        if let working { await working.value }
        // Turned on again meanwhile.
        guard !Preferences.helperEnabled else { return }
        await unregister()
        guard !Preferences.helperEnabled else { return await tryAgain() }
        set(.turnedOff)
    }

    /// Turns the helper off as CalShare quits, until it's opened again.
    func leave() async {
        isLeaving = true
        // Ends a wait for an answer that would hold this up.
        connection.close()
        if let working { await working.value }
        await unregister()
    }

    /// launchd ends the helper, which stops the server and backs up first. Its data stays.
    private func unregister() async {
        connection.close()
        do { try await Self.service.unregister() } catch { log("Unregistering failed: \(error)", level: .warning) }
    }

    private func set(_ new: State) {
        guard state != new else { return }
        state = new
        log("State: \(new)")
    }

    // MARK: What macOS says

    private static var anotherCopyIsOpen: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: identity.app).contains { $0 != .current }
    }

    private func status() async -> SMAppService.Status {
        let status = await Self.status()
        if status != lastStatus { log("macOS says the helper is \(Self.name(status))") }
        lastStatus = status
        return status
    }

    nonisolated static func name(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "not allowed in Login Items"
        case .notFound: "not found"
        @unknown default: "in state \(status.rawValue)"
        }
    }

    /// Where the helper keeps its debug log, in a container only it can read. Both
    /// containers are in the same folder, and in the sandbox the home folder is CalShare's own.
    static var logURL: URL {
        // …/Library/Containers/app.CalShare/Data
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent().deletingLastPathComponent()
        return containers.appendingPathComponent("\(identity.helper)/Data/Library/Application Support/CalShare Helper.log")
    }

    /// Asked off the main thread: it's a round trip to another process.
    nonisolated private static func status() async -> SMAppService.Status { await Task.detached { service.status }.value }

    private static var isOnDisk: Bool { FileManager.default.fileExists(atPath: helperURL.path) }

    private static func isSameFile(_ one: String, _ other: String) -> Bool {
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        return resolved(one) == resolved(other)
    }

    /// Whether this copy of CalShare has been replaced on disk since it was opened.
    nonisolated private static func isOutdated() async -> Bool {
        await Task.detached {
            guard let onDisk = CodeIdentity.uniqueID(at: Bundle.main.bundleURL), let own = CodeIdentity.own else { return false }
            return onDisk != own
        }.value
    }
}

/// What to tell the user while the helper isn't running as it should.
struct HelperProblem: Equatable {
    var state: HealthState
    var summary: String
    var detail: String
    var action: Action?
    var actionTitle: String?

    enum Action { case tryAgain, startOver, turnOn, openLoginItems, quit }

    init?(_ state: HelperManager.State, stalledSince: Date?) {
        switch state {
        case .starting:
            return nil
        case .running:
            guard let stalledSince else { return nil }
            self.init(state: .error, summary: "Not responding since \(stalledSince.formatted(date: .omitted, time: .shortened))",
                      detail: "The status shown may be out of date, and devices may not be able to sync. CalShare Helper restarts itself if this lasts.")
        case .paused(let until):
            self.init(state: .error, summary: "Keeps quitting unexpectedly",
                      detail: "Devices can't sync until it's running. It tries again at \(until.formatted(date: .omitted, time: .standard)).")
        case .turnedOff:
            self.init(state: .warning, summary: "Turned off",
                      detail: "Devices can't sync while CalShare Helper is off. Your data is kept.", action: .turnOn, actionTitle: "Turn On")
        case .needsApproval:
            self.init(state: .error, summary: "Not allowed to run",
                      detail: "Devices can't sync until CalShare is turned on under “Allow in the Background” in System Settings › General › Login Items & Extensions.",
                      action: .openLoginItems, actionTitle: "Open Login Items")
        case .appOutdated:
            self.init(state: .warning, summary: "CalShare was updated",
                      detail: "Devices still sync. Quit CalShare and open it again to use the new version.", action: .quit, actionTitle: "Quit CalShare")
        case .otherCopy(isOpen: true):
            self.init(state: .warning, summary: "Another copy of CalShare is open", detail: "Quit it, and this copy continues by itself.")
        case .otherCopy(isOpen: false):
            self.init(state: .warning, summary: "Belongs to another copy of CalShare",
                      detail: "This copy will try again to replace it with its own. Keep only one copy of CalShare on this Mac.", action: .tryAgain, actionTitle: "Try Again")
        case .dataMissing:
            self.init(state: .error, summary: "Its data is missing",
                      detail: "Devices can't sync. If you have a backup of this Mac, quit CalShare and restore the folder “\(HelperManager.identity.helper)” in Library › Containers. Otherwise, start over with an empty server.",
                      action: .startOver, actionTitle: "Start Over…")
        case .failed(let reason):
            self.init(state: .error, summary: "Not running", detail: "Devices can't sync until it is. \(reason)", action: .tryAgain, actionTitle: "Try Again")
        }
    }

    private init(state: HealthState, summary: String, detail: String, action: Action? = nil, actionTitle: String? = nil) {
        self.state = state
        self.summary = summary
        self.detail = detail
        self.action = action
        self.actionTitle = actionTitle
    }
}

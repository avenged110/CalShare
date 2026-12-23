// MARK: - HelperApp.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// CalShare Helper: a faceless application inside CalShare.app that runs the server as the user,
// whether or not CalShare is open. launchd starts it at login and again whenever it ends without
// being asked to. It keeps itself healthy in the ways the Supervisor can't:
//   • launchd notices a crash but not a hang. If the Supervisor or the main thread stops
//     responding for two minutes, the helper ends itself, at most hourly, and is started afresh.
//   • Several crashes in a row make it wait before starting the server again.
//   • When CalShare is updated or moved while it runs, it restarts as the new copy.
//   • When it's asked to quit it stops the server properly first, and then ends by the signal it
//     was sent, so that launchd starts it again.

import AppKit
import CalShareCore

@main
enum HelperApp {
    static func main() {
        // Read before anything can replace this copy on disk.
        _ = CodeIdentity.own
        let delegate = HelperDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.prohibited)
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}

final class HelperDelegate: NSObject, NSApplicationDelegate, Loggable {
    nonisolated static let logTag = "[HelperApp]"

    /// CalShare.app, which holds this application in Contents/Library/LoginItems.
    nonisolated static let appURL = (0..<4).reduce(Bundle.main.bundleURL) { url, _ in url.deletingLastPathComponent() }
    nonisolated private static let identity = HelperIdentity(app: Bundle.main.object(forInfoDictionaryKey: "CalShareAppIdentifier") as? String ?? "app.CalShare")
    nonisolated private static let guardURL = CalSharePaths.standard.base.appendingPathComponent("restarts.json")
    /// The debug logging setting, kept here so that logging never waits on the Supervisor.
    nonisolated private static let debugLogging = Locked(false)

    private var service: HelperService?
    private var listener: NSXPCListener?
    private var notifier: ProblemNotifier?
    private var timers: [any DispatchSourceTimer] = []
    private var termination: (any DispatchSourceSignal)?
    nonisolated private let ending = Locked(false)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened by hand rather than by launchd, it has no service to offer. CalShare is what
        // was wanted.
        guard ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == Self.identity.helper else {
            NSWorkspace.shared.openApplication(at: Self.appURL, configuration: .init()) { @Sendable _, _ in exit(0) }
            return
        }
        // With success, so launchd doesn't start it again; the app says what's wrong.
        guard CalSharePaths.isSandboxed else {
            NSLog("CalShare Helper isn't sandboxed, so it won't run.")
            exit(0)
        }
        let paths = CalSharePaths.helper
        Self.readLoggingSetting(paths)
        Logger.bootstrap(Diagnostics.logger(fileName: "CalShare Helper.log", isEnabled: { HelperDelegate.debugLogging.current }, observer: Supervisor.logObserver))
        Logger.prepareLogDirectory()
        Diagnostics.logExceptions()
        Diagnostics.logLaunch()
        Diagnostics.logSystemEvents()

        var history = HelperGuard.load(from: Self.guardURL)
        log("Before this: \(history.summary)")
        let (pause, wasForced) = history.begin()
        history.save(to: Self.guardURL)
        if pause > 0 { log("Too many failures in a row; waiting \(Int(pause)) s", level: .warning) }

        let notifier = ProblemNotifier()
        self.notifier = notifier
        var actions = HelperService.Actions()
        actions.reveal = { url in Task { @MainActor in NSWorkspace.shared.open(url) } }
        actions.revealLog = {
            Logger.prepareLogDirectory()
            Task { @MainActor in NSWorkspace.shared.activateFileViewerSelecting([Logger.safeLogFileURL]) }
        }
        actions.debugLogging = { on in Self.setDebugLogging(on) }
        actions.erased = {
            Self.debugLogging.withLock { $0 = false }
            Logger.shutdownLoggingBlocking()
            try? FileManager.default.removeItem(at: Logger.safeLogFileURL)
        }
        actions.started = { supervisor in Self.watch(supervisor, notifier: notifier, wasForced: wasForced) }
        let service = HelperService(paths: paths, requirement: CodeIdentity.requirement(for: Self.identity.app, at: Self.appURL), actions: actions)
        self.service = service
        notifier.dashboardIsInFront = { [weak service] in service?.dashboardIsInFront ?? false }
        notifier.onOpen = { [weak service] in
            service?.showOverview()
            NSWorkspace.shared.openApplication(at: Self.appURL, configuration: .init())
        }

        termination = Self.terminationHandler(service, ending)
        // Before the first request, so the answer to it is never that there's nothing yet.
        if pause > 0 {
            service.pause(until: Date().addingTimeInterval(pause))
            notifier.postRepeatedCrashes()
        } else {
            service.resume()
        }
        let listener = NSXPCListener(machServiceName: Self.identity.service)
        listener.delegate = service
        listener.resume()
        self.listener = listener
        startChecks(service)
    }

    /// A polite request to quit would end it with success, and launchd would leave it down.
    /// This way it ends like any other time it's asked to.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard service != nil else { return .terminateNow }
        log("macOS asked it to quit")
        kill(getpid(), SIGTERM)
        return .terminateLater
    }

    // MARK: The Supervisor

    /// Everything the helper does with a running Supervisor besides serving the app.
    nonisolated private static func watch(_ supervisor: Supervisor, notifier: ProblemNotifier, wasForced: Bool) {
        // What an earlier run said about itself is over.
        ProblemNotifier.withdrawStall()
        if wasForced { supervisor.record(.warning, "The server stopped responding, so CalShare Helper restarted itself.") }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "CalShare.Helper.Health", qos: .utility))
        // The notifier needs a sense of time, and some states change without an update.
        timer.schedule(deadline: .now() + 2, repeating: 15, leeway: .seconds(3))
        let changes = Locked(Diagnostics.HealthChanges())
        timer.setEventHandler { [weak supervisor] in
            guard let supervisor, supervisor.stalledSince == nil else { return }
            let (configuration, health) = supervisor.healthReport()
            changes.withLock { $0.log(health) }
            Task { @MainActor in notifier.update(configuration, health) }
        }
        timer.resume()
        healthTimer.withLock { $0 = Timer(source: timer) }
    }

    private struct Timer: @unchecked Sendable { let source: any DispatchSourceTimer }
    nonisolated private static let healthTimer = Locked<Timer?>(nil)

    /// The setting as saved, before there's a Supervisor to ask. Without any settings, it's on
    /// until CalShare says otherwise: taking over an older version's data is what comes next, and
    /// the one thing a log would be missed for.
    nonisolated private static func readLoggingSetting(_ paths: CalSharePaths) {
        let saved = (try? Data(contentsOf: paths.configuration)).flatMap { try? JSONDecoder().decode(ServerConfiguration.self, from: $0) }
        debugLogging.withLock { $0 = saved?.debugLogging ?? true }
        isUndecided.withLock { $0 = saved == nil }
    }

    /// Whether the log was turned on without being asked for.
    nonisolated private static let isUndecided = Locked(false)

    nonisolated private static func setDebugLogging(_ on: Bool) {
        let wasUndecided = isUndecided.withLock { undecided in defer { undecided = false }; return undecided }
        let was = debugLogging.withLock { current in defer { current = on }; return current }
        guard was != on else { return }
        if on { return Diagnostics.logLaunch() }
        Diagnostics.flushLog()
        if wasUndecided { try? FileManager.default.removeItem(at: Logger.safeLogFileURL) }
    }

    // MARK: Ending

    /// Asked to quit: by launchd at logout, by an update, or by Activity Monitor.
    /// Nonisolated, like everything here that another queue calls: a closure written in a
    /// main-actor method belongs to the main actor, and running it elsewhere is a crash.
    nonisolated private static func terminationHandler(_ service: HelperService, _ ending: Locked<Bool>) -> any DispatchSourceSignal {
        // A handler that does nothing, rather than SIG_IGN, which would be inherited.
        _ = signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue(label: "CalShare.Helper.Termination", qos: .userInitiated))
        source.setEventHandler { log("Asked to stop (SIGTERM)"); end(service, ending) {
            _ = signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
            sleep(2)
        } }
        source.resume()
        return source
    }

    /// Stops the server, then ends. launchd starts the helper again unless it ends with success,
    /// which it never does: turning it off is for CalShare or System Settings, through launchd.
    nonisolated private static func end(_ service: HelperService, _ ending: Locked<Bool>, by finish: @Sendable () -> Void = {}) {
        guard ending.withLock({ ending in defer { ending = true }; return !ending }) else { return }
        log("Stopping")
        // Stopping waits for whatever the server is doing. launchd's patience ends after 30
        // seconds, but nobody else's would.
        DispatchQueue(label: "CalShare.Helper.Deadline", qos: .userInitiated).asyncAfter(deadline: .now() + 60) {
            log("Stopping took too long; ending anyway", level: .error)
            Diagnostics.flushLog()
            _exit(1)
        }
        service.stop()
        var history = HelperGuard.load(from: guardURL)
        history.endCleanly()
        history.save(to: guardURL)
        Logger.shutdownLoggingBlocking()
        finish()
        _exit(1)
    }

    /// Ends at once, with a crash report that shows what was stuck. Every change the server
    /// confirmed is already on disk.
    nonisolated private static func forceRestart(because reason: String) {
        var history = HelperGuard.load(from: guardURL)
        guard history.mayForceRestart() else { return log("Not restarting, though \(reason): it did within the hour", level: .warning) }
        history.save(to: guardURL)
        log("Restarting: \(reason). \(Diagnostics.vitals)", level: .error)
        Diagnostics.flushLog()
        abort()
    }

    // MARK: Checks

    private func startChecks(_ service: HelperService) {
        // The main thread, asked to check in from another. Counted in questions, not in time, so
        // that waking, or going on after being suspended, isn't mistaken for a hang.
        let unanswered = Locked(0)
        repeating(every: 15) {
            let count = unanswered.withLock { $0 += 1; return $0 }
            DispatchQueue.main.async { unanswered.withLock { $0 = 0 } }
            if count > 8 { Self.forceRestart(because: "the main thread isn't responding") }
        }
        // The Supervisor, whose own watchdog reports it after a minute; this allows another. Asked
        // again and again, so one that's still stuck when the hour is up gets its restart.
        let stalled = Locked(0)
        repeating(every: 15) { [weak service] in
            guard service?.supervisor?.stalledSince != nil else {
                if stalled.withLock({ count in defer { count = 0 }; return count > 4 }) { ProblemNotifier.withdrawStall() }
                return
            }
            let count = stalled.withLock { $0 += 1; return $0 }
            guard count > 4 else { return }
            Self.forceRestart(because: "the Supervisor isn't responding")
            if count == 5 { ProblemNotifier.postStall() }
        }
        // Another copy where this one was, or none: launchd starts what's there now.
        let copy = Locked<(file: String?, misses: Int)>((Self.executableFile(), 0))
        repeating(every: 30) { [ending] in
            let now = Self.executableFile()
            let gone = copy.withLock { copy -> Bool in
                if now != nil, now == copy.file { copy.misses = 0; return false }
                copy.misses += 1
                // Twice in a row, so one being replaced right now is finished first.
                return copy.misses >= 2
            }
            guard gone else { return }
            if now != nil {
                if CodeIdentity.uniqueID(at: Bundle.main.bundleURL) == CodeIdentity.own { return copy.withLock { $0 = (now, 0) } }
                guard CodeIdentity.isIntact(at: Bundle.main.bundleURL) else {
                    return Self.log("CalShare was replaced, but the new copy isn't whole (yet)", level: .warning)
                }
            }
            Self.log(now == nil ? "CalShare was moved or deleted" : "CalShare was updated")
            Self.end(service, ending)
        }
    }

    private func repeating(every seconds: Int, _ body: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "CalShare.Helper.Check", qos: .utility))
        timer.schedule(deadline: .now() + .seconds(seconds), repeating: .seconds(seconds), leeway: .seconds(seconds / 5))
        timer.setEventHandler(handler: body)
        timer.resume()
        timers.append(timer)
    }

    /// Which file the helper's executable is, on disk now.
    nonisolated private static func executableFile() -> String? {
        guard let path = Bundle.main.executablePath, let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return "\(attributes[.systemFileNumber] ?? "") \(attributes[.modificationDate] ?? "") \(attributes[.size] ?? "")"
    }
}

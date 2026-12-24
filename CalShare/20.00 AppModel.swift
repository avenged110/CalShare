// MARK: - AppModel.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The bridge between the dashboard and CalShare Helper, whose Supervisor does all of the work.
// This model holds the latest snapshot for SwiftUI and turns button presses into requests to
// the helper.

import AppKit
import CalShareCore
import Observation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case overview, accounts, devices, backups, activity, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        // Named for the window's main page, and the menu bar item's "Open Dashboard".
        case .overview: "Dashboard"
        case .accounts: "Accounts"
        case .devices: "Devices"
        case .backups: "Backups"
        case .activity: "Activity"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .accounts: "person.2"
        case .devices: "iphone.and.arrow.forward"
        case .backups: "clock.arrow.circlepath"
        case .activity: "list.bullet.rectangle"
        case .settings: "gearshape"
        }
    }
}

@MainActor
@Observable
final class AppModel: Loggable {
    static let logTag = "[Model]"

    let helper: HelperManager
    var snapshot = SupervisorSnapshot()
    var hasLoaded = false
    var selection = SidebarItem.overview
    /// Whether the sidebar is showing. Remembered across launches, PhotoGallery's way:
    /// NavigationSplitView keeps no state of its own, so this seeds it at launch and takes
    /// every change back, from the toolbar button and the View menu alike.
    var sidebarVisible = UserDefaults.standard.bool(forKey: Preferences.Key.sidebarVisible) {
        didSet { UserDefaults.standard.set(sidebarVisible, forKey: Preferences.Key.sidebarVisible) }
    }
    var showSetupAssistant = false
    /// Set once the setup assistant reaches its server check. Until then (or until setup
    /// is finished) the dashboard behind it shows neutral "Configuring…" states rather
    /// than live status for a server nobody has set up yet.
    var setupReachedChecks = false
    /// The fixes in progress, so their buttons can show it.
    var workingFixes: Set<FixAction> = []
    /// Every alert in the app; shown by the AlertHostView in front.
    let alerts = AlertQueue()
    /// Sheets on screen, so alerts attach to the sheet rather than the window behind it.
    var openSheets = 0
    var loginItemEnabled = SMAppService.mainApp.status == .enabled

    @ObservationIgnored private var refreshInFlight = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var timer: Timer?

    /// Whether pages show the server's real status (see `setupReachedChecks`).
    var statusRevealed: Bool { !hasLoaded || snapshot.configuration.setupCompleted || setupReachedChecks }

    init() {
        // Both come from the connection's own queue.
        let model = Locked<WeakModel>(WeakModel())
        helper = HelperManager(onChange: { Task { @MainActor in model.current.value?.serverChanged() } },
                               onShowOverview: { Task { @MainActor in model.current.value?.show(.overview) } })
        model.withLock { $0.value = self }
    }

    private struct WeakModel: Sendable { weak var value: AppModel? }

    /// The server's end: every request to CalShare Helper goes through it.
    var server: HelperConnection { helper.connection }

    func start() {
        helper.onShowOverview = { [weak self] in self?.show(.overview) }
        helper.onHandover = { [weak self] in self?.handedOver($0) }
        removeLeftoverProfiles()
        logState()
        refresh()
        // A slow tick picks up what changes without telling the model, such as connection
        // counts, and notices a helper that has stopped.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Lets macOS wake the Mac's processor for several timers at once.
        timer?.tolerance = 1
        let center = NotificationCenter.default
        // Coming back to CalShare, often from changing a firewall setting, checks again
        // at once rather than at the next timed check.
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refresh()
                // Straight to the server: a background check, not a button press, so no
                // button shows it as working.
                if self.helper.isRunning, !self.isUninstalling { try? await self.server.perform(.checkNetworkAccess) }
            }
        }
        // The lists aren't kept current while nobody can see them (see `publish`).
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let self, self.listsAreBehind, Self.dashboardIsOnScreen { self.refresh() } }
        }
        // The helper posts no notification for what the dashboard in front already shows.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reportDashboard() }
            }
        }
    }

    /// What the app's side of the debug log starts with.
    func logState() {
        log("Launch at login: \(HelperManager.name(SMAppService.mainApp.status)); launches to \(Preferences.launchTo.rawValue); closes to the menu bar: \(Preferences.closeToMenuBar); "
            + "helper has served: \(Preferences.helperHasServed); older data here: \(DataHandover.holdsData(.standard)); helper: \(helper.state)")
    }

    /// CalShare quits; the server runs on in CalShare Helper.
    func stop() {
        timer?.invalidate()
        // One may still be waiting for its deletion, and it holds a password.
        removeLeftoverProfiles()
        saveEditsNow()
        server.close()
    }

    @ObservationIgnored private var reportedInFront = false

    private func reportDashboard() {
        let inFront = NSApp.isActive && DockPresence.dashboard?.isKeyWindow == true
        guard inFront != reportedInFront, helper.isRunning else { return }
        reportedInFront = inFront
        Task { try? await server.setDashboardInFront(inFront) }
    }

    /// Carries over what the app itself kept, and says what became of an older version's data.
    private func handedOver(_ outcome: DataHandover.Outcome) {
        switch outcome {
        case .nothing: break
        case .handedOver:
            Preferences.settingsToHandOver = true
        case .setAside(let folder):
            present(.confirm("Data from an Older Version Wasn't Used",
                             "CalShare Helper already has data, so what an older version of CalShare saved separately was moved to the folder “\(folder.lastPathComponent)”. It isn't deleted.",
                             action: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) })
        }
    }

    /// Tried until it works, before the first snapshot shows the settings.
    private func handOverSettings() async {
        guard Preferences.settingsToHandOver else { return }
        let old = ServerConfiguration()
        var new = old
        (new.notifyAboutProblems, new.debugLogging) = (Preferences.notifyAboutProblems, Preferences.loggingEnabled)
        do {
            try await server.updateConfiguration(from: old, to: new)
            Preferences.settingsToHandOver = false
        } catch { log("Handing over the settings failed: \(error)", level: .warning) }
    }

    /// The helper says something changed: at once the first time, then once a second at most,
    /// however many requests a syncing device sends.
    private func serverChanged() {
        guard !changeWaiting else { return }
        let wait = lastFetch.map { .seconds(1) - (ContinuousClock.now - $0) } ?? .zero
        guard wait > .zero else { return refresh() }
        changeWaiting = true
        Task {
            try? await Task.sleep(for: wait)
            changeWaiting = false
            refresh()
        }
    }

    @ObservationIgnored private var changeWaiting = false
    @ObservationIgnored private var lastFetch: ContinuousClock.Instant?

    /// Fetches a snapshot; bursts of requests collapse into one follow-up.
    func refresh() {
        // It would only find the helper gone, or bring it back.
        guard !isUninstalling else { return }
        if refreshInFlight { refreshAgain = true; return }
        refreshInFlight = true
        lastFetch = .now
        Task {
            await fetch()
            refreshInFlight = false
            if refreshAgain {
                refreshAgain = false
                refresh()
            }
        }
    }

    private func fetch() async {
        // Whatever answers on a new connection may be another version, so it's greeted first.
        if !helper.isRunning || !server.isOpen {
            await helper.ensureRunning()
            // A new connection to a helper that knows nothing of the dashboard yet.
            reportedInFront = false
        }
        guard helper.isRunning else { return showHelperProblem() }
        await handOverSettings()
        do {
            let snapshot = try await server.snapshot()
            helper.noteAnswer()
            failingSince = nil
            serverSnapshot = snapshot
            publish(snapshot)
            if !hasLoaded {
                hasLoaded = true
                if !snapshot.configuration.setupCompleted { showSetupAssistant = true }
            }
            reportDashboard()
        } catch HelperError.timedOut {
            log("The helper didn't send its status in time", level: .warning)
            // Either the server is stuck, which the helper says and sees to, or the helper is
            // frozen as a whole, which only registering it again can fix.
            await helper.ensureRunning()
            showHelperProblem()
        } catch {
            // Usually a restart that's over in a moment; ensureRunning sees to anything else.
            if failingSince == nil { log("Couldn't get the status: \(error)", level: .warning) }
            try? await Task.sleep(for: .milliseconds(200))
            await helper.ensureRunning()
            showHelperProblem()
            if helper.isRunning, failingSince.map({ Date().timeIntervalSince($0) < 2 }) ?? true { refreshAgain = true }
        }
    }

    /// The server's last snapshot as it arrived, for editing its settings.
    @ObservationIgnored private var serverSnapshot = SupervisorSnapshot()
    /// Since when no snapshot could be had.
    @ObservationIgnored private var failingSince: Date?

    /// While the helper isn't running, its last report can't be trusted: every component waits,
    /// and a card saying why goes at the front, which turns the overall status, the menu bar,
    /// and the Dashboard's summary with it. A restart that's over in a few seconds shows nothing.
    private func showHelperProblem() {
        let since = failingSince ?? Date()
        failingSince = since
        let problem = helperProblem
        guard problem != nil || Date().timeIntervalSince(since) > 8 else { return }
        var updated = serverSnapshot
        if !helper.serverMayRun {
            updated.httpsPort = nil
            updated.httpPort = nil
            updated.health = ComponentHealth.placeholders.map { item in
                var item = item
                item.summary = "Waiting for CalShare Helper"
                return item
            }
        }
        publish(updated)
    }

    private func publish(_ snapshot: SupervisorSnapshot) {
        var snapshot = snapshot
        if helperProblem != nil { snapshot.health.insert(helperHealth, at: 0) }
        // The long lists are most of the work of an update, and only the dashboard shows them.
        listsAreBehind = !Self.dashboardIsOnScreen && (snapshot.requests != self.snapshot.requests || snapshot.events != self.snapshot.events)
        if listsAreBehind { (snapshot.requests, snapshot.events) = (self.snapshot.requests, self.snapshot.events) }
        // Only a changed snapshot is published: every page reading it re-renders, and most
        // refreshes (the timer's, a burst of syncs) bring nothing new.
        if snapshot != self.snapshot { self.snapshot = snapshot }
    }

    /// Whether the dashboard's lists are older than the last report.
    @ObservationIgnored private var listsAreBehind = false

    /// Whether any of the dashboard can be seen: it's open, and neither minimized nor covered.
    private static var dashboardIsOnScreen: Bool {
        DockPresence.dashboard.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
    }

    /// The helper's own card. The app makes it, since a helper that isn't running can't report that.
    var helperHealth: ComponentHealth {
        func card(_ state: HealthState, _ summary: String, _ detail: String?) -> ComponentHealth {
            ComponentHealth(id: "helper", title: "CalShare Helper", symbol: "gearshape.2", state: state, summary: summary, detail: detail)
        }
        if let problem = helperProblem { return card(problem.state, problem.summary, problem.detail) }
        guard helper.isRunning else { return card(.working, "Starting…", nil) }
        let detail = "Runs the server in the background, whether or not CalShare is open."
        guard let since = helper.runningSince else { return card(.ok, "Running", detail) }
        let day: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(since) ? .omitted : .abbreviated
        return card(.ok, "Running since \(since.formatted(date: day, time: .shortened))", detail)
    }

    /// Starting up, until the first report or a problem that keeps one from coming.
    var overallState: HealthState { hasLoaded || helperProblem != nil ? snapshot.overallState : .working }

    /// What's wrong with the helper itself, if anything.
    var helperProblem: HelperProblem? { HelperProblem(helper.state, stalledSince: helper.stalledSince) }

    /// What the button on the helper's card does.
    func resolveHelperProblem(_ action: HelperProblem.Action) {
        switch action {
        case .tryAgain:
            Task {
                await helper.tryAgain()
                refresh()
            }
        case .startOver:
            present(.confirm("Start Over with an Empty Server?",
                             "You'll need to create accounts and set up each device again. Devices keep the copies they have until then.",
                             action: "Start Over", role: .destructive) { [weak self] in
                self?.helper.startOver()
                self?.refresh()
            })
        case .openLoginItems: SMAppService.openSystemSettingsLoginItems()
        case .quit: NSApp.terminatePastSheets()
        }
    }

    /// Account names in use, for checking a new name as it is typed.
    var accountNames: Set<String> { Set(snapshot.accounts.map(\.username)) }

    // MARK: Actions

    func perform(_ fix: FixAction) {
        Task { await performAndWait(fix) }
    }

    /// Carries out a fix and returns once it is done, or after two seconds if it was
    /// quicker, so a button showing progress never just flickers.
    func performAndWait(_ fix: FixAction) async {
        guard !workingFixes.contains(fix) else { return }
        workingFixes.insert(fix)
        let started = ContinuousClock.now
        if fix == .trustOnThisMac {
            _ = await trustAuthorityOnThisMac()
        } else {
            _ = await run("Couldn't Do That") { [server] in try await server.perform(fix) }
        }
        let remaining = Duration.seconds(2) - (ContinuousClock.now - started)
        if remaining > .zero { try? await Task.sleep(for: remaining) }
        workingFixes.remove(fix)
        refresh()
    }

    /// Runs Verify Data; `completion` runs on the main actor.
    func verifyData(completion: @escaping @MainActor (Result<VerificationReport, any Error>) -> Void) {
        Task {
            do { completion(.success(try await server.verifyData())) } catch { completion(.failure(error)) }
            refresh()
        }
    }

    func updateConfiguration(_ mutate: @escaping @Sendable (inout ServerConfiguration) -> Void) {
        // One after another, each starting from the one before, so that quick changes to the same
        // setting neither overtake nor undo each other.
        let old = unsaved?.new ?? serverSnapshot.configuration
        var new = old
        mutate(&new)
        guard new != old else { return }
        editCount += 1
        unsaved = (unsaved?.old ?? old, new)
        lastEdit = Task { [edit = editCount, previous = lastEdit, new] in
            await previous?.value
            let saved = await run("Couldn't Change the Setting") { [server] in try await server.updateConfiguration(from: old, to: new) } != nil
            if edit == editCount {
                unsaved = nil
                if saved { serverSnapshot.configuration = new }
            }
            refresh()
        }
    }

    /// The changes to settings that haven't reached the helper: from what, and to what.
    @ObservationIgnored private var unsaved: (old: ServerConfiguration, new: ServerConfiguration)?
    @ObservationIgnored private var lastEdit: Task<Void, Never>?
    @ObservationIgnored private var editCount = 0

    /// A setting changed right before quitting is sent before CalShare is gone. Off the main
    /// thread, which waits here: there's no later.
    private func saveEditsNow() {
        guard let unsaved else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { [server] in
            try? await server.updateConfiguration(from: unsaved.old, to: unsaved.new)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    func present(_ alert: HostAlert) {
        log("Showing “\(alert.title)”: \(alert.message)")
        alerts.enqueue(alert)
    }

    func openDashboard() {
        DockPresence.bringForward { [self] in showDashboardWindow() }
    }

    private func showDashboardWindow() {
        if let window = DockPresence.dashboard {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openWindowAction {
            openWindowAction(WindowID.dashboard)
        } else {
            // No view has handed over openWindow yet, as after a launch at login to the
            // MenuBar: SwiftUI's application delegate opens the window as a launch would.
            _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
        }
    }

    /// Brings up the dashboard on `item`, from a menu, the menu bar item or a button.
    func show(_ item: SidebarItem) {
        selection = item
        openDashboard()
    }

    /// Brings up the dashboard on the setup cards, for “Set Up a Device…”. The Devices page
    /// opens on them, but may already be showing Devices Seen.
    func showDeviceSetup() {
        deviceSetupRequests += 1
        show(.devices)
    }

    private(set) var deviceSetupRequests = 0

    /// Set by the dashboard view, which has the SwiftUI environment's openWindow.
    var openWindowAction: ((String) -> Void)?

    /// Makes a request to the helper and reports failures as alerts.
    func run<T: Sendable>(_ title: String, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        do {
            return try await work()
        } catch {
            present(.notice(title, String(describing: error)))
            return nil
        }
    }

    /// Returns whether it was made; if not, an alert has said why.
    func createAccount(username: String, displayName: String, password: String) async -> Bool {
        await run("Couldn't Create the Account") { [server] in
            try await server.createAccount(username: username, displayName: displayName, password: password)
        } != nil
    }

    // MARK: Login item

    func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("Login item change failed: \(error)", level: .warning)
            present(.notice("Couldn't Change Launch at Login",
                            "macOS refused the change (\(error.localizedDescription)). You can add CalShare in System Settings › General › Login Items."))
        }
        loginItemEnabled = SMAppService.mainApp.status == .enabled
        log("Launch at login turned \(enabled ? "on" : "off"); macOS says \(HelperManager.name(SMAppService.mainApp.status))")
    }

    // MARK: Uninstalling

    /// From the click that confirms it until CalShare quits, or until it fails.
    private(set) var isUninstalling = false

    /// As PTK's: asks, removes CalShare Helper and the login item, then quits, so that CalShare
    /// can be moved to the Trash.
    func confirmUninstall() {
        present(.confirm("Uninstall CalShare?",
                         "This stops the server, removes CalShare Helper, and stops CalShare from opening at login. Devices can't sync anymore, but keep their copies until the CalShare profile or account is removed from them. The server's own data and backups stay on this Mac in case you install CalShare again.",
                         action: "Uninstall", role: .destructive) { [weak self] in
            Task { await self?.uninstall() }
        })
    }

    private func uninstall() async {
        guard !isUninstalling else { return }
        log("Uninstalling")
        isUninstalling = true
        do {
            try await helper.remove()
        } catch {
            isUninstalling = false
            present(.notice("Couldn't Uninstall CalShare", "macOS didn't remove CalShare Helper, so nothing was changed. \(error.localizedDescription)"))
            return refresh()
        }
        if SMAppService.mainApp.status != .notRegistered {
            do { try await SMAppService.mainApp.unregister() } catch { log("Removing the login item failed: \(error)", level: .warning) }
        }
        removeLeftoverProfiles()
        log("Uninstalled")
        present(.notice("CalShare Was Uninstalled", "CalShare Helper was removed. After CalShare quits, you can move it to the Trash.", button: "Quit") {
            NSApp.terminatePastSheets()
        })
    }

    // MARK: Devices

    /// Builds the account's setup profile with its password inside, hands it to System
    /// Settings and brings up Device Management, where it waits to be installed. With the
    /// password in the profile, macOS asks for nothing but the Mac's own login password.
    ///
    /// The profile file holds the password in plain text, so it is deleted once macOS has
    /// taken its copy.
    func installProfileOnThisMac(username: String, password: String) async -> ProfileInstallResult {
        guard let matches = await run("Couldn't Check the Password", { [server] in try await server.checkPassword(password, for: username) }) else { return .stopped }
        guard matches else { return .wrongPassword }
        // macOS checks the account against the server while installing the profile, so
        // the certificate must be trusted first or the install fails.
        let trusted = (try? await server.checkTrustNow()) ?? nil
        if trusted != true {
            guard await trustAuthorityOnThisMac() else { return .stopped }
        }
        guard let data = await run("Couldn't Create the Setup Profile", { [server] in
            guard let data = try await server.profileData(for: username, password: password, forThisMac: true) else { throw ProfileError.notReady }
            return data
        }) else { return .stopped }
        do {
            let downloads = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let url = downloads.appendingPathComponent("CalShare-\(username).mobileconfig")
            // Owner-only from the moment it exists, since it holds the password: written
            // first and narrowed after, it would be readable by others in between.
            try? FileManager.default.removeItem(at: url)
            guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let opened = NSWorkspace.shared.open(url)
            log("Opened profile for \(username): \(opened)")
            // macOS copies an opened profile into its own store straight away; the file has
            // no further use, and it should not linger with a password in it.
            Task {
                try? await Task.sleep(for: .seconds(30))
                try? FileManager.default.removeItem(at: url)
            }
            try? await Task.sleep(for: .seconds(1))
            Self.openProfilesSettings()
            // Remembered, so the dashboard can warn if this Mac ever stops trusting the
            // server: an untrusted Mac can't connect, so it never shows up as a client.
            updateConfiguration { $0.thisMacEnrolled = true }
        } catch {
            present(.notice("Couldn't Save the Setup Profile", error.localizedDescription))
            return .stopped
        }
        return .opened
    }

    enum ProfileInstallResult {
        /// The profile is waiting in System Settings.
        case opened
        /// The password isn't the account's.
        case wrongPassword
        /// Something else stopped it (trust declined, or an error already reported).
        case stopped
    }

    // MARK: Trust

    /// Makes this Mac trust CalShare's certificate authority, which Calendar and Contacts
    /// need before they connect. A setup profile can't do this on a Mac: macOS installs a
    /// profile's certificate without SSL trust. macOS asks for the login password to
    /// confirm. Returns whether the change was made.
    func trustAuthorityOnThisMac() async -> Bool {
        guard let der = await authorityCertificate() else {
            present(.notice("The Server Is Still Starting", "Try again in a moment."))
            return false
        }
        let status = await Task.detached(priority: .userInitiated) { Self.setTrust(for: der) }.value
        try? await server.recheckTrust()
        if status == errSecSuccess {
            log("Authority trusted on this Mac")
            return true
        }
        log("Trusting the authority failed: \(status)", level: .warning)
        if status != errAuthorizationCanceled && status != errSecUserCanceled {
            present(.confirm(
                "Couldn't Trust CalShare's Certificate",
                "macOS refused the change (error \(status)). To trust it by hand: Save the certificate, double-click it to add it to Keychain Access, double-click the certificate that begins with “CalShare Local Authority” there, open Trust, and set “When using this certificate” to Always Trust.",
                action: "Save Certificate…") { [weak self] in Task { await self?.saveAuthorityCertificate() } })
        }
        return false
    }

    /// Adds the authority to the login keychain (where Keychain Access shows it) and sets
    /// the user's trust in it. Blocks while macOS asks for the password.
    nonisolated private static func setTrust(for der: Data) -> OSStatus {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return errSecParam }
        let add: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecValueRef: certificate]
        // Best effort: trust settings work without it, since the server sends the
        // authority in every handshake.
        let added = SecItemAdd(add as CFDictionary, nil)
        if added != errSecSuccess { Logger.log("Adding the certificate to the keychain: \(added)", cName: "[AppModel]") }
        // Trusted as a root for TLS server certificates only. With no settings array it
        // would be trusted for every purpose, code signing and S/MIME included, which a
        // private authority for one server has no need of.
        let sslOnly: [[String: Any]] = [[
            kSecTrustSettingsPolicy: SecPolicyCreateSSL(true, nil),
            kSecTrustSettingsResult: SecTrustSettingsResult.trustRoot.rawValue,
        ]]
        return SecTrustSettingsSetTrustSettings(certificate, .user, sslOnly as CFArray)
    }

    /// Removes setup profiles an earlier run left in Downloads (one holds a password).
    func removeLeftoverProfiles() {
        let files = FileManager.default
        guard let downloads = files.urls(for: .downloadsDirectory, in: .userDomainMask).first,
              let items = try? files.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix("CalShare-") && item.pathExtension == "mobileconfig" {
            try? files.removeItem(at: item)
        }
    }

    /// Opens System Settings on the pane that lists downloaded profiles.
    static func openProfilesSettings() {
        let pane = URL(string: "x-apple.systempreferences:com.apple.Profiles-Settings.extension")!
        if !NSWorkspace.shared.open(pane) {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        }
    }

    private func authorityCertificate() async -> Data? { (try? await server.authorityCertificate()) ?? nil }

    func saveAuthorityCertificate() async {
        guard let der = await authorityCertificate() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "CalShare Authority.cer"
        panel.allowedContentTypes = [.x509Certificate]
        panel.present { [weak self] url in
            do { try der.write(to: url, options: .atomic) } catch {
                self?.present(.notice("Couldn't Save the Certificate", error.localizedDescription))
            }
        }
    }

    // MARK: Reset for Testing

    #if DEBUG
    /// Debug builds only. Stops the server, deletes everything CalShare created — the database, backups,
    /// certificates, settings, preferences, logs, the login item and setup profiles in
    /// Downloads — and quits, so the next launch is a first launch.
    func resetForTesting() async {
        log("Reset for Testing: erasing everything", level: .warning)
        timer?.invalidate()
        do {
            try await server.eraseAllData()
        } catch {
            present(.notice("Couldn't Erase CalShare's Data", "\(error) Nothing else was changed."))
            return
        }
        await helper.leave()
        if SMAppService.mainApp.status == .enabled { try? await SMAppService.mainApp.unregister() }

        removeLeftoverProfiles()
        let files = FileManager.default
        // What an older version left, kept after it was handed over.
        DataHandover.removeSetAside(in: CalSharePaths.standard.base)

        // Logging off before its folder goes, so nothing writes a new log on the way out.
        UserDefaults.standard.set(false, forKey: Preferences.Key.loggingEnabled)
        Logger.shutdownLoggingBlocking()
        // The log sits in Application Support beside macOS's own items, so only the file goes.
        try? files.removeItem(at: Logger.safeLogFileURL)
        let library = files.urls(for: .libraryDirectory, in: .userDomainMask).first
        // Where earlier versions kept the log.
        if let library { try? files.removeItem(at: library.appendingPathComponent("Logs/CalShare.log")) }
        if let library, let bundleID = Bundle.main.bundleIdentifier {
            try? files.removeItem(at: library.appendingPathComponent("Saved Application State/\(bundleID).savedState"))
            try? files.removeItem(at: library.appendingPathComponent("Caches/\(bundleID)"))
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
            UserDefaults.standard.synchronize()
        }
        NSApp.terminatePastSheets()
    }
    #endif

    enum ProfileError: Error, CustomStringConvertible {
        case notReady
        var description: String { "The server is still starting up. Try again in a moment." }
    }
}

extension NSSavePanel {
    /// Asks where, as a sheet on the dashboard rather than an app-modal panel, and hands on the answer.
    func present(then use: @escaping @MainActor (URL) -> Void) {
        let answer: (NSApplication.ModalResponse) -> Void = { [self] response in
            if response == .OK, let url { use(url) }
        }
        if let window = DockPresence.dashboard, window.isVisible { beginSheetModal(for: window, completionHandler: answer) }
        else { answer(runModal()) }
    }
}

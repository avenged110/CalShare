// MARK: - HelperService.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The helper's end of the connection: answers the app on behalf of the Supervisor, and decides
// when there may be a Supervisor at all. Everything about being a macOS background process
// (signals, notifications, restarts) is in the helper itself.

import Foundation

public final class HelperService: NSObject, NSXPCListenerDelegate, HelperXPC, Loggable, @unchecked Sendable {
    public static let logTag = "[Helper]"

    /// What only the helper application can do, called on a background queue.
    public struct Actions: Sendable {
        public var reveal: @Sendable (URL) -> Void = { _ in }
        public var revealLog: @Sendable () -> Void = {}
        /// Everything was erased; erase what the application itself keeps.
        public var erased: @Sendable () -> Void = {}
        /// The server has started; set what depends on it.
        public var started: @Sendable (Supervisor) -> Void = { _ in }
        /// Turns the debug log on or off.
        public var debugLogging: @Sendable (Bool) -> Void = { _ in }
        public init() {}
    }

    private struct State {
        var supervisor: Supervisor?
        /// It looked, and there is no data: the only state in which it takes any, or starts with none.
        var awaitsData = false
        var pausedUntil: Date?
        var opensOverview = false
        /// The app's setting for debug logging; nil until it has said so during this run.
        var debugLogging: Bool?
        var connections: [ObjectIdentifier: Client] = [:]
        var stopped = false
    }

    /// NSXPCConnection is safe to use from any thread, but isn't marked so.
    private struct Client: @unchecked Sendable {
        let connection: NSXPCConnection
        var dashboardInFront = false
    }

    private let paths: CalSharePaths
    private let options: Supervisor.Options
    /// What a connecting app must satisfy; nil refuses everything unless `trustsAnyone`.
    private let requirement: String?
    private let trustsAnyone: Bool
    private let actions: Actions
    private let state = Locked(State())
    private let startedAt = Date()
    /// Requests run here, so one that takes long, such as a restore, never holds up a hello.
    private let work = DispatchQueue(label: "CalShare.Helper.Requests", qos: .userInitiated, attributes: .concurrent)
    /// Handing over data, starting and exporting: one at a time.
    private let exclusive = NSLock()

    public convenience init(paths: CalSharePaths, options: Supervisor.Options = .init(), requirement: String?, actions: Actions) {
        self.init(paths: paths, options: options, requirement: requirement, trustsAnyone: false, actions: actions)
    }

    init(paths: CalSharePaths, options: Supervisor.Options, requirement: String?, trustsAnyone: Bool, actions: Actions) {
        self.paths = paths
        self.options = options
        self.requirement = requirement
        self.trustsAnyone = trustsAnyone
        self.actions = actions
    }

    public var supervisor: Supervisor? { state.current.supervisor }
    /// Whether an app in front is already showing what a notification would say.
    public var dashboardIsInFront: Bool { state.current.connections.values.contains { $0.dashboardInFront } }

    // MARK: Starting and stopping

    /// Starts the server if there's data for it. Otherwise it waits for the app.
    public func resume() {
        exclusive.lock()
        defer { exclusive.unlock() }
        // From a handover that was interrupted; the app starts it over.
        if FileManager.default.fileExists(atPath: DataHandover.staging(for: paths).path) { log("Removing what an interrupted hand-over left", level: .warning) }
        try? FileManager.default.removeItem(at: DataHandover.staging(for: paths))
        // Likewise the plain copies an interrupted export left.
        try? FileManager.default.removeItem(at: exportFolder)
        if DataHandover.holdsData(paths) { return start() }
        state.withLock { $0.awaitsData = true }
        log("No data yet; waiting for CalShare")
    }

    /// Holds off starting, after several crashes in a row.
    public func pause(until date: Date) {
        state.withLock { $0.pausedUntil = date }
        log("Waiting until \(date) before starting the server", level: .warning)
        work.asyncAfter(deadline: .now() + max(date.timeIntervalSinceNow, 0)) { [weak self] in
            guard let self else { return }
            state.withLock { $0.pausedUntil = nil }
            resume()
            tellApps()
        }
    }

    private func start() {
        let supervisor = state.withLock { state -> Supervisor? in
            guard state.supervisor == nil, !state.stopped else { return nil }
            let supervisor = Supervisor(paths: paths, options: options)
            state.supervisor = supervisor
            state.awaitsData = false
            return supervisor
        }
        guard let supervisor else { return }
        supervisor.onUpdate.withLock { $0 = { [weak self] in self?.tellApps() } }
        actions.started(supervisor)
        supervisor.start()
        if let logging = state.current.debugLogging { supervisor.updateConfiguration { $0.debugLogging = logging } }
    }

    /// Stops the server, with its final backup. It stays stopped.
    public func stop() {
        state.withLock { state -> Supervisor? in
            state.stopped = true
            return state.supervisor
        }?.stop()
    }

    // MARK: Telling the app

    private func tellApps() {
        for client in state.current.connections.values {
            (client.connection.remoteObjectProxy as? any HelperClientXPC)?.changed()
        }
    }

    /// Has an open app show its Overview, or one about to open.
    public func showOverview() {
        let clients = state.withLock { state -> [Client] in
            state.opensOverview = state.connections.isEmpty
            return Array(state.connections.values)
        }
        for client in clients { (client.connection.remoteObjectProxy as? any HelperClientXPC)?.showOverview() }
    }

    // MARK: NSXPCListenerDelegate

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let requirement { connection.setCodeSigningRequirement(requirement) } else if !trustsAnyone {
            log("Refused a connection: this copy's signature can't be read", level: .error)
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: (any HelperXPC).self)
        connection.exportedObject = self
        connection.remoteObjectInterface = NSXPCInterface(with: (any HelperClientXPC).self)
        let id = ObjectIdentifier(connection)
        connection.invalidationHandler = { [weak self] in self?.forget(id) }
        connection.interruptionHandler = { [weak self] in self?.forget(id) }
        state.withLock { $0.connections[id] = Client(connection: connection) }
        log("CalShare connected (pid \(connection.processIdentifier))")
        connection.resume()
        return true
    }

    private func forget(_ id: ObjectIdentifier) {
        if state.withLock({ $0.connections.removeValue(forKey: id) }) != nil { log("CalShare disconnected") }
    }

    // MARK: HelperXPC

    public func hello(reply: @escaping @Sendable (Data) -> Void) {
        let hello = state.withLock { state -> HelperHello in
            defer { state.opensOverview = false }
            let phase: HelperHello.Phase = if state.supervisor != nil { .serving }
                else if let until = state.pausedUntil { .paused(until: until) }
                else if state.awaitsData { .awaitingData }
                else { .starting }
            return HelperHello(uniqueID: CodeIdentity.own, phase: phase, stalledSince: state.supervisor?.stalledSince,
                               importedID: nil, opensOverview: state.opensOverview, path: Bundle.main.bundlePath)
        }
        var complete = hello
        complete.importedID = DataHandover.importedID(paths)
        complete.debugLogging = state.current.debugLogging
        complete.startedAt = startedAt
        log("Hello: \(complete.phase)\(complete.stalledSince.map { ", server not responding since \($0)" } ?? "")")
        reply((try? JSONEncoder().encode(complete)) ?? Data())
    }

    public func stage(_ name: String, contents: FileHandle, digest: Data, reply: @escaping @Sendable (String?) -> Void) {
        exclusive.lock()
        defer { exclusive.unlock() }
        do {
            guard canTakeData else { throw HelperError.refused("CalShare Helper already has data.") }
            try DataHandover.stage(name, contents: contents, digest: digest, for: paths)
            log("Received \(name)")
            reply(nil)
        } catch {
            log("Receiving \(name) failed: \(error)", level: .warning)
            // The app starts over; until then this mustn't fill a disk that may be full already.
            if canTakeData { try? FileManager.default.removeItem(at: DataHandover.staging(for: paths)) }
            reply(HelperError.text(for: error))
        }
    }

    private var canTakeData: Bool { state.withLock { $0.awaitsData && !$0.stopped } && !DataHandover.holdsData(paths) }

    public func exported(_ name: String, reply: @escaping @Sendable (FileHandle?) -> Void) {
        // Only what the export made, whatever name is asked for.
        guard let names = try? FileManager.default.subpathsOfDirectory(atPath: exportFolder.path), names.contains(name) else { return reply(nil) }
        reply(try? FileHandle(forReadingFrom: exportFolder.appendingPathComponent(name)))
    }

    public func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let caller = NSXPCConnection.current().map(ObjectIdentifier.init)
        work.async { [self] in
            var answer = HelperReply()
            let started = DispatchTime.now().uptimeNanoseconds
            var name = "a request that can't be read"
            do {
                let request = try JSONDecoder().decode(HelperRequest.self, from: request)
                name = request.name
                answer.value = try respond(to: request, from: caller)
            } catch {
                log("Request \(name) failed: \(error)", level: .warning)
                answer.error = HelperError.text(for: error)
            }
            // The app asks for a snapshot every few seconds; those are worth a line only when slow.
            let elapsed = (DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000
            if elapsed > 1_000 || !["snapshot", "dashboardInFront"].contains(name) { log("Request \(name) took \(elapsed) ms", level: elapsed > 5_000 ? .warning : .debug) }
            reply((try? JSONEncoder().encode(answer)) ?? Data())
        }
    }

    private var exportFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Export", isDirectory: true) }

    private func respond(to request: HelperRequest, from caller: ObjectIdentifier?) throws -> Data? {
        func json(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }
        switch request {
        case .begin:
            exclusive.lock()
            defer { exclusive.unlock() }
            guard supervisor == nil else { return nil }
            // Starting up, or waiting out a crash, isn't having no data.
            guard canTakeData else { throw HelperError.refused("CalShare Helper is still starting. Try again in a moment.") }
            start()
            return nil
        case .commitImport(let manifest):
            exclusive.lock()
            defer { exclusive.unlock() }
            guard canTakeData else { throw HelperError.refused("CalShare Helper already has data.") }
            try DataHandover.commit(manifest, for: paths)
            start()
            supervisor?.record(.success, "CalShare Helper took over the server and all of its data.")
            return nil
        case .dashboardInFront(let inFront):
            if let caller { state.withLock { $0.connections[caller]?.dashboardInFront = inFront } }
            return nil
        case .revealLog:
            actions.revealLog()
            return nil
        case .debugLogging(let on):
            state.withLock { $0.debugLogging = on }
            actions.debugLogging(on)
            supervisor?.updateConfiguration { $0.debugLogging = on }
            return nil
        default: break
        }

        guard let supervisor else { throw AccountError.notReady }
        // Nearly every request waits on the Supervisor. Piled up behind a stuck one, they would
        // use up the threads the helper needs to recover.
        guard supervisor.stalledSince == nil else { throw HelperError.refused("The server isn't responding. CalShare Helper restarts itself if this lasts.") }
        switch request {
        case .begin, .commitImport, .dashboardInFront, .revealLog, .debugLogging: return nil
        case .snapshot: return try json(supervisor.snapshot())
        case .perform(let fix):
            let done = DispatchSemaphore(value: 0)
            supervisor.perform(fix) { done.signal() }
            done.wait()
        case .changeConfiguration(let old, let new):
            if old.debugLogging != new.debugLogging {
                state.withLock { $0.debugLogging = new.debugLogging }
                actions.debugLogging(new.debugLogging)
            }
            supervisor.updateConfiguration { $0 = (try? $0.applying(changesFrom: old, to: new)) ?? $0 }
        case .changePorts(let https, let http): try supervisor.changePorts(https: https, http: http)
        case .createAccount(let username, let displayName, let password):
            return try json(supervisor.createAccount(username: username, displayName: displayName, password: password))
        case .setPassword(let password, let username): try supervisor.setPassword(password, for: username)
        case .checkPassword(let password, let username): return try json(supervisor.checkPassword(password, for: username))
        case .deleteAccount(let username): try supervisor.deleteAccount(username)
        case .setShare(let id, let username, let access): try supervisor.setShare(of: id, with: username, access: access)
        case .profile(let username, let password, let forThisMac):
            return try json(supervisor.profileData(for: username, password: password, forThisMac: forThisMac))
        case .enrollmentURL(let username, let secure): return try json(supervisor.enrollmentURL(for: username, secure: secure))
        case .authorityCertificate: return try json(supervisor.authorityCertificate)
        case .checkTrustNow: return try json(supervisor.checkTrustNow())
        case .recheckTrust: supervisor.recheckTrust()
        case .restore(let record): try supervisor.restore(try own(record))
        case .deleteBackup(let record): supervisor.deleteBackup(try own(record))
        case .verifyData:
            let done = DispatchSemaphore(value: 0)
            let result = Locked<Result<VerificationReport, any Error>?>(nil)
            supervisor.verifyData { outcome in
                result.withLock { $0 = outcome }
                done.signal()
            }
            done.wait()
            return try result.current.map { try json($0.get()) }
        case .export:
            exclusive.lock()
            defer { exclusive.unlock() }
            try? FileManager.default.removeItem(at: exportFolder)
            _ = try supervisor.export(to: exportFolder)
            return try json(FileManager.default.subpathsOfDirectory(atPath: exportFolder.path).filter { name in
                (try? exportFolder.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }.sorted())
        case .finishExport(let count, let folder):
            // Plain copies of everyone's calendars and contacts aren't left lying around.
            try? FileManager.default.removeItem(at: exportFolder)
            if let folder { supervisor.noteExport(of: count, to: folder) }
        case .revealBackups: actions.reveal(paths.backups)
        case .eraseAllData:
            #if DEBUG
            exclusive.lock()
            defer { exclusive.unlock() }
            try supervisor.eraseAllData()
            state.withLock { $0.stopped = true }
            try? FileManager.default.removeItem(at: paths.base)
            actions.erased()
            #else
            throw HelperError.refused("Only debug builds can erase everything.")
            #endif
        }
        return nil
    }

    /// The backup as the helper knows it, never a path as it was sent.
    private func own(_ record: BackupRecord) throws -> BackupRecord {
        guard let known = BackupManager(directory: paths.backups).list().first(where: { $0.url.lastPathComponent == record.url.lastPathComponent }) else {
            throw HelperError.refused("That backup isn't there anymore.")
        }
        return known
    }
}

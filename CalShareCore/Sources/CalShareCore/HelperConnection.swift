// MARK: - HelperConnection.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The app's end of the connection to CalShare Helper: every Supervisor action it uses, as an
// async call. One connection is kept open, so the helper can say when something changes; when
// the helper restarts, the next call opens another. Every call ends, whatever the helper does.

import Foundation

public final class HelperConnection: Sendable, Loggable {
    public static let logTag = "[HelperConnection]"

    /// NSXPCConnection is safe to use from any thread, but isn't marked so.
    private struct Open: @unchecked Sendable { let connection: NSXPCConnection }

    private let make: @Sendable () -> NSXPCConnection
    private let requirement: @Sendable () -> String?
    private let checksIdentity: Bool
    private let callbacks: Callbacks
    private let open = Locked<Open?>(nil)

    /// Connects to `service`, and only to a helper that satisfies `requirement`.
    public convenience init(service: String, requirement: @escaping @Sendable () -> String?,
                            onChange: @escaping @Sendable () -> Void, onShowOverview: @escaping @Sendable () -> Void) {
        self.init(make: { NSXPCConnection(machServiceName: service, options: []) }, requirement: requirement, checksIdentity: true,
                  callbacks: Callbacks(onChange: onChange, onShowOverview: onShowOverview))
    }

    init(make: @escaping @Sendable () -> NSXPCConnection, requirement: @escaping @Sendable () -> String?, checksIdentity: Bool, callbacks: Callbacks) {
        self.make = make
        self.requirement = requirement
        self.checksIdentity = checksIdentity
        self.callbacks = callbacks
    }

    final class Callbacks: NSObject, HelperClientXPC, Sendable {
        let onChange: @Sendable () -> Void
        let onShowOverview: @Sendable () -> Void
        init(onChange: @escaping @Sendable () -> Void, onShowOverview: @escaping @Sendable () -> Void) {
            self.onChange = onChange
            self.onShowOverview = onShowOverview
        }
        func changed() { onChange() }
        func showOverview() { onShowOverview() }
    }

    // MARK: Connecting

    private func connection() throws -> NSXPCConnection {
        if let existing = open.current { return existing.connection }
        let requirement = requirement()
        guard requirement != nil || !checksIdentity else { throw HelperError.untrusted }
        return open.withLock { open -> Open in
            if let existing = open { return existing }
            let connection = make()
            connection.remoteObjectInterface = NSXPCInterface(with: (any HelperXPC).self)
            connection.exportedInterface = NSXPCInterface(with: (any HelperClientXPC).self)
            connection.exportedObject = callbacks
            if let requirement { connection.setCodeSigningRequirement(requirement) }
            let id = ObjectIdentifier(connection)
            connection.invalidationHandler = { [weak self] in self?.drop(id) }
            // The helper stopped. Told so at once, the app sees it come back at once.
            connection.interruptionHandler = { [weak self] in
                self?.drop(id)
                self?.callbacks.onChange()
            }
            connection.resume()
            let new = Open(connection: connection)
            open = new
            return new
        }.connection
    }

    public var isOpen: Bool { open.current != nil }

    private func drop(_ id: ObjectIdentifier) {
        let dropped = open.withLock { open -> Open? in
            guard let current = open, ObjectIdentifier(current.connection) == id else { return nil }
            open = nil
            return current
        }
        if dropped != nil { log("Lost the connection to CalShare Helper", level: .debug) }
        dropped?.connection.invalidate()
    }

    /// Closes the connection; the next call opens another.
    public func close() {
        open.withLock { open -> Open? in
            defer { open = nil }
            return open
        }?.connection.invalidate()
    }

    /// One call: `body` gets the helper and what to answer with. The reply, an error and the
    /// timeout race, and the first settles it.
    private func call<T: Sendable>(timeout: TimeInterval, _ body: (any HelperXPC, @escaping @Sendable (T) -> Void) -> Void) async throws -> T {
        let connection = try connection()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            let waiting = Locked<CheckedContinuation<T, any Error>?>(continuation)
            let settle: @Sendable (Result<T, any Error>) -> Void = { result in
                waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }?.resume(with: result)
            }
            let id = ObjectIdentifier(connection)
            let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.drop(id)
                Self.log("Calling CalShare Helper failed: \((error as NSError).domain) \((error as NSError).code), \((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)", level: .warning)
                settle(.failure(Self.translate(error as NSError)))
            }
            guard let helper = proxy as? any HelperXPC else { return settle(.failure(HelperError.unreachable)) }
            body(helper) { settle(.success($0)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { settle(.failure(HelperError.timedOut)) }
        }
    }

    private static func translate(_ error: NSError) -> HelperError {
        guard error.domain == NSCocoaErrorDomain else { return .unreachable }
        return switch error.code {
        case NSXPCConnectionInterrupted, NSXPCConnectionReplyInvalid: .interrupted
        case NSXPCConnectionCodeSigningRequirementFailure: .untrusted
        default: .unreachable
        }
    }

    // MARK: Calls

    public func hello(timeout: TimeInterval = 5) async throws -> HelperHello {
        let data: Data = try await call(timeout: timeout) { helper, reply in helper.hello(reply: reply) }
        return try JSONDecoder().decode(HelperHello.self, from: data)
    }

    /// Long enough for the slowest request there is, a restore or an export of a very large
    /// database; a helper that stops ends the call at once.
    private static let patience: TimeInterval = 600

    /// Named apart from `ask`: for a reply that is itself optional data, Swift would choose this
    /// one and return it still encoded.
    private func send(_ request: HelperRequest, timeout: TimeInterval = patience) async throws -> Data? {
        let encoded = try JSONEncoder().encode(request)
        if !["snapshot", "dashboardInFront"].contains(request.name) { log("Asking for \(request.name)", level: .debug) }
        let once: @Sendable () async throws -> Data = {
            try await self.call(timeout: timeout) { helper, reply in helper.handle(encoded, reply: reply) }
        }
        let data: Data
        do { data = try await once() } catch let error as HelperError where request.isRepeatable && [.interrupted, .unreachable].contains(error) {
            data = try await once()
        }
        let reply = try JSONDecoder().decode(HelperReply.self, from: data)
        if let error = reply.error {
            log("\(request.name) was refused: \(error)", level: .warning)
            throw HelperError.refused(error)
        }
        return reply.value
    }

    private func ask<T: Decodable>(_ request: HelperRequest, timeout: TimeInterval = patience, for type: T.Type = T.self) async throws -> T {
        guard let data = try await send(request, timeout: timeout) else { throw HelperError.refused("CalShare Helper sent an empty reply.") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func snapshot() async throws -> SupervisorSnapshot { try await ask(.snapshot, timeout: 15) }
    public func perform(_ fix: FixAction) async throws { _ = try await send(.perform(fix)) }
    public func updateConfiguration(from old: ServerConfiguration, to new: ServerConfiguration) async throws {
        _ = try await send(.changeConfiguration(from: old, to: new))
    }
    public func changePorts(https: UInt16, http: UInt16) async throws { _ = try await send(.changePorts(https: https, http: http)) }
    @discardableResult
    public func createAccount(username: String, displayName: String, password: String) async throws -> AccountSummary {
        try await ask(.createAccount(username: username, displayName: displayName, password: password))
    }
    public func setPassword(_ password: String, for username: String) async throws { _ = try await send(.setPassword(password, username: username)) }
    public func checkPassword(_ password: String, for username: String) async throws -> Bool { try await ask(.checkPassword(password, username: username)) }
    public func deleteAccount(_ username: String) async throws { _ = try await send(.deleteAccount(username)) }
    public func setShare(of id: Int64, with username: String, access: ShareAccess?) async throws {
        _ = try await send(.setShare(collectionID: id, username: username, access: access))
    }
    public func profileData(for username: String, password: String?, forThisMac: Bool = false) async throws -> Data? {
        try await ask(.profile(username: username, password: password, forThisMac: forThisMac))
    }
    public func enrollmentURL(for username: String, secure: Bool) async throws -> URL? { try await ask(.enrollmentURL(username: username, secure: secure)) }
    public func authorityCertificate() async throws -> Data? { try await ask(.authorityCertificate) }
    public func checkTrustNow() async throws -> Bool? { try await ask(.checkTrustNow) }
    public func recheckTrust() async throws { _ = try await send(.recheckTrust) }
    public func restore(_ record: BackupRecord) async throws { _ = try await send(.restore(record)) }
    public func deleteBackup(_ record: BackupRecord) async throws { _ = try await send(.deleteBackup(record)) }
    public func verifyData() async throws -> VerificationReport { try await ask(.verifyData) }
    public func revealBackups() async throws { _ = try await send(.revealBackups) }
    public func setDebugLogging(_ on: Bool) async throws { _ = try await send(.debugLogging(on), timeout: 5) }
    public func revealLog() async throws { _ = try await send(.revealLog) }
    public func setDashboardInFront(_ inFront: Bool) async throws { _ = try await send(.dashboardInFront(inFront), timeout: 5) }
    public func eraseAllData() async throws { _ = try await send(.eraseAllData) }

    /// Exports into `folder`, which only the app may write to: the helper prepares the files, and
    /// they are copied from there. Returns how many there are.
    public func export(to folder: URL) async throws -> Int {
        let names: [String] = try await ask(.export)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names {
                let source: FileHandle? = try await call(timeout: 30) { (helper, reply: @escaping @Sendable (FileHandle?) -> Void) in helper.exported(name, reply: reply) }
                guard let source else { throw HelperError.refused("“\(name)” couldn't be read back from CalShare Helper.") }
                defer { try? source.close() }
                try Self.copy(source, to: folder.appendingPathComponent(name))
            }
        } catch {
            _ = try? await send(.finishExport(count: 0, folder: nil))
            throw error
        }
        _ = try? await send(.finishExport(count: names.count, folder: folder.lastPathComponent))
        return names.count
    }

    /// Never over a file that's there already, as when exporting twice on one day.
    private static func copy(_ source: FileHandle, to wanted: URL) throws {
        let files = FileManager.default
        let folder = wanted.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        func create(_ name: String) -> URL? {
            var url = folder.appendingPathComponent(name).appendingPathExtension(wanted.pathExtension), number = 2
            while files.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(name) \(number)").appendingPathExtension(wanted.pathExtension)
                number += 1
            }
            return files.createFile(atPath: url.path, contents: nil) ? url : nil
        }
        // Some disks refuse names others take.
        guard let url = create(wanted.deletingPathExtension().lastPathComponent) ?? create("Untitled") else { throw CocoaError(.fileWriteUnknown) }
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
        } catch {
            try? files.removeItem(at: url)
            throw error
        }
    }

    // Handing over data

    func begin() async throws { _ = try await send(.begin) }
    func commitImport(_ manifest: [String: Data]) async throws { _ = try await send(.commitImport(manifest)) }
    func stage(_ name: String, contents: FileHandle, digest: Data) async throws {
        let failure: String? = try await call(timeout: Self.patience) { (helper, reply: @escaping @Sendable (String?) -> Void) in
            helper.stage(name, contents: contents, digest: digest, reply: reply)
        }
        if let failure { throw HelperError.refused(failure) }
    }
}

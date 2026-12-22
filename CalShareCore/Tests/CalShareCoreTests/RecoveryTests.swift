// MARK: - RecoveryTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Failures caused for real (files deleted, damaged, locked, or replaced while CalShare runs),
// and what must be true afterward: nothing lost that could be kept, and nothing called healthy
// that isn't.

import Foundation
import Testing
@testable import CalShareCore

@Suite(.serialized) struct RecoveryTests {
    private let files = FileManager.default

    private func start(_ directory: URL, _ adjust: (inout Supervisor.Options) -> Void = { _ in }) async throws -> Supervisor {
        var options = Supervisor.Options()
        options.advertiseBonjour = false
        options.watchNetwork = false
        options.manageProcessActivity = false
        adjust(&options)
        let paths = CalSharePaths(base: directory)
        if !files.fileExists(atPath: paths.configuration.path), !files.fileExists(atPath: paths.configurationCopy.path) {
            var configuration = ServerConfiguration()
            (configuration.httpsPort, configuration.httpPort) = (0, 0)
            try ConfigurationStore(url: paths.configuration).save(configuration)
        }
        let supervisor = Supervisor(paths: paths, options: options)
        supervisor.start()
        return supervisor
    }

    private func card(_ supervisor: Supervisor, _ id: String) -> ComponentHealth? { supervisor.snapshot().health.first { $0.id == id } }
    private func perform(_ supervisor: Supervisor, _ fix: FixAction) async { await withCheckedContinuation { done in supervisor.perform(fix) { done.resume() } } }
    private func calendar(_ store: Store) throws -> Int64 {
        let user = try #require(try store.users().first)
        return try #require(try store.collections(ownerID: user.id, kind: .calendar).first).id
    }
    private func add(_ range: Range<Int>, to store: Store) throws {
        let id = try calendar(store)
        for index in range {
            let text = Fixtures.event(uid: "item\(index)-", extra: "DESCRIPTION:\(String(repeating: "d", count: 3_000))\r\n")
            _ = try store.putResource(collectionID: id, uri: "\(index).ics", input: .init(data: Data(text.utf8), component: "VEVENT", uid: "item\(index)-"))
        }
    }
    /// Overwrites the page of the database file that holds `text`.
    private func damage(_ url: URL, pageHolding text: String) throws {
        var data = try Data(contentsOf: url)
        let at = try #require(data.range(of: Data(text.utf8))).lowerBound / 4_096 * 4_096
        data.replaceSubrange(at..<at + 4_096, with: Data(repeating: 0x42, count: 4_096))
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    // MARK: Database

    @Test func aDatabaseDeletedWhileRunningComesBack() async throws {
        let directory = Fixtures.temporaryDirectory()
        let supervisor = try await start(directory)
        defer { supervisor.stop() }
        try supervisor.createAccount(username: "carol", displayName: "", password: "integration-pass")
        await perform(supervisor, .backupNow)
        for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: CalSharePaths(base: directory).database.path + suffix) }
        supervisor.runChecks()
        #expect(card(supervisor, "database")?.summary == "Restored from backup")
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
        try supervisor.createAccount(username: "dave", displayName: "", password: "integration-pass")
        _ = try await IntegrationTests.waitForPorts(supervisor)
    }

    /// An empty database here would have every device refused, and read as healthy.
    @Test func backupsThatCannotBeReadAreNotMissing() async throws {
        let directory = Fixtures.temporaryDirectory(), paths = CalSharePaths(base: directory)
        let first = try await start(directory)
        try first.createAccount(username: "carol", displayName: "", password: "integration-pass")
        await perform(first, .backupNow)
        first.stop()
        try files.removeItem(at: paths.database)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: paths.backups.path)
        let second = try await start(directory)
        defer { second.stop() }
        #expect(second.snapshot().accounts.isEmpty && !files.fileExists(atPath: paths.database.path))
        #expect(card(second, "database")?.state == .error)
        #expect(card(second, "accounts")?.summary == "Waiting for the database")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.backups.path)
        second.runMaintenance()
        #expect(second.snapshot().accounts.map(\.username) == ["carol"])
        // The same goes for a single backup file.
        let record = try #require(second.snapshot().backups.first)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: record.url.path)
        #expect(BackupManager.verdict(on: record.url) == .unreadable)
    }

    @Test func aReadOnlyDatabaseIsMadeWritable() async throws {
        let directory = Fixtures.temporaryDirectory(), database = CalSharePaths(base: directory).database
        let first = try await start(directory)
        first.stop()
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database.path)
        let second = try await start(directory)
        #expect(card(second, "database")?.state == .ok)
        try second.createAccount(username: "carol", displayName: "", password: "integration-pass")
        second.stop()
        // Locked, so permissions don't help: devices can read, and the card says what's wrong.
        try files.setAttributes([.immutable: true], ofItemAtPath: database.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: database.path) }
        let third = try await start(directory)
        defer { third.stop() }
        #expect(card(third, "database")?.summary == Supervisor.databaseReadOnly)
        #expect(third.snapshot().accounts.map(\.username) == ["carol"])
        try files.setAttributes([.immutable: false], ofItemAtPath: database.path)
        third.runMaintenance()
        #expect(card(third, "database")?.state == .ok)
        try third.createAccount(username: "dave", displayName: "", password: "integration-pass")
    }

    /// Damage confined to an index loses nothing, and only a backup's fuller check finds it.
    @Test func damagedIndexesAreRebuilt() async throws {
        let directory = Fixtures.temporaryDirectory(), database = CalSharePaths(base: directory).database
        let first = try await start(directory)
        try first.createAccount(username: "carol", displayName: "", password: "integration-pass")
        let store = try #require(first.store)
        try add(0..<5, to: store)
        let page = Int(try #require(try store.db.queryOne("SELECT rootpage FROM sqlite_master WHERE name = 'resources_uid'")).int("rootpage"))
        first.stop()
        var data = try Data(contentsOf: database)
        let range = (page - 1) * 4_096..<page * 4_096
        let name = try #require(data.range(of: Data("item3-".utf8), in: range))
        data.replaceSubrange(name, with: Data("wrong!".utf8))
        try data.write(to: database)

        let second = try await start(directory)
        defer { second.stop() }
        let epoch = second.store?.syncEpoch
        await perform(second, .backupNow)
        #expect(card(second, "backups")?.state == .ok && card(second, "database")?.state == .ok)
        #expect(second.snapshot().events.contains { $0.message.contains("nothing was lost") })
        #expect(second.snapshot().statistics.events == 5 && second.store?.syncEpoch != epoch)
        #expect(!files.fileExists(atPath: CalSharePaths(base: directory).damaged.path))
    }

    /// Whatever was saved after the last backup is read from the damaged file, not lost.
    @Test func newerItemsSurviveARestore() async throws {
        let directory = Fixtures.temporaryDirectory(), database = CalSharePaths(base: directory).database
        do {
            let store = try Store(url: database)
            _ = try store.createUser(username: "carol", displayName: "", passwordHash: "x")
            try add(0..<20, to: store)
            try BackupManager(directory: CalSharePaths(base: directory).backups).create(from: store, kind: "auto")
            try store.db.run("UPDATE resources SET modified_at = modified_at - 3600")
            try add(20..<60, to: store)
            let trip = try store.createCollection(ownerID: 1, kind: .calendar, uri: "trip", displayName: "Trip", components: ["VEVENT"])
            _ = try store.putResource(collectionID: trip.id, uri: "t.ics", input: .init(data: Data(Fixtures.event(uid: "t").utf8), component: "VEVENT", uid: "t"))
            store.checkpoint()
            store.close()
        }
        try damage(database, pageHolding: "UID:item40-")
        let supervisor = try await start(directory)
        defer { supervisor.stop() }
        #expect(card(supervisor, "database")?.summary == "Restored from backup")
        #expect(card(supervisor, "database")?.detail?.contains("recovered from the damaged file") == true)
        let store = try #require(supervisor.store)
        let names = Set(try store.resources(collectionID: try calendar(store)).map(\.uri))
        #expect((0..<20).allSatisfy { names.contains("\($0).ics") })
        #expect(names.count >= 50, "\(names.count) of 60")
        #expect(supervisor.snapshot().statistics.events == names.count + 1)
        #expect(try store.integrityCheck())
    }

    @Test func aDamagedDatabaseWithoutABackupIsSalvaged() async throws {
        let directory = Fixtures.temporaryDirectory(), database = CalSharePaths(base: directory).database
        do {
            let store = try Store(url: database)
            _ = try store.createUser(username: "carol", displayName: "", passwordHash: "x")
            try add(0..<40, to: store)
            store.checkpoint()
            store.close()
        }
        try damage(database, pageHolding: "UID:item20-")
        let supervisor = try await start(directory)
        defer { supervisor.stop() }
        #expect(card(supervisor, "database")?.summary == Supervisor.databaseSalvaged)
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
        #expect(supervisor.snapshot().statistics.events >= 30)
    }

    @Test func aNewerDatabaseIsLeftAlone() throws {
        let url = Fixtures.temporaryDirectory().appendingPathComponent("s.sqlite")
        let store = try Store(url: url)
        try store.db.execute("PRAGMA user_version = 99")
        store.close()
        #expect(throws: SQLiteError.self) { try Store(url: url) }
    }

    @Test func aFullDiskIsSaidToBeFull() async throws {
        let (handler, store, user) = try Fixtures.handler()
        let pages = try #require(try store.db.queryOne("PRAGMA page_count")).int("page_count")
        try store.db.execute("PRAGMA max_page_count = \(pages)")
        let big = Fixtures.request("PUT", "/dav/calendars/alice/calendar/a.ics", body: Fixtures.event(extra: "DESCRIPTION:\(String(repeating: "x", count: 200_000))\r\n"))
        #expect(handler.handle(big).status == 507)
        #expect(try store.users().map(\.id) == [user.id])

        let free = Locked<Int64>(1_000)
        let supervisor = try await start(Fixtures.temporaryDirectory()) { $0.freeSpace = { _ in free.current } }
        defer { supervisor.stop() }
        #expect(card(supervisor, "database")?.summary == Supervisor.diskAlmostFull)
        free.withLock { $0 = 1 << 40 }
        supervisor.runMaintenance()
        #expect(card(supervisor, "database")?.state == .ok)
    }

    // MARK: Backups

    @Test func backupsRecoverFromAMissingFolderAndLeaveNoPieces() async throws {
        let directory = Fixtures.temporaryDirectory(), backups = CalSharePaths(base: directory).backups
        let supervisor = try await start(directory)
        defer { supervisor.stop() }
        try supervisor.createAccount(username: "carol", displayName: "", password: "integration-pass")
        await perform(supervisor, .acknowledgeAddressChange)  // After the backup that a new account gets.
        try files.removeItem(at: backups)
        await perform(supervisor, .backupNow)
        #expect(card(supervisor, "backups")?.state == .ok && supervisor.snapshot().backups.count == 1)

        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: backups.path)
        for _ in 0..<3 { await perform(supervisor, .backupNow) }
        #expect(card(supervisor, "backups")?.state == .error)
        #expect(supervisor.snapshot().events.filter { $0.message.hasPrefix("Backup failed") }.count == 1)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backups.path)
        // Tried again without waiting for the hour, or for someone to press the button.
        supervisor.runMaintenance()
        #expect(card(supervisor, "backups")?.state == .ok)
        #expect(try files.contentsOfDirectory(atPath: backups.path).allSatisfy { $0.hasSuffix(".sqlite") })
    }

    // MARK: Settings & certificates

    @Test func settingsComeBackFromTheirCopy() throws {
        let store = ConfigurationStore(url: Fixtures.temporaryDirectory().appendingPathComponent("config.json"))
        var configuration = ServerConfiguration()
        configuration.setupCompleted = true
        configuration.preferredHostname = "192.168.1.9"
        try store.save(configuration)
        try Data("{\"httpsPort\"".utf8).write(to: store.url)
        #expect(store.load().0 == configuration)
        #expect(store.load().1 == nil)
        try files.removeItem(at: store.url)
        #expect(store.load().0 == configuration)
        // One bad value costs only itself.
        try Data(#"{"httpsPort": 70000, "httpPort": 9191, "keepAwake": "yes", "setupCompleted": true}"#.utf8).write(to: store.url)
        let loaded = store.load().0
        #expect(loaded.httpPort == 9191 && loaded.setupCompleted && loaded.httpsPort == 8443 && !loaded.keepAwake)
    }

    @Test func theAuthorityComesBackFromItsCopy() async throws {
        let directory = Fixtures.temporaryDirectory(), paths = CalSharePaths(base: directory)
        let first = try await start(directory)
        let original = try #require(first.authorityCertificate)
        first.stop()
        let file = paths.certificates.appendingPathComponent("authority.json")
        for ruin in [{ try Data("{".utf8).write(to: file) }, { try FileManager.default.removeItem(at: paths.certificates) }] {
            try ruin()
            let supervisor = try await start(directory)
            #expect(supervisor.authorityCertificate == original)
            #expect(files.fileExists(atPath: file.path))
            supervisor.stop()
        }
        // A certificate with someone else's key would fail every connection.
        let store = CertificateStore(directory: paths.certificates)
        var mixed = try #require(try store.load("server"))
        mixed.privateKey = try CertificateBuilder.makeAuthority(commonName: "Other").privateKey
        try store.save(mixed, as: "server")
        #expect(throws: CertificateStore.DamagedFile.self) { try store.load("server") }
        let last = try await start(directory)
        defer { last.stop() }
        _ = try await IntegrationTests.waitForPorts(last)
        #expect(last.authorityCertificate == original && card(last, "certificate")?.state == .ok)
    }

    /// A clock that's years off after a drained battery mustn't cost every device its setup.
    @Test func anExpiringAuthorityIsNotReplacedAtOnce() async throws {
        let directory = Fixtures.temporaryDirectory(), paths = CalSharePaths(base: directory)
        var authority = try CertificateBuilder.makeAuthority(commonName: "Test")
        authority.notAfter = Date().addingTimeInterval(86_400)
        try CertificateStore(directory: paths.certificates).save(authority, as: "authority")
        let patient = try await start(directory)
        patient.runMaintenance()
        #expect(patient.authorityCertificate == authority.certificateDER)
        patient.stop()
        let later = try await start(directory) { $0.clockGrace = 0 }
        defer { later.stop() }
        #expect(later.authorityCertificate != authority.certificateDER)
    }

    // MARK: Server

    @Test func aFailingServerIsRestartedLessAndLessOften() {
        #expect((0...400).filter(Supervisor.shouldRestart(afterFailures:)) == [2, 4, 8, 16, 32, 64, 90, 180, 270, 360])
    }

    @Test func theSetupServiceIsProbed() async throws {
        let supervisor = try await start(Fixtures.temporaryDirectory())
        let ports = try await IntegrationTests.waitForPorts(supervisor)
        #expect(!SelfProbe.plain(port: ports.https, token: "x", timeout: 1))
        await perform(supervisor, .checkNetworkAccess)
        #expect(!supervisor.snapshot().events.contains { $0.message.contains("stopped answering") })
        supervisor.stop()
        #expect(!SelfProbe.plain(port: ports.http, token: "x", timeout: 1))
    }

    @Test func requestsThatNeverFinishAreReported() async throws {
        let supervisor = try await start(Fixtures.temporaryDirectory()) { $0.overdueThreshold = 0.2 }
        defer { supervisor.stop() }
        let ports = try await IntegrationTests.waitForPorts(supervisor)
        try supervisor.createAccount(username: "carol", displayName: "", password: "integration-pass")
        let session = try IntegrationTests.session(for: supervisor)
        let db = try #require(supervisor.store).db
        let release = DispatchSemaphore(value: 0), held = Locked(false)
        // Something keeps the database to itself.
        DispatchQueue.global().async { _ = try? db.transaction { held.withLock { $0 = true }; release.wait() } }
        while !held.current { try await Task.sleep(for: .milliseconds(10)) }
        async let answer = IntegrationTests.send(session, "PROPFIND", "https://127.0.0.1:\(ports.https)/dav/calendars/carol/", headers: ["Depth": "0"])
        try await Task.sleep(for: .seconds(1))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { release.signal() }
        supervisor.runChecks()
        supervisor.runChecks()
        _ = try await answer
        #expect(supervisor.snapshot().events.filter { $0.message.contains("has had no answer") }.count == 1)
    }

    /// Quitting is the way out of a stuck Supervisor, so it can't wait for it forever.
    @Test func quittingDoesNotWaitForAStuckSupervisor() async throws {
        let supervisor = try await start(Fixtures.temporaryDirectory()) { $0.stallThreshold = 0.6 }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        supervisor.occupyQueue(for: 9)
        for _ in 0..<40 where supervisor.stalledSince == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(supervisor.stalledSince != nil)
        let began = Date()
        supervisor.stop()
        #expect(Date().timeIntervalSince(began) < 6)
    }

    /// The setup port being taken is no reason to disconnect every device.
    @Test func onlyTheBlockedPortMoves() async throws {
        let first = try await start(Fixtures.temporaryDirectory())
        defer { first.stop() }
        let taken = try await IntegrationTests.waitForPorts(first).http
        let directory = Fixtures.temporaryDirectory()
        var configuration = ServerConfiguration()
        configuration.httpsPort = PortFinder.nextFree(after: 21_000)
        configuration.httpPort = taken
        try ConfigurationStore(url: CalSharePaths(base: directory).configuration).save(configuration)
        let second = try await start(directory)
        defer { second.stop() }
        for _ in 0..<50 where second.snapshot().httpsPort == nil || card(second, "setup")?.state != .warning { try await Task.sleep(for: .milliseconds(100)) }
        await perform(second, .useNextFreePort)
        #expect(second.currentConfiguration.httpsPort == configuration.httpsPort)
        #expect(second.currentConfiguration.httpPort != taken)
    }

    @Test func storageFailuresDoNotRestartTheServer() {
        var ledger = FaultLedger()
        for _ in 0..<5 { ledger.add(.storage, "x") }
        #expect(!ledger.isBurst())
    }
}

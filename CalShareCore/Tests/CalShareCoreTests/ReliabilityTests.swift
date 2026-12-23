// MARK: - ReliabilityTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The rare moments that decide whether devices keep the right data: storage that fails for
// a while, a database that goes missing, and collections that are deleted and made again.

import Foundation
import Testing
@testable import CalShareCore

@Suite struct TokenLifetimeTests {
    private func token(_ handler: DAVHandler, _ path: String) throws -> (sync: String, ctag: String) {
        let response = handler.handle(Fixtures.request("PROPFIND", path, body: """
            <d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/"><d:prop><d:sync-token/><cs:getctag/></d:prop></d:propfind>
            """, headers: [("Depth", "0")]))
        let props = try #require(try response.multistatus()[path]?.props)
        return (try #require(props["sync-token"]), try #require(props["getctag"]))
    }

    private func sync(_ handler: DAVHandler, _ path: String, _ token: String) -> HTTPResponse {
        handler.handle(Fixtures.request("REPORT", path, body: """
            <d:sync-collection xmlns:d="DAV:"><d:sync-token>\(token)</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:getetag/></d:prop></d:sync-collection>
            """))
    }

    /// SQLite hands the highest ID out again once its row is gone. A device that kept the
    /// deleted calendar's token would then be told nothing changed.
    @Test func aRecreatedCalendarRefusesTheOldOnesTokens() throws {
        let (handler, store, user) = try Fixtures.handler()
        let path = "/dav/calendars/alice/trip/"
        let first = try store.createCollection(ownerID: user.id, kind: .calendar, uri: "trip", displayName: "Trip", components: ["VEVENT"])
        let old = try token(handler, path)
        try store.deleteCollectionKeepingRequired(first.id)
        let second = try store.createCollection(ownerID: user.id, kind: .calendar, uri: "trip", displayName: "Trip", components: ["VEVENT"])
        #expect(second.id != first.id)
        let new = try token(handler, path)
        #expect(new.sync != old.sync)
        #expect(new.ctag != old.ctag)
        let response = sync(handler, path, old.sync)
        #expect(response.status == 403)
        #expect(response.text.contains("valid-sync-token"))
        #expect(sync(handler, path, new.sync).status == 207)
    }

    @Test func aRecreatedAccountRefusesTheOldOnesTokens() throws {
        let (handler, store, user) = try Fixtures.handler()
        let path = "/dav/calendars/alice/calendar/"
        let old = try token(handler, path)
        try store.deleteUser(user.id)
        try store.createUser(username: "alice", displayName: "Alice", passwordHash: PasswordHasher.hash("correct horse", iterations: 1_000))
        #expect(sync(handler, path, old.sync).status == 403)
        #expect(try token(handler, path).ctag != old.ctag)
    }
}

@Suite struct StorageFailureTests {
    /// SQLite gives back a connection even when opening fails; it has to be closed, and what's
    /// asked of a closed one has to have an answer.
    @Test func closedAndUnopenableDatabasesAreHandled() throws {
        let database = try SQLiteConnection(url: Fixtures.temporaryDirectory().appendingPathComponent("test.sqlite"))
        #expect(throws: SQLiteError.self) { try database.backup(to: URL(fileURLWithPath: "/nonexistent/backup.sqlite")) }
        try database.execute("CREATE TABLE t (a); INSERT INTO t VALUES (1)")
        #expect(database.lastInsertRowID == 1)
        database.close()
        #expect(database.lastInsertRowID == 0)
        #expect(throws: SQLiteError.self) { try database.run("INSERT INTO t VALUES (2)") }
    }

    /// Replies come on the advertiser's own queue, and can come just as it goes away.
    @Test func anAdvertiserCanGoAwayWhileRepliesArrive() async throws {
        for round in 0..<40 {
            let advertiser = BonjourAdvertiser()
            advertiser.advertise(name: "CalShare Test \(UUID().uuidString.prefix(8))", port: 9)
            try await Task.sleep(for: .milliseconds(round * 3))
        }
    }

    /// 401 would make every device ask for its password, and count toward a lockout.
    @Test func signInDuringAStorageFailureIsUnavailableNotRefused() throws {
        let (handler, store, _) = try Fixtures.handler()
        store.close()
        for _ in 0..<12 {
            #expect(handler.handle(Fixtures.request("PROPFIND", "/dav/calendars/alice/", headers: [("Depth", "0")])).status == 503)
        }
    }

    /// 404 for an item in a multiget tells the device to delete its copy.
    @Test func multigetDuringAStorageFailureNeverReportsItemsMissing() throws {
        let (handler, store, user) = try Fixtures.handler()
        let body = """
            <c:calendar-multiget xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><d:getetag/></d:prop><d:href>/dav/calendars/alice/calendar/a.ics</d:href></c:calendar-multiget>
            """
        let request = Fixtures.request("REPORT", "/dav/calendars/alice/", body: body)
        #expect(handler.handleInternally(request, as: user).status == 207)
        store.close()
        #expect(handler.handleInternally(request, as: user).status >= 500)
    }
}

@Suite struct TextEdgeTests {
    /// Folding splits between octets, so a continuation line can begin with a combining
    /// mark or a variation selector, which Swift joins to the space before it.
    @Test func unfoldsBeforeCombiningCharacters() throws {
        for mark in ["\u{FE0F}", "\u{200D}", "\u{0301}", "\u{1F3FD}"] {
            #expect(ContentLineParser.unfold("SUMMARY:x\r\n \(mark)y\r\nUID:1\r\n") == ["SUMMARY:x\(mark)y", "UID:1"])
            #expect(try ContentLineParser.parseLine("SUMMARY:\(mark)y").value == "\(mark)y")
            #expect(ContentLineParser.unescapeText("a\\,\(mark)b") == "a,\(mark)b")
        }
        for length in 55...80 {
            let summary = String(repeating: "a", count: length) + "❤️👩🏽‍🚀e\u{0301}"
            let component = try #require(try ContentLineParser.parse("BEGIN:VEVENT\r\nSUMMARY:\(summary)\r\nEND:VEVENT\r\n").first)
            let again = try #require(try ContentLineParser.parse(ContentLineParser.serialize(component)).first)
            #expect(again == component)
        }
    }

    @Test func mergedCardsHaveNoBlankLinesBetweenThem() {
        let merged = VCard.merge([Data(Fixtures.card().utf8), Data(Fixtures.card().utf8)])
        #expect(!merged.contains("\r\n\r\n"))
    }

    @Test func aRealNetworkBeatsAVirtualOne() {
        let network = NetworkSnapshot(localHostName: "Mac", computerName: "Mac", addresses: [
            InterfaceAddress(interface: "bridge100", address: "192.168.64.1", family: .ipv4),
            InterfaceAddress(interface: "en0", address: "192.168.1.5", family: .ipv4),
            InterfaceAddress(interface: "utun4", address: "100.80.1.2", family: .ipv4),
        ])
        #expect(network.primaryLANAddress == "192.168.1.5")
    }
}

@Suite(.serialized) struct DatabaseRecoveryTests {
    /// An empty database in place of a missing one would have every device delete its copy.
    @Test func aMissingDatabaseComesBackFromTheBackup() async throws {
        let directory = Fixtures.temporaryDirectory()
        let paths = CalSharePaths(base: directory)
        do {
            let supervisor = try IntegrationTests.makeSupervisor(at: directory)
            supervisor.start()
            _ = try await IntegrationTests.waitForPorts(supervisor)
            try supervisor.createAccount(username: "carol", displayName: "Carol", password: "integration-pass")
            supervisor.perform(.backupNow)
            for _ in 0..<50 where supervisor.snapshot().backups.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            supervisor.stop()
        }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: paths.database.path + suffix) }

        let supervisor = try IntegrationTests.makeSupervisor(at: directory)
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
        #expect(supervisor.store?.syncEpoch.isEmpty == false)

        // Checking the restored database clears the warning about it.
        func database() -> ComponentHealth? { supervisor.snapshot().health.first { $0.id == "database" } }
        #expect(database()?.summary == "Restored from backup")
        await withCheckedContinuation { done in supervisor.perform(.repairDatabase) { done.resume() } }
        #expect(database()?.summary == "Healthy")
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
    }

    /// With a good backup that can't be put in place (a full disk), an empty database would
    /// be worse than none: it waits, and restores once it can.
    @Test func neverStartsEmptyWhenABackupCannotBeCopied() async throws {
        let directory = Fixtures.temporaryDirectory()
        let paths = CalSharePaths(base: directory)
        do {
            let store = try Store(url: paths.database)
            defer { store.close() }
            try store.createUser(username: "carol", displayName: "Carol", passwordHash: "x")
            try BackupManager(directory: paths.backups).create(from: store, kind: "manual")
        }
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: paths.database.path + suffix) }
        let damage = Data(repeating: 0x42, count: 8192)
        try damage.write(to: paths.database)
        // Something immovable where the copy goes.
        try FileManager.default.createDirectory(at: paths.stagedDatabase, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: paths.stagedDatabase.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: paths.stagedDatabase.path) }

        let supervisor = try IntegrationTests.makeSupervisor(at: directory)
        supervisor.start()
        defer { supervisor.stop() }
        func database() -> ComponentHealth? { supervisor.snapshot().health.first { $0.id == "database" } }
        #expect(database()?.summary == "Couldn't restore a backup")
        #expect(supervisor.store == nil)
        #expect(try Data(contentsOf: paths.database) == damage)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: paths.stagedDatabase.path)
        await withCheckedContinuation { done in supervisor.perform(.repairDatabase) { done.resume() } }
        #expect(database()?.summary == "Restored from backup")
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
    }

    /// Old tokens must not come to match a database made after the old one was removed.
    @Test func aNewDatabaseStartsANewGeneration() async throws {
        var epochs = Set<String>()
        for _ in 0..<2 {
            let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
            supervisor.start()
            _ = try await IntegrationTests.waitForPorts(supervisor)
            epochs.insert(try #require(supervisor.store).syncEpoch)
            supervisor.stop()
        }
        #expect(epochs.count == 2 && !epochs.contains(""))
    }

    /// The database stops working while its file is fine: nothing may be replaced.
    @Test func aFailedCheckIsNotTakenForDamage() async throws {
        let directory = Fixtures.temporaryDirectory()
        let supervisor = try IntegrationTests.makeSupervisor(at: directory)
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        try supervisor.createAccount(username: "carol", displayName: "Carol", password: "integration-pass")
        supervisor.perform(.backupNow)
        for _ in 0..<50 where supervisor.snapshot().backups.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        supervisor.store?.close()
        await withCheckedContinuation { done in supervisor.perform(.repairDatabase) { done.resume() } }
        let card = try #require(supervisor.snapshot().health.first { $0.id == "database" })
        // Opened again, with everything still in it.
        #expect(card.state == .ok)
        #expect(supervisor.snapshot().accounts.map(\.username) == ["carol"])
        #expect(!FileManager.default.fileExists(atPath: CalSharePaths(base: directory).damaged.path))
    }

    @Test func readFailuresAreToldFromDamage() {
        #expect(SQLiteError(code: 266, message: "").isReadFailure)
        #expect(!SQLiteError(code: 266, message: "").isCorruption)
        #expect(SQLiteError(code: 267, message: "").isCorruption)
        #expect(!SQLiteError(code: 13, message: "").isReadFailure)
    }
}

@Suite(.serialized) struct TailscaleTests {
    private static let lan = InterfaceAddress(interface: "en0", address: "192.168.1.5", family: .ipv4)
    private static let tailscale = InterfaceAddress(interface: "utun4", address: "100.80.1.2", family: .ipv4)

    private static func network(_ addresses: [InterfaceAddress]) -> NetworkSnapshot {
        NetworkSnapshot(localHostName: "Studio", computerName: "Studio", addresses: addresses)
    }

    @Test func recognizesTailscaleHosts() {
        for host in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1", "mac.tail1234.ts.net", "Mac.Tail1234.TS.net"] {
            #expect(NetworkSnapshot.isTailscaleHost(host))
        }
        for host in ["100.63.0.1", "100.128.0.1", "192.168.1.5", "studio.local", "example.com", "ts.net.example.com"] {
            #expect(!NetworkSnapshot.isTailscaleHost(host))
        }
    }

    @Test(arguments: ["100.80.1.2", "studio.tail1234.ts.net"])
    func staysOnTheTailscaleIdentityWhileTailscaleIsOff(_ host: String) async throws {
        let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        supervisor.simulateNetwork(Self.network([Self.lan, Self.tailscale]))
        supervisor.updateConfiguration {
            if host.hasSuffix("ts.net") { $0.customHostnames = [host] }
            $0.preferredHostname = host
        }
        func card() -> ComponentHealth? { supervisor.snapshot().health.first { $0.id == "network" } }

        var snapshot = supervisor.snapshot()
        #expect(snapshot.deviceHostname == host)
        #expect(snapshot.certificateNames.contains(host))
        #expect(card()?.state == .ok)

        supervisor.simulateNetwork(Self.network([Self.lan]))
        snapshot = supervisor.snapshot()
        #expect(snapshot.deviceHostname == host)
        #expect(card()?.state == .error)
        #expect(card()?.summary == Supervisor.tailscaleDisconnected)
        #expect(card()?.fix == nil)
        #expect(!snapshot.events.contains { $0.message.contains("Reserve") || $0.message.contains("IP address changed from 192") })

        // Back on, with only Tailscale: nothing is wrong, and the card doesn't say so.
        supervisor.simulateNetwork(Self.network([Self.tailscale]))
        #expect(supervisor.snapshot().certificateNames.contains(host))
        #expect(card()?.state == .ok)
        #expect(card()?.detail?.contains("100.80.1.2 on Tailscale") == true)
    }

    @Test func aNewTailscaleAddressIsReported() async throws {
        let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        supervisor.simulateNetwork(Self.network([Self.lan, Self.tailscale]))
        supervisor.updateConfiguration { $0.preferredHostname = "100.80.1.2" }
        supervisor.simulateNetwork(Self.network([Self.lan, InterfaceAddress(interface: "utun4", address: "100.80.9.9", family: .ipv4)]))
        let card = supervisor.snapshot().health.first { $0.id == "network" }
        #expect(card?.state == .error)
        #expect(card?.summary == "Tailscale address changed to 100.80.9.9")
    }

    @Test func aLostLocalAddressStillSaysSo() async throws {
        let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        supervisor.simulateNetwork(Self.network([Self.lan]))
        supervisor.updateConfiguration { $0.preferredHostname = "192.168.1.5" }
        supervisor.simulateNetwork(Self.network([InterfaceAddress(interface: "en0", address: "192.168.1.9", family: .ipv4)]))
        let card = supervisor.snapshot().health.first { $0.id == "network" }
        #expect(card?.summary == "IP address changed to 192.168.1.9")
        #expect(card?.fix == .useLocalName)
    }

    @Test func anUnreadableNameIsNotARename() async throws {
        let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        supervisor.simulateNetwork(Self.network([Self.lan]))
        supervisor.simulateNetwork(NetworkSnapshot(localHostName: "", computerName: "", addresses: [Self.lan, Self.tailscale]))
        let snapshot = supervisor.snapshot()
        #expect(snapshot.deviceHostname == "Studio.local")
        #expect(snapshot.certificateNames.contains("studio.local"))
        #expect(snapshot.network.tailscaleAddress == "100.80.1.2")
    }
}

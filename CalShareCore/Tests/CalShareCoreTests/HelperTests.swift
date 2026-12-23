// MARK: - HelperTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// CalShare Helper: what the app and the helper say to each other, over a real XPC connection
// within the test, the handover of an older version's data, and the restart rules.

import CryptoKit
import Foundation
import Testing
@testable import CalShareCore

@Suite(.serialized) struct HelperTests {
    /// A service and a client connected to it, as the helper and the app are.
    final class Pair: @unchecked Sendable {
        let base: URL
        let service: HelperService
        let listener = NSXPCListener.anonymous()
        let client: HelperConnection
        let changes = Locked(0)
        let overviews = Locked(0)

        var paths: CalSharePaths { CalSharePaths(base: base.appendingPathComponent("Helper/Data", isDirectory: true)) }
        var appPaths: CalSharePaths { CalSharePaths(base: base.appendingPathComponent("App", isDirectory: true)) }

        init(at base: URL, trustsAnyone: Bool = true, stallThreshold: TimeInterval = 60, actions: HelperService.Actions = .init()) {
            self.base = base
            var options = Supervisor.Options()
            options.advertiseBonjour = false
            options.watchNetwork = false
            options.manageProcessActivity = false
            options.stallThreshold = stallThreshold
            service = HelperService(paths: CalSharePaths(base: base.appendingPathComponent("Helper/Data", isDirectory: true)), options: options,
                                    requirement: nil, trustsAnyone: trustsAnyone, actions: actions)
            listener.delegate = service
            listener.resume()
            let endpoint = Sending(listener.endpoint)
            let (changes, overviews) = (changes, overviews)
            client = HelperConnection(make: { NSXPCConnection(listenerEndpoint: endpoint.value) }, requirement: { nil }, checksIdentity: false,
                                      callbacks: .init(onChange: { changes.withLock { $0 += 1 } }, onShowOverview: { overviews.withLock { $0 += 1 } }))
        }

        func end() {
            client.close()
            service.stop()
            listener.invalidate()
        }

        /// A new installation starts on the default ports, which something on this Mac may use.
        func readyOnFreePorts() async throws -> SupervisorSnapshot {
            let shown = ServerConfiguration()
            var wanted = shown
            (wanted.httpsPort, wanted.httpPort) = (0, 0)
            try await client.updateConfiguration(from: shown, to: wanted)
            return try await ready()
        }

        func ready() async throws -> SupervisorSnapshot {
            for _ in 0..<200 {
                if let snapshot = try? await client.snapshot(), snapshot.httpsPort != nil { return snapshot }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw HelperError.timedOut
        }
    }

    struct Sending: @unchecked Sendable {
        let value: NSXPCListenerEndpoint
        init(_ value: NSXPCListenerEndpoint) { self.value = value }
    }

    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CalShareHelper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// What an older version leaves in the app's container: an account, ports, and a backup.
    static func oldInstallation(at paths: CalSharePaths) async throws -> SupervisorSnapshot {
        try FileManager.default.createDirectory(at: paths.base, withIntermediateDirectories: true)
        let supervisor = try IntegrationTests.makeSupervisor(at: paths.base)
        supervisor.start()
        _ = try await IntegrationTests.waitForPorts(supervisor)
        _ = try supervisor.createAccount(username: "carol", displayName: "Carol", password: "correct horse battery")
        supervisor.updateConfiguration { $0.setupCompleted = true }
        let snapshot = supervisor.snapshot()
        supervisor.stop()
        return snapshot
    }

    static func contents(of folder: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        for name in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name)) { found[name] = data }
        }
        return found
    }

    // MARK: Requests

    @Test func aNewInstallationWaitsForTheAppAndThenServes() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        pair.service.resume()
        let hello = try await pair.client.hello()
        #expect(hello.phase == .awaitingData)
        #expect(pair.service.supervisor == nil)
        await #expect(throws: HelperError.self) { try await pair.client.snapshot() }

        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: hello) == .nothing)
        _ = try await pair.readyOnFreePorts()
        #expect(try await pair.client.hello().phase == .serving)
        try await pair.client.createAccount(username: "carol", displayName: "Carol", password: "correct horse battery")
        #expect(try await pair.client.checkPassword("correct horse battery", for: "carol"))
        #expect(try await !pair.client.checkPassword("wrong", for: "carol"))
        let snapshot = try await pair.client.snapshot()
        #expect(snapshot.accounts.map(\.username) == ["carol"])
        // Byte for byte what the server has.
        let supervisor = try #require(pair.service.supervisor)
        let certificate = try #require(try await pair.client.authorityCertificate())
        #expect(certificate == supervisor.authorityCertificate)
        #expect(SecCertificateCreateWithData(nil, certificate as CFData) != nil)
        let profile = try #require(try await pair.client.profileData(for: "carol", password: "x"))
        #expect(try PropertyListSerialization.propertyList(from: profile, format: nil) is [String: Any])
        #expect(try await pair.client.enrollmentURL(for: "carol", secure: true)?.scheme == "https")
        #expect(try await pair.client.verifyData().isClean)
        // Sent as they happen, but on a queue of their own.
        for _ in 0..<100 where pair.changes.current == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(pair.changes.current > 0)

        // An error arrives in the words the Supervisor chose.
        do {
            try await pair.client.createAccount(username: "carol", displayName: "Carol", password: "correct horse battery")
            Issue.record("A second “carol” was accepted")
        } catch HelperError.refused(let reason) {
            #expect(!reason.isEmpty && !reason.contains("AccountError"))
        }
    }

    @Test func backupsAndExportsGoThroughTheHelper() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        pair.service.resume()
        try await pair.client.begin()
        _ = try await pair.readyOnFreePorts()
        try await pair.client.createAccount(username: "carol", displayName: "Carol", password: "correct horse battery")
        try await pair.client.perform(.backupNow)
        let backup = try #require(try await pair.client.snapshot().backups.first)
        try await pair.client.deleteAccount("carol")
        try await pair.client.restore(backup)
        for _ in 0..<100 where try await pair.client.snapshot().accounts.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await pair.client.snapshot().accounts.map(\.username) == ["carol"])

        // A path that isn't one of the backups is refused, not opened.
        var forged = backup
        forged.url = base.appendingPathComponent("elsewhere.sqlite")
        await #expect(throws: HelperError.self) { try await pair.client.deleteBackup(forged) }

        let folder = base.appendingPathComponent("Export")
        let count = try await pair.client.export(to: folder)
        #expect(count > 0 && Self.contents(of: folder).count == count)
        // Again into the same folder: beside the first, never over it.
        _ = try await pair.client.export(to: folder)
        #expect(Self.contents(of: folder).count == count * 2)
    }

    @Test func aListenerWithoutARequirementRefusesEveryone() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base, trustsAnyone: false)
        defer { pair.end() }
        await #expect(throws: HelperError.self) { try await pair.client.hello() }
    }

    @Test func aNotificationOpensTheOverviewOnce() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        pair.service.showOverview()
        let hello = try await pair.client.hello()
        #expect(hello.opensOverview)
        #expect(hello.startedAt.map { $0 <= Date() } == true)
        #expect(try await !pair.client.hello().opensOverview)
        pair.service.showOverview()
        for _ in 0..<50 where pair.overviews.current == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(pair.overviews.current == 1)
    }

    @Test func aPausedHelperTakesNoDataAndStartsByItself() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        _ = try await Self.oldInstallation(at: pair.paths)
        pair.service.pause(until: Date().addingTimeInterval(1))
        guard case .paused = try await pair.client.hello().phase else { Issue.record("Not paused"); return }
        await #expect(throws: HelperError.self) { try await pair.client.begin() }
        #expect(try await pair.ready().accounts.map(\.username) == ["carol"])
    }

    // MARK: Handing over data

    @Test func anOlderVersionsDataMovesOver() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        let old = try await Self.oldInstallation(at: pair.appPaths)
        let originals = Self.contents(of: pair.appPaths.base)
        pair.service.resume()
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        let new = try await pair.ready()
        #expect(new.accounts == old.accounts)
        #expect(new.configuration.setupCompleted)
        // Devices trust the certificate, so it has to be the same one.
        #expect(new.authorityFingerprint == old.authorityFingerprint)
        #expect(try await pair.client.checkPassword("correct horse battery", for: "carol"))
        #expect(Self.contents(of: pair.appPaths.base.appendingPathComponent(DataHandover.keptFolder)) == originals)
        #expect(!DataHandover.holdsData(pair.appPaths))
        // Nothing left to do the next time.
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .nothing)
    }

    @Test func aHandoverCutShortStartsOver() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        let old = try await Self.oldInstallation(at: pair.appPaths)
        pair.service.resume()
        // One file arrived, one arrived damaged, and then the app was quit.
        let config = try FileHandle(forReadingFrom: pair.appPaths.configuration)
        try await pair.client.stage("config.json", contents: config, digest: Data(SHA256.hash(data: Data(contentsOf: pair.appPaths.configuration))))
        let again = try FileHandle(forReadingFrom: pair.appPaths.configuration)
        await #expect(throws: HelperError.self) { try await pair.client.stage("other", contents: again, digest: Data(count: 32)) }
        await #expect(throws: HelperError.self) { try await pair.client.commitImport(["config.json": Data(count: 32)]) }
        #expect(!DataHandover.holdsData(pair.paths))
        #expect(DataHandover.holdsData(pair.appPaths))

        pair.service.resume()
        #expect(try await pair.client.hello().phase == .awaitingData)
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        #expect(try await pair.ready().accounts == old.accounts)
    }

    @Test func originalsAreSetAsideEvenAfterAnInterruption() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        _ = try await Self.oldInstallation(at: pair.appPaths)
        let files = FileManager.default
        let copy = base.appendingPathComponent("Copy")
        try files.copyItem(at: pair.appPaths.base, to: copy)
        pair.service.resume()
        _ = try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello())
        _ = try await pair.ready()

        // Quit after the helper had the data, before any original was moved.
        try files.removeItem(at: pair.appPaths.base)
        try files.copyItem(at: copy, to: pair.appPaths.base)
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        #expect(!DataHandover.holdsData(pair.appPaths))

        // Quit halfway through moving them.
        try files.removeItem(at: pair.appPaths.base)
        try files.copyItem(at: copy, to: pair.appPaths.base)
        let filling = pair.appPaths.base.appendingPathComponent("\(DataHandover.keptFolder) (moving)")
        try files.createDirectory(at: filling, withIntermediateDirectories: true)
        try files.moveItem(at: pair.appPaths.backups, to: filling.appendingPathComponent("Backups"))
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .nothing)
        #expect(!files.fileExists(atPath: filling.path))
        #expect(files.fileExists(atPath: pair.appPaths.base.appendingPathComponent("\(DataHandover.keptFolder)/calshare.sqlite").path)
                || files.fileExists(atPath: pair.appPaths.base.appendingPathComponent("\(DataHandover.keptFolder)/\(pair.appPaths.database.lastPathComponent)").path))
    }

    @Test func otherDataNeverReplacesTheHelpers() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        pair.service.resume()
        try await pair.client.begin()
        _ = try await pair.readyOnFreePorts()
        try await pair.client.createAccount(username: "dave", displayName: "Dave", password: "correct horse battery")
        _ = try await Self.oldInstallation(at: pair.appPaths)
        guard case .setAside(let folder) = try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) else {
            Issue.record("Not set aside"); return
        }
        #expect(!Self.contents(of: folder).isEmpty)
        #expect(try await pair.client.snapshot().accounts.map(\.username) == ["dave"])
        let data = try FileHandle(forReadingFrom: folder.appendingPathComponent("config.json"))
        await #expect(throws: HelperError.self) { try await pair.client.stage("config.json", contents: data, digest: Data()) }
    }

    @Test func leftoversAloneStartFresh() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        try FileManager.default.createDirectory(at: pair.appPaths.damaged, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: pair.appPaths.damaged.appendingPathComponent("old.sqlite"))
        pair.service.resume()
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .nothing)
        _ = try await pair.readyOnFreePorts()
    }

    @Test(arguments: ["../config.json", "/etc/hosts", "a/b/c", "", "Backups/", ".hidden", "Backups/../x"])
    func namesOutsideTheFolderAreRefused(name: String) throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("file")
        try Data("x".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        #expect(throws: (any Error).self) {
            try DataHandover.stage(name, contents: handle, digest: Data(SHA256.hash(data: Data("x".utf8))),
                                   for: CalSharePaths(base: base.appendingPathComponent("Helper/Data")))
        }
    }

    /// The app quit partway, and an older version replaced some of its backups before the next try.
    @Test func filesFromAnEarlierAttemptAreLeftOut() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        let old = try await Self.oldInstallation(at: pair.appPaths)
        pair.service.resume()
        let stray = base.appendingPathComponent("stray")
        try Data("old".utf8).write(to: stray)
        try await pair.client.stage("Backups/CalShare-auto-20200101-000000.sqlite", contents: FileHandle(forReadingFrom: stray),
                                    digest: Data(SHA256.hash(data: Data("old".utf8))))
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        let new = try await pair.ready()
        #expect(new.accounts == old.accounts)
        #expect(!new.backups.contains { $0.url.lastPathComponent.contains("20200101") })
    }

    /// The database is there but can't be read: nothing may start without it.
    @Test func dataThatCantBeReadStopsTheHandover() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        _ = try await Self.oldInstallation(at: pair.appPaths)
        let files = FileManager.default
        pair.service.resume()
        for item in [pair.appPaths.database, pair.appPaths.certificates] {
            let mode = try #require(try files.attributesOfItem(atPath: item.path)[.posixPermissions])
            try files.setAttributes([.posixPermissions: 0], ofItemAtPath: item.path)
            await #expect(throws: (any Error).self) { try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) }
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: item.path)
            #expect(try await pair.client.hello().phase == .awaitingData)
            #expect(DataHandover.holdsData(pair.appPaths))
        }
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        #expect(try await pair.ready().accounts.map(\.username) == ["carol"])
    }

    /// Setting the originals aside was cut short, and then an older version ran and made new files.
    @Test func twoSetsOfOriginalsStayApart() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        let files = FileManager.default
        _ = try await Self.oldInstallation(at: pair.appPaths)
        let filling = pair.appPaths.base.appendingPathComponent("\(DataHandover.keptFolder) (moving)")
        try files.createDirectory(at: filling, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: filling.appendingPathComponent("config.json"))
        pair.service.resume()
        #expect(try await DataHandover.run(from: pair.appPaths, to: pair.client, hello: pair.client.hello()) == .handedOver)
        #expect(try await pair.ready().accounts.map(\.username) == ["carol"])
        let kept = pair.appPaths.base.appendingPathComponent(DataHandover.keptFolder)
        #expect(try Data(contentsOf: kept.appendingPathComponent("config.json")) == Data("first".utf8))
        #expect(files.fileExists(atPath: pair.appPaths.base.appendingPathComponent("\(DataHandover.keptFolder) 2/config.json").path))
    }

    /// Asked before it has looked, it neither claims to have no data nor takes any.
    @Test func aStartingHelperNeverSaysItHasNoData() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base)
        defer { pair.end() }
        #expect(try await pair.client.hello().phase == .starting)
        await #expect(throws: HelperError.self) { try await pair.client.begin() }
        #expect(!DataHandover.holdsData(pair.paths))
        pair.service.resume()
        #expect(try await pair.client.hello().phase == .awaitingData)
    }

    @Test func aStuckServerRefusesAtOnceAndRecovers() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = Pair(at: base, stallThreshold: 0.6)
        defer { pair.end() }
        pair.service.resume()
        try await pair.client.begin()
        _ = try await pair.readyOnFreePorts()
        let supervisor = try #require(pair.service.supervisor)
        supervisor.occupyQueue(for: 3)
        for _ in 0..<100 where supervisor.stalledSince == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await pair.client.hello().stalledSince != nil)
        let asked = Date()
        await #expect(throws: HelperError.self) { try await pair.client.snapshot() }
        #expect(Date().timeIntervalSince(asked) < 0.5)
        for _ in 0..<200 where supervisor.stalledSince != nil { try await Task.sleep(for: .milliseconds(20)) }
        _ = try await pair.client.snapshot()
    }

    /// The originals go after a month, but never while they may be the only copy.
    @Test func originalsExpireOnlyOnceTheirDataIsServed() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let files = FileManager.default
        func makeOld(_ paths: CalSharePaths, _ name: String) throws -> URL {
            let folder = paths.base.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.setAttributes([.creationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: folder.path)
            return folder
        }
        // Started empty: whatever was kept isn't what it serves.
        let empty = Pair(at: base.appendingPathComponent("empty"))
        defer { empty.end() }
        empty.service.resume()
        try await empty.client.begin()
        let kept = try makeOld(empty.appPaths, DataHandover.keptFolder)
        _ = try await DataHandover.run(from: empty.appPaths, to: empty.client, hello: empty.client.hello())
        #expect(files.fileExists(atPath: kept.path))

        let full = Pair(at: base.appendingPathComponent("full"))
        defer { full.end() }
        _ = try await Self.oldInstallation(at: full.appPaths)
        full.service.resume()
        #expect(try await DataHandover.run(from: full.appPaths, to: full.client, hello: full.client.hello()) == .handedOver)
        let expired = try makeOld(full.appPaths, DataHandover.keptFolder + " 2")
        _ = try await DataHandover.run(from: full.appPaths, to: full.client, hello: full.client.hello())
        #expect(!files.fileExists(atPath: expired.path))
        #expect(files.fileExists(atPath: full.appPaths.base.appendingPathComponent(DataHandover.keptFolder).path))
    }

    /// The log must never hold a password, whichever way a request or a setting is described in it.
    @Test func requestsAreNamedWithoutTheirContents() {
        #expect(HelperRequest.setPassword("secret", username: "carol").name == "setPassword")
        #expect(HelperRequest.createAccount(username: "a", displayName: "b", password: "secret").name == "createAccount")
        #expect(HelperRequest.profile(username: "a", password: "secret", forThisMac: true).name == "profile")
        #expect(HelperRequest.checkPassword("secret", username: "a").name == "checkPassword")
        #expect(HelperRequest.snapshot.name == "snapshot")
        #expect(HelperRequest.debugLogging(true).name == "debugLogging")
    }

    @Test func setupLinksAreMaskedInTheLog() {
        #expect(HTTPRequest(method: "GET", target: "/enroll/token").loggedPath == "/enroll/…")
    }

    @Test func lockoutsFromAWrongClockAreRecognized() {
        let now = Date()
        #expect(!Authenticator.isFromWrongClock(now.addingTimeInterval(3_600), now: now))
        #expect(!Authenticator.isFromWrongClock(now.addingTimeInterval(-60), now: now))
        #expect(Authenticator.isFromWrongClock(now.addingTimeInterval(86_400), now: now))
    }

    @Test func settingsChangesAreDescribed() {
        let old = ServerConfiguration()
        var new = old
        new.keepAwake = true
        new.preferredHostname = "mac.example"
        #expect(new.summary(since: old) == "keepAwake: false → true, preferredHostname: none → mac.example")
        #expect(old.summary(since: old).isEmpty)
        #expect(old.summary().contains("httpsPort: 8443"))
    }

    /// The setting reaches a helper that has no server yet, and the server's settings once it has.
    @Test func debugLoggingIsPassedOnBeforeThereIsAServer() async throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let seen = Locked<[Bool]>([])
        var actions = HelperService.Actions()
        actions.debugLogging = { on in seen.withLock { $0.append(on) } }
        let pair = Pair(at: base, actions: actions)
        defer { pair.end() }
        pair.service.resume()
        // Nil, so that the app states its setting to every new run.
        #expect(try await pair.client.hello(timeout: 5).debugLogging == nil)
        try await pair.client.setDebugLogging(true)
        #expect(try await pair.client.hello(timeout: 5).debugLogging == true)
        #expect(seen.current == [true])
        try await pair.client.begin()
        #expect(try await pair.readyOnFreePorts().configuration.debugLogging)
        try await pair.client.setDebugLogging(false)
        #expect(try await !pair.client.snapshot().configuration.debugLogging)
        #expect(seen.current == [true, false])
    }

    // MARK: Rules

    @Test func onlyChangedSettingsAreApplied() throws {
        let shown = ServerConfiguration()
        var wanted = shown, current = shown
        wanted.keepAwake.toggle()
        current.setupCompleted = true
        let merged = try current.applying(changesFrom: shown, to: wanted)
        #expect(merged.keepAwake == wanted.keepAwake)
        #expect(merged.setupCompleted)
    }

    @Test func restartsWaitOnlyAfterSeveralFailures() {
        var history = HelperGuard()
        var now = Date()
        let first = history.begin(at: now).pause
        #expect(first == 0)
        var pauses: [TimeInterval] = []
        for _ in 0..<12 {
            now += 5
            pauses.append(history.begin(at: now).pause)
        }
        #expect(pauses.prefix(4) == [0, 0, 0, 15])
        #expect(pauses.last == HelperGuard.longestPause)
        #expect(zip(pauses, pauses.dropFirst()).allSatisfy { $0 <= $1 })
        // An update starts afresh.
        var updated = history
        let afterUpdate = updated.begin(as: Data("new".utf8), at: now).pause
        #expect(afterUpdate == 0)
        // Ending as asked to clears the record, and so does time.
        history.endCleanly()
        let afterCleanEnd = history.begin(at: now).pause
        #expect(afterCleanEnd == 0)
        for _ in 0..<5 { _ = history.begin(at: now) }
        let later = history.begin(at: now + HelperGuard.window + 1).pause
        #expect(later == 0)
    }

    @Test func aStallRestartsAtMostHourly() {
        var history = HelperGuard()
        let now = Date()
        _ = history.begin(at: now)
        let first = history.mayForceRestart(at: now)
        #expect(first)
        let told = history.begin(at: now).wasForced, again = history.begin(at: now).wasForced
        #expect(told && !again)
        let soon = history.mayForceRestart(at: now + 60), later = history.mayForceRestart(at: now + 3_601)
        #expect(!soon && later)
        // A clock set back doesn't block it for good.
        let earlier = history.mayForceRestart(at: now - 86_400)
        #expect(earlier)
    }

    /// Twenty restarts in a row don't push out this morning's backup.
    @Test func automaticBackupsAreThinnedByTheHour() throws {
        let base = try Self.folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let manager = BackupManager(directory: base)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let now = Date(), morning = now - 5 * 3_600
        let dates = [morning] + (0..<20).map { now - Double($0) }
        for date in dates { try Data("x".utf8).write(to: base.appendingPathComponent("CalShare-auto-\(format.string(from: date)).sqlite")) }
        #expect(manager.list().count == 21)
        manager.prune(hourly: 24, daily: 7)
        let kept = manager.list()
        #expect(kept.count <= 5)
        #expect(kept.contains { abs($0.date.timeIntervalSince(morning)) < 2 })
    }
}

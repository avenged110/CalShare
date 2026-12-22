// MARK: - AuditTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Regressions for faults found by going over the whole server: dates indexed too narrowly,
// files mistaken for missing ones, and work that recovery left undone.

import Foundation
import Testing
@testable import CalShareCore

@Suite struct AuditTests {
    // MARK: Repeating items

    private func span(_ lines: String) throws -> CalendarObjectInfo {
        try ICalendar.validate(Data("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:x\r\n\(lines)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n".utf8))
    }

    private struct Day { var year, month, day, weekday, ordinal, monthLength: Int }

    /// Every day from 2020 to 2099, with Monday as weekday 0.
    private static let days: [Day] = {
        var result: [Day] = []
        var ordinal = 2   // January 1, 2020 was a Wednesday.
        for year in 2020..<2100 {
            let leap = year % 4 == 0
            for (index, length) in [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].enumerated() {
                for day in 1...length {
                    result.append(Day(year: year, month: index + 1, day: day, weekday: ordinal % 7, ordinal: ordinal, monthLength: length))
                    ordinal += 1
                }
            }
        }
        return result
    }()

    /// Random COUNT rules, expanded day by day: the stored end is never before the real one.
    @Test func neverEndsARepeatingEventEarly() throws {
        let names = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]
        var generator = SystemRandomNumberGenerator()
        var bounded = 0
        for _ in 0..<400 {
            let start = Self.days[Int.random(in: 0..<2_000, using: &generator)]
            let frequency = ["DAILY", "WEEKLY", "MONTHLY", "YEARLY"].randomElement()!
            let interval = [1, 1, 1, 2, 3].randomElement()!, count = Int.random(in: 1...10)
            var rule = "FREQ=\(frequency);COUNT=\(count);INTERVAL=\(interval)"
            var byDay: [(ordinal: Int, weekday: Int)] = [], byMonthDay: [Int] = [], byMonth: [Int] = []
            if Bool.random() {
                byDay = (0..<Int.random(in: 1...2)).map { _ in
                    (frequency == "MONTHLY" || frequency == "YEARLY" ? [0, 1, 2, 4, 5, -1, -5].randomElement()! : 0, Int.random(in: 0..<7))
                }
                rule += ";BYDAY=" + byDay.map { "\($0.ordinal == 0 ? "" : String($0.ordinal))\(names[$0.weekday])" }.joined(separator: ",")
            }
            if frequency != "WEEKLY", Int.random(in: 0..<3) == 0 {
                byMonthDay = [[1, 13, 28, 29, 30, 31, -1, -28, -31].randomElement()!]
                rule += ";BYMONTHDAY=\(byMonthDay[0])"
            }
            if Int.random(in: 0..<3) == 0 { byMonth = [Int.random(in: 1...12)]; rule += ";BYMONTH=\(byMonth[0])" }

            func matches(_ day: Day) -> Bool {
                if !byMonth.isEmpty, !byMonth.contains(day.month) { return false }
                if !byMonthDay.isEmpty, !byMonthDay.contains(day.day), !byMonthDay.contains(day.day - day.monthLength - 1) { return false }
                let inYear = frequency == "YEARLY" && byMonth.isEmpty
                if !byDay.isEmpty, !byDay.contains(where: { rule in
                    guard rule.weekday == day.weekday else { return false }
                    if rule.ordinal == 0 { return true }
                    let leap = day.year % 4 == 0
                    let position = inYear ? day.ordinal - Self.days.first { $0.year == day.year }!.ordinal + 1 : day.day
                    let length = inYear ? (leap ? 366 : 365) : day.monthLength
                    return rule.ordinal > 0 ? (position - 1) / 7 + 1 == rule.ordinal : (length - position) / 7 + 1 == -rule.ordinal
                }) { return false }
                switch frequency {
                case "DAILY": return (day.ordinal - start.ordinal) % interval == 0
                case "WEEKLY": return (day.ordinal / 7 - start.ordinal / 7) % interval == 0 && (!byDay.isEmpty || day.weekday == start.weekday)
                case "MONTHLY":
                    return ((day.year - start.year) * 12 + day.month - start.month) % interval == 0
                        && (!byDay.isEmpty || !byMonthDay.isEmpty || day.day == start.day)
                default:
                    return (day.year - start.year) % interval == 0
                        && (!byDay.isEmpty || !byMonthDay.isEmpty || (day.day == start.day && (!byMonth.isEmpty || day.month == start.month)))
                }
            }
            var found = 0
            var last = start
            for day in Self.days[(start.ordinal - 2)...] where matches(day) {
                last = day
                found += 1
                if found == count { break }
            }
            func text(_ day: Day) -> String { String(format: "%04d%02d%02dT100000Z", day.year, day.month, day.day) }
            let info = try span("DTSTART:\(text(start))\r\nDTEND:\(text(start).replacingOccurrences(of: "T10", with: "T11"))\r\nRRULE:\(rule)")
            guard let end = info.lastOccurrence else { continue }
            bounded += 1
            #expect(try end >= #require(TimeZoneResolver.utcDate(text(last))).addingTimeInterval(3_600), "\(text(start)) \(rule) reaches \(text(last))")
        }
        #expect(bounded > 100)
    }

    /// The rules calendar apps make most still have an end, so limited ranges leave them out
    /// once they're over.
    @Test(arguments: ["FREQ=DAILY;COUNT=5", "FREQ=WEEKLY;COUNT=5;BYDAY=MO,WE;WKST=SU", "FREQ=DAILY;COUNT=5;BYDAY=MO,TU,WE,TH,FR",
                      "FREQ=MONTHLY;COUNT=5", "FREQ=MONTHLY;COUNT=5;BYDAY=-1FR", "FREQ=MONTHLY;COUNT=5;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1",
                      "FREQ=YEARLY;COUNT=5", "FREQ=YEARLY;COUNT=5;BYMONTH=11;BYDAY=4TH", "FREQ=DAILY;UNTIL=20270101T000000Z"])
    func commonRulesHaveAnEnd(_ rule: String) throws {
        #expect(try span("DTSTART:20260105T100000Z\r\nDTEND:20260105T110000Z\r\nRRULE:\(rule)").lastOccurrence != nil)
    }

    @Test func coversWholeLastDaysAndAddedDates() throws {
        let until = try span("DTSTART;TZID=America/Los_Angeles:20260105T200000\r\nDTEND;TZID=America/Los_Angeles:20260105T210000\r\nRRULE:FREQ=DAILY;UNTIL=20260110")
        #expect(try #require(until.lastOccurrence) >= #require(TimeZoneResolver.utcDate("20260111T050000Z")))
        let added = try span("DTSTART:20260601T100000Z\r\nDTEND:20260601T110000Z\r\nRDATE;VALUE=PERIOD:20260301T100000Z/PT1H,20260701T100000Z/P3D")
        #expect(try #require(added.firstOccurrence) <= #require(TimeZoneResolver.utcDate("20260301T100000Z")))
        #expect(try #require(added.lastOccurrence) >= #require(TimeZoneResolver.utcDate("20260704T100000Z")))
    }

    @Test func upgradingCorrectsStoredDatesAndLeavesItemsAlone() throws {
        let url = Fixtures.temporaryDirectory().appendingPathComponent("s.sqlite")
        let data = Data(Fixtures.event(uid: "r", start: "20260131T100000Z", end: "20260131T110000Z", extra: "RRULE:FREQ=MONTHLY;COUNT=12\r\n").utf8)
        let id: Int64, before: DAVResource, token: Int64
        do {
            let store = try Store(url: url)
            let user = try store.createUser(username: "alice", displayName: "", passwordHash: "x")
            id = try #require(try store.collections(ownerID: user.id, kind: .calendar).first).id
            _ = try store.putResource(collectionID: id, uri: "r.ics", input: .init(data: data, component: "VEVENT", uid: "r",
                                      firstOccurrence: .init(timeIntervalSince1970: 1_769_853_600), lastOccurrence: .init(timeIntervalSince1970: 1_802_084_400)))
            before = try #require(try store.resource(collectionID: id, uri: "r.ics"))
            token = try #require(try store.collection(id: id)).syncToken
            try store.db.execute("DROP INDEX changes_uri; PRAGMA user_version = 4;")
            store.close()
        }
        let store = try Store(url: url)
        let after = try #require(try store.resource(collectionID: id, uri: "r.ics"))
        #expect(after.data == before.data && after.etag == before.etag && after.modifiedAt == before.modifiedAt)
        #expect(try store.collection(id: id)?.syncToken == token)
        let august = Date(timeIntervalSince1970: 1_785_542_400 + 365 * 86_400)
        #expect(try store.resources(collectionID: id, component: "VEVENT", overlapping: august, nil).count == 1)
        let plan = try store.db.query("EXPLAIN QUERY PLAN DELETE FROM changes WHERE collection_id = 1 AND uri = 'x'")
        #expect(plan.contains { $0.string("detail").contains("changes_uri") })
    }

    // MARK: Queries

    /// The shortcut for a component and a time range answers just as reading every item does.
    @Test func timeRangeShortcutMatchesTheFullQuery() throws {
        let (handler, store, user) = try Fixtures.handler()
        for (index, day) in ["20260110", "20260210", "20260310"].enumerated() {
            let body = Fixtures.event(uid: "\(index)", summary: "A & B", start: "\(day)T100000Z", end: "\(day)T110000Z")
            #expect(handler.handle(Fixtures.request("PUT", "/dav/calendars/alice/calendar/\(index).ics", body: body)).status == 201)
        }
        _ = store
        for contents in ["", "<c:calendar-data/>"] {
            func query(_ extra: String) -> HTTPResponse {
                handler.handleInternally(Fixtures.request("REPORT", "/dav/calendars/alice/calendar/", body: """
                    <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><d:getetag/><d:getcontentlength/>\(contents)</d:prop>
                    <c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"><c:time-range start="20260201T000000Z" end="20260301T000000Z"/>\(extra)</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>
                    """, authorized: false), as: user)
            }
            let quick = query(""), full = query("<c:prop-filter name=\"UID\"/>")
            #expect(quick.status == 207 && quick.body == full.body)
            #expect(try quick.multistatus().keys.sorted() == ["/dav/calendars/alice/calendar/1.ics"])
            #expect(quick.text.contains("A &amp; B") == !contents.isEmpty)
        }
    }

    @Test func incrementalSyncSendsContentsOnlyWhenAsked() throws {
        let (handler, store, user) = try Fixtures.handler()
        let calendar = try #require(try store.collection(ownerID: user.id, kind: .calendar, uri: "calendar"))
        let token = handler.syncToken(calendar)
        #expect(handler.handle(Fixtures.request("PUT", "/dav/calendars/alice/calendar/1.ics", body: Fixtures.event(uid: "1", summary: "Hello"))).status == 201)
        for contents in ["", "<c:calendar-data/>"] {
            let response = handler.handleInternally(Fixtures.request("REPORT", "/dav/calendars/alice/calendar/", body: """
                <d:sync-collection xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:sync-token>\(token)</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:getetag/>\(contents)</d:prop></d:sync-collection>
                """, authorized: false), as: user)
            #expect(response.text.contains("getetag") && response.text.contains("SUMMARY:Hello") == !contents.isEmpty)
        }
    }

    // MARK: XML and HTTP

    @Test func storedPropertiesKeepTheirAttributesPrefixes() throws {
        let (handler, store, user) = try Fixtures.handler()
        let body = #"<d:propertyupdate xmlns:d="DAV:" xmlns:z="urn:a"><d:set><d:prop><z:pref><z:item z:kind="a&amp;b" xml:lang="en"><i xmlns:z="urn:b" z:k="1"/><z:j z:k="2"/></z:item></z:pref></d:prop></d:set></d:propertyupdate>"#
        #expect(handler.handleInternally(Fixtures.request("PROPPATCH", "/dav/calendars/alice/calendar/", body: body, authorized: false), as: user).status == 207)
        let calendar = try #require(try store.collection(ownerID: user.id, kind: .calendar, uri: "calendar"))
        let xml = try #require(try store.deadProperties(of: calendar).first).xml
        let document = try XMLDocument(xmlString: "<r>\(xml)</r>")
        let item = try #require(document.rootElement()?.children?.first as? XMLElement)
        #expect(item.attribute(forLocalName: "kind", uri: "urn:a")?.stringValue == "a&b")
        #expect((item.children?.first as? XMLElement)?.attribute(forLocalName: "k", uri: "urn:b")?.stringValue == "1")
        #expect((item.children?.last as? XMLElement)?.attribute(forLocalName: "k", uri: "urn:a")?.stringValue == "2")
        #expect(!xml.contains("xmlns:xml"))
    }

    @Test func escapesLikeTheRules() {
        func slow(_ string: String) -> String {
            var out = ""
            for scalar in string.unicodeScalars {
                switch scalar {
                case "&": out += "&amp;"
                case "<": out += "&lt;"
                case ">": out += "&gt;"
                case "\"": out += "&quot;"
                case "'": out += "&apos;"
                case "\t", "\n", "\r": out.unicodeScalars.append(scalar)
                default: if scalar.value >= 0x20, !(0xFFFE...0xFFFF).contains(scalar.value) { out.unicodeScalars.append(scalar) }
                }
            }
            return out
        }
        let pool: [Unicode.Scalar] = ["&", "<", ">", "\"", "'", "\t", "\r", "\n", "\0", "\u{1F}", "\u{7F}", "a", "é", "\u{FFFD}", "\u{FFFE}", "\u{FFFF}", "\u{FEFF}", "\u{1FFFE}", "😀", "\u{301}"]
        for _ in 0..<5_000 {
            var string = ""
            for _ in 0..<Int.random(in: 0...12) { string.unicodeScalars.append(pool.randomElement()!) }
            #expect(Array(XMLEscape.text(string).utf8) == Array(slow(string).utf8))
        }
    }

    @Test func pathIgnoresAddressesInTheQuery() {
        #expect(HTTPRequest(method: "GET", target: "/dav/a/?u=http://x/y").path == "/dav/a/")
        #expect(HTTPRequest(method: "GET", target: "https://host:1/dav/a/?u=http://x/y").path == "/dav/a/")
        #expect(HTTPRequest(method: "GET", target: "https://host").path == "/")
    }

    // MARK: Backups and export

    @Test func exportsLongAndMultilineNames() throws {
        let (_, store, user) = try Fixtures.handler()
        for uri in ["a", "b"] {
            try store.createCollection(ownerID: user.id, kind: .calendar, uri: uri, displayName: String(repeating: "👨‍👩‍👧é", count: 60), components: ["VEVENT"])
        }
        #expect(try Exporter.export(store: store, to: Fixtures.temporaryDirectory()) == 5)
        #expect(ICalendar.merge([], name: "One\r\nTwo").contains("X-WR-CALNAME:One"))
        #expect(try ContentLineParser.parse(ICalendar.merge([], name: "One\nEND:VCALENDAR")).count == 1)
    }

    @Test func backupsFromTheFutureDontCountAsTheLatest() throws {
        let (_, store, _) = try Fixtures.handler()
        let manager = BackupManager(directory: Fixtures.temporaryDirectory())
        let real = try manager.create(from: store, kind: "auto")
        let future = manager.directory.appendingPathComponent("CalShare-auto-20990101-000000.sqlite")
        try FileManager.default.copyItem(at: real.url, to: future)
        #expect(manager.latest?.url.lastPathComponent == real.url.lastPathComponent)
        let partial = manager.directory.appendingPathComponent("CalShare-auto-20260101-000000.sqlite.partial")
        try Data("x".utf8).write(to: partial)
        manager.prune(hourly: 24, daily: 7)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(manager.list().count == 2)
    }

    @Test func oversizedNumbersInADamagedRowReadAsZero() throws {
        let store = try Store(url: Fixtures.temporaryDirectory().appendingPathComponent("s.sqlite"))
        let row = try #require(try store.db.queryOne("SELECT 1e300 AS big, -9e999 AS low, 2.9 AS fine, 7 AS whole"))
        #expect(row.int("big") == 0 && row.int("low") == 0 && row.int("fine") == 2 && row.int("whole") == 7)
    }

    // MARK: Certificates and the Supervisor

    @Test func tellsAMissingCertificateFromAnUnusableOne() throws {
        let store = CertificateStore(directory: Fixtures.temporaryDirectory())
        #expect(try store.load("authority") == nil)
        try store.save(CertificateBuilder.makeAuthority(commonName: "Ünïcode “Mac”"), as: "authority")
        #expect(try store.load("authority")?.commonName == "Ünïcode “Mac”")
        let url = store.directory.appendingPathComponent("authority.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect(throws: CocoaError.self) { try store.load("authority") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Data("{".utf8).write(to: url)
        #expect(throws: CertificateStore.DamagedFile.self) { try store.load("authority") }
        try store.setAside("authority")
        #expect(try store.load("authority") == nil)
    }

    /// An authority that can't be read for a while is kept, and the server starts by itself
    /// once it can be.
    @Test func keepsAnUnreadableAuthorityAndRecovers() async throws {
        let directory = Fixtures.temporaryDirectory()
        let first = try IntegrationTests.makeSupervisor(at: directory)
        first.start()
        _ = try await IntegrationTests.waitForPorts(first)
        let original = first.authorityCertificate
        first.stop()
        let folder = CalSharePaths(base: directory).certificates
        let file = folder.appendingPathComponent("authority.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        // Without its copy, which would be used instead.
        try FileManager.default.removeItem(at: CalSharePaths(base: directory).authorityCopy)
        // Out of step with the authority, as after a crash between writing the two.
        try Data("Another Name".utf8).write(to: folder.appendingPathComponent("authority-name.txt"))

        let second = try IntegrationTests.makeSupervisor(at: directory)
        second.start()
        defer { second.stop() }
        #expect(second.authorityCertificate == nil && second.snapshot().httpsPort == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        second.runMaintenance()
        _ = try await IntegrationTests.waitForPorts(second)
        #expect(second.authorityCertificate == original)
        let issued = second.snapshot().events.filter { $0.message.contains("Issued a new server certificate") }.count
        second.runMaintenance()
        #expect(second.snapshot().events.filter { $0.message.contains("Issued a new server certificate") }.count == issued)
    }

    @Test func itsOwnChecksStayOutOfTheRequestLog() async throws {
        let supervisor = try IntegrationTests.makeSupervisor(at: Fixtures.temporaryDirectory())
        supervisor.start()
        defer { supervisor.stop() }
        _ = try await IntegrationTests.waitForPorts(supervisor)
        for _ in 0..<2 { await withCheckedContinuation { done in supervisor.perform(.checkNetworkAccess) { done.resume() } } }
        let snapshot = supervisor.snapshot()
        #expect(snapshot.requests.isEmpty)
        #expect(!snapshot.events.contains { $0.message.contains("stopped answering") })
    }

    /// Changes made just before a crash are backed up after the next launch, without waiting
    /// for another change.
    @Test func backsUpWhatACrashLeftBehind() async throws {
        let directory = Fixtures.temporaryDirectory()
        let paths = CalSharePaths(base: directory)
        let store = try Store(url: paths.database)   // Left open, as a crash leaves its log.
        try store.createUser(username: "alice", displayName: "", passwordHash: "x")
        let manager = BackupManager(directory: paths.backups)
        let made = try manager.create(from: store, kind: "auto")
        try FileManager.default.moveItem(at: made.url, to: paths.backups.appendingPathComponent("CalShare-auto-20260101-000000.sqlite"))
        let supervisor = try IntegrationTests.makeSupervisor(at: directory)
        supervisor.start()
        defer { supervisor.stop() }
        #expect(supervisor.snapshot().backups.count == 1)
        supervisor.runMaintenance()
        #expect(supervisor.snapshot().backups.count == 2)
        store.close()
    }
}

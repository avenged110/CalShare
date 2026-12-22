// MARK: - HostileInputTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Data nobody planned for: malformed, contradictory, or enormous requests, items, names, and
// settings. Whatever arrives, CalShare may refuse it, but mustn't crash, fill memory, mix up
// items, or leave a collection that devices can't read.

import Foundation
import Network
import Testing
@testable import CalShareCore

private let calendarPath = "/dav/calendars/alice/calendar/"
private let bookPath = "/dav/addressbooks/alice/contacts/"
private let namespaces = "xmlns:d='DAV:' xmlns:c='urn:ietf:params:xml:ns:caldav' xmlns:a='urn:ietf:params:xml:ns:carddav'"

struct HostileInputTests {
    // MARK: Items

    /// The lowest integer has no positive counterpart, so `abs` of it stops the process.
    @Test(arguments: ["BYDAY=\(Int.min)MO", "BYMONTHDAY=\(Int.min)", "BYDAY=MO;BYSETPOS=\(Int.min)", "BYMONTH=\(Int.min)",
                      "INTERVAL=\(Int.max)", "INTERVAL=\(Int.min)", "BYDAY=99999999999999999999MO", "BYDAY=,,;BYMONTHDAY=,", ";;=;=="])
    func extremeRecurrenceRules(_ part: String) throws {
        for frequency in ["DAILY", "WEEKLY", "MONTHLY", "YEARLY", "", "NEVER"] {
            for count in ["3", "\(Int.max)", "\(Int.min)", "x"] {
                let rule = "RRULE:FREQ=\(frequency);COUNT=\(count);\(part)\r\n"
                #expect(try ICalendar.validate(Data(Fixtures.event(uid: "u", extra: rule).utf8)).uid == "u")
            }
        }
    }

    @Test(arguments: ["DURATION:-P\(String(repeating: "9", count: 400))W", "DURATION:P\(String(repeating: "9", count: 400))W",
                      "DTEND:20200101T000000Z", "DTEND:99999999T999999Z", "DTEND:nonsense", "DURATION:PT½H"])
    func eventsWithImpossibleEndsStillShow(_ end: String) throws {
        let (handler, _, _) = try Fixtures.handler()
        let body = Fixtures.event(uid: "u").replacingOccurrences(of: "DTEND:20261012T130000Z", with: end)
        #expect(handler.handle(Fixtures.request("PUT", calendarPath + "u.ics", body: body)).status == 201)
        let query = "<c:calendar-query \(namespaces)><d:prop><d:getetag/></d:prop><c:filter><c:comp-filter name='VCALENDAR'><c:comp-filter name='VEVENT'><c:time-range start='20261001T000000Z' end='20261101T000000Z'/></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
        #expect(handler.handle(Fixtures.request("REPORT", calendarPath, body: query)).text.contains("u.ics"))
    }

    /// Rows stored before the fix are put right when the database is opened.
    @Test func reversedEventsAreCorrectedOnUpgrade() throws {
        let url = Fixtures.temporaryDirectory().appendingPathComponent("test.sqlite")
        do {
            let store = try Store(url: url)
            let user = try store.createUser(username: "alice", displayName: "", passwordHash: "x")
            let calendar = try #require(try store.collections(ownerID: user.id, kind: .calendar).first)
            let day = Date(timeIntervalSince1970: 1_790_000_000)
            _ = try store.putResource(collectionID: calendar.id, uri: "r.ics", input: .init(
                data: Data("x".utf8), component: "VEVENT", uid: "r", firstOccurrence: day, lastOccurrence: day.addingTimeInterval(-86_400)))
            try store.db.execute("PRAGMA user_version = 5;")
            store.close()
        }
        let row = try #require(try Store(url: url).db.queryOne("SELECT first_occurrence, last_occurrence FROM resources"))
        #expect(row["first_occurrence"] == row["last_occurrence"])
    }

    /// Two items named "é", written two ways, are equal as text and different as files.
    @Test func lookAlikeNamesStayApart() throws {
        let (handler, store, _) = try Fixtures.handler()
        for (name, uid) in [("caf%C3%A9.ics", "one"), ("cafe%CC%81.ics", "two")] {
            #expect(handler.handle(Fixtures.request("PUT", calendarPath + name, body: Fixtures.event(uid: uid))).status == 201)
        }
        let body = "<d:sync-collection \(namespaces)><d:sync-token/><d:sync-level>1</d:sync-level><d:prop><d:getetag/><c:calendar-data/></d:prop></d:sync-collection>"
        let items = try handler.handle(Fixtures.request("REPORT", calendarPath, body: body)).multistatus()
        #expect(items[calendarPath + "caf%C3%A9.ics"]?.props["calendar-data"]?.contains("UID:one") == true)
        #expect(items[calendarPath + "cafe%CC%81.ics"]?.props["calendar-data"]?.contains("UID:two") == true)
        #expect(try Verifier.run(handler: handler, store: store).isClean)
        let moved = handler.handle(Fixtures.request("MOVE", calendarPath + "caf%C3%A9.ics", headers: [("Destination", calendarPath + "cafe%CC%81.ics"), ("Overwrite", "F")]))
        #expect(moved.status == 412)
    }

    @Test func textAfterANULCounts() throws {
        let (handler, store, user) = try Fixtures.handler()
        #expect(handler.handle(Fixtures.request("PUT", calendarPath + "a.ics", body: Fixtures.event(uid: "x\0a"))).status == 201)
        #expect(handler.handle(Fixtures.request("PUT", calendarPath + "b.ics", body: Fixtures.event(uid: "x\0b"))).status == 201)
        let calendar = try #require(try store.collections(ownerID: user.id, kind: .calendar).first)
        #expect(try store.resources(collectionID: calendar.id).map(\.uid) == ["xa", "xb"])
        #expect(handler.handle(Fixtures.request("GET", calendarPath + "a.ics")).text.contains("x\0a"))
    }

    /// XML can't carry control characters, so an item has to make sense without them.
    @Test func itemsAreJudgedAsDevicesGetThem() throws {
        #expect(throws: ContactValidationError.self) { try VCard.validate(Data(Fixtures.card().replacingOccurrences(of: "END:", with: "\u{1}:x\r\nEND:").utf8), fallbackUID: "x") }
        #expect(throws: CalendarValidationError.self) { try ICalendar.validate(Data(Fixtures.event(extra: "\u{1}:x\r\n").utf8)) }
        // One in the text itself, as pasted notes can have, is fine.
        #expect(try ICalendar.validate(Data(Fixtures.event(uid: "u", extra: "DESCRIPTION:a\u{B}b\r\n").utf8)).uid == "u")
    }

    /// One item's stray quote or space can't make the whole exported calendar unreadable.
    @Test func oddItemsDoNotSpoilAnExport() throws {
        for line in ["X-A;P=a\"b:1", "X-A;P=a\"b,\"c;d\":1", "X-A;P=\"a,b\":1", "\r\n  X-B:1", "X-A;=:1", "X-A;P=,,:1", "a.b.X:1", "a.:1"] {
            let text = ICalendar.merge([Data(Fixtures.event(uid: "u", extra: line + "\r\nSUMMARY:After\r\n").utf8)], name: "N")
            let event = try #require(try ICalendar.parseCalendar(text).children.first)
            #expect(event.properties("SUMMARY").last?.value == "After", "\(line)")
        }
    }

    @Test func partialAndCompressedItemsAreRefused() throws {
        let (handler, _, _) = try Fixtures.handler()
        let path = calendarPath + "a.ics"
        #expect(handler.handle(Fixtures.request("PUT", path, body: Fixtures.event(uid: "a", summary: "Whole"))).status == 201)
        #expect(handler.handle(Fixtures.request("PUT", path, body: Fixtures.event(uid: "a"), headers: [("Content-Range", "bytes 0-9/500")])).status == 400)
        #expect(handler.handle(Fixtures.request("PUT", path, body: Fixtures.event(uid: "a"), headers: [("Content-Encoding", "gzip")])).status == 415)
        #expect(handler.handle(Fixtures.request("GET", path)).text.contains("Whole"))
    }

    // MARK: XML

    /// 220 KB that took 1.8 GB and two minutes, and 900 KB that took 12 seconds.
    @Test(.timeLimit(.minutes(1))) func smallBodiesStaySmall() throws {
        let long = "<a xmlns='\(String(repeating: "n", count: 200_000))'>" + String(repeating: "<b/>", count: 5_000) + "</a>"
        #expect(throws: XMLParseError.self) { try XMLRequestParser.parse(Data(long.utf8)) }
        let nested = String(repeating: "<a>", count: 60) + String(repeating: "&quot;abc", count: 100_000) + String(repeating: "</a>", count: 60)
        let started = Date()
        let root = try XMLRequestParser.parse(Data(nested.utf8))
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(root.innerXML(limit: 100_000) == nil)
        #expect(throws: XMLParseError.self) { try XMLRequestParser.parse(Data(("<a>" + String(repeating: "<b/>", count: 250_001) + "</a>").utf8)) }
        for depth in [63, 64, 65, 500] {
            _ = try? XMLRequestParser.parse(Data((String(repeating: "<a>", count: depth) + "<b/>" + String(repeating: "</a>", count: depth)).utf8))
        }
    }

    @Test func innerXMLKeepsItsOrderAndMeaning() throws {
        let root = try XMLRequestParser.parse(Data("<a xmlns:p='q'>one<p:b p:x='1' y='2'>two</p:b>th&amp;ree<![CDATA[<4>]]></a>".utf8))
        #expect(root.innerXML == "one<b xmlns=\"q\" p:x=\"1\" y=\"2\" xmlns:p=\"q\">two</b>th&amp;ree&lt;4&gt;")
        #expect(root.text == "oneth&ree<4>")
    }

    /// Custom properties go out with every listing, so one that can't be written back would
    /// stop every device.
    @Test func customPropertiesCannotSpoilTheListing() throws {
        let (handler, _, _) = try Fixtures.handler()
        func set(_ xml: String) -> HTTPResponse {
            handler.handle(Fixtures.request("PROPPATCH", calendarPath, body: "<d:propertyupdate \(namespaces) xmlns:p='q'><d:set><d:prop>\(xml)</d:prop></d:set></d:propertyupdate>"))
        }
        #expect(set("<p:b:c/>").status == 400)
        #expect(set("<foo:bar u:v='1'><z u:w='2'/></foo:bar>").status == 207)
        #expect(set("<p:big>\(String(repeating: "x", count: DAVHandler.maxValueBytes + 1))</p:big>").text.contains("403"))
        #expect(set("<d:displayname>\(String(repeating: "x", count: 5_000))</d:displayname>").text.contains("403"))
        for index in 0..<300 { _ = set("<p:n\(index)>v</p:n\(index)>") }
        let listing = handler.handle(Fixtures.request("PROPFIND", "/dav/calendars/alice/", headers: [("Depth", "1")]))
        let calendar = try #require(try listing.multistatus()[calendarPath])
        #expect(calendar.props["displayname"] == "Calendar" && calendar.props["bar"] == "<z xmlns=\"\"></z>")
        #expect(calendar.props.count < 300)
        // Removing still works once full.
        #expect(handler.handle(Fixtures.request("PROPPATCH", calendarPath, body: "<d:propertyupdate \(namespaces) xmlns:p='q'><d:remove><d:prop><p:n1/></d:prop></d:remove></d:propertyupdate>")).text.contains("200 OK"))
    }

    /// The same item or property asked for over and over is answered once.
    @Test func repeatedRequestsAreAnsweredOnce() throws {
        let (handler, _, _) = try Fixtures.handler()
        #expect(handler.handle(Fixtures.request("PUT", calendarPath + "a.ics", body: Fixtures.event(uid: "a", summary: String(repeating: "s", count: 100_000)))).status == 201)
        let spellings = (0..<2_000).map { "<d:href>\(calendarPath)a.ics?\($0)</d:href><d:href>\(calendarPath)%61.ics</d:href>" }.joined()
        let data = String(repeating: "<c:calendar-data/>", count: 2_000)
        let response = handler.handle(Fixtures.request("REPORT", calendarPath, body: "<c:calendar-multiget \(namespaces)><d:prop>\(data)</d:prop>\(spellings)</c:calendar-multiget>"))
        #expect(response.status == 207 && response.body.count < 300_000 && response.text.contains("UID:a"))
        let many = (0..<1_000).map { "<d:p\($0)/>" }.joined()
        #expect(handler.handle(Fixtures.request("PROPFIND", calendarPath, body: "<d:propfind \(namespaces)><d:prop>\(many)</d:prop></d:propfind>", headers: [("Depth", "1")])).status == 400)
        let filters = String(repeating: "<a:prop-filter name='FN'/>", count: 5_000)
        #expect(handler.handle(Fixtures.request("REPORT", bookPath, body: "<a:addressbook-query \(namespaces)><d:prop><d:getetag/></d:prop><a:filter>\(filters)</a:filter></a:addressbook-query>")).status == 403)
    }

    // MARK: HTTP

    @Test(arguments: [
        ("Content-Length: 1\r\nContent-Length: 3", 400), ("Content-Length: +3", 400), ("Content-Length: -3", 400), ("Content-Length:", 400),
        ("Content-Length: 99999999999999999999999", 413), ("Content-Length : 3", 400), ("X: 1\r\n Content-Length: 3", 400),
        ("Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip", 400), ("Transfer-Encoding: chunked\r\nContent-Length: 3", 400),
        ("X: a\nY: b", 400), ("X: a\rb", 400), ("X: a\0b", 400), ("no colon", 400), (": empty", 400),
    ])
    func ambiguousHeadersAreRefused(_ headers: String, _ status: Int) {
        var parser = HTTPRequestParser(remoteAddress: "", isSecure: true)
        parser.feed(Data("PUT /a HTTP/1.1\r\n\(headers)\r\n\r\nabc".utf8))
        guard case .error(let code)? = parser.next() else { Issue.record("Accepted \(headers.debugDescription)"); return }
        #expect(code == status)
    }

    @Test func ordinaryHeadersStillPass() {
        var parser = HTTPRequestParser(remoteAddress: "", isSecure: true)
        parser.feed(Data("\r\n\r\nPUT /a HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 3\r\nX:\ttab\tand é\r\n\r\nabc".utf8))
        guard case .request(let request)? = parser.next() else { Issue.record("Refused"); return }
        #expect(request.body == Data("abc".utf8) && request.headers["X"] == "tab\tand é")
        for size in ["+1", "-1", "1x", "", "8000000000000000", "7fffffffffffffff"] {
            var chunked = HTTPRequestParser(remoteAddress: "", isSecure: true)
            chunked.feed(Data("PUT /a HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n\(size)\r\na\r\n0\r\n\r\n".utf8))
            if case .error? = chunked.next() {} else { Issue.record("Accepted chunk size \(size)") }
        }
    }

    /// A client that asks and never reads isn't answered without end; one that does read
    /// still gets every answer.
    @Test(.timeLimit(.minutes(1))) func aClientThatNeverReadsIsHeldBack() async throws {
        let answered = Locked(0)
        let body = String(repeating: "x", count: 256 * 1024)
        let server = HTTPServer(name: "Held", port: 0, identity: nil) { _ in answered.withLock { $0 += 1 }; return .text(200, body) }
        server.start()
        defer { server.stop() }
        var port: UInt16?
        for _ in 0..<200 where port == nil {
            if case .ready(let ready) = server.state.current { port = ready } else { try await Task.sleep(for: .milliseconds(20)) }
        }
        let client = LargeCollectionTests.SlowClient(port: try #require(port), tls: false)
        try await client.start()
        let count = 200
        client.send(String(repeating: "GET /a HTTP/1.1\r\nHost: t\r\n\r\n", count: count - 1) + "GET /a HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
        try await Task.sleep(for: .seconds(1))
        #expect(answered.current > 0 && answered.current < count / 2, "\(answered.current) answered")
        let received = await client.readAll(pause: .zero)
        #expect(answered.current == count)
        #expect(received.count > count * body.utf8.count)
    }

    @Test func aHostHeaderCannotSteerTheRedirect() {
        for host in ["[evil.example/]", "[evil.example]", "[]", "[", "[1:2]", "a b", "evil/x"] { #expect(EnrollmentHandler.hostWithoutPort(host) == nil, "\(host)") }
        #expect(EnrollmentHandler.hostWithoutPort("[fd00::1]:8080") == "fd00::1")
        #expect(EnrollmentHandler.hostWithoutPort("mac.local:8080") == "mac.local")
    }

    @Test func deviceListStaysBounded() throws {
        let (handler, _, _) = try Fixtures.handler()
        for index in 0..<(DAVHandler.maxClients + 50) {
            let response = handler.handle(Fixtures.request("PROPFIND", "/dav/", headers: [("Depth", "0"), ("User-Agent", "App\(index)/1 " + String(repeating: "z", count: 2_000) + "/1")]))
            #expect(response.status == 207)
        }
        #expect(handler.clients.current.count == DAVHandler.maxClients)
        #expect(handler.clients.current.values.allSatisfy { $0.product.count < 100 && $0.platform.count < 100 })
    }

    // MARK: The app's own input

    @Test func everyNameExports() throws {
        let (_, store, user) = try Fixtures.handler()
        let names = ["a/\u{301}b", "e" + String(repeating: "\u{301}", count: 300), "x\u{0378}y", "tab\tnew\nline", "..", ".hidden", "/", "", "\0",
                     String(repeating: "👨‍👩‍👧‍👦", count: 100), "Calendar", "CALENDAR", "\u{202E}gnp.ics", "CON", "\u{FFFF}"]
        for name in names {
            _ = try store.createCollection(ownerID: user.id, kind: .calendar, uri: UUID().uuidString, displayName: name, components: ["VEVENT"])
        }
        let folder = Fixtures.temporaryDirectory()
        #expect(try Exporter.export(store: store, to: folder) == names.count + 3)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path + "/alice")
        #expect(files.count == names.count + 3 && files.allSatisfy { !$0.hasPrefix(".") })
    }

    @Test func settingsEditedByHandAreChecked() throws {
        let json = #"{"httpsPort": 80, "httpPort": 8080, "hourlyBackupsToKeep": -5, "dailyBackupsToKeep": 0, "customHostnames": ["OK.example.com", "bad name", "", "-x", "a..b"]}"#
        let configuration = try JSONDecoder().decode(ServerConfiguration.self, from: Data(json.utf8))
        #expect(configuration.httpsPort == 8443 && configuration.httpPort == 8080)
        #expect(configuration.hourlyBackupsToKeep == 24 && configuration.dailyBackupsToKeep == 14)
        #expect(configuration.customHostnames == ["ok.example.com"])
    }

    @Test func anotherDatabaseIsNotABackup() throws {
        let url = Fixtures.temporaryDirectory().appendingPathComponent("other.sqlite")
        let other = try SQLiteConnection(url: url)
        try other.execute("CREATE TABLE users (id INTEGER);")
        other.close()
        #expect(!BackupManager.verify(url))
    }

    @Test func credentialsWithOddPasswords() {
        for password in ["a:b:c", "\u{301}accent", "", "é", "e\u{301}", ":"] {
            let parsed = BasicCredentials.parse("Basic " + Data("alice:\(password)".utf8).base64EncodedString())
            #expect(parsed?.username == "alice")
            #expect(parsed.map { Array($0.password.utf8) } == Array(password.utf8))
        }
    }

    // MARK: Fuzzing

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Fragments that parsers get wrong, dropped into otherwise real data.
    private static let shrapnel = ["\0", "\r", "\n", "\r\n", "\r\n ", ":", ";", "=", ",", "\"", "\\", "/", "%", "%00", "%2F", "..", "-", "+", "é", "\u{301}", "\u{FEFF}",
                                   "\u{FFFF}", "👨‍👩‍👧‍👦", "BEGIN:VEVENT\r\n", "END:VEVENT\r\n", "END:VCALENDAR\r\n", "<", ">", "&", "&#0;", "&lt;", "]]>", "<![CDATA[", "<!--",
                                   "xmlns=''", "<d:prop/>", "\(Int.min)", "\(Int.max)", "99999999999999999999", "1e999", "T", "Z", "P", "NaN", "00000000T000000Z", "99999999"]

    private static func mutate(_ source: String, _ generator: inout Generator) -> Data {
        var bytes = Array(source.utf8)
        for _ in 0..<Int.random(in: 1...6, using: &generator) {
            let at = Int.random(in: 0...bytes.count, using: &generator)
            let end = min(bytes.count, at + Int.random(in: 0...12, using: &generator))
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: bytes.insert(contentsOf: shrapnel.randomElement(using: &generator)!.utf8, at: at)
            case 1: bytes.removeSubrange(at..<end)
            case 2: bytes.replaceSubrange(at..<end, with: shrapnel.randomElement(using: &generator)!.utf8)
            case 3: if at < bytes.count { bytes[at] = UInt8.random(in: 0...255, using: &generator) }
            case 4: bytes.insert(contentsOf: Array(bytes[at..<end]), at: at)
            default: if Int.random(in: 0..<8, using: &generator) == 0 { bytes.removeSubrange(at...) }
            }
        }
        return Data(bytes)
    }

    /// Thousands of damaged requests of every kind. Each must get an answer that isn't a
    /// server error, and afterward the database is sound and every item a device can list
    /// reads back whole.
    @Test(.timeLimit(.minutes(2)), arguments: [1, 2, 1051, 1106, 1149, 1219, 1225]) func damagedRequestsLeaveEverythingIntact(_ seed: UInt64) throws {
        let (handler, store, user) = try Fixtures.handler()
        var generator = Generator(state: seed)
        _ = handler.handle(Fixtures.request("PUT", calendarPath + "keep.ics", body: Fixtures.event(uid: "keep")))
        _ = handler.handle(Fixtures.request("PUT", bookPath + "keep.vcf", body: Fixtures.card(uid: "keep")))
        let event = Fixtures.event(uid: "f", extra: "RRULE:FREQ=MONTHLY;COUNT=10;INTERVAL=2;BYDAY=1MO,-1FR;BYSETPOS=1\r\nRDATE;VALUE=PERIOD:20261101T000000Z/PT1H\r\nDESCRIPTION;ALTREP=\"x:y\":a\\, b\\n\r\n folded\r\n")
        let xml: [(String, String, String)] = [
            ("PROPFIND", calendarPath, "<d:propfind \(namespaces)><d:prop><d:getetag/><c:calendar-data/><d:displayname/></d:prop></d:propfind>"),
            ("PROPPATCH", calendarPath, "<d:propertyupdate \(namespaces) xmlns:p='q'><d:set><d:prop><p:x p:y='1'>a<b/>c</p:x><d:displayname>N</d:displayname><c:calendar-timezone>T</c:calendar-timezone></d:prop></d:set></d:propertyupdate>"),
            ("REPORT", calendarPath, "<c:calendar-query \(namespaces)><d:prop><d:getetag/></d:prop><c:filter><c:comp-filter name='VCALENDAR'><c:comp-filter name='VEVENT'><c:time-range start='20261001T000000Z' end='20261101T000000Z'/><c:prop-filter name='SUMMARY'><c:text-match>L</c:text-match></c:prop-filter></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"),
            ("REPORT", calendarPath, "<c:calendar-multiget \(namespaces)><d:prop><d:getetag/><c:calendar-data/></d:prop><d:href>\(calendarPath)keep.ics</d:href></c:calendar-multiget>"),
            ("REPORT", calendarPath, "<d:sync-collection \(namespaces)><d:sync-token>http://calshare.app/ns/sync/1/1</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:getetag/></d:prop></d:sync-collection>"),
            ("REPORT", bookPath, "<a:addressbook-query \(namespaces)><d:prop><a:address-data/></d:prop><a:filter test='allof'><a:prop-filter name='FN'><a:text-match match-type='contains'>a</a:text-match></a:prop-filter></a:filter><a:limit><a:nresults>5</a:nresults></a:limit></a:addressbook-query>"),
            ("REPORT", "/dav/principals/alice/", "<d:expand-property \(namespaces)><d:property name='current-user-principal'><d:property name='displayname'/></d:property></d:expand-property>"),
            ("MKCALENDAR", "/dav/calendars/alice/new/", "<c:mkcalendar \(namespaces)><d:set><d:prop><d:displayname>New</d:displayname><c:supported-calendar-component-set><c:comp name='VEVENT'/></c:supported-calendar-component-set></d:prop></d:set></c:mkcalendar>"),
        ]
        var accepted = 0
        for round in 0..<2_500 {
            var request: HTTPRequest
            switch round % 4 {
            case 0: request = Fixtures.request("PUT", calendarPath + "f\(round % 50).ics"); request.body = Self.mutate(event.replacingOccurrences(of: "UID:f", with: "UID:f\(round % 50)"), &generator)
            case 1: request = Fixtures.request("PUT", bookPath + "f\(round % 50).vcf"); request.body = Self.mutate(Fixtures.card(uid: "f\(round % 50)"), &generator)
            case 2:
                let (method, path, body) = xml.randomElement(using: &generator)!
                request = Fixtures.request(method, path, headers: [("Depth", "1")])
                request.body = Self.mutate(body, &generator)
            default:
                // Whole requests, through the parser: damaged request lines, headers, and names.
                let method = ["GET", "PUT", "MOVE", "HEAD", "PROPFIND", "OPTIONS"].randomElement(using: &generator)!
                let head = "\(method) \(calendarPath)g\(round % 20).ics HTTP/1.1\r\nHost: a\r\nDepth: 0\r\nIf-None-Match: \"x\", W/\"y\"\r\nDestination: \(calendarPath)h.ics\r\nAuthorization: \(Fixtures.authorization)\r\nContent-Length: 5\r\n\r\nhello"
                var parser = HTTPRequestParser(remoteAddress: "192.168.1.20", isSecure: true)
                let damaged = Self.mutate(head, &generator)
                let middle = Int.random(in: 0...damaged.count, using: &generator)
                parser.feed(Data(damaged.prefix(middle)))
                var events = 0
                func drain() {
                    while events < 50, let next = parser.next() {
                        events += 1
                        // Lockouts would hide everything after a few damaged passwords.
                        if case .request(let parsed) = next { handler.authenticator.clearLockouts(); check(handler.handle(parsed), parsed) }
                        if case .error = next { return }
                    }
                }
                drain()
                parser.feed(Data(damaged.dropFirst(middle)))
                drain()
                #expect(events < 50)
                continue
            }
            let response = handler.handle(request)
            if response.status == 201 || response.status == 204 { accepted += 1 }
            check(response, request)
        }
        func check(_ response: HTTPResponse, _ request: HTTPRequest) {
            #expect(response.status < 500 || response.status == 501, "\(request.method) \(request.path) → \(response.status): \(String(decoding: request.body, as: UTF8.self))")
            if response.status == 207 {
                #expect((try? response.multistatus()) != nil, "Unreadable answer to \(request.method): \(String(decoding: request.body, as: UTF8.self))")
            }
        }
        // Enough got through to mean something.
        #expect(accepted > 100, "\(accepted)")
        #expect(try store.quickCheck())
        let home = handler.handle(Fixtures.request("PROPFIND", "/dav/calendars/alice/", headers: [("Depth", "1")]))
        #expect(try home.multistatus()[calendarPath] != nil)
        #expect(handler.handle(Fixtures.request("GET", calendarPath + "keep.ics")).text.contains("UID:keep") )
        #expect(handler.handle(Fixtures.request("GET", bookPath + "keep.vcf")).text.contains("UID:keep"))
        let report = try Verifier.run(handler: handler, store: store)
        #expect(report.isClean, "\(report.results.flatMap(\.problems).prefix(5))")
        // An export of all of it still reads back.
        for collection in try store.collections(ownerID: user.id, kind: .calendar) {
            let items = try store.resources(collectionID: collection.id)
            let merged = ICalendar.merge(items.map(\.data), name: collection.displayName)
            #expect(throws: Never.self) { try ICalendar.parseCalendar(merged) }
        }
        for collection in try store.collections(ownerID: user.id, kind: .addressBook) {
            let items = try store.resources(collectionID: collection.id)
            #expect(try ContentLineParser.parse(VCard.merge([Data((" " + Fixtures.card()).utf8)] + items.map(\.data))).count == items.count + 1)
        }
    }
}

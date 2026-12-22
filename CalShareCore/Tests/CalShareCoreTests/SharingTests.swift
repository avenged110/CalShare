// MARK: - SharingTests.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Calendars and reminders lists shared between accounts: one set of data seen from two
// accounts, with the member held to the access it was given.

import Foundation
import Testing
@testable import CalShareCore

@Suite struct SharingTests {
    /// Alice owns "Groceries"; Bob and Eve have accounts too.
    private struct Household {
        let handler: DAVHandler, store: Store
        let alice: User, bob: User, eve: User
        let list: DAVCollection
        var mount: String { "/dav/calendars/bob/shared-\(list.id)/" }
        let home = "/dav/calendars/bob/"

        init() throws {
            (handler, store, alice) = try Fixtures.handler()
            bob = try store.createUser(username: "bob", displayName: "Bob", passwordHash: "x")
            eve = try store.createUser(username: "eve", displayName: "Eve", passwordHash: "x")
            list = try store.createCollection(ownerID: alice.id, kind: .calendar, uri: "groceries", displayName: "Groceries",
                                              color: "#FF0000FF", components: ["VTODO"])
        }

        func send(_ user: User, _ method: String, _ path: String, body: String = "", _ headers: [(String, String)] = []) -> HTTPResponse {
            handler.handleInternally(Fixtures.request(method, path, body: body, headers: headers, authorized: false), as: user)
        }

        func properties(_ user: User, _ path: String, depth: String = "0") throws -> [String: (props: [String: String], missing: Set<String>, status: String?)] {
            try send(user, "PROPFIND", path, body: """
                <d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/" xmlns:a="http://apple.com/ns/ical/" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:x="urn:x">
                <d:prop><d:displayname/><d:owner/><d:current-user-privilege-set/><d:sync-token/><cs:getctag/><a:calendar-color/><a:calendar-order/><c:calendar-home-set/><c:calendar-user-address-set/><x:pref/></d:prop></d:propfind>
                """, [("Depth", depth)]).multistatus()
        }

        func rename(_ user: User, _ path: String, _ properties: String) -> HTTPResponse {
            send(user, "PROPPATCH", path, body: """
                <d:propertyupdate xmlns:d="DAV:" xmlns:a="http://apple.com/ns/ical/" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:x="urn:x"><d:set><d:prop>\(properties)</d:prop></d:set></d:propertyupdate>
                """)
        }

        func sync(_ user: User, _ path: String, _ token: String = "") -> HTTPResponse {
            send(user, "REPORT", path, body: """
                <d:sync-collection xmlns:d="DAV:"><d:sync-token>\(token)</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:getetag/></d:prop></d:sync-collection>
                """)
        }
    }

    @Test func editsTravelBothWaysThroughOneSyncToken() throws {
        let house = try Household()
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        #expect(house.send(house.alice, "PUT", "/dav/calendars/alice/groceries/a.ics", body: Fixtures.task(uid: "a")).status == 201)

        let listing = try house.properties(house.bob, house.home, depth: "1")
        let shared = try #require(listing[house.mount]?.props)
        #expect(shared["displayname"] == "Groceries")
        #expect(shared["calendar-color"] == "#FF0000FF")
        #expect(shared["owner"]?.contains("/dav/principals/alice/") == true)
        #expect(shared["current-user-privilege-set"]?.contains("write-content") == true)
        let token = try #require(shared["sync-token"])
        let alices = try house.properties(house.alice, "/dav/calendars/alice/groceries/")
        #expect(alices["/dav/calendars/alice/groceries/"]?.props["sync-token"] == token)

        // Bob adds one, edits Alice's, and deletes it; Alice sees each.
        #expect(house.send(house.bob, "PUT", house.mount + "b.ics", body: Fixtures.task(uid: "b")).status == 201)
        #expect(house.send(house.bob, "PUT", house.mount + "a.ics", body: Fixtures.task(uid: "a", summary: "Oat milk")).status == 204)
        var changes = try house.sync(house.alice, "/dav/calendars/alice/groceries/", token).multistatus()
        #expect(Set(changes.keys) == ["/dav/calendars/alice/groceries/a.ics", "/dav/calendars/alice/groceries/b.ics"])
        #expect(house.send(house.alice, "GET", "/dav/calendars/alice/groceries/a.ics").text.contains("Oat milk"))
        #expect(house.send(house.bob, "DELETE", house.mount + "a.ics").status == 204)
        changes = try house.sync(house.bob, house.mount, token).multistatus()
        #expect(changes[house.mount + "a.ics"]?.status?.contains("404") == true)
        #expect(changes[house.mount + "b.ics"] != nil)
    }

    @Test func viewingOnlyRefusesEveryWayOfChangingContents() throws {
        let house = try Household()
        let path = "/dav/calendars/alice/groceries/a.ics"
        _ = house.send(house.alice, "PUT", path, body: Fixtures.task(uid: "a"))
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .view)
        let before = try #require(try house.store.collection(id: house.list.id)).syncToken

        let privileges = try #require(try house.properties(house.bob, house.mount)[house.mount]?.props["current-user-privilege-set"])
        #expect(privileges.contains("<read "))
        for denied in ["<write ", "write-content", "<bind ", "<unbind "] { #expect(!privileges.contains(denied)) }

        let own = "/dav/calendars/bob/reminders/"
        #expect(house.send(house.bob, "PUT", own + "mine.ics", body: Fixtures.task(uid: "mine")).status == 201)
        #expect(house.send(house.bob, "GET", house.mount + "a.ics").status == 200)
        #expect(house.send(house.bob, "PUT", house.mount + "new.ics", body: Fixtures.task()).status == 403)
        #expect(house.send(house.bob, "PUT", house.mount + "a.ics", body: Fixtures.task(uid: "a", summary: "x")).status == 403)
        #expect(house.send(house.bob, "DELETE", house.mount + "a.ics").status == 403)
        #expect(house.send(house.bob, "MOVE", house.mount + "a.ics", [("Destination", own + "a.ics")]).status == 403)
        #expect(house.send(house.bob, "MOVE", own + "mine.ics", [("Destination", house.mount + "mine.ics")]).status == 403)
        #expect(house.send(house.bob, "MKCALENDAR", house.mount).status == 405)
        #expect(try house.store.collection(id: house.list.id)?.syncToken == before)
        #expect(try house.store.resources(collectionID: house.list.id).map(\.uri) == ["a.ics"])

        // Access can change without the member's place, and so its data, changing.
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        #expect(house.send(house.bob, "PUT", house.mount + "new.ics", body: Fixtures.task()).status == 201)
    }

    @Test func aMembersNameColorAndPreferencesAreItsOwn() throws {
        let house = try Household()
        for access in [ShareAccess.view, .edit] {
            try house.store.setShare(of: house.list.id, with: house.bob.id, access: access)
            #expect(house.rename(house.bob, house.mount, "<d:displayname>Food</d:displayname><a:calendar-color>#00FF00FF</a:calendar-color><a:calendar-order>7</a:calendar-order><c:calendar-description>mine</c:calendar-description><x:pref>bob</x:pref>").status == 207)
            let bobs = try #require(try house.properties(house.bob, house.mount)[house.mount]?.props)
            #expect(bobs["displayname"] == "Food")
            #expect(bobs["calendar-color"] == "#00FF00FF")
            #expect(bobs["calendar-order"] == "7")
            #expect(bobs["pref"] == "bob")
            let list = try #require(try house.store.collection(id: house.list.id))
            #expect(list.displayName == "Groceries")
            #expect(list.color == "#FF0000FF")
            #expect(list.description.isEmpty)
            #expect(try house.store.deadProperties(collectionID: list.id).isEmpty)
        }
        // Clearing the name goes back to the owner's, which is followed from then on.
        _ = house.rename(house.bob, house.mount, "<d:displayname></d:displayname>")
        _ = house.rename(house.alice, "/dav/calendars/alice/groceries/", "<d:displayname>Shopping</d:displayname>")
        #expect(try house.properties(house.bob, house.mount)[house.mount]?.props["displayname"] == "Shopping")
        // Sending back the name it was shown doesn't pin it.
        _ = house.rename(house.bob, house.mount, "<d:displayname>Shopping</d:displayname>")
        _ = house.rename(house.alice, "/dav/calendars/alice/groceries/", "<d:displayname>Errands</d:displayname>")
        #expect(try house.properties(house.bob, house.mount)[house.mount]?.props["displayname"] == "Errands")
    }

    @Test func sameNamedListsSayWhoseTheyAre() throws {
        let house = try Household()
        let reminders = try #require(try house.store.collection(ownerID: house.alice.id, kind: .calendar, uri: "reminders"))
        try house.store.setShare(of: reminders.id, with: house.bob.id, access: .edit)
        let names = try house.properties(house.bob, house.home, depth: "1").values.compactMap { $0.props["displayname"] }
        #expect(names.contains("Reminders"))
        #expect(names.contains("Reminders (Alice)"))
    }

    @Test func deletingASharedListOnADeviceOnlyLeavesIt() throws {
        let house = try Household()
        _ = house.send(house.alice, "PUT", "/dav/calendars/alice/groceries/a.ics", body: Fixtures.task(uid: "a"))
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        try house.store.setShare(of: house.list.id, with: house.eve.id, access: .view)
        #expect(house.send(house.bob, "DELETE", house.mount).status == 204)
        #expect(try house.properties(house.bob, house.home, depth: "1")[house.mount] == nil)
        #expect(house.send(house.bob, "PROPFIND", house.mount, [("Depth", "0")]).status == 404)
        #expect(house.sync(house.bob, house.mount).status >= 400)
        #expect(try house.store.resources(collectionID: house.list.id).count == 1)
        #expect(try house.store.shares(of: house.list.id).map(\.username) == ["eve"])
        // The owner deleting it takes it from everyone.
        #expect(house.send(house.alice, "DELETE", "/dav/calendars/alice/groceries/").status == 204)
        #expect(try house.store.collections(sharedWith: house.eve.id, kind: .calendar).isEmpty)
    }

    @Test func sharingOneListRevealsNothingElse() throws {
        let house = try Household()
        #expect(house.send(house.bob, "PROPFIND", "/dav/principals/alice/", [("Depth", "0")]).status == 403)
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        for path in ["/dav/calendars/alice/", "/dav/calendars/alice/groceries/", "/dav/calendars/alice/calendar/", "/dav/addressbooks/alice/"] {
            #expect(house.send(house.bob, "PROPFIND", path, [("Depth", "1")]).status == 403)
            #expect(house.send(house.bob, "DELETE", path).status == 403)
        }
        #expect(house.send(house.bob, "PUT", "/dav/calendars/alice/groceries/x.ics", body: Fixtures.task()).status == 403)
        // The owner can be named, and no more.
        let alice = try #require(try house.properties(house.bob, "/dav/principals/alice/")["/dav/principals/alice/"])
        #expect(alice.props["displayname"] == "Alice")
        #expect(alice.missing.isSuperset(of: ["calendar-home-set", "calendar-user-address-set"]))
        #expect(house.rename(house.bob, "/dav/principals/alice/", "<d:displayname>Mallory</d:displayname>").status == 403)
        // Eve is part of nothing, and guessing the shared address gets her nowhere.
        #expect(house.send(house.eve, "PROPFIND", "/dav/principals/alice/", [("Depth", "0")]).status == 403)
        #expect(house.send(house.eve, "PROPFIND", "/dav/calendars/eve/shared-\(house.list.id)/", [("Depth", "0")]).status == 404)
        #expect(house.send(house.eve, "PROPFIND", house.mount, [("Depth", "0")]).status == 403)
    }

    @Test func onlyOthersCalendarsCanBeShared() throws {
        let house = try Household()
        let book = try #require(try house.store.collections(ownerID: house.alice.id, kind: .addressBook).first)
        #expect(throws: StoreError.notShareable) { try house.store.setShare(of: book.id, with: house.bob.id, access: .edit) }
        #expect(throws: StoreError.notShareable) { try house.store.setShare(of: house.list.id, with: house.alice.id, access: .edit) }
        #expect(throws: StoreError.notFound) { try house.store.setShare(of: 9_999, with: house.bob.id, access: .edit) }
        #expect(throws: StoreError.notFound) { try house.store.setShare(of: house.list.id, with: 9_999, access: .edit) }
        #expect(try !house.store.setShare(of: house.list.id, with: house.bob.id, access: nil))
        // A calendar already at the address the share would take keeps it.
        let clash = try house.store.createCollection(ownerID: house.bob.id, kind: .calendar, uri: "shared-\(house.list.id)", displayName: "Own", components: ["VEVENT"])
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        #expect(try house.store.collections(sharedWith: house.bob.id, kind: .calendar).first?.uri == "shared-\(house.list.id)-")
        #expect(house.send(house.bob, "PROPFIND", house.mount + "", [("Depth", "0")]).text.contains("Own"))
        #expect(clash.membership == nil)
    }

    @Test func aBorrowedCalendarIsNotTheAccountsOwn() throws {
        let house = try Household()
        let calendar = try #require(try house.store.collection(ownerID: house.alice.id, kind: .calendar, uri: "calendar"))
        try house.store.setShare(of: calendar.id, with: house.bob.id, access: .edit)
        // Bob's own last calendar is still protected.
        #expect(house.send(house.bob, "DELETE", "/dav/calendars/bob/calendar/").status == 403)
        // Deleting either account leaves the other whole.
        try house.store.deleteUser(house.bob.id)
        #expect(try house.store.collection(id: calendar.id) != nil)
        #expect(try house.store.shares(of: calendar.id).isEmpty)
        try house.store.setShare(of: calendar.id, with: house.eve.id, access: .edit)
        try house.store.deleteUser(house.alice.id)
        #expect(try house.store.collections(sharedWith: house.eve.id, kind: .calendar).isEmpty)
        #expect(try house.store.collections(ownerID: house.eve.id, kind: .calendar).count == 2)
        #expect(try house.store.db.queryOne("SELECT COUNT(*) AS n FROM shares")?.int("n") == 0)
    }

    @Test func movesKeepTheItemInExactlyOnePlace() throws {
        let house = try Household()
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        let own = "/dav/calendars/bob/reminders/"
        _ = house.send(house.bob, "PUT", own + "m.ics", body: Fixtures.task(uid: "m"))
        #expect(house.send(house.bob, "MOVE", own + "m.ics", [("Destination", house.mount + "m.ics")]).status == 201)
        #expect(house.send(house.bob, "GET", own + "m.ics").status == 404)
        #expect(house.send(house.alice, "GET", "/dav/calendars/alice/groceries/m.ics").status == 200)
        let multiget = house.send(house.bob, "REPORT", house.mount, body: """
            <c:calendar-multiget xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><d:getetag/><c:calendar-data/></d:prop><d:href>\(house.mount)m.ics</d:href><d:href>/dav/calendars/alice/groceries/m.ics</d:href></c:calendar-multiget>
            """)
        let items = try multiget.multistatus()
        #expect(items[house.mount + "m.ics"]?.props["calendar-data"]?.contains("UID:m") == true)
        #expect(items["/dav/calendars/alice/groceries/m.ics"]?.status?.contains("404") == true)
    }

    @Test func everySharedListIsVerifiedExportedAndBackedUpOnce() throws {
        let house = try Household()
        _ = house.send(house.alice, "PUT", "/dav/calendars/alice/groceries/a.ics", body: Fixtures.task(uid: "a"))
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .view)
        let report = try Verifier.run(handler: house.handler, store: house.store)
        #expect(report.isClean)
        #expect(report.results.filter { $0.id == house.list.id }.count == 1)
        let folder = Fixtures.temporaryDirectory()
        #expect(try Exporter.export(store: house.store, to: folder) == 10)
        let backup = try BackupManager(directory: folder.appendingPathComponent("b")).create(from: house.store, kind: "manual")
        let copy = try Store(url: backup.url)
        #expect(try copy.shares(of: house.list.id) == [CollectionShare(username: "bob", access: .view)])
    }

    @Test func upgradesVersionThreeDatabases() throws {
        let url = Fixtures.temporaryDirectory().appendingPathComponent("s.sqlite")
        do {
            let store = try Store(url: url)
            try store.createUser(username: "alice", displayName: "Alice", passwordHash: "x")
            try store.db.execute("DROP TABLE share_properties; DROP TABLE shares; DELETE FROM meta; PRAGMA user_version = 3;")
            store.close()
        }
        let store = try Store(url: url)
        let alice = try #require(try store.user(named: "alice"))
        let bob = try store.createUser(username: "bob", displayName: "", passwordHash: "x")
        let calendar = try #require(try store.collections(ownerID: alice.id, kind: .calendar).first)
        #expect(try store.setShare(of: calendar.id, with: bob.id, access: .edit))
        #expect(try store.collections(sharedWith: bob.id, kind: .calendar).first?.displayName == "Calendar (Alice)")
    }

    /// Both accounts signing in over the public entry point, writing at the same time.
    @Test func simultaneousEditsFromBothAccountsAllLand() throws {
        let (handler, store, alice) = try Fixtures.handler()
        let bob = try store.createUser(username: "bob", displayName: "Bob", passwordHash: PasswordHasher.hash("bobs password", iterations: 1_000))
        let list = try store.createCollection(ownerID: alice.id, kind: .calendar, uri: "l", displayName: "L", components: ["VTODO"])
        try store.setShare(of: list.id, with: bob.id, access: .edit)
        let bobs = "Basic " + Data("bob:bobs password".utf8).base64EncodedString()
        let failures = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            var request = Fixtures.request("PUT", index.isMultiple(of: 2) ? "/dav/calendars/alice/l/\(index).ics" : "/dav/calendars/bob/shared-\(list.id)/\(index).ics",
                                           body: Fixtures.task(uid: "\(index)"))
            if !index.isMultiple(of: 2) { request.headers["Authorization"] = bobs }
            if handler.handle(request).status != 201 { failures.withLock { $0 += 1 } }
        }
        #expect(failures.current == 0)
        #expect(try store.resources(collectionID: list.id).count == 200)
        let changes = try #require(try store.changes(collectionID: list.id, since: 1))
        #expect(changes.changed.count == 200 && changes.newToken == 201)
    }

    /// One of two people editing the same item from an old copy is told so, not overwritten.
    @Test func editsFromAnOldCopyAreRefused() throws {
        let house = try Household()
        try house.store.setShare(of: house.list.id, with: house.bob.id, access: .edit)
        let path = "/dav/calendars/alice/groceries/a.ics"
        let etag = try #require(house.send(house.alice, "PUT", path, body: Fixtures.task(uid: "a")).headers["ETag"])
        #expect(house.send(house.bob, "PUT", house.mount + "a.ics", body: Fixtures.task(uid: "a", summary: "Bob"), [("If-Match", etag)]).status == 204)
        #expect(house.send(house.alice, "PUT", path, body: Fixtures.task(uid: "a", summary: "Alice"), [("If-Match", etag)]).status == 412)
        #expect(house.send(house.alice, "DELETE", path, [("If-Match", etag)]).status == 412)
        #expect(house.send(house.alice, "GET", path).text.contains("SUMMARY:Bob"))
    }

    @Test func namesFromOthersAreEscapedAndUnnamedListsReadable() throws {
        let house = try Household()
        let odd = try house.store.createUser(username: "odd", displayName: "<d:x>&\"", passwordHash: "x")
        for uri in ["one", "two"] {
            let list = try house.store.createCollection(ownerID: odd.id, kind: .calendar, uri: uri, displayName: "", components: ["VTODO"])
            try house.store.setShare(of: list.id, with: house.bob.id, access: .view)
        }
        let listing = try house.properties(house.bob, house.home, depth: "1")
        #expect(listing.values.filter { $0.props["displayname"] == "<d:x>&\"" }.count == 2)
    }
}

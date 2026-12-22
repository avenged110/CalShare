// MARK: - Salvage.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Reads what it still can out of a damaged database. A backup can be an hour old, and devices
// sync to whatever the server has, so anything saved since would disappear from them too.
// Damage is usually confined to a few pages; the rest of the file reads normally.

import Foundation

enum Salvage {
    /// Adds to `store` the items saved since `date` that the damaged file still has. An item
    /// deleted since then may come back, which is the safer way to be wrong.
    static func newerItems(in damaged: URL, than date: Date, into store: Store) -> Int {
        guard let source = try? SQLiteConnection(url: damaged, readOnly: true) else { return 0 }
        defer { source.close() }
        // Backup names hold whole seconds.
        let since = SQLValue.double(date.timeIntervalSince1970 - 2)
        let rows = source.readableRows(of: "resources", where: "modified_at > ?", [since]).filter(isWhole)
        guard !rows.isEmpty else { return 0 }
        // Calendars made since then come along, with the accounts already in the backup.
        for row in source.readableRows(of: "collections", where: "created_at > ?", [since]) { insert(row, into: "collections", of: store) }
        let places = Dictionary(source.readableRows(of: "collections").map { ($0.int("id"), $0) }, uniquingKeysWith: { first, _ in first })
        var count = 0
        _ = try? store.db.transaction {
            for row in rows {
                let id = row.int("collection_id"), uri = row.string("uri")
                // The same calendar, not another that has its number.
                guard let collection = try? store.collection(id: id), let place = places[id],
                      place.string("uri") == collection.uri, place.int("owner_id") == collection.ownerID, place.string("kind") == collection.kind.rawValue else { continue }
                let existing = try? store.db.queryOne("SELECT etag FROM resources WHERE collection_id = ? AND uri = ?", [.int(id), .text(uri)])
                guard existing?.string("etag") != row.string("etag") else { continue }
                func occurrence(_ name: String) -> Date? {
                    if case .double(let value) = row[name] { return Date(timeIntervalSince1970: value) }
                    return nil
                }
                let input = Store.ResourceInput(data: row.data("data"), component: row.string("component"), uid: row.string("uid"),
                                          firstOccurrence: occurrence("first_occurrence"), lastOccurrence: occurrence("last_occurrence"))
                if (try? store.putResource(collectionID: id, uri: uri, input: input)) != nil { count += 1 }
            }
        }
        return count
    }

    /// Fills an empty `store` with everything the damaged file still has, for when there is
    /// no backup. Returns how many accounts and items came over.
    static func everything(in damaged: URL, into store: Store) -> (accounts: Int, items: Int) {
        guard let source = try? SQLiteConnection(url: damaged, readOnly: true) else { return (0, 0) }
        defer { source.close() }
        var counts: [String: Int] = [:]
        _ = try? store.db.transaction {
            // In this order, so what each row belongs to is there before it.
            for table in ["users", "collections", "resources", "dead_properties", "shares", "share_properties"] {
                for row in source.readableRows(of: table) where table != "resources" || isWhole(row) {
                    if insert(row, into: table, of: store) { counts[table, default: 0] += 1 }
                }
            }
        }
        return (counts["users"] ?? 0, counts["resources"] ?? 0)
    }

    /// An item's ETag is a hash of its contents, so one that was damaged shows.
    private static func isWhole(_ row: SQLRow) -> Bool {
        !row.string("uri").isEmpty && Store.etag(for: row.data("data")) == row.string("etag")
    }

    @discardableResult
    private static func insert(_ row: SQLRow, into table: String, of store: Store) -> Bool {
        guard let known = try? store.db.query("PRAGMA table_info(\(table))").map({ $0.string("name") }) else { return false }
        // An older database lacks some columns; its damage could also invent some.
        let columns = known.filter { row.columns[$0] != nil }
        guard !columns.isEmpty else { return false }
        let sql = "INSERT OR IGNORE INTO \(table) (\(columns.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))"
        return ((try? store.db.run(sql, columns.map { row[$0] })) ?? 0) > 0
    }
}

extension SQLiteConnection {
    /// The rows of a damaged table that can still be read: from its start to the damage,
    /// then from its end back to it.
    func readableRows(of table: String, where condition: String = "1", _ parameters: [SQLValue] = []) -> [SQLRow] {
        func read(_ order: String) -> (rows: [SQLRow], complete: Bool) {
            // By the table alone: an index can be damaged on its own.
            readUntilError("SELECT rowid AS salvage_row, * FROM \(table) NOT INDEXED WHERE \(condition) ORDER BY rowid \(order)", parameters)
        }
        let forward = read("ASC")
        if forward.complete { return forward.rows }
        let seen = Set(forward.rows.map { $0.int("salvage_row") })
        return forward.rows + read("DESC").rows.filter { !seen.contains($0.int("salvage_row")) }
    }
}

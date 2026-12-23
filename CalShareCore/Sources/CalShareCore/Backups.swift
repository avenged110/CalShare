// MARK: - Backups.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Rolling database backups taken with SQLite's online backup API (consistent while the
// server keeps running), each verified after writing, pruned to a fixed number of hourly
// and daily copies. Also plain-format export of every calendar (.ics) and address book
// (.vcf), which any calendar or contacts app can read without CalShare.

import Foundation

public struct BackupRecord: Sendable, Codable, Equatable, Identifiable, Hashable {
    public var id: URL { url }
    public var url: URL
    public var date: Date
    public var size: Int64
    public var kind: String   // "auto", "manual", "pre-restore", "pre-delete"
}

public final class BackupManager: @unchecked Sendable, Loggable {
    public static let logTag = "[Backup]"
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    public func list() -> [BackupRecord] { (try? records()) ?? [] }

    /// As `list`, but throws when the folder is there and can't be read, which must not be
    /// taken for having no backups.
    func records() throws -> [BackupRecord] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        } catch CocoaError.fileReadNoSuchFile { return [] }
        return files.compactMap { url -> BackupRecord? in
            // CalShare-<kind>-<yyyyMMdd-HHmmss>.sqlite
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix("CalShare-") else { return nil }
            let body = name.dropFirst("CalShare-".count)
            guard body.count > 16, let date = Self.stampFormatter.date(from: String(body.suffix(15))) else { return nil }
            let kind = String(body.dropLast(16))
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            return BackupRecord(url: url, date: date, size: size, kind: kind)
        }.sorted { $0.date > $1.date }
    }

    /// The newest backup. One dated in the future, made while the clock was ahead, doesn't
    /// count: it would hold off every backup until the clock caught up.
    public var latest: BackupRecord? {
        let limit = Date().addingTimeInterval(60)
        return list().first { $0.date <= limit }
    }

    /// Writes and verifies a backup. Throws if the copy cannot be verified.
    @discardableResult
    public func create(from store: Store, kind: String) throws -> BackupRecord {
        let started = DispatchTime.now().uptimeNanoseconds
        var date = Date()
        var url = directory.appendingPathComponent("CalShare-\(kind)-\(Self.stampFormatter.string(from: date)).sqlite")
        while FileManager.default.fileExists(atPath: url.path) {
            date = date.addingTimeInterval(1)
            url = directory.appendingPathComponent("CalShare-\(kind)-\(Self.stampFormatter.string(from: date)).sqlite")
        }
        let partial = url.appendingPathExtension("partial")
        // The folder can have been deleted since launch.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        removeUnfinished()
        do { try store.db.backup(to: partial) } catch {
            // Left behind, one after another would fill a disk that's already short of room.
            removeUnfinished()
            throw error
        }
        let verified = Self.verify(partial)
        // Opening the copy to verify it leaves SQLite's shared-memory file beside it.
        Self.removeSidecars(of: partial)
        guard verified else {
            try? FileManager.default.removeItem(at: partial)
            throw FailedVerification()
        }
        try FileManager.default.moveItem(at: partial, to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        log("Created \(kind) backup \(url.lastPathComponent), \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), in \((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000) ms")
        return BackupRecord(url: url, date: date, size: size, kind: kind)
    }

    /// The copy isn't sound, which usually means what it was copied from isn't.
    struct FailedVerification: Error, CustomStringConvertible {
        var description: String { "The backup failed verification" }
    }

    /// `unreadable`: it couldn't be looked at just now, which says nothing about it.
    enum Verdict { case good, damaged, unreadable }

    /// True if the file opens as a CalShare database and passes an integrity check.
    public static func verify(_ url: URL) -> Bool { verdict(on: url) == .good }

    static func verdict(on url: URL) -> Verdict {
        do {
            let connection = try SQLiteConnection(url: url, readOnly: true)
            defer { connection.close() }
            guard try connection.queryOne("PRAGMA integrity_check")?.string("integrity_check") == "ok" else { return .damaged }
            // Every table since the first version, so another application's database, or part
            // of one, never replaces the real one.
            for table in ["users", "collections", "resources", "changes", "dead_properties"] {
                _ = try connection.queryOne("SELECT COUNT(*) AS n FROM \(table)")
            }
            return .good
        } catch let error as SQLiteError where error.isCorruption || error.code & 0xFF == 1 {
            return .damaged   // 1: a table isn't there.
        } catch {
            return .unreadable
        }
    }

    /// Keeps the three newest automatic backups, the newest of each of the last `hourly` hours
    /// that has any, one per day for `daily` days, and the ten newest of each other kind. By
    /// the hour, so that many in a row, as from restarts, can't push out the rest of the day's.
    public func prune(hourly: Int, daily: Int) {
        let records = list()
        var keep = Set<URL>()
        let automatic = records.filter { $0.kind == "auto" }
        let dayAgo = Date().addingTimeInterval(-86_400)
        keep.formUnion(automatic.prefix(3).map(\.url))
        var hours = Set<Int>()
        for record in automatic where record.date > dayAgo && hours.count < max(hourly, 1) {
            if hours.insert(Int(record.date.timeIntervalSince1970 / 3_600)).inserted { keep.insert(record.url) }
        }
        var days = Set<String>()
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyyMMdd"
        for record in automatic where days.count < daily {
            if days.insert(dayFormatter.string(from: record.date)).inserted { keep.insert(record.url) }
        }
        for kind in Set(records.map(\.kind)) where kind != "auto" {
            keep.formUnion(records.filter { $0.kind == kind }.prefix(10).map(\.url))
        }
        if let newest = records.first { keep.insert(newest.url) }
        removeUnfinished()
        for record in records where !keep.contains(record.url) {
            try? FileManager.default.removeItem(at: record.url)
            Self.removeSidecars(of: record.url)
            log("Pruned \(record.url.lastPathComponent)", level: .debug)
        }
    }

    /// Removes unfinished copies, from quitting partway or a full disk, and what SQLite kept
    /// beside them. Backups are made one at a time, so none is in use here.
    private func removeUnfinished() {
        let strays = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for stray in strays where [".partial", ".partial-shm", ".partial-wal", ".partial-journal"].contains(where: stray.lastPathComponent.hasSuffix) {
            try? FileManager.default.removeItem(at: stray)
        }
    }

    public func delete(_ record: BackupRecord) {
        try? FileManager.default.removeItem(at: record.url)
        Self.removeSidecars(of: record.url)
    }

    static func removeSidecars(of url: URL) {
        for suffix in ["-shm", "-wal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }
}

public enum Exporter {
    /// Writes every collection of every account into `folder/<account>/`. Returns the
    /// number of files written.
    @discardableResult
    public static func export(store: Store, to folder: URL) throws -> Int {
        var count = 0
        for user in try store.users() {
            let userFolder = folder.appendingPathComponent(sanitize(user.username), isDirectory: true)
            try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: true)
            for kind in CollectionKind.allCases {
                for collection in try store.collections(ownerID: user.id, kind: kind) {
                    let resources = try store.resources(collectionID: collection.id)
                    let base = sanitize(collection.displayName.isEmpty ? collection.uri : collection.displayName)
                    let text: String
                    let fileExtension: String
                    if kind == .calendar {
                        text = ICalendar.merge(resources.map(\.data), name: collection.displayName)
                        fileExtension = "ics"
                    } else {
                        text = VCard.merge(resources.map(\.data))
                        fileExtension = "vcf"
                    }
                    func unusedURL(_ base: String) -> URL {
                        var url = userFolder.appendingPathComponent("\(base).\(fileExtension)")
                        var suffix = 2
                        while FileManager.default.fileExists(atPath: url.path) {
                            url = userFolder.appendingPathComponent("\(base) \(suffix).\(fileExtension)")
                            suffix += 1
                        }
                        return url
                    }
                    do {
                        try Data(text.utf8).write(to: unusedURL(base), options: .atomic)
                    } catch where base != "Untitled" {
                        // Some disks refuse names others take. One name mustn't cost the whole
                        // export; a full disk fails again here.
                        try Data(text.utf8).write(to: unusedURL("Untitled"), options: .atomic)
                    }
                    count += 1
                }
            }
        }
        return count
    }

    static func sanitize(_ name: String) -> String {
        // By scalar, not Character: a slash with an accent on it still separates folders.
        var cleaned = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            // Disks refuse characters that Unicode hasn't assigned.
            case .unassigned, .surrogate, .control, .lineSeparator, .paragraphSeparator: cleaned.append(" ")
            default: cleaned.append("/:\\".unicodeScalars.contains(scalar) ? "-" : scalar)
            }
        }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        // A file name holds 255 bytes; this leaves room for a number and the extension.
        var short = String.UnicodeScalarView(), bytes = 0
        for scalar in result.unicodeScalars {
            bytes += String(scalar).utf8.count
            if bytes > 200 { break }
            short.append(scalar)
        }
        let name = String(short).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.hasPrefix(".") ? "Untitled" : name
    }
}

// MARK: - DataHandover.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Versions before CalShare Helper kept everything in the app's own container, which the helper
// can't read. The app hands it over, once:
//   • Every file is sent as it is, the database with its write-ahead log, and never opened, so
//     the originals can't change. The helper then starts on them as the app would have, with
//     all of the Supervisor's checks and repairs.
//   • The helper keeps what arrives in a staging folder until every file is there with the
//     right digest. One rename then makes that folder its data, so however either half is
//     interrupted, it has all of it or none.
//   • The app sets its originals aside only once the helper has the data, and deletes them
//     after a month.

import CryptoKit
import Foundation

public enum DataHandover: Loggable {
    public static let logTag = "[Handover]"

    /// The originals, once the helper has them.
    static let keptFolder = "Before CalShare Helper"
    /// Data an older version left that the helper didn't take, having its own.
    static let unusedFolder = "Unused Data"
    static let keepFor: TimeInterval = 30 * 86_400
    static let receipt = "handover.json"

    struct Failure: Error, CustomStringConvertible { var description: String }

    /// The files to hand over, by path within `paths.base`.
    static func files(in paths: CalSharePaths) throws -> [String: URL] {
        var found: [String: URL] = [:]
        // SQLite rebuilds the shared-memory file from the log; a staged restore was never
        // finished; damaged databases stay with the originals.
        let left = [paths.database.path + "-shm", paths.stagedDatabase.path, paths.damaged.path]
        for item in paths.ownedItems where !left.contains(item.path) {
            let values: URLResourceValues
            // One that's there but can't be read stops the handover: going on without it could
            // start the server without its database.
            do { values = try item.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) } catch CocoaError.fileReadNoSuchFile { continue }
            if values.isRegularFile == true { found[item.lastPathComponent] = item }
            guard values.isDirectory == true else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: [.isRegularFileKey]) {
                guard !file.lastPathComponent.hasPrefix("."), try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                found["\(item.lastPathComponent)/\(file.lastPathComponent)"] = file
            }
        }
        return found
    }

    public static func holdsData(_ paths: CalSharePaths) -> Bool { paths.ownedItems.contains { holds($0) } }

    /// An empty folder isn't data: a Supervisor makes one as it's created.
    private static func holds(_ item: URL) -> Bool {
        let values: URLResourceValues
        do { values = try item.resourceValues(forKeys: [.isDirectoryKey]) } catch CocoaError.fileReadNoSuchFile { return false } catch { return true }
        if values.isDirectory != true { return true }
        // One that can't be read may well hold some.
        return (try? FileManager.default.contentsOfDirectory(atPath: item.path).contains { $0 != ".DS_Store" }) ?? true
    }

    static func digest(of handle: FileHandle, copyingTo output: FileHandle? = nil) throws -> Data {
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
            try output?.write(contentsOf: chunk)
        }
        return Data(hash.finalize())
    }

    /// Tells one set of data from another.
    static func id(of manifest: [String: Data]) -> String {
        var hash = SHA256()
        for (name, digest) in manifest.sorted(by: { $0.key < $1.key }) {
            hash.update(data: Data("\(name)\n".utf8))
            hash.update(data: digest)
        }
        return CodeIdentity.hex(hash.finalize())
    }

    // MARK: The app's side

    public enum Outcome: Sendable, Equatable {
        case nothing, handedOver
        /// The helper has data of its own, so an older version's was only set aside, here.
        case setAside(URL)
    }

    /// Hands over what `paths` holds, or, when the helper already has data, sets it aside.
    public static func run(from paths: CalSharePaths, to helper: HelperConnection, hello: HelperHello) async throws -> Outcome {
        paths.migrateFromLegacyFolder()
        // Only while the helper has the data they are the originals of, not one started empty.
        if hello.phase == .serving, hello.importedID != nil { removeExpired(in: paths.base) }
        try finishSettingAside(paths, helperHasData: hello.phase != .awaitingData)
        guard holdsData(paths) else {
            if hello.phase == .awaitingData { try await helper.begin() }
            return .nothing
        }
        let files = try files(in: paths)
        log("There is data in \(paths.base.path): \(files.keys.sorted().joined(separator: ", ")). The helper is \(hello.phase)")
        // Backups or settings alone still go: the Supervisor knows what to do with them.
        var manifest: [String: Data] = [:]
        for (name, url) in files {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            manifest[name] = try digest(of: handle)
        }
        // Only leftovers that aren't worth having, such as a damaged database.
        if manifest.isEmpty, hello.phase == .awaitingData {
            try await helper.begin()
            _ = try setAside(paths, as: keptFolder)
            return .nothing
        }
        guard hello.phase == .awaitingData else {
            // Handed over, but interrupted before the originals were set aside, or before the
            // app heard that it had worked.
            if hello.importedID == id(of: manifest) {
                _ = try setAside(paths, as: keptFolder)
                return .handedOver
            }
            return .setAside(try setAside(paths, as: unusedFolder))
        }
        for (name, url) in files.sorted(by: { $0.key < $1.key }) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try await helper.stage(name, contents: handle, digest: manifest[name] ?? Data())
        }
        log("Sent \(files.count) files; asking the helper to use them")
        try await helper.commitImport(manifest)
        _ = try setAside(paths, as: keptFolder)
        return .handedOver
    }

    /// The folder being filled: its name changes once everything is in it.
    private static func unfinished(_ name: String, in base: URL) -> URL { base.appendingPathComponent(name + unfinishedSuffix, isDirectory: true) }
    private static let unfinishedSuffix = " (moving)"

    /// Picks up where setting the originals aside was interrupted, or, should the helper have
    /// no data after all, puts them back to be handed over again.
    private static func finishSettingAside(_ paths: CalSharePaths, helperHasData: Bool) throws {
        let files = FileManager.default
        for name in [keptFolder, unusedFolder] {
            let folder = unfinished(name, in: paths.base)
            guard files.fileExists(atPath: folder.path) else { continue }
            let inside = Set(try files.contentsOfDirectory(atPath: folder.path))
            // An older version ran since and made new files: two sets, which stay apart.
            if paths.ownedItems.contains(where: { inside.contains($0.lastPathComponent) && files.fileExists(atPath: $0.path) }) {
                try files.moveItem(at: folder, to: unusedName(name, in: paths.base))
                continue
            }
            if helperHasData { _ = try setAside(paths, as: name); continue }
            for item in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try files.moveItem(at: item, to: paths.base.appendingPathComponent(item.lastPathComponent))
            }
            try files.removeItem(at: folder)
        }
    }

    private static func unusedName(_ name: String, in base: URL) -> URL {
        var folder = base.appendingPathComponent(name, isDirectory: true), number = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = base.appendingPathComponent("\(name) \(number)", isDirectory: true)
            number += 1
        }
        return folder
    }

    private static func setAside(_ paths: CalSharePaths, as name: String) throws -> URL {
        let files = FileManager.default
        let filling = unfinished(name, in: paths.base)
        let folder = unusedName(name, in: paths.base)
        try files.createDirectory(at: filling, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The database's log goes before the database, so it's never left behind to be taken
        // for another's.
        for item in paths.ownedItems.reversed() where files.fileExists(atPath: item.path) {
            try files.moveItem(at: item, to: filling.appendingPathComponent(item.lastPathComponent))
        }
        try files.moveItem(at: filling, to: folder)
        log("Moved the originals to “\(folder.lastPathComponent)”")
        return folder
    }

    private static func removeExpired(in base: URL) {
        let items = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for item in items where item.lastPathComponent.hasPrefix(keptFolder) && !item.lastPathComponent.hasSuffix(unfinishedSuffix) {
            guard let made = try? item.resourceValues(forKeys: [.creationDateKey]).creationDate, Date().timeIntervalSince(made) > keepFor else { continue }
            log("Removing “\(item.lastPathComponent)”, kept for a month")
            try? FileManager.default.removeItem(at: item)
        }
    }

    /// For Reset for Testing.
    public static func removeSetAside(in base: URL) {
        for item in (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix(keptFolder) || item.lastPathComponent.hasPrefix(unusedFolder) {
            try? FileManager.default.removeItem(at: item)
        }
    }

    // MARK: The helper's side

    /// Where files wait until all have arrived: beside the data folder, so one rename moves it.
    static func staging(for paths: CalSharePaths) -> URL {
        paths.base.deletingLastPathComponent().appendingPathComponent("Incoming", isDirectory: true)
    }

    static func stage(_ name: String, contents: FileHandle, digest expected: Data, for paths: CalSharePaths) throws {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else {
            throw Failure(description: "“\(name)” isn't one of CalShare's files.")
        }
        let files = FileManager.default
        let url = staging(for: paths).appendingPathComponent(name)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? files.removeItem(at: url)
        guard files.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let actual = try digest(of: contents, copyingTo: output)
        // On the disk itself before the originals are set aside.
        try output.synchronize()
        guard actual == expected else { throw Failure(description: "“\(name)” didn't arrive intact.") }
    }

    struct Receipt: Codable { var id: String; var date: Date }

    /// Checks everything again as it is on disk, then makes it the helper's data.
    static func commit(_ manifest: [String: Data], for paths: CalSharePaths) throws {
        let files = FileManager.default
        let folder = staging(for: paths)
        guard !holdsData(paths) else { throw Failure(description: "CalShare Helper already has data.") }
        var arrived: Set<String> = []
        for name in (try? files.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            // From an earlier attempt, and since deleted by the app.
            guard manifest[name] != nil else { try files.removeItem(at: url); continue }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard manifest[name] == (try digest(of: handle)) else { throw Failure(description: "“\(name)” didn't arrive intact.") }
            arrived.insert(name)
        }
        guard !manifest.isEmpty, arrived == Set(manifest.keys) else { throw Failure(description: "Some of the data didn't arrive.") }
        try JSONEncoder().encode(Receipt(id: id(of: manifest), date: Date())).write(to: folder.appendingPathComponent(receipt), options: .atomic)
        try? files.removeItem(at: paths.base)
        try files.moveItem(at: folder, to: paths.base)
    }

    static func importedID(_ paths: CalSharePaths) -> String? {
        (try? Data(contentsOf: paths.base.appendingPathComponent(receipt))).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }?.id
    }
}

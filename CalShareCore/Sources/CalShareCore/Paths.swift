// MARK: - Paths.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Where everything CalShare keeps on disk is.

import Foundation

public struct CalSharePaths: Sendable {
    public var base: URL
    public var database: URL { base.appendingPathComponent("calshare.sqlite") }
    /// Where a backup is made ready before it replaces the database.
    var stagedDatabase: URL { base.appendingPathComponent("calshare.sqlite.restoring") }
    public var configuration: URL { base.appendingPathComponent("config.json") }
    var configurationCopy: URL { ConfigurationStore(url: configuration).copyURL }
    var authorityCopy: URL { base.appendingPathComponent("\(CertificateStore.copyName).json") }
    /// The devices that have signed in, so they are still known after a relaunch.
    public var clients: URL { base.appendingPathComponent("clients.json") }
    public var backups: URL { base.appendingPathComponent("Backups", isDirectory: true) }
    public var certificates: URL { base.appendingPathComponent("Certificates", isDirectory: true) }
    public var damaged: URL { base.appendingPathComponent("Damaged", isDirectory: true) }

    public init(base: URL) { self.base = base }

    /// The sandbox container's Application Support folder itself: the container already
    /// belongs to CalShare alone, so a folder of its own would only add a level.
    public static var standard: CalSharePaths {
        CalSharePaths(base: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!)
    }

    /// Whether this process has a container. Without one, `standard` is the folder every
    /// application shares, where nothing here may be created, moved, or deleted; a mistake in
    /// signing is enough for that, so both applications check before touching anything.
    public static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    /// The helper's: a folder of its own, so data handed over by an older version becomes the
    /// helper's in one step (see DataHandover.swift).
    public static var helper: CalSharePaths { CalSharePaths(base: standard.base.appendingPathComponent("Data", isDirectory: true)) }

    /// Everything CalShare keeps in `base`. The folder also holds macOS's own links
    /// (AddressBook, iCloud…), so erasing removes these and nothing else.
    var ownedItems: [URL] {
        [database, URL(fileURLWithPath: database.path + "-wal"), URL(fileURLWithPath: database.path + "-shm"), stagedDatabase,
         configuration, configurationCopy, authorityCopy, clients, backups, certificates, damaged]
    }

    /// Moves the data of earlier versions up out of `base/CalShare/`. Runs before anything
    /// opens a file. Folders present in both places are merged; a file already at the new
    /// location is left alone, and anything left over stays in the old folder.
    func migrateFromLegacyFolder() {
        Self.merge(base.appendingPathComponent("CalShare", isDirectory: true), into: base)
    }

    private static func merge(_ source: URL, into destination: URL) {
        let files = FileManager.default
        guard let items = try? files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent != ".DS_Store" {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            // Resource values rather than fileExists(atPath:isDirectory:) and its ObjCBool
            // pointer; resolving first follows a link the way fileExists does.
            if let existing = try? target.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]) {
                if existing.isDirectory == true { merge(item, into: target) }
            } else {
                try? files.moveItem(at: item, to: target)
            }
        }
        let remaining = (try? files.contentsOfDirectory(atPath: source.path))?.filter { $0 != ".DS_Store" } ?? []
        if remaining.isEmpty { try? files.removeItem(at: source) }
    }
}

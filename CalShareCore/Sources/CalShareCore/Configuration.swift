// MARK: - Configuration.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The few settings a user can change, persisted as JSON with atomic writes. An unreadable
// file is set aside (never deleted) and replaced with defaults, so a damaged settings file
// can never keep the server from starting.

import Foundation

public struct ServerConfiguration: Codable, Equatable, Sendable {
    /// Fixed: the name in Bonjour, on devices and in profiles is always CalShare.
    public var serverName: String { "CalShare" }
    public var httpsPort: UInt16 = 8443
    public var httpPort: UInt16 = 8080
    /// Extra names for the certificate and profiles: a Tailscale MagicDNS name, a
    /// dynamic-DNS name, or a name from the router's DNS.
    public var customHostnames: [String] = []
    /// The name devices are told to use. nil means the Mac's .local name (its IP address
    /// when it has none), which follows the Mac when the router gives it a new address.
    public var preferredHostname: String?
    /// The Mac's local network IP address when last seen, so a change (even one made while
    /// CalShare wasn't running) is noticed and shown.
    public var lastLANAddress: String?
    /// False in settings from versions whose automatic identity was the IP address; those
    /// are moved to that address explicitly once, so their devices keep working.
    public var automaticIsLocalName = true
    public var bonjourEnabled = true
    public var keepAwake = false
    public var setupCompleted = false
    /// Whether this Mac has been given a setup profile (it syncs as a client of itself).
    public var thisMacEnrolled = false
    public var hourlyBackupsToKeep = 24
    public var dailyBackupsToKeep = 14
    /// CalShare Helper posts the notifications and keeps its own log, so both settings are here
    /// rather than among the app's preferences.
    public var notifyAboutProblems = true
    public var debugLogging = false

    public init() {}

    // Decoding tolerates missing keys, so adding a setting never invalidates an older file.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ServerConfiguration()
        // One value of the wrong kind costs only itself, not every other setting.
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? container.decodeIfPresent(type, forKey: key)) ?? nil }
        httpsPort = value(UInt16.self, .httpsPort) ?? defaults.httpsPort
        httpPort = value(UInt16.self, .httpPort) ?? defaults.httpPort
        customHostnames = value([String].self, .customHostnames) ?? []
        preferredHostname = value(String.self, .preferredHostname)
        lastLANAddress = value(String.self, .lastLANAddress)
        automaticIsLocalName = value(Bool.self, .automaticIsLocalName) ?? false
        bonjourEnabled = value(Bool.self, .bonjourEnabled) ?? defaults.bonjourEnabled
        keepAwake = value(Bool.self, .keepAwake) ?? defaults.keepAwake
        setupCompleted = value(Bool.self, .setupCompleted) ?? false
        thisMacEnrolled = value(Bool.self, .thisMacEnrolled) ?? false
        hourlyBackupsToKeep = value(Int.self, .hourlyBackupsToKeep) ?? defaults.hourlyBackupsToKeep
        dailyBackupsToKeep = value(Int.self, .dailyBackupsToKeep) ?? defaults.dailyBackupsToKeep
        notifyAboutProblems = value(Bool.self, .notifyAboutProblems) ?? defaults.notifyAboutProblems
        debugLogging = value(Bool.self, .debugLogging) ?? defaults.debugLogging
        // The file can be edited by hand, past the checks Settings makes.
        // (0 stands for any free port.)
        if (1..<1024).contains(httpsPort) || (1..<1024).contains(httpPort) || (httpsPort == httpPort && httpsPort != 0) { (httpsPort, httpPort) = (defaults.httpsPort, defaults.httpPort) }
        if hourlyBackupsToKeep < 1 { hourlyBackupsToKeep = defaults.hourlyBackupsToKeep }
        if dailyBackupsToKeep < 1 { dailyBackupsToKeep = defaults.dailyBackupsToKeep }
        customHostnames = customHostnames.map { $0.lowercased() }.filter(Self.isValidHostname)
    }

    public static func isValidHostname(_ name: String) -> Bool {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !name.isEmpty, name.count <= 253, !labels.isEmpty else { return false }
        // An all-numeric last label is an IP address, not a hostname (RFC 3696 §2): it would
        // go into the certificate as a name, which no device matches against an address.
        guard let last = labels.last, !last.allSatisfy(\.isNumber) else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }
        }
    }
}

extension ServerConfiguration {
    /// For the debug log: every setting, or only those that differ from `old`. None is a secret.
    func summary(since old: ServerConfiguration? = nil) -> String {
        func fields(_ configuration: ServerConfiguration) -> [String: String] {
            Dictionary(uniqueKeysWithValues: Mirror(reflecting: configuration).children.compactMap { child in
                child.label.map { ($0, Mirror(reflecting: child.value).displayStyle == .optional ? (Mirror(reflecting: child.value).children.first.map { "\($0.value)" } ?? "none") : "\(child.value)") }
            })
        }
        let (now, before) = (fields(self), old.map(fields))
        return now.sorted { $0.key < $1.key }.filter { before == nil || before?[$0.key] != $0.value }
            .map { key, value in "\(key): \(before?[key].map { "\($0) → " } ?? "")\(value)" }.joined(separator: ", ")
    }

    /// These settings with what differs between `old` and `new` applied, and nothing else: the
    /// app edits the copy it last saw, and the helper may have changed others since.
    public func applying(changesFrom old: ServerConfiguration, to new: ServerConfiguration) throws -> ServerConfiguration {
        func fields(_ configuration: ServerConfiguration) throws -> [String: Data] {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any] ?? [:]
            return try object.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
        }
        let (before, after) = (try fields(old), try fields(new))
        var result = try fields(self)
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] { result[key] = after[key] }
        let object = try result.mapValues { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        return try JSONDecoder().decode(ServerConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

public struct ConfigurationStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    /// The settings as they are on disk, for whoever can't ask the Supervisor. Repairs nothing.
    public static func saved(at url: URL) -> ServerConfiguration? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ServerConfiguration.self, from: $0) }
    }

    /// The last settings saved, for when the file itself is damaged or gone.
    var copyURL: URL { url.deletingPathExtension().appendingPathExtension("copy.json") }

    /// Loads the configuration; the second value describes any recovery that happened.
    public func load() -> (ServerConfiguration, String?) {
        func read(_ url: URL) throws -> ServerConfiguration { try JSONDecoder().decode(ServerConfiguration.self, from: Data(contentsOf: url)) }
        guard FileManager.default.fileExists(atPath: url.path) else {
            guard let copy = try? read(copyURL) else { return (ServerConfiguration(), nil) }
            try? save(copy)
            return (copy, "The settings file was missing. The settings were recovered from its copy.")
        }
        do {
            let configuration = try read(url)
            // From a version that kept no copy, or changed by hand since.
            if (try? read(copyURL)) != configuration { try? write(configuration, to: copyURL) }
            return (configuration, nil)
        } catch {
            let aside = url.deletingPathExtension().appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: aside)
            if let copy = try? read(copyURL) {
                try? save(copy)
                return (copy, "The settings file could not be read, so the settings were recovered from its copy (the old file was kept as \(aside.lastPathComponent)).")
            }
            return (ServerConfiguration(), "Settings could not be read and were reset to defaults (the old file was kept as \(aside.lastPathComponent)).")
        }
    }

    public func save(_ configuration: ServerConfiguration) throws {
        try write(configuration, to: url)
        try write(configuration, to: copyURL)
    }

    private func write(_ configuration: ServerConfiguration, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try encoder.encode(configuration).write(to: url, options: [.atomic])
    }
}

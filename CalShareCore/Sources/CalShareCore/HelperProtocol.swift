// MARK: - HelperProtocol.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// What CalShare and CalShare Helper say to each other over XPC. The helper runs the server and
// owns all of its data; the app only asks. Requests and replies are JSON in `Data`, so XPC
// itself never decodes anything but that and an open file.

import Foundation

/// Names both halves derive from the app's bundle identifier, as the build does for the
/// launchd file, so none can drift from another.
public struct HelperIdentity: Sendable {
    public let app: String
    public var helper: String { "\(app).Helper" }
    public var service: String { "\(helper).xpc" }
    public var propertyList: String { "\(helper).plist" }
    /// Where the helper is inside CalShare.app.
    public static let bundlePath = "Contents/Library/LoginItems/CalShare Helper.app"

    public init(app: String) { self.app = app }
}

@objc public protocol HelperXPC {
    /// A `HelperHello`. Answered at once, whatever the server is doing.
    func hello(reply: @escaping @Sendable (Data) -> Void)
    /// A `HelperRequest`; replies with a `HelperReply`.
    func handle(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
    /// One file of the data being handed over (see DataHandover.swift). Replies with what went
    /// wrong, or nil.
    func stage(_ name: String, contents: FileHandle, digest: Data, reply: @escaping @Sendable (String?) -> Void)
    /// One file of the last export, open for reading.
    func exported(_ name: String, reply: @escaping @Sendable (FileHandle?) -> Void)
}

/// What the helper tells an open app.
@objc public protocol HelperClientXPC {
    func changed()
    func showOverview()
}

public struct HelperHello: Codable, Sendable, Equatable {
    public enum Phase: Codable, Sendable, Equatable {
        /// It hasn't looked for its data yet. Over in a moment, and never to be taken for having none.
        case starting
        /// It has no data, and won't start a server until told whether there is any to take over:
        /// devices would sync to an empty one and delete their own copies.
        case awaitingData
        /// It crashed several times in a row and is waiting before it tries again.
        case paused(until: Date)
        case serving
    }

    public var uniqueID: Data?
    public var phase: Phase
    /// Since when the server hasn't been responding, if it isn't.
    public var stalledSince: Date?
    /// Which data was handed over to this helper, if any was.
    public var importedID: String?
    /// The user opened CalShare from a notification.
    public var opensOverview = false
    /// Where it runs from. The same helper at another path belongs to a copy of CalShare that was
    /// moved, or that may be deleted.
    public var path: String?
    /// What the app said about debug logging since the helper started; nil when it has yet to.
    public var debugLogging: Bool?
    /// Since when it has been running.
    public var startedAt: Date?
}

public enum HelperRequest: Codable, Sendable {
    /// There's no earlier data: start with none.
    case begin
    case commitImport([String: Data])
    case snapshot
    case perform(FixAction)
    case changeConfiguration(from: ServerConfiguration, to: ServerConfiguration)
    case changePorts(https: UInt16, http: UInt16)
    case createAccount(username: String, displayName: String, password: String)
    case setPassword(String, username: String)
    case checkPassword(String, username: String)
    case deleteAccount(String)
    case setShare(collectionID: Int64, username: String, access: ShareAccess?)
    case profile(username: String, password: String?, forThisMac: Bool)
    case enrollmentURL(username: String, secure: Bool)
    case authorityCertificate
    case checkTrustNow
    case recheckTrust
    case restore(BackupRecord)
    case deleteBackup(BackupRecord)
    case verifyData
    case export
    case finishExport(count: Int, folder: String?)
    case revealBackups
    case revealLog
    case debugLogging(Bool)
    /// Whether the dashboard is in front, where a notification would only repeat it.
    case dashboardInFront(Bool)
    case eraseAllData

    /// For the debug log: which request it is, never what's in it, as that can be a password.
    var name: String { Mirror(reflecting: self).children.first?.label ?? "\(self)" }

    /// Whether asking twice is the same as asking once, so it can be repeated when the helper
    /// restarts before answering.
    var isRepeatable: Bool {
        switch self {
        case .snapshot, .checkPassword, .profile, .authorityCertificate, .checkTrustNow, .recheckTrust, .verifyData, .dashboardInFront, .debugLogging, .begin: true
        default: false
        }
    }
}

struct HelperReply: Codable, Sendable {
    var value: Data?
    var error: String?
}

public enum HelperError: Error, CustomStringConvertible, Equatable {
    /// The helper answered, and this is why it wouldn't or couldn't.
    case refused(String)
    /// It isn't running or can't be reached.
    case unreachable
    /// It stopped before answering, so whether the change was made isn't known.
    case interrupted
    case timedOut
    /// What answered isn't this copy's helper.
    case untrusted

    /// Errors written for people read as they are; the rest are macOS's own, which describe
    /// themselves only when asked this way.
    public static func text(for error: any Error) -> String {
        (error as NSError).domain.hasPrefix("NS") ? error.localizedDescription : String(describing: error)
    }

    public var description: String {
        switch self {
        case .refused(let reason): reason
        case .unreachable: "CalShare Helper isn't running. Check CalShare's Dashboard, then try again."
        case .interrupted: "CalShare Helper stopped before confirming this. Check whether it was done before trying again."
        case .timedOut: "CalShare Helper didn't answer in time. Check whether this was done before trying again."
        case .untrusted: "The CalShare Helper that's running belongs to another copy of CalShare. Quit CalShare, then open it again."
        }
    }
}

// MARK: - Support.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// Small, dependency-free helpers shared by every layer: hashing, random tokens, HTTP
// dates, XML escaping and URL path handling.

import CryptoKit
import Foundation
import Synchronization

public enum Hashing {
    public static func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    public static func sha256Hex(_ string: String) -> String { sha256Hex(Data(string.utf8)) }

    public static func sha1(_ data: Data) -> Data { Data(Insecure.SHA1.hash(data: data)) }

    /// Colon-separated uppercase SHA-256 fingerprint, the form Settings shows for a certificate.
    public static func fingerprint(_ data: Data) -> String {
        hex(SHA256.hash(data: data), uppercase: true, separator: ":")
    }

    /// Two hex digits per byte. Built by hand rather than with `String(format:)`, whose
    /// C variadic arguments are unchecked.
    static func hex(_ bytes: some Sequence<UInt8>, uppercase: Bool = false, separator: String = "") -> String {
        let digits = Array(uppercase ? "0123456789ABCDEF" : "0123456789abcdef")
        return bytes.map { String([digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]]) }.joined(separator: separator)
    }
}

public enum RandomToken {
    /// Bytes from the system CSPRNG (`SystemRandomNumberGenerator` is arc4random_buf on
    /// Apple platforms), with no pointer handling and no failure path.
    public static func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<max(0, count)).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// URL-safe base64 without padding.
    public static func urlSafe(_ count: Int = 24) -> String {
        bytes(count).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A password that is easy to read aloud and type on a phone: four groups of five
    /// characters from an alphabet without look-alikes (no 0/O, 1/l/I).
    public static func password() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var groups: [String] = []
        for _ in 0..<4 {
            var group = ""
            for _ in 0..<5 { group.append(alphabet[uniform(alphabet.count)]) }
            groups.append(group)
        }
        return groups.joined(separator: "-")
    }

    /// Unbiased random integer in `0..<upperBound` from the system CSPRNG.
    static func uniform(_ upperBound: Int) -> Int {
        var generator = SystemRandomNumberGenerator()
        return Int.random(in: 0..<upperBound, using: &generator)
    }
}

public enum HTTPDate {
    private static let formatter = DateFormatter.fixed("EEE, dd MMM yyyy HH:mm:ss 'GMT'")
    private static let lock = NSLock()

    public static func string(_ date: Date) -> String {
        lock.withLock { formatter.string(from: date) }
    }
}

public enum XMLEscape {
    /// `string` as a device gets it, without the characters XML can't carry; nil when it has
    /// none, and arrives as it is.
    static func delivered(_ string: String) -> String? {
        func isDropped(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value < 0x20 && scalar != "\t" && scalar != "\n" && scalar != "\r" || scalar.value == 0xFFFE || scalar.value == 0xFFFF
        }
        guard string.unicodeScalars.contains(where: isDropped) else { return nil }
        return String(String.UnicodeScalarView(string.unicodeScalars.filter { !isDropped($0) }))
    }

    public static func text(_ string: String) -> String {
        // By bytes, several times as fast as by characters: every byte that needs anything
        // done is ASCII, but for U+FFFE and U+FFFF.
        let bytes = Array(string.utf8)
        var out: [UInt8] = []
        /// The start of the bytes not yet copied, which go over unchanged in one run.
        var pending = 0
        func replace(_ index: Int, length: Int = 1, with replacement: String) {
            if out.isEmpty { out.reserveCapacity(bytes.count + bytes.count / 8 + 16) }
            out.append(contentsOf: bytes[pending..<index])
            out.append(contentsOf: replacement.utf8)
            pending = index + length
        }
        for (index, byte) in bytes.enumerated() {
            switch byte {
            case UInt8(ascii: "&"): replace(index, with: "&amp;")
            case UInt8(ascii: "<"): replace(index, with: "&lt;")
            case UInt8(ascii: ">"): replace(index, with: "&gt;")
            case UInt8(ascii: "\""): replace(index, with: "&quot;")
            case UInt8(ascii: "'"): replace(index, with: "&apos;")
            case 0x09, 0x0A, 0x0D: break
            // Characters XML 1.0 cannot carry at all are dropped rather than emitted.
            case 0..<0x20: replace(index, with: "")
            case 0xEF where index + 2 < bytes.count && bytes[index + 1] == 0xBF && bytes[index + 2] >= 0xBE:
                replace(index, length: 3, with: "")
            default: break
            }
        }
        if pending == 0 { return string }
        out.append(contentsOf: bytes[pending...])
        return String(decoding: out, as: UTF8.self)
    }
}

extension String {
    /// Whether two names are the same bytes, as the database compares them. `==` also takes
    /// "é" for "e" with an accent added, which can be the names of two different items.
    func isIdentical(to other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    /// The start of text a client sent, short enough to show in a list or keep in a log.
    func clipped(to length: Int) -> String {
        guard utf8.count > length else { return self }
        return String(String.UnicodeScalarView(unicodeScalars.prefix(length))) + "…"
    }
}

public enum URLPath {
    /// Splits a raw request path into decoded segments, rejecting traversal and NULs.
    /// Returns nil for paths that are not acceptable at all.
    public static func segments(_ rawPath: String) -> [String]? {
        let pathOnly = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        var result: [String] = []
        for piece in pathOnly.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = String(piece).removingPercentEncoding else { return nil }
            if decoded == "." || decoded == ".." || decoded.contains("/")
                || decoded.contains("\0") { return nil }
            result.append(decoded)
        }
        return result
    }

    /// A name or address as a URL holds it: an IPv6 address goes in brackets.
    public static func host(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }

    /// Percent-encodes a single path segment.
    public static func encode(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;?#")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    /// Builds an absolute path from segments, with a trailing slash for collections.
    public static func build(_ segments: [String], collection: Bool) -> String {
        let body = segments.map(encode).joined(separator: "/")
        if segments.isEmpty { return "/" }
        return "/" + body + (collection ? "/" : "")
    }
}

/// "1 item", "2 items".
public func counted(_ count: Int, _ noun: String, plural: String? = nil) -> String {
    "\(count) \(count == 1 ? noun : plural ?? noun + "s")"
}

extension BinaryInteger {
    /// A size as the Finder shows it: "2.1 MB".
    public var byteString: String { ByteCountFormatter.string(fromByteCount: Int64(self), countStyle: .file) }
}

extension DateFormatter {
    /// For dates a machine reads: the same whatever this Mac's language, calendar, and time zone.
    static func fixed(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }
}

extension URL {
    /// `name`, or "name 2", "name 3", and so on, whichever isn't in this folder yet.
    func unused(_ name: String, extension suffix: String = "", isDirectory: Bool = false) -> URL {
        let ending = suffix.isEmpty ? "" : ".\(suffix)"
        var url = appendingPathComponent(name + ending, isDirectory: isDirectory), number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = appendingPathComponent("\(name) \(number)\(ending)", isDirectory: isDirectory)
            number += 1
        }
        return url
    }
}

/// A simple lock-protected box for state shared across queues. Only for values that are safe to
/// hand to another thread, since `current` does just that.
public final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    public init(_ value: Value) { mutex = Mutex(value) }

    /// Never locked again by `body`: that ends the process.
    public func withLock<R: Sendable>(_ body: (inout Value) throws -> R) rethrows -> R {
        try mutex.withLock { try body(&$0) }
    }

    public var current: Value { withLock { $0 } }
}

public extension Date {
    /// How long ago this was, for things that have already happened: "just now" for the first
    /// minute, then "1 minute ago", "2 minutes ago" and so on. Never "in …": a timestamp a hair
    /// ahead of the clock reads as just now.
    var relative: String {
        let elapsed = Date().timeIntervalSince(self)
        guard elapsed >= 60 else { return "just now" }
        return RelativeDateTimeFormatter().localizedString(fromTimeInterval: -elapsed)
    }
}

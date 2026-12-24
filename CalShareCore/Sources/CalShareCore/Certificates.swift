// MARK: - Certificates.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// A private certificate authority, generated on this Mac. Devices trust the authority once
// (it ships inside the setup profile); the server certificate it signs can then be reissued
// at will — when it nears expiry, or when the Mac's names or addresses change — without
// anyone having to trust anything again.
//
// Certificates are built directly in DER (X.509 v3, ECDSA P-256 with SHA-256) and meet
// Apple's TLS requirements: subjectAltName present, serverAuth EKU, validity ≤ 398 days for
// the server certificate.

import CryptoKit
import Foundation
import Network
import Security

// MARK: - DER

enum DER {
    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 { bytes.insert(UInt8(value & 0xFF), at: 0); value >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data { Data([tag]) + length(content.count) + content }
    static func sequence(_ parts: [Data]) -> Data { tlv(0x30, parts.reduce(Data(), +)) }
    static func set(_ parts: [Data]) -> Data { tlv(0x31, parts.reduce(Data(), +)) }
    static func explicit(_ number: UInt8, _ content: Data) -> Data { tlv(0xA0 | number, content) }
    static func octetString(_ data: Data) -> Data { tlv(0x04, data) }
    static func bitString(_ data: Data) -> Data { tlv(0x03, Data([0]) + data) }
    static func utf8String(_ string: String) -> Data { tlv(0x0C, Data(string.utf8)) }
    static func boolean(_ value: Bool) -> Data { tlv(0x01, Data([value ? 0xFF : 0x00])) }

    static func integer(_ bytes: Data) -> Data {
        var content = Data(bytes.drop { $0 == 0 })
        if content.isEmpty { content = Data([0]) }
        if content[content.startIndex] & 0x80 != 0 { content.insert(0, at: 0) }
        return tlv(0x02, content)
    }

    static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var remaining = value
        repeat { bytes.insert(UInt8(remaining & 0xFF), at: 0); remaining >>= 8 } while remaining > 0
        return integer(Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        var content = Data([UInt8(parts[0] * 40 + parts[1])])
        for part in parts.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(part & 0x7F)]
            var value = part >> 7
            while value > 0 { chunk.insert(UInt8(value & 0x7F) | 0x80, at: 0); value >>= 7 }
            content.append(contentsOf: chunk)
        }
        return tlv(0x06, content)
    }

    static func time(_ date: Date) -> Data {
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2026
        // RFC 5280 §4.1.2.5: UTCTime through 2049, GeneralizedTime from then on.
        return year < 2050 ? tlv(0x17, Data(DateFormatter.fixed("yyMMddHHmmss'Z'").string(from: date).utf8))
            : tlv(0x18, Data(DateFormatter.fixed("yyyyMMddHHmmss'Z'").string(from: date).utf8))
    }
}

// MARK: - Certificate building

public struct CertificateMaterial: Sendable {
    public var certificateDER: Data
    public var privateKey: P256.Signing.PrivateKey
    public var notAfter: Date
    public var names: [String]
    public var addresses: [String]

    public var fingerprint: String { Hashing.fingerprint(certificateDER) }

    /// The name the certificate was issued to, which those it signs must give as their issuer.
    public var commonName: String? {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else { return nil }
        var name: CFString?
        guard unsafe SecCertificateCopyCommonName(certificate, &name) == errSecSuccess else { return nil }
        return name as String?
    }
}

public enum CertificateBuilder {
    static let ecPublicKey = "1.2.840.10045.2.1"
    static let prime256v1 = "1.2.840.10045.3.1.7"
    static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"

    static func name(commonName: String, organization: String) -> Data {
        DER.sequence([
            DER.set([DER.sequence([DER.oid("2.5.4.3"), DER.utf8String(commonName)])]),
            DER.set([DER.sequence([DER.oid("2.5.4.10"), DER.utf8String(organization)])]),
        ])
    }

    static func publicKeyInfo(_ key: P256.Signing.PublicKey) -> Data {
        DER.sequence([
            DER.sequence([DER.oid(ecPublicKey), DER.oid(prime256v1)]),
            DER.bitString(key.x963Representation),
        ])
    }

    static func extensionField(_ oid: String, critical: Bool, _ value: Data) -> Data {
        DER.sequence([DER.oid(oid)] + (critical ? [DER.boolean(true)] : []) + [DER.octetString(value)])
    }

    static func keyIdentifier(_ key: P256.Signing.PublicKey) -> Data { Hashing.sha1(key.x963Representation) }

    static func serialNumber() -> Data {
        var bytes = RandomToken.bytes(16)
        bytes[bytes.startIndex] &= 0x7F
        bytes[bytes.startIndex] |= 0x01   // never zero, never negative
        return bytes
    }

    /// A version 3 certificate for `key`, signed with `signer`.
    private static func issue(_ key: P256.Signing.PublicKey, subject: Data, issuer: Data, validity: Range<Date>,
                              extensions: [Data], signer: P256.Signing.PrivateKey) throws -> Data {
        let algorithm = DER.sequence([DER.oid(ecdsaWithSHA256)])
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(2)),
            DER.integer(serialNumber()),
            algorithm,
            issuer,
            DER.sequence([DER.time(validity.lowerBound), DER.time(validity.upperBound)]),
            subject,
            publicKeyInfo(key),
            DER.explicit(3, DER.sequence(extensions)),
        ])
        return DER.sequence([tbs, algorithm, DER.bitString(try signer.signature(for: tbs).derRepresentation)])
    }

    /// A self-signed root, valid for ten years, that may only vouch for `permittedNames`
    /// (each with its subdomains) and the addresses in `NameConstraints.addressRanges`.
    /// macOS enforces the limit on a trusted root, so if the key ever leaked it could
    /// impersonate this Mac's own names, never a bank or any other public site.
    public static func makeAuthority(commonName: String, organization: String = "CalShare",
                                     permittedNames: [String] = NameConstraints.standardNames) throws -> CertificateMaterial {
        let key = P256.Signing.PrivateKey()
        let subject = name(commonName: commonName, organization: organization)
        let notBefore = Date().addingTimeInterval(-3600)
        let notAfter = notBefore.addingTimeInterval(10 * 365 * 86_400)
        let extensions = [
            extensionField("2.5.29.19", critical: true, DER.sequence([DER.boolean(true), DER.integer(0)])),
            // keyCertSign (bit 5) and cRLSign (bit 6): 0b0000_0110 with 1 unused bit.
            extensionField("2.5.29.15", critical: true, DER.tlv(0x03, Data([0x01, 0x06]))),
            extensionField("2.5.29.14", critical: false, DER.octetString(keyIdentifier(key.publicKey))),
            extensionField("2.5.29.30", critical: true, NameConstraints.encode(names: permittedNames)),
        ]
        let certificate = try issue(key.publicKey, subject: subject, issuer: subject, validity: notBefore..<notAfter, extensions: extensions, signer: key)
        // `names` records the permitted names, so a later name can be checked against them.
        return CertificateMaterial(certificateDER: certificate, privateKey: key,
                                   notAfter: notAfter, names: permittedNames, addresses: [])
    }

    /// A server certificate for the given DNS names and IP addresses, signed by `authority`.
    public static func makeServerCertificate(names: [String], addresses: [String], authority: CertificateMaterial,
                                             authorityName: String, organization: String = "CalShare",
                                             validity: TimeInterval = 397 * 86_400) throws -> CertificateMaterial {
        let key = P256.Signing.PrivateKey()
        let notBefore = Date().addingTimeInterval(-3600)
        let notAfter = notBefore.addingTimeInterval(validity)
        var altNames: [Data] = names.map { DER.tlv(0x82, Data($0.utf8)) }
        for address in addresses {
            if let bytes = IPAddressBytes.parse(address) { altNames.append(DER.tlv(0x87, bytes)) }
        }
        let extensions = [
            extensionField("2.5.29.19", critical: true, DER.sequence([])),
            // digitalSignature (bit 0): 0b1000_0000 with 7 unused bits.
            extensionField("2.5.29.15", critical: true, DER.tlv(0x03, Data([0x07, 0x80]))),
            extensionField("2.5.29.37", critical: false, DER.sequence([DER.oid("1.3.6.1.5.5.7.3.1")])),
            extensionField("2.5.29.17", critical: false, DER.sequence(altNames)),
            extensionField("2.5.29.14", critical: false, DER.octetString(keyIdentifier(key.publicKey))),
            extensionField("2.5.29.35", critical: false, DER.sequence([DER.tlv(0x80, keyIdentifier(authority.privateKey.publicKey))])),
        ]
        let certificate = try issue(key.publicKey, subject: name(commonName: names.first ?? addresses.first ?? "CalShare", organization: organization),
                                    issuer: name(commonName: authorityName, organization: organization),
                                    validity: notBefore..<notAfter, extensions: extensions, signer: authority.privateKey)
        return CertificateMaterial(certificateDER: certificate, privateKey: key,
                                   notAfter: notAfter, names: names, addresses: addresses)
    }

    /// An in-memory identity for Network.framework. No keychain is involved, so there are
    /// no access prompts and nothing is left behind.
    public static func identity(for material: CertificateMaterial) -> SecIdentity? {
        guard let certificate = SecCertificateCreateWithData(nil, material.certificateDER as CFData) else { return nil }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        // No error out-parameter: the reason is never used, and an unconsumed one leaks.
        guard let key = SecKeyCreateWithData(material.privateKey.x963Representation as CFData,
                                             attributes as CFDictionary, nil) else { return nil }
        return SecIdentityCreate(nil, certificate, key)
    }

    /// Validates a server certificate against the authority, as a client would.
    public static func evaluate(_ server: CertificateMaterial, authority: CertificateMaterial, hostname: String) -> Bool {
        guard let (trust, root) = trust(in: server, authority: authority, hostname: hostname, sendsAuthority: false) else { return false }
        SecTrustSetAnchorCertificates(trust, [root] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Validates a server certificate as Calendar or Contacts on this Mac would: against
    /// the system's anchors and the user's trust settings, with the authority available
    /// only as a chain certificate (the way the server sends it), never as an anchor.
    public static func evaluateWithSystemTrust(_ server: CertificateMaterial, authority: CertificateMaterial, hostname: String) -> Bool {
        guard let (trust, _) = trust(in: server, authority: authority, hostname: hostname, sendsAuthority: true) else { return false }
        SecTrustSetNetworkFetchAllowed(trust, false)
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// What decides whether `server` may speak for `hostname`, and the authority as macOS takes it.
    private static func trust(in server: CertificateMaterial, authority: CertificateMaterial, hostname: String, sendsAuthority: Bool) -> (SecTrust, SecCertificate)? {
        guard let leaf = SecCertificateCreateWithData(nil, server.certificateDER as CFData),
              let root = SecCertificateCreateWithData(nil, authority.certificateDER as CFData) else { return nil }
        var trust: SecTrust?
        guard unsafe SecTrustCreateWithCertificates((sendsAuthority ? [leaf, root] : [leaf]) as CFArray, SecPolicyCreateSSL(true, hostname as CFString), &trust) == errSecSuccess,
              let trust else { return nil }
        return (trust, root)
    }
}

// MARK: - Name constraints

/// The names and addresses CalShare's authority may vouch for (RFC 5280 §4.2.1.10).
/// A server certificate carrying anything outside them is rejected as a whole, so the
/// server certificate is limited to what `permits` accepts.
public enum NameConstraints {
    /// Bonjour names and this Mac itself. Custom hostnames are added to these.
    public static let standardNames = ["local", "localhost"]

    /// Loopback, private LAN ranges, Tailscale's CGNAT range, and IPv6 unique local
    /// addresses: everything a device on the home network or a VPN can reach this Mac at.
    /// Public addresses are left out, since they could belong to anyone.
    static let addressRanges: [(address: [UInt8], prefix: Int)] = [
        ([127, 0, 0, 0], 8), ([10, 0, 0, 0], 8), ([172, 16, 0, 0], 12), ([192, 168, 0, 0], 16), ([100, 64, 0, 0], 10),
        ([UInt8](repeating: 0, count: 15) + [1], 128), ([0xFC] + [UInt8](repeating: 0, count: 15), 7),
    ]

    /// The permitted names for an authority that covers `customHostnames` as well.
    public static func names(customHostnames: [String]) -> [String] {
        var seen = Set<String>()
        return (standardNames + customHostnames.map { $0.lowercased() }).filter { seen.insert($0).inserted }
    }

    /// Whether `name` is one of `permitted` or below one, as a verifier matches dNSName.
    public static func permits(name: String, within permitted: [String]) -> Bool {
        let name = name.lowercased()
        return permitted.contains { name == $0 || name.hasSuffix(".\($0)") }
    }

    /// Whether `address` lies in one of the permitted ranges.
    public static func permits(address: String) -> Bool {
        guard let bytes = IPAddressBytes.parse(address).map(Array.init) else { return false }
        return addressRanges.contains { range in
            guard range.address.count == bytes.count else { return false }
            var remaining = range.prefix
            for index in bytes.indices where remaining > 0 {
                let bits = min(8, remaining)
                let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
                if bytes[index] & mask != range.address[index] & mask { return false }
                remaining -= bits
            }
            return true
        }
    }

    /// NameConstraints ::= SEQUENCE { permittedSubtrees [0] GeneralSubtrees }, each subtree
    /// a dNSName [2] or an iPAddress [7] of address followed by mask.
    static func encode(names: [String]) -> Data {
        var subtrees = names.map { DER.sequence([DER.tlv(0x82, Data($0.utf8))]) }
        for range in addressRanges {
            var mask = [UInt8](repeating: 0, count: range.address.count)
            for bit in 0..<range.prefix { mask[bit / 8] |= 0x80 >> UInt8(bit % 8) }
            subtrees.append(DER.sequence([DER.tlv(0x87, Data(range.address + mask))]))
        }
        return DER.sequence([DER.tlv(0xA0, subtrees.reduce(Data(), +))])
    }
}

/// Strict numeric addresses only. Network's IPv4Address also takes shorthand such as "127.1"
/// and "0x7f.0.0.1" that no certificate or Host header should carry, so IPv4 is read here.
/// inet_pton is no better: it takes leading zeros, stops at a NUL, and writes the number of the
/// interface after a "%" into an IPv6 address.
enum IPAddressBytes {
    static func parse(_ text: String) -> Data? {
        guard let colon = text.utf8.lastIndex(of: UInt8(ascii: ":")) else { return parseIPv4(text.utf8[...]) }
        guard text.utf8.allSatisfy({ isDigit($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0 | 0x20) || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") }) else { return nil }
        // The last 32 bits may be written as an IPv4 address.
        let last = text.utf8[text.utf8.index(after: colon)...]
        if last.contains(UInt8(ascii: ".")), parseIPv4(last) == nil { return nil }
        return IPv6Address(text)?.rawValue
    }

    private static func parseIPv4(_ text: Substring.UTF8View) -> Data? {
        let parts = text.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes = Data()
        for part in parts {
            // A leading zero means octal to some software and nothing to the rest.
            guard (1...3).contains(part.count), part.allSatisfy(isDigit), part.count == 1 || part.first != UInt8(ascii: "0"),
                  let byte = UInt8(Substring(part)) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
}

// MARK: - Persistence

/// Stores the authority and server certificate in the app's (sandboxed, user-only) data
/// folder, keys PEM-free as raw x9.63, with 0600 permissions.
public struct CertificateStore: Sendable {
    public let directory: URL
    /// Where the authority is kept a second time. Every device trusts that one certificate,
    /// so losing it means setting each of them up again.
    public let copyDirectory: URL?

    public init(directory: URL, copyDirectory: URL? = nil) { self.directory = directory; self.copyDirectory = copyDirectory }

    static let copyName = "authority-copy"
    private var copies: CertificateStore? { copyDirectory.map { CertificateStore(directory: $0) } }

    /// The authority from its second copy, put back in its place; nil when there's none.
    public func recoverAuthority() -> CertificateMaterial? {
        guard let copy = try? copies?.load(Self.copyName) else { return nil }
        try? write(copy, as: "authority")
        return copy
    }

    /// Makes the second copy when it's missing or out of date.
    public func keepCopy(of authority: CertificateMaterial) throws {
        guard let copies, (try? copies.load(Self.copyName))?.certificateDER != authority.certificateDER else { return }
        try copies.write(authority, as: Self.copyName)
    }

    struct Record: Codable {
        var certificate: Data
        var key: Data
        var notAfter: Date
        var names: [String]
        var addresses: [String]
    }

    /// The file is there and could be read, but what's in it isn't a certificate and key.
    public struct DamagedFile: Error, CustomStringConvertible {
        public var name: String
        public var description: String { "The file \(name).json is damaged." }
    }

    /// The saved certificate, or nil if there is none. Throws when there is one that can't be
    /// read or used: taken for none, an authority would be replaced, and every device would
    /// have to be set up again.
    public func load(_ name: String) throws -> CertificateMaterial? {
        let url = directory.appendingPathComponent("\(name).json")
        let data: Data
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              let key = try? P256.Signing.PrivateKey(x963Representation: record.key),
              let certificate = SecCertificateCreateWithData(nil, record.certificate as CFData),
              // A key that isn't the certificate's fails every connection.
              let publicKey = SecCertificateCopyKey(certificate).flatMap({ SecKeyCopyExternalRepresentation($0, nil) }),
              publicKey as Data == key.publicKey.x963Representation else { throw DamagedFile(name: name) }
        return CertificateMaterial(certificateDER: record.certificate, privateKey: key, notAfter: record.notAfter,
                                   names: record.names, addresses: record.addresses)
    }

    /// Renames a damaged file out of the way, keeping it.
    public func setAside(_ name: String) throws {
        let url = directory.appendingPathComponent("\(name).json")
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent("\(name)-damaged-\(UUID().uuidString.prefix(8)).json"))
    }

    public func save(_ material: CertificateMaterial, as name: String) throws {
        // The old copy goes first, so an authority that was replaced can't come back.
        if name == "authority", let copyDirectory { try? FileManager.default.removeItem(at: copyDirectory.appendingPathComponent("\(Self.copyName).json")) }
        try write(material, as: name)
        if name == "authority" { try? keepCopy(of: material) }
    }

    private func write(_ material: CertificateMaterial, as name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let record = Record(certificate: material.certificateDER, key: material.privateKey.x963Representation,
                            notAfter: material.notAfter, names: material.names, addresses: material.addresses)
        let url = directory.appendingPathComponent("\(name).json")
        try JSONEncoder().encode(record).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

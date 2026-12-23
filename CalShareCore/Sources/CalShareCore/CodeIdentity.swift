// MARK: - CodeIdentity.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// How CalShare and CalShare Helper recognize each other, by code signature.

import CryptoKit
import Foundation
import Security

public enum CodeIdentity {
    /// The running code's unique ID (its cdhash, different for every build). Read once, at
    /// launch: later, macOS would answer with whatever has since replaced it on disk.
    public static let own: Data? = {
        guard let code = ownCode() else { return nil }
        return information(code)?[kSecCodeInfoUnique as String] as? Data
    }()

    /// The unique ID of the application at `url`, as it is on disk now.
    public static func uniqueID(at url: URL) -> Data? {
        guard let code = code(at: url) else { return nil }
        return information(code)?[kSecCodeInfoUnique as String] as? Data
    }

    /// Whether the application at `url` is whole: one still being copied isn't.
    public static func isIntact(at url: URL) -> Bool {
        guard let code = code(at: url) else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil) == errSecSuccess
    }

    /// Whether the application at `url` was signed to run in a sandbox.
    public static func isSandboxed(at url: URL) -> Bool {
        guard let code = code(at: url) else { return false }
        let entitlements = information(code)?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        return entitlements?["com.apple.security.app-sandbox"] as? Bool == true
    }

    /// What the other half must satisfy. With a signing certificate: its identifier and the
    /// same certificate, which every build of CalShare shares. Without one (built to run
    /// locally), it must be exactly the copy at `url`. nil, when neither can be told, means
    /// to refuse.
    public static func requirement(for identifier: String, at url: URL) -> String? {
        if let code = ownCode(), let certificates = information(code)?[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certificates.first {
            let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            return "identifier \"\(identifier)\" and certificate leaf = H\"\(hex(digest))\""
        }
        return uniqueID(at: url).map { "identifier \"\(identifier)\" and cdhash H\"\(hex($0))\"" }
    }

    /// The name on the certificate this code was signed with; nil when there is none.
    static var signer: String? {
        guard let code = ownCode(), let certificates = information(code)?[kSecCodeInfoCertificates as String] as? [SecCertificate] else { return nil }
        return certificates.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    private static func ownCode() -> SecStaticCode? {
        var code: SecCode?, fixed: SecStaticCode?
        guard unsafe SecCodeCopySelf([], &code) == errSecSuccess, let code,
              unsafe SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess else { return nil }
        return fixed
    }

    private static func code(at url: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard unsafe SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func information(_ code: SecStaticCode) -> [String: Any]? {
        var information: CFDictionary?
        guard unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation), &information) == errSecSuccess else { return nil }
        return information as? [String: Any]
    }
}

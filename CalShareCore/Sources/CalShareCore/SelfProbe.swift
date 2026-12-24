// MARK: - SelfProbe.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The requests the server makes to itself, to find out whether it can be reached and whether
// large responses arrive whole, and which ports are free.

import Foundation
import Network
import Security

public enum PortFinder {
    public static func isFree(_ port: UInt16) -> Bool {
        let socketFD = socket(AF_INET6, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return false }
        defer { close(socketFD) }
        var no: Int32 = 0
        var yes: Int32 = 1
        unsafe setsockopt(socketFD, IPPROTO_IPV6, IPV6_V6ONLY, &no, socklen_t(MemoryLayout<Int32>.size))
        // SO_REUSEADDR ignores connections lingering in TIME_WAIT, but still fails against a live listener.
        unsafe setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_any
        let result = unsafe withUnsafePointer(to: &address) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        return result == 0
    }

    public static func nextFree(after port: UInt16, avoiding: Set<UInt16> = []) -> UInt16 {
        var candidate = port
        for _ in 0..<200 {
            candidate = candidate >= 65_000 ? 8_000 : candidate + 1
            if !avoiding.contains(candidate), isFree(candidate) { return candidate }
        }
        return port
    }
}

enum SelfProbe: Loggable {
    static let logTag = "[SelfProbe]"
    static let answer = "CalShare is running."

    /// Asks the setup listener for a sign of life. Straight over TCP: App Transport Security
    /// would refuse it to URLSession.
    static func plain(port: UInt16, token: String, timeout: TimeInterval = 10) -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        let semaphore = DispatchSemaphore(value: 0)
        let ok = Locked(false)
        let reason = Locked("no answer within \(Int(timeout)) s")
        connection.stateUpdateHandler = { if case .failed(let error) = $0 { reason.withLock { $0 = "\(error)" }; semaphore.signal() } }
        connection.start(queue: DispatchQueue(label: "CalShare.SetupProbe"))
        connection.send(content: Data("GET / HTTP/1.1\r\nHost: localhost\r\n\(tokenHeader): \(token)\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        connection.receive(minimumIncompleteLength: 12, maximumLength: 4_096) { data, _, _, _ in
            ok.withLock { $0 = data?.starts(with: Data("HTTP/1.1 200".utf8)) == true }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        if !ok.current { log("Checking the setup service on port \(port) failed: \(reason.current)", level: .warning) }
        return ok.current
    }

    static let deliveryPath = "/.calshare/delivery-test"
    static let tokenHeader = "X-CalShare-Probe"
    /// Larger than the listing that once arrived cut off. Patterned, so a piece that arrives
    /// out of place doesn't match either.
    static let deliveryBody: Data = {
        var state: UInt32 = 0x9E37_79B9
        return Data((0..<(2 * 1024 * 1024)).map { _ in
            state ^= state << 13; state ^= state >> 17; state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
    }()
    static let deliveryResponse = HTTPResponse(status: 200, headers: HTTPHeaders([("Content-Type", "application/octet-stream"),
                                                                                  ("Cache-Control", "no-store")]),
                                               body: deliveryBody)

    /// Downloads the test body; nil when every byte arrived, otherwise what went wrong.
    static func delivery(host: String, port: UInt16, authorityDER: Data, token: String, timeout: TimeInterval = 30) -> String? {
        switch get(deliveryPath, host: host, port: port, authorityDER: authorityDER, token: token, timeout: timeout) {
        case .unusable: "the test couldn't be set up"
        case .unanswered: "it timed out"
        case .failed(let error): error.localizedDescription
        case .answered(let status, _) where status != 200: "status \(status)"
        case .answered(_, let data) where data.count != deliveryBody.count: "\(data.count.byteString) of \(deliveryBody.count.byteString) arrived"
        case .answered(_, let data): data == deliveryBody ? nil : "the bytes that arrived didn't match what was sent"
        }
    }

    private enum Outcome { case unusable, unanswered, failed(any Error), answered(status: Int, Data) }

    /// A synchronous HTTPS GET that trusts only CalShare's authority.
    private static func get(_ path: String, host: String, port: UInt16, authorityDER: Data, token: String, timeout: TimeInterval) -> Outcome {
        guard let authority = SecCertificateCreateWithData(nil, authorityDER as CFData),
              let url = URL(string: "https://\(URLPath.host(host)):\(port)\(path)") else { return .unusable }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration, delegate: Delegate(authority: authority), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: tokenHeader)
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = Locked(Outcome.unanswered)
        session.dataTask(with: request) { data, response, error in
            outcome.withLock { $0 = error.map(Outcome.failed) ?? .answered(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()) }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 1)
        return outcome.current
    }

    final class Delegate: NSObject, URLSessionDelegate, @unchecked Sendable {
        let authority: SecCertificate
        init(authority: SecCertificate) { self.authority = authority }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let trust = challenge.protectionSpace.serverTrust else { completionHandler(.cancelAuthenticationChallenge, nil); return }
            SecTrustSetAnchorCertificates(trust, [authority] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    static func run(host: String = "127.0.0.1", port: UInt16, authorityDER: Data, token: String = "", timeout: TimeInterval = 10) -> Bool {
        let reason: String
        switch get("/", host: host, port: port, authorityDER: authorityDER, token: token, timeout: timeout) {
        case .answered(status: 200, _): return true
        case .answered(let status, _): reason = "status \(status)"
        case .unusable: return false
        case .unanswered: reason = "no answer within \(Int(timeout)) s"
        case .failed(let error as NSError):
            // The reason macOS gives is under its own error: a refused, reset, or unanswered connection.
            let cause = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain) \($0.code) \($0.userInfo)" }
            reason = "\(error.domain) \(error.code), \(cause ?? error.localizedDescription)"
        }
        log("Checking \(host):\(port) failed: \(reason)", level: .warning)
        return false
    }
}

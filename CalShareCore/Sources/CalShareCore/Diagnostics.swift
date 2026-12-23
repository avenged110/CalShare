// MARK: - Diagnostics.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// What the debug logs of CalShare and CalShare Helper say about the Mac and the process, so that
// a log alone is enough to find out what went wrong on a Mac nobody can look at. Nothing here is
// logged unless debug logging is on. Passwords and setup links never are.

import AppKit
import Darwin
import Foundation

public enum Diagnostics: Loggable {
    public static let logTag = "[System]"

    /// Both logs are written alike, so they can be read side by side: times to the millisecond
    /// with the time zone, the level of each line, and lines on disk within a second, because the
    /// last ones before a crash are the ones that matter.
    public static func logger(fileName: String, isEnabled: @escaping @Sendable () -> Bool, observer: LogObserver? = nil) -> LoggerConfiguration {
        LoggerConfiguration(fileName: fileName, destination: .applicationSupport, isEnabled: isEnabled,
                            maxFileSizeBytes: 40 * 1024 * 1024, flushInterval: 1, timestampFormat: "yyyy-MM-dd'T'HH:mm:ss.SSSxxx",
                            echoToConsole: false, includesLevelInOutput: true, observer: observer)
    }

    // MARK: The Mac and the process

    /// "1.1.0 (9)"
    public static var version: String {
        func value(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "?" }
        return "\(value("CFBundleShortVersionString")) (\(value("CFBundleVersion")))"
    }

    /// Everything about this launch that could explain what comes after it.
    public static func logLaunch() {
        guard Logger.isLoggingEnabled else { return }
        let process = ProcessInfo.processInfo
        log("=== \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? process.processName) \(version), pid \(getpid()), parent \(getppid()) ===")
        log("macOS \(process.operatingSystemVersionString); \(text("hw.model")), \(architecture), \(process.processorCount) cores, "
            + "\(ByteCountFormatter.string(fromByteCount: Int64(clamping: process.physicalMemory), countStyle: .memory)) memory")
        log("Mac started \(bootTime.map { "\($0.formatted(.iso8601)), \(duration(Date().timeIntervalSince($0))) ago" } ?? "at an unknown time"); "
            + "awake for \(duration(process.systemUptime)) since; time zone \(TimeZone.current.identifier), locale \(Locale.current.identifier)")
        log("Runs from \(Bundle.main.bundlePath)\(quarantine.map { "; quarantined (\($0))" } ?? "")\(Bundle.main.bundlePath.contains("/AppTranslocation/") ? "; translocated" : "")")
        log("Signature \(CodeIdentity.own.map { String(CodeIdentity.hex($0).prefix(12)) } ?? "unreadable"), signed by \(CodeIdentity.signer ?? "nobody (ad hoc)"); "
            + "sandboxed: \(CalSharePaths.isSandboxed); data in \(CalSharePaths.standard.base.path)")
        log("Low Power Mode: \(process.isLowPowerModeEnabled); thermal state: \(name(process.thermalState))")
    }

    /// How this process is doing, for noticing a leak or a slow decline.
    public static var vitals: String {
        var usage = rusage()
        let gotUsage = unsafe getrusage(RUSAGE_SELF, &usage) == 0
        let processor = gotUsage ? Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) : 0
        return "\(footprint.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory) } ?? "?") memory, "
            + "\(openFiles) open files, \(Int(processor)) s processor time"
    }

    /// Connections count as well. The sandbox doesn't allow listing /dev/fd.
    private static var openFiles: Int {
        let size = Int32(MemoryLayout<proc_fdinfo>.stride)
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: 16_384)
        return Int(unsafe proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &entries, size * Int32(entries.count)) / size)
    }

    /// The memory macOS holds this process to account for, as Activity Monitor shows it.
    private static var footprint: Int64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = unsafe withUnsafeMutablePointer(to: &info) { pointer in
            unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                unsafe task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(clamping: info.phys_footprint) : nil
    }

    private static func text(_ name: String) -> String {
        var size = 0
        guard unsafe sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard unsafe sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "?" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        var translated: Int32 = 0, size = MemoryLayout<Int32>.size
        return unsafe sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1 ? "x86_64 (Rosetta)" : "x86_64"
        #endif
    }

    private static var bootTime: Date? {
        var time = timeval(), size = MemoryLayout<timeval>.size
        guard unsafe sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(time.tv_sec))
    }

    /// What macOS marked a downloaded copy with, if it did.
    public static var quarantine: String? {
        var bytes = [UInt8](repeating: 0, count: 512)
        let size = unsafe getxattr(Bundle.main.bundlePath, "com.apple.quarantine", &bytes, bytes.count, 0, 0)
        return size > 0 ? String(decoding: bytes.prefix(size), as: UTF8.self) : nil
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        if total < 120 { return "\(total) s" }
        if total < 7_200 { return "\(total / 60) min" }
        return total < 172_800 ? "\(total / 3_600) h \(total % 3_600 / 60) min" : "\(total / 86_400) days"
    }

    private static func name(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    // MARK: Ending

    /// Writes what's still in memory, but never waits long: whoever calls is about to end the
    /// process because something in it is stuck, which may include the log.
    public static func flushLog(within seconds: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            Logger.shutdownLoggingBlocking()
            done.signal()
        }
        _ = done.wait(timeout: .now() + seconds)
    }

    /// An exception in one of macOS's own frameworks ends the process; its reason is worth more
    /// than the crash report's addresses.
    public static func logExceptions() {
        NSSetUncaughtExceptionHandler { exception in
            Diagnostics.log("Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "no reason") at \(exception.callStackSymbols.prefix(12).joined(separator: " | "))", level: .error)
            Diagnostics.flushLog()
        }
    }

    // MARK: What happens to the Mac

    private static let observers = Locked<[Observer]>([])
    private struct Observer: @unchecked Sendable { let token: any NSObjectProtocol }
    private static let asleepSince = Locked<Date?>(nil)

    /// Logs sleep, wake, and everything else that happens to a Mac and could upset a server.
    @MainActor
    public static func logSystemEvents() {
        guard observers.current.isEmpty else { return }
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ message: @escaping @Sendable () -> String) {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in log(message()) }
            observers.withLock { $0.append(Observer(token: token)) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) {
            asleepSince.withLock { $0 = Date() }
            return "The Mac is going to sleep"
        }
        observe(workspace, NSWorkspace.didWakeNotification) {
            let since = asleepSince.withLock { since in defer { since = nil }; return since }
            return "The Mac woke up\(since.map { " after \(duration(Date().timeIntervalSince($0)))" } ?? "")"
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { "The displays went to sleep" }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { "The displays woke up" }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { "Another user's session is in front" }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { "This user's session is in front again" }
        observe(workspace, NSWorkspace.willPowerOffNotification) { "The user is logging out, restarting, or shutting down" }
        let center = NotificationCenter.default
        observe(center, .NSSystemClockDidChange) { "The clock was set" }
        observe(center, .NSSystemTimeZoneDidChange) { "The time zone is now \(TimeZone.current.identifier)" }
        observe(center, .NSProcessInfoPowerStateDidChange) { "Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)" }
        observe(center, ProcessInfo.thermalStateDidChangeNotification) { "Thermal state: \(name(ProcessInfo.processInfo.thermalState))" }
    }

    // MARK: Health

    /// Which components' states were logged last, so that only changes are.
    public struct HealthChanges: Loggable {
        public static let logTag = "[Health]"
        private var last: [String: (state: HealthState, summary: String)] = [:]
        public init() {}

        public mutating func log(_ health: [ComponentHealth]) {
            for item in health {
                let known = last[item.id]
                // A healthy card's summary counts minutes and connections; a failing one's says what's wrong.
                guard known?.state != item.state || item.state >= .warning && known?.summary != item.summary else { continue }
                last[item.id] = (item.state, item.summary)
                Self.log("\(item.title): \(known.map { "\($0.state) → " } ?? "")\(item.state): \(item.summary)\(item.detail.map { " — \($0)" } ?? "")",
                         level: item.state >= .warning ? .warning : .info)
            }
        }
    }
}

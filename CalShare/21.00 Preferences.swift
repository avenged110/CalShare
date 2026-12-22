// MARK: - Preferences.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// App-level preferences kept in UserDefaults. Server settings live in the configuration file
// of CalShare Helper instead, which can't read the app's defaults.

import Foundation

enum Preferences {
    enum Key {
        nonisolated static let loggingEnabled = "debugLoggingEnabled"
        nonisolated static let showMenuBarItem = "showMenuBarItem"
        nonisolated static let notifyAboutProblems = "notifyAboutProblems"
        nonisolated static let hidePasswords = "hidePasswords"
        nonisolated static let sidebarVisible = "sidebarVisible"
        nonisolated static let closeToMenuBar = "closeToMenuBar"
        nonisolated static let launchTo = "launchTo"
        nonisolated static let helperEnabled = "helperEnabled"
        nonisolated static let helperHasServed = "helperHasServed"
        nonisolated static let settingsToHandOver = "settingsToHandOver"
    }

    /// What any launch brings up: the dashboard as a regular app, or only the MenuBar item
    /// as an accessory app. Whether CalShare launches at login is the login item's own
    /// state (SMAppService), not a preference.
    enum LaunchTo: String {
        case dashboard, menuBar
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            Key.loggingEnabled: false,
            Key.showMenuBarItem: true,
            Key.notifyAboutProblems: true,
            Key.hidePasswords: true,
            Key.sidebarVisible: true,
            Key.closeToMenuBar: false,
            Key.launchTo: LaunchTo.dashboard.rawValue,
            Key.helperEnabled: true,
        ])
    }

    nonisolated static var loggingEnabled: Bool { UserDefaults.standard.bool(forKey: Key.loggingEnabled) }
    /// Only for carrying over: the setting is now the helper's (ServerConfiguration).
    nonisolated static var notifyAboutProblems: Bool { UserDefaults.standard.bool(forKey: Key.notifyAboutProblems) }
    /// Whether the user wants the helper to run. It's registered again at every launch, so
    /// having turned it off has to be remembered.
    nonisolated static var helperEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Key.helperEnabled) }
        set { UserDefaults.standard.set(newValue, forKey: Key.helperEnabled) }
    }
    /// Whether the helper has had data, so that having none later is noticed.
    nonisolated static var helperHasServed: Bool {
        get { UserDefaults.standard.bool(forKey: Key.helperHasServed) }
        set { if helperHasServed != newValue { UserDefaults.standard.set(newValue, forKey: Key.helperHasServed) } }
    }
    /// Whether the settings that moved to the helper still have to reach it.
    nonisolated static var settingsToHandOver: Bool {
        get { UserDefaults.standard.bool(forKey: Key.settingsToHandOver) }
        set { UserDefaults.standard.set(newValue, forKey: Key.settingsToHandOver) }
    }
    nonisolated static var closeToMenuBar: Bool { UserDefaults.standard.bool(forKey: Key.closeToMenuBar) }
    nonisolated static var launchTo: LaunchTo {
        UserDefaults.standard.string(forKey: Key.launchTo).flatMap(LaunchTo.init) ?? .dashboard
    }
}

import AppKit
import Foundation

/// Reads and updates user-owned macOS system preferences that interact with Miter:
/// - `com.apple.symbolichotkeys` screenshot shortcuts (remapped away from `Cmd+Shift+3/4/5`
///   and `Cmd+Ctrl+Shift+3/4` when using the Command preset, with backup & restore).
/// - `com.apple.WindowManager` edge-tiling flags that can fight tiled window drags.
///
/// All operations are unprivileged, work with SIP enabled, and apply immediately via
/// `/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u`.
@MainActor
enum SystemShortcuts {
    private nonisolated static let symbolicDomain = "com.apple.symbolichotkeys"
    private nonisolated static let symbolicKey = "AppleSymbolicHotKeys"
    private nonisolated static let wmDomain = "com.apple.WindowManager"

    /// Screenshot symbolic hotkey IDs and their Command-preset-safe replacements:
    /// - 28: Save picture of screen as a file        (Cmd+Shift+3 → Cmd+Opt+3)
    /// - 29: Copy picture of screen to clipboard     (Cmd+Ctrl+Shift+3 → Cmd+Ctrl+Opt+3)
    /// - 30: Save picture of selected area as a file (Cmd+Shift+4 → Cmd+Opt+4)
    /// - 31: Copy picture of selected area           (Cmd+Ctrl+Shift+4 → Cmd+Ctrl+Opt+4)
    /// - 184: Screenshot and recording options       (Cmd+Shift+5 → Cmd+Opt+5)
    private struct HotkeySpec {
        let id: String
        let ascii: Int
        let keyCode: Int
        let defaultMods: Int
        let remappedMods: Int
    }

    // Modifier bitmasks in com.apple.symbolichotkeys:
    // Cmd = 0x100000 (1048576), Opt = 0x080000 (524288), Ctrl = 0x040000 (262144), Shift = 0x020000 (131072)
    private nonisolated static let cmdShift = 0x120000          // 1179648
    private nonisolated static let cmdCtrlShift = 0x160000      // 1441792
    private nonisolated static let cmdOpt = 0x180000            // 1572864
    private nonisolated static let cmdCtrlOpt = 0x1C0000        // 1835008

    private nonisolated static let screenshotSpecs: [HotkeySpec] = [
        .init(id: "28", ascii: 51, keyCode: 20, defaultMods: cmdShift, remappedMods: cmdOpt),
        .init(id: "29", ascii: 51, keyCode: 20, defaultMods: cmdCtrlShift, remappedMods: cmdCtrlOpt),
        .init(id: "30", ascii: 52, keyCode: 21, defaultMods: cmdShift, remappedMods: cmdOpt),
        .init(id: "31", ascii: 52, keyCode: 21, defaultMods: cmdCtrlShift, remappedMods: cmdCtrlOpt),
        .init(id: "184", ascii: 53, keyCode: 23, defaultMods: cmdShift, remappedMods: cmdOpt),
    ]

    private nonisolated static let backupURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("miter/symbolichotkeys-backup.plist")
    }()

    nonisolated static var hasScreenshotBackup: Bool {
        FileManager.default.fileExists(atPath: backupURL.path)
    }

    /// True when all 5 screenshot hotkeys are already remapped to `Cmd+Opt` / `Cmd+Ctrl+Opt`.
    nonisolated static var screenshotsRemapped: Bool {
        guard let map = readSymbolicHotKeys() else { return false }
        for spec in screenshotSpecs {
            guard let entry = map[spec.id] as? [String: Any],
                  (entry["enabled"] as? Bool) == true,
                  let val = entry["value"] as? [String: Any],
                  let params = val["parameters"] as? [Any], params.count >= 3,
                  let mods = (params[2] as? NSNumber)?.intValue,
                  mods == spec.remappedMods else { return false }
        }
        return true
    }

    /// Remaps macOS screenshot shortcuts from `Cmd+Shift+3/4/5` & `Cmd+Ctrl+Shift+3/4` to
    /// `Cmd+Opt+3/4/5` & `Cmd+Ctrl+Opt+3/4`, saving a one-time backup of prior values first.
    @discardableResult
    static func remapScreenshotsForCommandPreset() -> Bool {
        var map = readSymbolicHotKeys() ?? [:]
        if !hasScreenshotBackup {
            var backup: [String: Any] = [:]
            for spec in screenshotSpecs {
                if let existing = map[spec.id] { backup[spec.id] = existing }
            }
            try? FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: backup, format: .xml, options: 0) {
                try? data.write(to: backupURL, options: .atomic)
            }
        }
        for spec in screenshotSpecs {
            map[spec.id] = [
                "enabled": true,
                "value": [
                    "type": "standard",
                    "parameters": [spec.ascii, spec.keyCode, spec.remappedMods],
                ],
            ] as [String: Any]
        }
        return writeSymbolicHotKeys(map)
    }

    /// Restores macOS screenshot shortcuts from the saved backup (or standard macOS defaults if
    /// no backup exists) and removes the backup file.
    @discardableResult
    static func restoreScreenshots() -> Bool {
        var map = readSymbolicHotKeys() ?? [:]
        let backup: [String: Any]? = (try? Data(contentsOf: backupURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        for spec in screenshotSpecs {
            if let saved = backup?[spec.id] {
                map[spec.id] = saved
            } else {
                map[spec.id] = [
                    "enabled": true,
                    "value": [
                        "type": "standard",
                        "parameters": [spec.ascii, spec.keyCode, spec.defaultMods],
                    ],
                ] as [String: Any]
            }
        }
        let ok = writeSymbolicHotKeys(map)
        if ok { try? FileManager.default.removeItem(at: backupURL) }
        return ok
    }

    private nonisolated static func readSymbolicHotKeys() -> [String: Any]? {
        CFPreferencesAppSynchronize(symbolicDomain as CFString)
        return CFPreferencesCopyAppValue(symbolicKey as CFString, symbolicDomain as CFString) as? [String: Any]
    }

    private static func writeSymbolicHotKeys(_ map: [String: Any]) -> Bool {
        CFPreferencesSetAppValue(symbolicKey as CFString, map as CFDictionary, symbolicDomain as CFString)
        guard CFPreferencesAppSynchronize(symbolicDomain as CFString) else { return false }
        activateSettings()
        return true
    }

    /// Tells WindowServer / SystemUIServer to reload `com.apple.symbolichotkeys` asynchronously off-main.
    private static func activateSettings() {
        let path = "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"
        guard FileManager.default.isExecutableFile(atPath: path) else { return }
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-u"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }

    // MARK: macOS built-in edge tiling

    private nonisolated static let edgeTilingKeys = [
        "EnableTilingByEdgeDrag",
        "EnableTopTilingByEdgeDrag",
        "EnableTilingOptionAccelerator",
    ]

    /// True if any of macOS's built-in edge/option tiling toggles are enabled (defaults to true on macOS 15+).
    nonisolated static var macOSEdgeTilingEnabled: Bool {
        CFPreferencesAppSynchronize(wmDomain as CFString)
        return edgeTilingKeys.contains { key in
            guard let v = CFPreferencesCopyAppValue(key as CFString, wmDomain as CFString) as? NSNumber else { return true }
            return v.boolValue
        }
    }

    struct StatusSnapshot: Sendable, Equatable {
        let accessibilityGranted: Bool
        let partialAccessibility: Bool
        let macOSEdgeTiling: Bool
        let screenshotsRemapped: Bool
        let hasScreenshotBackup: Bool
        let startAtLogin: Bool
    }

    /// Reads all TCC / `cfprefsd` / launch-agent status flags off `@MainActor`.
    nonisolated static func readStatusSnapshot() -> StatusSnapshot {
        let allApps = AXTrust.isTrustedForAllApps()
        let partial = !allApps && AXIsProcessTrusted()
        return StatusSnapshot(
            accessibilityGranted: allApps,
            partialAccessibility: partial,
            macOSEdgeTiling: macOSEdgeTilingEnabled,
            screenshotsRemapped: screenshotsRemapped,
            hasScreenshotBackup: hasScreenshotBackup,
            startAtLogin: Service.installed
        )
    }

    /// Turns off macOS's built-in edge/option tiling so it doesn't fight Miter's tiled drags.
    @discardableResult
    static func disableMacOSEdgeTiling() -> Bool {
        for key in edgeTilingKeys {
            CFPreferencesSetAppValue(key as CFString, kCFBooleanFalse, wmDomain as CFString)
        }
        let ok = CFPreferencesAppSynchronize(wmDomain as CFString)
        activateSettings()
        return ok
    }

    // MARK: System Settings deep links

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openDesktopDockSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

import Foundation

/// `miter service install|uninstall|start|stop|status`: a per-user launch agent
/// that starts miter at login and restarts it if it crashes (a clean quit
/// stays quit). Run from the app bundle, so the Accessibility grant belongs to
/// Miter.app rather than to whichever terminal started it.
enum Service {
    static let label = "dev.miter"
    static var plistPath: String { NSString(string: "~/Library/LaunchAgents/\(label).plist").expandingTildeInPath }
    static var logPath: String { NSString(string: "~/Library/Logs/miter.log").expandingTildeInPath }
    static var domain: String { "gui/\(getuid())" }

    /// Is the login item set up (Settings › Start Miter at login)?
    static var installed: Bool { FileManager.default.fileExists(atPath: plistPath) }

    /// The settings window's switch. Turning it off removes the login item but
    /// leaves this Miter running (no bootout, which would stop it now).
    @MainActor static func setStartAtLogin(_ on: Bool) -> Bool {
        if on { return installed || install() == 0 }
        do { if installed { try FileManager.default.removeItem(atPath: plistPath) }; return true } catch { return false }
    }

    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "install": return install()
        case "uninstall":
            _ = launchctl("bootout", "\(domain)/\(label)")
            try? FileManager.default.removeItem(atPath: plistPath)
            print("removed \(plistPath)")
            return 0
        case "start":
            if launchctl("print", "\(domain)/\(label)") != 0 {
                guard FileManager.default.fileExists(atPath: plistPath) else {
                    print("not installed; run `miter service install` first"); return 1
                }
                return launchctl("bootstrap", domain, plistPath)
            }
            return launchctl("kickstart", "\(domain)/\(label)")
        case "stop": return launchctl("bootout", "\(domain)/\(label)")
        case "status":
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["print", "\(domain)/\(label)"]
            do { try p.run() } catch { return 1 }
            p.waitUntilExit()
            return p.terminationStatus
        default:
            print("usage: miter service install|uninstall|start|stop|status")
            return 2
        }
    }

    private static func install() -> Int32 {
        guard let exe = Bundle.main.executablePath, exe.contains(".app/Contents/MacOS/") else {
            print("run this from the app bundle (build it with scripts/bundle.sh), so the "
                + "Accessibility permission belongs to Miter.app")
            return 1
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "--verbose"],      // events go to the log, for diagnosing
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        do {
            try FileManager.default.createDirectory(atPath: (plistPath as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: plistPath))
        } catch {
            print("couldn't write \(plistPath): \(error.localizedDescription)"); return 1
        }
        print("wrote \(plistPath); Miter will start at login. `miter service start` starts it now.")
        print("stop any other tiling window manager's login item first (e.g. `rift service uninstall`).")
        return 0
    }

    @discardableResult
    private static func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        if args.first == "print", args.count == 2 {          // just asking whether it's loaded
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do { try p.run() } catch { return 1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

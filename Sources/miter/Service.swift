import Foundation

/// `miter service ...`: a launch agent that starts Miter at login and restarts it after a crash.
/// Runs from Miter.app so the Accessibility grant belongs to it.
enum Service {
    static let label = "dev.miter"
    static var plistPath: String {
        ProcessInfo.processInfo.environment["MITER_LAUNCHAGENT"]   // tests: a throwaway copy
            ?? NSString(string: "~/Library/LaunchAgents/\(label).plist").expandingTildeInPath
    }
    static var logPath: String { NSString(string: "~/Library/Logs/miter.log").expandingTildeInPath }
    static var domain: String { "gui/\(getuid())" }

    /// Resolves symlinks with POSIX `realpath` (consistent with `realExecutablePath()` under `/private/tmp`, `/private/var`).
    private static func canonicalPath(_ p: String) -> String {
        if let real = realpath(p, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        return (p as NSString).resolvingSymlinksInPath
    }

    /// A login item that starts another copy of Miter (an older install, a dev build) is
    /// pointed at this one. Skipped for test instances (--config / --test / --exec-host).
    static func repairIfStale(_ args: [String]) {
        guard installed, !args.contains("--config"), !args.contains("--test"), !args.contains("--exec-host"),
              let exe = realExecutablePath(), exe.contains(".app/Contents/MacOS/"),
              let data = FileManager.default.contents(atPath: plistPath),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var argv = plist["ProgramArguments"] as? [String], let first = argv.first,
              canonicalPath(first) != exe else { return }
        argv[0] = exe
        plist["ProgramArguments"] = argv
        guard let out = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
              (try? out.write(to: URL(fileURLWithPath: plistPath), options: .atomic)) != nil else { return }
        print("login item now starts \(exe) (was \(first))")
    }

    /// The program the login item starts (symlinks resolved), or nil without one.
    static func loginItemTarget() -> String? {
        guard let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let first = (plist["ProgramArguments"] as? [String])?.first else { return nil }
        return canonicalPath(first)
    }

    /// Is the login item set up (Settings › Start Miter at login)?
    static var installed: Bool { FileManager.default.fileExists(atPath: plistPath) }

    /// The Settings switch. Turning it off removes the login item but keeps this Miter running.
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
            guard FileManager.default.fileExists(atPath: plistPath) else {
                print("not installed; run `miter service install` first"); return 1
            }
            if launchctl("print", "\(domain)/\(label)") == 0 {
                // Reload from disk so an updated plist after `service install` or `repairIfStale` takes effect.
                // launchctl print unloads before the old PID exits restoreAndExit (and releases miter.lock).
                let oldPID = currentJobPID()
                _ = launchctl("bootout", "\(domain)/\(label)")
                for _ in 0..<100 {   // up to 5 s: require BOTH job unload and old PID exit before bootstrap
                    let unloaded = launchctl("print", "\(domain)/\(label)") != 0
                    let exited = oldPID.map { kill($0, 0) != 0 } ?? true
                    if unloaded && exited { break }
                    usleep(50_000)
                }
            } else if CtlSocket.otherRunning() {
                print("another Miter instance is already running (`miter ctl quit` stops it first)")
                return 1
            }
            return launchctl("bootstrap", domain, plistPath)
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
        guard let exe = realExecutablePath(), exe.contains(".app/Contents/MacOS/") else {
            print("run this from the app bundle (build it with scripts/bundle.sh), so the "
                + "Accessibility permission belongs to Miter.app")
            return 1
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe],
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
            try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        } catch {
            print("couldn't write \(plistPath): \(error.localizedDescription)"); return 1
        }
        print("wrote \(plistPath); Miter will start at login. `miter service start` starts it now.")
        print("stop any other tiling window manager's login item first.")
        return 0
    }

    private static func currentJobPID() -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "\(domain)/\(label)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.contains("pid = ") {
            return Int32(line.split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? "")
        }
        return nil
    }

    @discardableResult
    private static func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        if args.first == "print", args.count == 2 {          // is it loaded?
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do { try p.run() } catch { return 1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}

/// This process's executable with links resolved (Homebrew runs `miter` through a link
/// in its bin directory; the login item must point inside Miter.app).
func realExecutablePath() -> String? {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0, let real = realpath(buf, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}

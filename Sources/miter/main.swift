import AppKit
import ConfigText
@preconcurrency import ApplicationServices

// miter              run the daemon with ~/.config/miter/config.toml
//                    (TOML; without one, built-in keys with Cmd as Super)
// miter --mod alt    Super key for the built-in keys when there's no config (default cmd)
// miter --verbose    log every command and window event
// miter ctl <cmd>    send a command to the running daemon, e.g.
//                    `miter ctl focus left`, `miter ctl dump`, `miter ctl quit`
// miter service install|uninstall|start|stop|status   login item (from Miter.app)

// --log <file>: append output there (an app started with `open` has nowhere to print).
if let i = CommandLine.arguments.firstIndex(of: "--log"), i + 1 < CommandLine.arguments.count {
    let path = NSString(string: CommandLine.arguments[i + 1]).expandingTildeInPath
    freopen(path, "a", stdout); freopen(path, "a", stderr)
}
// Under launchd: cap the log at ~20 MB (previous kept as miter.old.log).
if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == Service.label,
   let size = (try? FileManager.default.attributesOfItem(atPath: Service.logPath))?[.size] as? Int, size > 20_000_000 {
    let old = Service.logPath.replacingOccurrences(of: ".log", with: ".old.log")
    try? FileManager.default.removeItem(atPath: old)
    try? FileManager.default.copyItem(atPath: Service.logPath, toPath: old)
    ftruncate(STDOUT_FILENO, 0)
}
setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered
signal(SIGPIPE, SIG_IGN)          // a ctl client that hangs up early mustn't kill Miter
var signalSources: [DispatchSourceSignal] = []
let args = Array(CommandLine.arguments.dropFirst())

if args.first == "service" { exit(Service.run(Array(args.dropFirst()))) }

if args.first == "ctl" {
    let text = args.dropFirst().joined(separator: " ")
    guard Command(text) != nil else {
        FileHandle.standardError.write("unknown command: \(text)\n".data(using: .utf8)!)
        exit(2)
    }
    guard let reply = CtlSocket.send(text) else {
        FileHandle.standardError.write("Miter isn't running\n".data(using: .utf8)!)
        exit(1)
    }
    guard !reply.isEmpty else {
        FileHandle.standardError.write("\(CtlSocket.silence)\n".data(using: .utf8)!)
        exit(1)
    }
    if reply != "\n" { print(reply, terminator: "") }
    exit(reply.hasPrefix("refused") ? 1 : 0)
}

if args.first == "doctor" {
    if let reply = CtlSocket.send("doctor") {
        if reply.isEmpty {
            print("!!  \(CtlSocket.silence): `miter service stop && miter service start`, or quit it from the menu bar and reopen it")
            exit(1)
        }
        print(reply, terminator: "")
        exit(reply.contains("!!  ") ? 1 : 0)
    }
    print("!!  Miter isn't running: open Miter.app, or `miter service start`")
    switch Service.loginItemTarget() {
    case nil: print("!!  no login item: run `miter service install` to start Miter at login")
    case let t?: print(FileManager.default.isExecutableFile(atPath: t) ? "ok  login item starts \(t)" : "!!  login item starts \(t), which is missing: run `miter service install`")
    }
    exit(1)
}

var fallbackMod: CGEventFlags = .maskCommand
if let i = args.firstIndex(of: "--mod"), i + 1 < args.count {
    switch args[i + 1] {
    case "alt", "option": fallbackMod = .maskAlternate
    case "ctrl": fallbackMod = .maskControl
    default: fallbackMod = .maskCommand
    }
}

// `ctl exec` runs only programs passed with --allow-exec <path> (config exec bindings are unaffected).
var allowedExec = Set<String>()
for (i, a) in args.enumerated() where a == "--allow-exec" && i + 1 < args.count { allowedExec.insert(args[i + 1]) }

// --config <file>: another config (tests use one with rules for their windows).
let configPath = args.firstIndex(of: "--config").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let config = Config.load(path: configPath ?? Config.defaultPath, fallbackMod: fallbackMod)
print(config.path.map { "config: \($0)" } ?? "no usable config at \(Config.defaultPath); using the built-in keys")
print("  \(config.bindings.count) key bindings, gaps \(Int(config.innerGap)) inner / \(Int(config.outerGap)) outer, "
    + "\(config.floatRuleCount) floating rules, focus follows mouse \(config.focusFollowsMouse ? "on" : "off")")
if !config.unsupported.isEmpty {
    print("  not yet supported (left unbound, keys pass through to apps):")
    for u in config.unsupported { print("    \(u)") }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

/// A Quit request (Homebrew upgrading, logout, `osascript … quit`) brings parked windows back first.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { if manager != nil { manager.restoreAndExit() } }
        return .terminateNow
    }
}
let appDelegate = AppDelegate()
app.delegate = appDelegate
var hotkeys: Hotkeys?
var statusBar: StatusBar?

for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { if manager == nil { exit(0) } else { manager.restoreAndExit() } }
    src.resume()
    signalSources.append(src)
}

// Test-only commands (snapshots, fake sleep) need --test; the login item never passes it.
let testMode = args.contains("--test")
// Tests: start as if at the lock screen (--start-dark: with the on-screen list empty as well).
if testMode, args.contains("--start-locked") || args.contains("--start-dark") {
    WindowManager.simulatedLocked = true
    WindowManager.simulatedDark = args.contains("--start-dark")
}

// One Miter at a time: two would fight over every window.
if CtlSocket.otherRunning() {
    print("Miter is already running (`miter ctl quit` stops it)")
    exit(0)
}
// Only when starting as the window manager (no command, and the only one running):
// `miter doctor` or a second instance mustn't change the login item.
if args.first?.hasPrefix("-") ?? true { Service.repairIfStale(args) }

CtlSocket.listen { text in
    guard let cmd = Command(text) else { return "refused '\(text)': unknown command" }
    if case .quit = cmd {
        // Answered first: the reply goes out when this returns, and quitting never does.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if manager == nil { exit(0) } else { manager.restoreAndExit() }
        }
        return manager == nil ? "quit" : "quit: bringing parked windows back first"
    }
    if !testMode {
        switch cmd {
        case .snapshotSettings, .simulateScreen, .simulateLock:
            let msg = "refused '\(text)': test-only (start with --test)"
            print(msg); return msg
        default: break
        }
    }
    if manager == nil {                         // waiting for permission, or an exec host
        if case .doctor = cmd {
            var lines = WindowManager.doctorBasics(config: config)
            if execHost { lines.insert("!!  this Miter is a test exec host: it manages no windows", at: 1) }
            return lines.joined(separator: "\n")
        }
        if execHost, case .exec(let argv) = cmd, allowedExec.contains(argv[0]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
            try? p.run()
            return "exec \(argv[0])"
        }
        return !execHost ? "Miter is waiting for Accessibility permission" : ""
    }
    if case .exec(let argv) = cmd, !allowedExec.contains(argv[0]) {
        let msg = "refused 'ctl exec \(argv[0])': not allowed (start with --allow-exec <path>)"
        print(msg); return msg
    }
    return manager.run(cmd)
}

@MainActor func startManaging() {
manager = WindowManager(config: config, verbose: args.contains("--verbose"))
let bar = statusBar ?? StatusBar()
statusBar = bar
bar.setTiling(true)
manager.onTilingChanged = { bar.setTiling($0) }
bar.persistent = config.menuBarPersistent
manager.onWorkspacesChanged = { bar.show(active: $0, occupied: $1) }
let keys = Hotkeys(bindings: config.bindings)
hotkeys = keys
manager.onConfigReload = { keys.update($0.bindings); bar.persistent = $0.menuBarPersistent; SettingsWindow.shared.refresh($0) }
manager.onOpenSettings = { SettingsWindow.shared.show(config: manager.config) }
manager.onCloseSettings = { SettingsWindow.shared.close() }
manager.onKey = { args in
    // ctl key set <Meta+Shift+K> <action> [arg] | ctl key delete <combo>: the shortcut editor's save and delete.
    let m = SettingsWindow.shared.model
    m.refresh(manager.config)
    guard args.count > 1, let combo = KeyCombo.normalize(args[1]) else { return }
    let existing = manager.config.rawKeys.first { KeyCombo.same($0.combo, combo) }?.combo
    if args[0] == "delete" { if let existing { m.deleteKey(existing) }; return }
    guard args[0] == "set", args.count > 2, let action = KeyAction.named(args[2]) else { return }
    var v = KeyActionValue()
    v.name = action.name
    let arg = args.count > 3 ? args[3...].joined(separator: " ") : ""
    switch action.arg {
    case .direction: v.direction = arg
    case .workspace, .moveToWorkspace: v.workspace = (Int(arg) ?? 1) - 1
    case .skipEmpty: v.skipEmpty = arg == "true"
    case .axis: v.axis = arg
    case .amount: v.amount = Double(arg) ?? 50
    case .command: v.command = arg
    case .app: v.app = arg
    case .none: break
    }
    m.saveKey(original: existing, combo: combo, value: v.toml)
}
manager.onRule = { args in
    // ctl rule add key=value ... | ctl rule delete <n>: the rules editor's save and delete.
    let m = SettingsWindow.shared.model
    m.refresh(manager.config)
    if args.first == "delete", args.count > 1, let n = Int(args[1]) { m.deleteRule(n - 1); return }
    guard args.first == "add" else { return }
    var t: [String: TOMLValue] = [:]
    for kv in args.dropFirst() {
        let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
        guard p.count == 2 else { continue }
        switch TOMLEdit.Value(parsing: p[1]) {
        case .bool(let b): t[p[0]] = .bool(b)
        case .number(let n): t[p[0]] = .number(n)
        default: t[p[0]] = .string(p[1])
        }
    }
    m.saveRule(RuleDraft(index: nil, t))
}
manager.onSnapshotSettings = { pane, path in
    if pane.hasPrefix("key-editor") { SettingsWindow.shared.snapshot(pane: .keys, to: path, config: manager.config, editKey: Int(pane.dropFirst(10)) ?? 0) }
    else if pane == "rule-editor" { SettingsWindow.shared.snapshot(pane: .rules, to: path, config: manager.config, editRule: 0) }
    else if let p = SettingsPane(rawValue: pane) { SettingsWindow.shared.snapshot(pane: p, to: path, config: manager.config) }
}
manager.start()

guard keys.start() else {
    print("could not create the keyboard event tap (Accessibility permission?)")
    exit(1)
}
print("Miter running — emergency quit: Cmd+Alt+Ctrl+Shift+Escape, or `miter ctl quit`")
}

// --exec-host: manage nothing; only run allowed `ctl exec` programs.
let execHost = args.contains("--exec-host")
if execHost {
    print("Miter exec host (managing nothing); allowed: \(allowedExec.sorted())")
} else if AXIsProcessTrusted() {
    startManaging()
} else {
    statusBar = StatusBar()                      // the glyph, saying why nothing's tiling
    // Poll for permission without blocking main (exiting would make launchd restart us in a loop).
    print("Miter needs Accessibility permission (System Settings → Privacy & Security → "
        + "Accessibility). Waiting for it… (Listed and on already? That grant is an older build's: "
        + "`tccutil reset Accessibility \(Bundle.main.bundleIdentifier ?? "dev.miter")`, then restart Miter.)")
    let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(prompt)
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
        guard AXIsProcessTrusted() else { return }
        timer.invalidate()
        print("permission granted")
        MainActor.assumeIsolated { startManaging() }
    }
}
app.run()

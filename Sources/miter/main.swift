import AppKit
import ConfigText
@preconcurrency import ApplicationServices

// miter              run the daemon with ~/.config/miter/config.toml
//                    (TOML; without one, built-in Option-based keys)
// miter --mod alt    modifier for built-in keys when there's no config (default alt)
// miter --verbose    log every command and window event
// miter ctl <cmd>    send a command to the running daemon, e.g.
//                    `miter ctl focus left`, `miter ctl dump`, `miter ctl quit`
// miter service install|uninstall|start|stop|status   login item (from Miter.app)

let args = Array(CommandLine.arguments.dropFirst())
let isSubcommand = ["ctl", "service", "doctor", "-h", "--help", "help"].contains(args.first ?? "")

// --log <file>: append daemon output there (never hijack stdout/stderr for `ctl`/`service`/`doctor`).
if !isSubcommand, let i = args.firstIndex(of: "--log"), i + 1 < args.count {
    let path = NSString(string: args[i + 1]).expandingTildeInPath
    freopen(path, "a", stdout); freopen(path, "a", stderr)
}
func rotateLaunchdLogIfNeeded() {
    guard ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == Service.label,
          let size = (try? FileManager.default.attributesOfItem(atPath: Service.logPath))?[.size] as? Int,
          size > 20_000_000 else { return }
    let old = Service.logPath.replacingOccurrences(of: ".log", with: ".old.log")
    try? FileManager.default.removeItem(atPath: old)
    try? FileManager.default.copyItem(atPath: Service.logPath, toPath: old)
    ftruncate(STDOUT_FILENO, 0)
}
if !isSubcommand { rotateLaunchdLogIfNeeded() }
setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered
signal(SIGPIPE, SIG_IGN)          // a ctl client that hangs up early mustn't kill Miter
var signalSources: [DispatchSourceSignal] = []

if args.first == "-h" || args.first == "--help" || args.first == "help" {
    print("usage: miter [--verbose] [--config <file>] [--mod cmd|alt|ctrl] [--log <file>]")
    print("       miter ctl <command> [args...]")
    print("       miter service install|uninstall|start|stop|status")
    print("       miter doctor")
    exit(0)
}

if args.first == "service" { exit(Service.run(Array(args.dropFirst()))) }

if args.first == "ctl" {
    let ctlArgs = Array(args.dropFirst())
    let wire = ctlArgs.contains(where: { $0.contains(" ") || $0.contains("\t") })
        ? ctlArgs.joined(separator: "\0")
        : ctlArgs.joined(separator: " ")
    let display = ctlArgs.joined(separator: " ")
    guard Command(wire) != nil else {
        FileHandle.standardError.write("unknown command: \(display)\n".data(using: .utf8)!)
        exit(2)
    }
    guard let reply = CtlSocket.send(wire) else {
        FileHandle.standardError.write("Miter isn't running\n".data(using: .utf8)!)
        exit(1)
    }
    guard !reply.isEmpty else {
        FileHandle.standardError.write("\(CtlSocket.silence)\n".data(using: .utf8)!)
        exit(1)
    }
    if reply != "\n" { print(reply, terminator: "") }
    exit((reply.hasPrefix("refused") || reply.hasPrefix("error:")) ? 1 : 0)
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
    let offlineCfg = Config.load(path: Config.defaultPath, fallbackMod: .maskAlternate, createIfMissing: false)
    for line in WindowManager.doctorBasics(config: offlineCfg).dropFirst() { print(line) }
    exit(1)
}

if let first = args.first, !first.hasPrefix("-") {
    FileHandle.standardError.write("unknown subcommand: \(first) (run `miter --help` for usage)\n".data(using: .utf8)!)
    exit(2)
}

var fallbackMod: CGEventFlags = .maskAlternate
if let i = args.firstIndex(of: "--mod"), i + 1 < args.count {
    switch args[i + 1] {
    case "cmd", "meta", "command": fallbackMod = .maskCommand
    case "ctrl", "control": fallbackMod = .maskControl
    default: fallbackMod = .maskAlternate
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

/// Minimal standard main menu so Settings text fields get ⌘C/⌘V/⌘X/⌘A/⌘Z and `⌘,`/`⌘W` work via AppKit.
@MainActor
private final class MainMenuTarget: NSObject {
    @objc func openSettings(_ sender: Any?) {
        if let m = manager { m.run(.openSettings) }
        else {
            SettingsWindow.shared.model.fallbackMod = fallbackMod
            SettingsWindow.shared.show(config: Config.load(path: configPath ?? Config.defaultPath, fallbackMod: fallbackMod), pane: .general)
        }
    }
    @objc func openAbout(_ sender: Any?) {
        SettingsWindow.shared.model.fallbackMod = fallbackMod
        SettingsWindow.shared.show(config: manager?.config ?? Config.load(path: configPath ?? Config.defaultPath, fallbackMod: fallbackMod), pane: .about)
    }
}
private let mainMenuTarget = MainMenuTarget()

@MainActor private func installMainMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    main.addItem(appItem)
    let appMenu = NSMenu(title: "Miter")
    appItem.submenu = appMenu

    let about = NSMenuItem(title: "About Miter", action: #selector(MainMenuTarget.openAbout(_:)), keyEquivalent: "")
    about.target = mainMenuTarget
    appMenu.addItem(about)
    let settings = NSMenuItem(title: "Settings…", action: #selector(MainMenuTarget.openSettings(_:)), keyEquivalent: ",")
    settings.keyEquivalentModifierMask = [.command]
    settings.target = mainMenuTarget
    appMenu.addItem(settings)
    appMenu.addItem(.separator())
    let hide = NSMenuItem(title: "Hide Miter", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    hide.keyEquivalentModifierMask = [.command]
    hide.target = NSApp
    appMenu.addItem(hide)
    // No ⌘Q key equivalent: Quit stays menu-only and restores parked windows via AppDelegate.
    let quit = NSMenuItem(title: "Quit Miter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    quit.target = NSApp
    appMenu.addItem(quit)

    let editItem = NSMenuItem()
    main.addItem(editItem)
    let editMenu = NSMenu(title: "Edit")
    editItem.submenu = editMenu
    let editSpecs: [(String, Selector, String, NSEvent.ModifierFlags)] = [
        ("Undo", Selector(("undo:")), "z", [.command]),
        ("Redo", Selector(("redo:")), "z", [.command, .shift]),
        ("Cut", #selector(NSText.cut(_:)), "x", [.command]),
        ("Copy", #selector(NSText.copy(_:)), "c", [.command]),
        ("Paste", #selector(NSText.paste(_:)), "v", [.command]),
        ("Select All", #selector(NSText.selectAll(_:)), "a", [.command]),
    ]
    for (i, (title, sel, key, mask)) in editSpecs.enumerated() {
        if i == 2 { editMenu.addItem(.separator()) }
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        item.keyEquivalentModifierMask = mask
        item.target = nil
        editMenu.addItem(item)
    }

    let winItem = NSMenuItem()
    main.addItem(winItem)
    let winMenu = NSMenu(title: "Window")
    winItem.submenu = winMenu
    let closeItem = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    closeItem.keyEquivalentModifierMask = [.command]
    closeItem.target = nil
    winMenu.addItem(closeItem)
    let minItem = NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    minItem.keyEquivalentModifierMask = [.command]
    minItem.target = nil
    winMenu.addItem(minItem)
    app.mainMenu = main
}

installMainMenu()
// `.accessory` apps with no visible `NSWindow`s get throttled into App Nap (10-22 ms runloop/IPC
// wakeup stalls). Keep App Nap and timer coalescing off while allowing normal idle system sleep.
let wmActivity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
    reason: "Latency-sensitive tiling window manager"
)
_ = wmActivity
// Join the shared XNU os_workgroup interval on main so short bursts promote directly to P-cores.
Workgroup.shared.joinMainThread()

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

// One Miter at a time: flock closes the startup TOCTOU race between two launching instances.
// Exit non-zero on contention: launchd KeepAlive.SuccessfulExit=false retries on its 10 s throttle
// once the holder finishes exiting, instead of staying permanently dead after an exit-0.
if !CtlSocket.acquireInstanceLock() || CtlSocket.otherRunning() {
    print("Miter is already running (`miter ctl quit` stops it)")
    exit(1)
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
        case .snapshotSettings, .simulateScreen, .simulateLock, .simulateDisplay, .simulateHang, .simulateFault:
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
    return manager.run(cmd, from: "ctl")
}

@MainActor func startManaging() {
// Reload fresh config so any edits made in Settings while waiting for Accessibility permission apply immediately.
let liveConfig = Config.load(path: configPath ?? Config.defaultPath, fallbackMod: fallbackMod)
SettingsWindow.shared.model.fallbackMod = fallbackMod
manager = WindowManager(config: liveConfig, verbose: args.contains("--verbose"), fallbackMod: fallbackMod)
let bar = statusBar ?? StatusBar()
bar.preManagerConfigPath = configPath
bar.preManagerFallbackMod = fallbackMod
statusBar = bar
bar.setTiling(true)
manager.onTilingChanged = { bar.setTiling($0) }
manager.onBarChanged = { bar.show($0) }
let keys = Hotkeys(bindings: liveConfig.bindings)
hotkeys = keys
manager.onCheckMouseTap = { keys.isMouseTapActive }
WindowEventMonitor.shared.onSecureInputChanged = { [weak bar] on in
    MainActor.assumeIsolated {
        keys.clearModifierFlags()
        bar?.setSecureInputIndicator(on)
    }
}
manager.onConfigReload = {
    keys.update($0.bindings)
    keys.setFocusFollowsMouse($0.focusFollowsMouse)
    SettingsWindow.shared.refresh($0)
}
manager.onFocusFollowsMouseChanged = { keys.setFocusFollowsMouse($0) }
manager.onOpenSettings = { SettingsWindow.shared.show(config: manager.config) }
manager.onCloseSettings = { SettingsWindow.shared.close() }
manager.onKey = { args in
    // ctl key set <Meta+Shift+K> <action> [arg] | ctl key delete <combo> | ctl key preset <option|ctrl_option|command> [remap|restore|keep]
    let m = SettingsWindow.shared.model
    m.refresh(manager.config)
    if args.first == "preset" {
        guard args.count > 1, let preset = KeyPreset(rawValue: args[1]) else {
            return "error: unknown key preset '\(args.dropFirst().joined(separator: " "))' (expected option, ctrl_option, or command)"
        }
        let mode = args.count > 2 ? args[2].lowercased() : "keep"
        let adjust = (preset == .command && mode == "remap") || (preset != .command && mode == "restore")
        m.applyKeyPreset(preset, adjustSystemShortcuts: adjust)
        return m.error.map { "error: \($0)" } ?? "key preset \(preset.rawValue)"
    }
    guard args.count > 1, let combo = KeyCombo.normalize(args[1]) else {
        return "error: invalid shortcut '\(args.dropFirst().first ?? "")'"
    }
    let existing = manager.config.rawKeys.first { KeyCombo.same($0.combo, combo) }?.combo
    if args[0] == "delete" {
        guard let existing else { return "error: shortcut '\(combo)' not found" }
        return m.deleteKey(existing) ? "key delete \(combo)" : "error: couldn't write \(manager.config.file)"
    }
    guard args[0] == "set", args.count > 2, let action = KeyAction.named(args[2]) else {
        return "error: invalid key command '\(args.joined(separator: " "))'"
    }
    var v = KeyActionValue()
    v.name = action.name
    let arg = args.count > 3 ? args[3...].joined(separator: " ") : ""
    switch action.arg {
    case .direction: v.direction = arg
    case .workspace, .moveToWorkspace: v.workspace = (Int(arg) ?? 1) - 1
    case .skipEmpty: v.skipEmpty = arg == "true"
    case .axis: v.axis = arg
    case .amount: v.amount = Double(arg) ?? 50
    case .command:
        guard !KeyActionValue.shellSplit(arg).isEmpty else { return "error: exec command cannot be empty" }
        v.command = arg
    case .app:
        guard !arg.trimmingCharacters(in: .whitespaces).isEmpty else { return "error: app cannot be empty" }
        v.app = arg
    case .none: break
    }
    return m.saveKey(original: existing, combo: combo, value: v.toml)
        ? "key set \(combo) \(action.name)"
        : "error: couldn't write \(manager.config.file)"
}
manager.onRule = { args in
    // ctl rule add key=value ... | ctl rule delete <n>: the rules editor's save and delete.
    let m = SettingsWindow.shared.model
    m.refresh(manager.config)
    if args.first == "delete" {
        guard args.count > 1, let n = Int(args[1]) else { return "error: invalid rule index" }
        return m.deleteRule(n - 1) ? "rule delete \(n)" : "error: rule \(n) not found"
    }
    guard args.first == "add", args.count > 1 else { return "error: usage: ctl rule add key=value ... | delete <n>" }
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
    return m.saveRule(RuleDraft(index: nil, t, names: manager.config.workspaceNames))
        ? "rule add"
        : "error: couldn't write \(manager.config.file)"
}
manager.onSnapshotSettings = { pane, path in
    if pane.hasPrefix("key-editor") { SettingsWindow.shared.snapshot(pane: .keys, to: path, config: manager.config, editKey: Int(pane.dropFirst(10)) ?? 0) }
    else if pane == "rule-editor" { SettingsWindow.shared.snapshot(pane: .rules, to: path, config: manager.config, editRule: 0) }
    else if let p = SettingsPane(rawValue: pane) { SettingsWindow.shared.snapshot(pane: p, to: path, config: manager.config) }
}
manager.start()
SettingsWindow.shared.refresh(manager.config)

guard keys.start() else {
    print("could not create the keyboard event tap (Accessibility permission?)")
    manager.restoreAndExit(exitCode: 1)
}
if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == Service.label {
    Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in rotateLaunchdLogIfNeeded() }
}
print("Miter running — emergency quit: Cmd+Alt+Ctrl+Shift+Escape, or `miter ctl quit`")
if (config.createdOnFirstRun || liveConfig.createdOnFirstRun) && !testMode && configPath == nil {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        SettingsWindow.shared.show(config: manager.config, pane: .general)
    }
}
}

// --exec-host: manage nothing; only run allowed `ctl exec` programs.
let execHost = args.contains("--exec-host")
if execHost {
    print("Miter exec host (managing nothing); allowed: \(allowedExec.sorted())")
} else if AXTrust.isTrustedForAllApps() {
    startManaging()
} else {
    let bar = StatusBar()                        // the glyph, saying why nothing's tiling
    bar.preManagerConfigPath = configPath
    bar.preManagerFallbackMod = fallbackMod
    statusBar = bar
    // Poll for permission without blocking main (exiting would make launchd restart us in a loop).
    if AXIsProcessTrusted() {
        print("Miter has partial Accessibility permission (macOS 27.3+ per-app grant). "
            + "Allow all applications in System Settings → Privacy & Security → Accessibility → Miter.")
    } else {
        print("Miter needs Accessibility permission (System Settings → Privacy & Security → "
            + "Accessibility). Waiting for it… (Listed and on already? That grant is an older build's: "
            + "`tccutil reset Accessibility \(Bundle.main.bundleIdentifier ?? "dev.miter")`, then restart Miter.)")
    }
    _ = AXTrust.isTrustedForAllApps(prompt: true)
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
        guard AXTrust.isTrustedForAllApps() else { return }
        timer.invalidate()
        print("permission granted")
        MainActor.assumeIsolated { startManaging() }
    }
}
app.run()

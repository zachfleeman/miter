import AppKit
import ConfigText
@preconcurrency import ApplicationServices

// miter              run the daemon with ~/.config/miter/config.toml
//                    (rift's config format; without one, Omarchy's keys with Cmd as Super)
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
// Started by launchd, logging to Service.logPath: keep the log under ~20 MB
// (the previous one is kept as miter.old.log).
if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "dev.miter",
   let size = (try? FileManager.default.attributesOfItem(atPath: Service.logPath))?[.size] as? Int, size > 20_000_000 {
    let old = Service.logPath.replacingOccurrences(of: ".log", with: ".old.log")
    try? FileManager.default.removeItem(atPath: old)
    try? FileManager.default.copyItem(atPath: Service.logPath, toPath: old)
    ftruncate(STDOUT_FILENO, 0)
}
setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered, so a log file shows lines as they happen
var signalSources: [DispatchSourceSignal] = []
let commandNotification = Notification.Name("dev.miter.command")
let args = Array(CommandLine.arguments.dropFirst())

if args.first == "service" { exit(Service.run(Array(args.dropFirst()))) }

if args.first == "ctl" {
    let text = args.dropFirst().joined(separator: " ")
    guard Command(text) != nil else {
        FileHandle.standardError.write("unknown command: \(text)\n".data(using: .utf8)!)
        exit(2)
    }
    DistributedNotificationCenter.default().postNotificationName(
        commandNotification, object: text, userInfo: nil, deliverImmediately: true)
    exit(0)
}

var fallbackMod: CGEventFlags = .maskCommand
if let i = args.firstIndex(of: "--mod"), i + 1 < args.count {
    switch args[i + 1] {
    case "alt", "option": fallbackMod = .maskAlternate
    case "ctrl": fallbackMod = .maskControl
    default: fallbackMod = .maskCommand
    }
}

// `miter ctl exec` would let any local program run something with miter's
// Accessibility permission, so it's refused unless started with
// --allow-exec <path> for that program (the test harness allows wmtool).
// exec bindings in the config aren't affected.
var allowedExec = Set<String>()
for (i, a) in args.enumerated() where a == "--allow-exec" && i + 1 < args.count { allowedExec.insert(args[i + 1]) }

// --config <file>: another config (tests use one with rules for their windows).
let configPath = args.firstIndex(of: "--config").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let config = Config.load(path: configPath ?? Config.defaultPath, fallbackMod: fallbackMod)
print(config.path.map { "config: \($0)" } ?? "no usable config at \(Config.defaultPath); using Omarchy keys")
print("  \(config.bindings.count) key bindings, gaps \(Int(config.innerGap)) inner / \(Int(config.outerGap)) outer, "
    + "\(config.floatRuleCount) floating rules, focus follows mouse \(config.focusFollowsMouse ? "on" : "off")")
if !config.unsupported.isEmpty {
    print("  not yet supported (left unbound, keys pass through to apps):")
    for u in config.unsupported { print("    \(u)") }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var hotkeys: Hotkeys?
var statusBar: StatusBar?

for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { if manager == nil { exit(0) } else { manager.restoreAndExit() } }
    src.resume()
    signalSources.append(src)
}

DistributedNotificationCenter.default().addObserver(
    forName: commandNotification, object: nil, queue: .main
) { note in
    // Delivered on the main queue.
    guard let text = note.object as? String else { return }
    MainActor.assumeIsolated {
        guard let cmd = Command(text) else { return }
        if manager == nil {                         // waiting for permission, or an exec host
            if case .quit = cmd { exit(0) }
            if execHost, case .exec(let argv) = cmd, allowedExec.contains(argv[0]) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: argv[0])
                p.arguments = Array(argv.dropFirst())
                try? p.run()
            }
            return
        }
        if case .exec(let argv) = cmd, !allowedExec.contains(argv[0]) {
            print("refused 'ctl exec \(argv[0])': not allowed (start with --allow-exec <path>)")
            return
        }
        manager.run(cmd)
    }
}

@MainActor func startManaging() {
manager = WindowManager(config: config, verbose: args.contains("--verbose"))
let bar = StatusBar()
statusBar = bar
manager.onWorkspacesChanged = { bar.show(active: $0, occupied: $1) }
let keys = Hotkeys(bindings: config.bindings)
hotkeys = keys
manager.onConfigReload = { keys.update($0.bindings); SettingsWindow.shared.refresh($0) }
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

// --exec-host: manage nothing, only run allowed `ctl exec` programs with
// Miter's Accessibility permission (experiments where window management
// would interfere).
let execHost = args.contains("--exec-host")
if execHost {
    print("Miter exec host (managing nothing); allowed: \(allowedExec.sorted())")
} else if AXIsProcessTrusted() {
    startManaging()
} else {
    // Ask once, then keep checking without blocking the main thread, so quit
    // and signals still work (exiting would make a launch agent restart us in
    // a loop).
    print("Miter needs Accessibility permission (System Settings → Privacy & Security → "
        + "Accessibility). Waiting for it…")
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

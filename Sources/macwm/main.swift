import AppKit
@preconcurrency import ApplicationServices

// macwm              run the daemon with ~/.config/macwm/config.toml
//                    (rift's config format; without one, Omarchy's keys with Cmd as Super)
// macwm --mod alt    Super key for the built-in keys when there's no config (default cmd)
// macwm --verbose    log every command and window event
// macwm ctl <cmd>    send a command to the running daemon, e.g.
//                    `macwm ctl focus left`, `macwm ctl dump`, `macwm ctl quit`
// macwm service install|uninstall|start|stop|status   login item (from macwm.app)

setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered, so a log file shows lines as they happen
var signalSources: [DispatchSourceSignal] = []
let commandNotification = Notification.Name("dev.macwm.command")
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

// Without Accessibility permission, ask for it and wait (exiting would make a
// launch agent restart us in a loop).
if !AXIsProcessTrusted() {
    print("macwm needs Accessibility permission (System Settings → Privacy & Security → "
        + "Accessibility). Waiting for it…")
    let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(prompt)
    while !AXIsProcessTrusted() { sleep(1) }
    print("permission granted")
}

var fallbackMod: CGEventFlags = .maskCommand
if let i = args.firstIndex(of: "--mod"), i + 1 < args.count {
    switch args[i + 1] {
    case "alt", "option": fallbackMod = .maskAlternate
    case "ctrl": fallbackMod = .maskControl
    default: fallbackMod = .maskCommand
    }
}

let config = Config.load(fallbackMod: fallbackMod)
print(config.path.map { "config: \($0)" } ?? "no usable config at \(Config.defaultPath); using Omarchy keys")
print("  \(config.bindings.count) key bindings, gaps \(Int(config.innerGap)) inner / \(Int(config.outerGap)) outer, "
    + "\(config.floatRules.count) floating rules, focus follows mouse \(config.focusFollowsMouse ? "on" : "off")")
if !config.unsupported.isEmpty {
    print("  not yet supported (left unbound, keys pass through to apps):")
    for u in config.unsupported { print("    \(u)") }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

manager = WindowManager(config: config, verbose: args.contains("--verbose"))
let statusBar = StatusBar()
manager.onWorkspacesChanged = { statusBar.show(active: $0, occupied: $1) }
let hotkeys = Hotkeys(bindings: config.bindings)
manager.onConfigReload = { hotkeys.update($0.bindings) }
manager.start()

guard hotkeys.start() else {
    print("could not create the keyboard event tap (Accessibility permission?)")
    exit(1)
}

DistributedNotificationCenter.default().addObserver(
    forName: commandNotification, object: nil, queue: .main
) { note in
    // Delivered on the main queue.
    guard let text = note.object as? String else { return }
    MainActor.assumeIsolated { if let cmd = Command(text) { manager.run(cmd) } }
}

for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { manager.restoreAndExit() }
    src.resume()
    signalSources.append(src)
}

print("macwm running — emergency quit: Cmd+Alt+Ctrl+Shift+Escape, or `macwm ctl quit`")
app.run()

import AppKit
import ApplicationServices

// macwm            run the daemon (Option stands in for Super)
// macwm --mod cmd  use Command (or: alt, ctrl) as the Super key
// macwm --quiet    no per-command logging
// macwm ctl <cmd>  send a command to the running daemon, e.g.
//                  `macwm ctl focus left`, `macwm ctl dump`, `macwm ctl quit`

var signalSources: [DispatchSourceSignal] = []
let commandNotification = Notification.Name("dev.macwm.command")
let args = Array(CommandLine.arguments.dropFirst())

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

guard AXIsProcessTrusted() else {
    print("macwm needs Accessibility permission for the app that launches it "
        + "(System Settings → Privacy & Security → Accessibility).")
    exit(1)
}

var mod: CGEventFlags = .maskAlternate
if let i = args.firstIndex(of: "--mod"), i + 1 < args.count {
    switch args[i + 1] {
    case "cmd": mod = .maskCommand
    case "ctrl": mod = .maskControl
    case "alt", "option": mod = .maskAlternate
    default: print("unknown --mod \(args[i + 1]); using alt")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

manager = WindowManager(verbose: !args.contains("--quiet"))
manager.start()

let hotkeys = Hotkeys(mod: mod)
guard hotkeys.start() else {
    print("could not create the keyboard event tap (Accessibility/Input Monitoring permission?)")
    exit(1)
}

DistributedNotificationCenter.default().addObserver(
    forName: commandNotification, object: nil, queue: .main
) { note in
    if let text = note.object as? String, let cmd = Command(text) { manager.run(cmd) }
}

for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { print("bye"); exit(0) }
    src.resume()
    signalSources.append(src)
}

let modName = mod == .maskCommand ? "Cmd" : mod == .maskControl ? "Ctrl" : "Option"
print("macwm running — \(modName)+arrows focus, \(modName)+Shift+arrows swap, "
    + "\(modName)+J split, \(modName)+T float, \(modName)+W close, \(modName)+-/= resize, "
    + "\(modName)+Shift+R retile, \(modName)+Shift+Esc quit")
app.run()

// helper — opens test windows and runs commands appended to a command file
// (polled, so any script can drive it). Prints machine-readable lines.
//
//   helper <count> <cmdfile> [--quiet [--resizable]] [--slow-resize <ms>] [--min <W>x<H>]
//
//   default        titled windows, so a tiling WM manages them
//   --quiet        borderless floating panels, which tiling WMs ignore
//   --slow-resize  block the main thread on every size change, like a heavy app
//   --min          give window 0 a minimum size (like Music's 980 px width)
//   --at           open the windows at this top-left point (global, AX coordinates)
//
// Commands, one per line appended to <cmdfile>:
//   move <idx> <x> <y>   setFrameOrigin (AppKit coordinates)
//   report               print each window's frame as the app sees it
//   stop                 quit

import AppKit

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func emit(_ s: String) { print(s); fflush(stdout) }

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("usage: helper <count> <cmdfile> [--quiet [--resizable]] [--slow-resize <ms>]\n".data(using: .utf8)!)
    exit(2)
}
let count = Int(args[1]) ?? 1
let cmdfile = args[2]
let quiet = args.contains("--quiet")
var slowResizeMS: Double = 0
if let i = args.firstIndex(of: "--slow-resize"), i + 1 < args.count { slowResizeMS = Double(args[i + 1]) ?? 0 }
var origin: NSPoint? = nil
if let i = args.firstIndex(of: "--at"), i + 1 < args.count {
    let p = args[i + 1].split(separator: ",").compactMap { Double($0) }
    if p.count == 2 { origin = NSPoint(x: p[0], y: p[1]) }
}
var openDelay = 0.0   // --delay <s>: open the windows this long after launch (a slow app)
if let i = args.firstIndex(of: "--delay"), i + 1 < args.count { openDelay = Double(args[i + 1]) ?? 0 }
var plainFirst = 0.0  // --plain-first <s>: open borderless, become a normal window later (no AX event)
if let i = args.firstIndex(of: "--plain-first"), i + 1 < args.count { plainFirst = Double(args[i + 1]) ?? 0 }
var minSize: NSSize? = nil
if let i = args.firstIndex(of: "--min"), i + 1 < args.count {
    let p = args[i + 1].split(separator: "x").compactMap { Double($0) }
    if p.count == 2 { minSize = NSSize(width: p[0], height: p[1]) }
}

/// A window that reports itself to Accessibility as a dialog (like Xcode's
/// file picker does).
final class DialogWindow: NSWindow {
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .dialog }
}

/// Logs each key typed into its window, so tests can tell which window has
/// the keyboard.
final class KeyView: NSView {
    let idx: Int
    init(idx: Int) { self.idx = idx; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) { emit("KEY idx=\(idx) chars=\(e.charactersIgnoringModifiers ?? "") t=\(nowNS())") }
}

final class SlowContent: NSView {
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed && slowResizeMS > 0 { usleep(useconds_t(slowResizeMS * 1000)) }
    }
}

/// `axhide` makes the app list no windows over Accessibility while they stay
/// on screen (what a broken AX tree looks like to a window manager); `axshow` undoes it.
final class HelperApp: NSApplication {
    var hideFromAX = false
    override func accessibilityWindows() -> [Any]? { hideFromAX ? [] : super.accessibilityWindows() }
    override func accessibilityChildren() -> [Any]? { hideFromAX ? [] : super.accessibilityChildren() }
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        if hideFromAX, attribute == .windows || attribute == .children { return [] }
        return super.accessibilityAttributeValue(attribute)
    }
}
let app = HelperApp.shared as! HelperApp
// --ax-late <s>: windows on screen at once, but missing from the AX list for this long
// (an Electron app still building its AX tree). No AX event when they appear.
if let i = args.firstIndex(of: "--ax-late"), i + 1 < args.count, let late = Double(args[i + 1]) {
    app.hideFromAX = true
    DispatchQueue.main.asyncAfter(deadline: .now() + late) { app.hideFromAX = false; print("AXLISTED"); fflush(stdout) }
}
// --late-regular <s>: launch as a background (accessory) app, become a regular one later (Shapr3D).
let lateRegular = args.firstIndex(of: "--late-regular").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
app.setActivationPolicy(quiet || lateRegular != nil ? .accessory : .regular)
if let lateRegular {
    DispatchQueue.main.asyncAfter(deadline: .now() + lateRegular) {
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        print("REGULAR t=\(DispatchTime.now().uptimeNanoseconds)"); fflush(stdout)
    }
}
var windows: [NSWindow] = []
var openPanel: NSOpenPanel?

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        if openDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + openDelay) { self.openWindows() }
        } else {
            openWindows()
        }
    }

    func openWindows() {
        let colors: [NSColor] = [.systemRed, .systemBlue, .systemGreen, .systemOrange]
        for i in 0..<count {
            var rect = NSRect(x: 120 + i * 60, y: 120 + i * 40, width: 420, height: 320)
            if let origin {   // AX (top-left) → AppKit (bottom-left of the primary screen)
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                rect.origin = NSPoint(x: origin.x + Double(i * 60), y: primaryHeight - origin.y - Double(i * 40) - 352)
            }
            var style: NSWindow.StyleMask = quiet
                ? (args.contains("--resizable") ? [.borderless, .resizable] : [.borderless])
                : [.titled, .closable, .miniaturizable, .resizable]
            if plainFirst > 0 { style = [.borderless] }
            let w = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            if plainFirst > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + plainFirst) {
                    w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                    emit("NORMAL wid=\(w.windowNumber) t=\(nowNS())")
                }
            }
            w.title = "probe-\(i)"
            w.isReleasedWhenClosed = false
            w.backgroundColor = colors[i % colors.count].withAlphaComponent(0.9)
            if slowResizeMS == 0 {
                let kv = KeyView(idx: i)
                w.contentView = kv
                w.initialFirstResponder = kv
                w.makeFirstResponder(kv)
            }
            if slowResizeMS > 0 { w.contentView = SlowContent() }
            if i == 0, let minSize { w.minSize = minSize }
            if quiet {
                w.level = .floating
                w.collectionBehavior = [.ignoresCycle, .stationary]
            }
            w.orderFrontRegardless()
            if origin != nil { w.setFrame(w.frameRect(forContentRect: rect), display: true) }   // AppKit moved it on open
            windows.append(w)
            emit("WIN idx=\(i) wid=\(w.windowNumber) t=\(nowNS())")
        }
        emit("READY pid=\(getpid()) quiet=\(quiet) t=\(nowNS())")
        startCommandPoller()
    }
}

var cmdOffset: UInt64 = 0
func startCommandPoller() {
    FileManager.default.createFile(atPath: cmdfile, contents: nil)
    DispatchQueue.global().async {
        while true {
            usleep(50000)
            guard let fh = FileHandle(forReadingAtPath: cmdfile) else { continue }
            fh.seek(toFileOffset: cmdOffset)
            let data = fh.readDataToEndOfFile()
            fh.closeFile()
            if data.isEmpty { continue }
            cmdOffset += UInt64(data.count)
            guard let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ").map(String.init)
                DispatchQueue.main.async {
                    switch parts.first {
                    case "move":
                        guard parts.count == 4, let i = Int(parts[1]), let x = Double(parts[2]),
                              let y = Double(parts[3]), i < windows.count else { return }
                        windows[i].setFrameOrigin(NSPoint(x: x, y: y))
                        emit("MOVED idx=\(i) t=\(nowNS())")
                    case "report":
                        for (i, w) in windows.enumerated() {
                            let f = w.frame
                            emit("REPORT idx=\(i) wid=\(w.windowNumber) frame=\(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))x\(Int(f.height))")
                        }
                    case "hide":   // "close" by hiding, as some apps (Shapr3D) do: no AX destroyed event
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].orderOut(nil); emit("HIDDEN idx=\(i) t=\(nowNS())")
                    case "show":   // "reopen" a hidden window, as Shapr3D does: no AX created event
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
                        emit("SHOWN idx=\(i) t=\(nowNS())")
                    case "freeze":   // block the main thread: AX requests to the app time out
                        guard parts.count == 2, let secs = Double(parts[1]) else { return }
                        emit("FREEZE t=\(nowNS())"); usleep(useconds_t(secs * 1e6)); emit("THAWED t=\(nowNS())")
                    case "openbusy":   // openbusy <s>: open a window, then stay busy (as Xcode opening a project)
                        guard parts.count == 2, let secs = Double(parts[1]) else { return }
                        let w = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 600, height: 400),
                                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
                        w.title = "busy"; w.isReleasedWhenClosed = false
                        w.makeKeyAndOrderFront(nil); windows.append(w)
                        emit("OPENED wid=\(w.windowNumber) t=\(nowNS())")
                        DispatchQueue.main.async {
                            usleep(useconds_t(secs * 1e6)); emit("AWAKE t=\(nowNS())")
                        }
                    case "tab":   // a new window as a native tab of window 0 (as Ghostty/Safari/Finder tabs)
                        let base = windows[0]
                        let w = NSWindow(contentRect: base.frame, styleMask: base.styleMask, backing: .buffered, defer: false)
                        w.title = "tab \(windows.count)"; w.isReleasedWhenClosed = false
                        w.tabbingMode = .preferred
                        base.addTabbedWindow(w, ordered: .above)
                        w.makeKeyAndOrderFront(nil); windows.append(w)
                        emit("TAB idx=\(windows.count - 1) wid=\(w.windowNumber) t=\(nowNS())")
                    case "selecttab":   // selecttab <idx>: switch to that tab
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].tabGroup?.selectedWindow = windows[i]
                        windows[i].makeKeyAndOrderFront(nil)
                        emit("SELECTED idx=\(i) t=\(nowNS())")
                    case "openpanel":   // a real Open panel (the file picker apps use)
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        openPanel = panel
                        panel.begin { _ in emit("PANEL ended t=\(nowNS())") }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { emit("PANEL wid=\(panel.windowNumber) t=\(nowNS())") }
                    case "dialog":
                        let d = DialogWindow(contentRect: NSRect(x: 500, y: 400, width: 480, height: 300),
                                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
                        d.title = "dialog"; d.isReleasedWhenClosed = false
                        d.backgroundColor = .systemPurple
                        d.makeKeyAndOrderFront(nil); windows.append(d)
                        emit("DIALOG wid=\(d.windowNumber) t=\(nowNS())")
                    case "hiddendialog":   // a dialog made but not shown (as wxWidgets apps like Bambu Studio make them)
                        let d = DialogWindow(contentRect: NSRect(x: 500, y: 400, width: 480, height: 300),
                                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
                        d.title = "dialog"; d.isReleasedWhenClosed = false
                        d.backgroundColor = .systemPurple
                        windows.append(d)
                        emit("HIDDENDIALOG idx=\(windows.count - 1) wid=\(d.windowNumber) t=\(nowNS())")
                    case "leveldialog":   // leveldialog <level>: a dialog shown at that window level (8 = modal panel)
                        guard parts.count == 2, let lv = Int(parts[1]) else { return }
                        let d = DialogWindow(contentRect: NSRect(x: 500, y: 400, width: 480, height: 300),
                                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
                        d.title = "dialog"; d.isReleasedWhenClosed = false
                        d.backgroundColor = .systemPurple; d.level = NSWindow.Level(rawValue: lv)
                        d.makeKeyAndOrderFront(nil); windows.append(d)
                        emit("DIALOG idx=\(windows.count - 1) wid=\(d.windowNumber) t=\(nowNS())")
                    case "showquiet":   // showquiet <idx>: show a window without activating the app
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].makeKeyAndOrderFront(nil); emit("SHOWNQUIET idx=\(i) t=\(nowNS())")
                    case "closepanel":
                        openPanel?.cancel(nil); openPanel = nil
                    case "close":
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].close(); emit("CLOSED idx=\(i) t=\(nowNS())")
                    case "front":   // bring a window forward on its own, without activating (no event to Miter)
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        windows[i].orderFrontRegardless(); emit("FRONT idx=\(i) t=\(nowNS())")
                    case "axhide":
                        app.hideFromAX = true; emit("AXHIDDEN t=\(nowNS())")
                    case "axshow":
                        app.hideFromAX = false; emit("AXSHOWN t=\(nowNS())")
                    case "stop":
                        app.terminate(nil)
                    default:
                        emit("UNKNOWN \(line)")
                    }
                }
            }
        }
    }
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()

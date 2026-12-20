// helper — opens test windows and runs commands appended to a command file
// (polled, so any script can drive it). Prints machine-readable lines.
//
//   helper <count> <cmdfile> [--quiet [--resizable]] [--slow-resize <ms>] [--min <W>x<H>]
//          [--min-all] [--max <W>x<H>] [--snap <px>] [--late-resize <ms>]
//
//   default        titled windows, so a tiling WM manages them
//   --quiet        borderless floating panels, which tiling WMs ignore
//   --slow-resize  block the main thread on every size change, like a heavy app
//   --min          give window 0 a minimum size (like Music's 980 px width)
//   --min-all      give every window that minimum
//   --max          give window 0 a maximum size (a window that won't fill its tile)
//   --snap         round every size up to a multiple of this (like a terminal's cells)
//   --late-resize  apply size changes this long after they're asked for (moves stay prompt)
//   --at           open the windows at this top-left point (global, AX coordinates)
//
// Commands, one per line appended to <cmdfile>:
//   move <idx> <x> <y>   setFrameOrigin (AppKit coordinates)
//   report               print each window's frame as the app sees it
//   min <idx> <W> <H>    change a window's minimum size
//   sheet <idx>          put a sheet on a window
//   child <idx>          attach a child window above a window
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
// --present-after <ms>: made (minimum size and all) that long before it's shown, as a window from a nib is
var presentAfter = 0.0
// --size WxH: content size to open at (default 420x320)
var openSize: NSSize? = nil
if let i = args.firstIndex(of: "--size"), i + 1 < args.count {
    let p = args[i + 1].split(separator: "x").compactMap { Double($0) }
    if p.count == 2 { openSize = NSSize(width: p[0], height: p[1]) }
}
if let i = args.firstIndex(of: "--present-after"), i + 1 < args.count { presentAfter = Double(args[i + 1]) ?? 0 }
var plainFirst = 0.0  // --plain-first <s>: open borderless, become a normal window later (no AX event)
if let i = args.firstIndex(of: "--plain-first"), i + 1 < args.count { plainFirst = Double(args[i + 1]) ?? 0 }
var minSize: NSSize? = nil
if let i = args.firstIndex(of: "--min"), i + 1 < args.count {
    let p = args[i + 1].split(separator: "x").compactMap { Double($0) }
    if p.count == 2 { minSize = NSSize(width: p[0], height: p[1]) }
}

var maxSize: NSSize? = nil
if let i = args.firstIndex(of: "--max"), i + 1 < args.count {
    let p = args[i + 1].split(separator: "x").compactMap { Double($0) }
    if p.count == 2 { maxSize = NSSize(width: p[0], height: p[1]) }
}
var snap = 0.0
if let i = args.firstIndex(of: "--snap"), i + 1 < args.count { snap = Double(args[i + 1]) ?? 0 }

var lateMS = 0.0
if let i = args.firstIndex(of: "--late-resize"), i + 1 < args.count { lateMS = Double(args[i + 1]) ?? 0 }

/// A window that rounds its size up to whole steps (keeping its top-left corner) and/or
/// applies size changes late.
final class OddWindow: NSWindow {
    override func setFrame(_ r: NSRect, display flag: Bool) {
        var r = r
        if snap > 0 {
            let w = (r.width / snap).rounded(.up) * snap, h = (r.height / snap).rounded(.up) * snap
            r = NSRect(x: r.minX, y: r.maxY - h, width: w, height: h)
        }
        guard lateMS > 0, r.size != frame.size else { return super.setFrame(r, display: flag) }
        // The move now, the size later (top-left kept).
        super.setFrame(NSRect(x: r.minX, y: r.maxY - frame.height, width: frame.width, height: frame.height), display: flag)
        let size = r.size
        DispatchQueue.main.asyncAfter(deadline: .now() + lateMS / 1000) { self.resizeNow(size) }
    }
    private func resizeNow(_ size: NSSize) {
        super.setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }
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
var attached: [NSWindow] = []   // sheets and child windows, kept alive

/// What the close button does: `--close-hides` hides the window and the app stays (as
/// Shapr3D); `--close-slow <ms>` keeps the app busy that long before the window goes (as
/// Bambu Studio); `--close-asks` leaves it open (as a "save changes?" question does).
final class CloseDelegate: NSObject, NSWindowDelegate {
    let slowMS = args.firstIndex(of: "--close-slow").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 0
    var active: Bool { slowMS > 0 || args.contains("--close-hides") || args.contains("--close-asks") }
    func windowShouldClose(_ w: NSWindow) -> Bool {
        emit("CLOSEASKED wid=\(w.windowNumber) t=\(nowNS())")
        if args.contains("--close-hides") {
            w.orderOut(nil)
            // `--yield-to <pid>`: that app takes focus at once, as the app in use before does.
            if let i = args.firstIndex(of: "--yield-to"), i + 1 < args.count, let pid = pid_t(args[i + 1]) {
                NSRunningApplication(processIdentifier: pid)?.activate()
            }
            return false
        }
        if args.contains("--close-asks") { return false }
        usleep(UInt32(slowMS * 1000))
        return true
    }
}
let closeDelegate = CloseDelegate()
var openPanel: NSOpenPanel?

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `--close-hides`: activated again, the app shows the window it hid (as a reopened app does).
    func applicationDidBecomeActive(_ n: Notification) {
        guard args.contains("--close-hides") else { return }
        for w in windows where !w.isVisible { w.makeKeyAndOrderFront(nil); emit("RESHOWN wid=\(w.windowNumber) t=\(nowNS())") }
    }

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
            let openW: CGFloat = openSize?.width ?? 420, openH: CGFloat = openSize?.height ?? 320
            var rect = NSRect(x: CGFloat(120 + i * 60), y: CGFloat(120 + i * 40), width: openW, height: openH)
            if let origin {   // AX (top-left) → AppKit (bottom-left of the primary screen)
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                rect.origin = NSPoint(x: origin.x + Double(i * 60), y: primaryHeight - origin.y - Double(i * 40) - 352)
            }
            var style: NSWindow.StyleMask = quiet
                ? (args.contains("--resizable") ? [.borderless, .resizable] : [.borderless])
                : [.titled, .closable, .miniaturizable, .resizable]
            if plainFirst > 0 { style = [.borderless] }
            let w = snap > 0 || lateMS > 0 ? OddWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
                                           : NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            if plainFirst > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + plainFirst) {
                    w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                    emit("NORMAL wid=\(w.windowNumber) t=\(nowNS())")
                }
            }
            w.title = "probe-\(i)"
            if closeDelegate.active { w.delegate = closeDelegate }
            w.isReleasedWhenClosed = false
            w.backgroundColor = colors[i % colors.count].withAlphaComponent(0.9)
            if slowResizeMS == 0 {
                let kv = KeyView(idx: i)
                w.contentView = kv
                w.initialFirstResponder = kv
                w.makeFirstResponder(kv)
            }
            if slowResizeMS > 0 { w.contentView = SlowContent() }
            if i == 0 || args.contains("--min-all"), let minSize { w.minSize = minSize }
            if i == 0, let maxSize { w.maxSize = maxSize }
            if quiet {
                w.level = .floating
                w.collectionBehavior = [.ignoresCycle, .stationary]
            }
            if presentAfter > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + presentAfter / 1000) { w.orderFrontRegardless() }
            } else {
                w.orderFrontRegardless()
            }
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
                    case "grow":   // grow <idx> <dw>: the app widens its window by dw, kept on screen (Zoom opening its chat)
                        guard parts.count == 3, let i = Int(parts[1]), let dw = Double(parts[2]), i < windows.count else { return }
                        var f = windows[i].frame
                        f.size.width += dw
                        if let vis = windows[i].screen?.visibleFrame {
                            f.size.width = min(f.width, vis.width)
                            if f.maxX > vis.maxX { f.origin.x = vis.maxX - f.width }
                            if f.minX < vis.minX { f.origin.x = vis.minX }
                        }
                        windows[i].setFrame(f, display: true)
                        emit("GREW idx=\(i) t=\(nowNS())")
                    case "glide":   // glide <idx> <dx> <steps> <ms>: the app moves its window right in steps, on a timer
                        guard parts.count == 5, let i = Int(parts[1]), let dx = Double(parts[2]), let steps = Int(parts[3]),
                              let ms = Double(parts[4]), i < windows.count else { return }
                        var k = 0
                        Timer.scheduledTimer(withTimeInterval: ms / 1000, repeats: true) { t in
                            k += 1
                            windows[i].setFrameOrigin(NSPoint(x: windows[i].frame.minX + dx / Double(steps), y: windows[i].frame.minY))
                            if k >= steps { t.invalidate(); emit("GLIDED idx=\(i) t=\(nowNS())") }
                        }
                    case "min":
                        guard parts.count == 4, let i = Int(parts[1]), let mw = Double(parts[2]),
                              let mh = Double(parts[3]), i < windows.count else { return }
                        windows[i].minSize = NSSize(width: mw, height: mh)
                        emit("MIN idx=\(i) t=\(nowNS())")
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
                    case "sheet":   // sheet <idx>: a sheet on that window (a window of its own, attached above it)
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        let s = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
                        s.isReleasedWhenClosed = false
                        attached.append(s)
                        windows[i].beginSheet(s) { _ in }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { emit("SHEET wid=\(s.windowNumber) t=\(nowNS())") }
                    case "child":   // child <idx>: a borderless child window kept above it (as popovers are)
                        guard parts.count == 2, let i = Int(parts[1]), i < windows.count else { return }
                        let f = windows[i].frame
                        let c = NSWindow(contentRect: NSRect(x: f.midX - 100, y: f.midY - 60, width: 200, height: 120), styleMask: .borderless, backing: .buffered, defer: false)
                        c.isReleasedWhenClosed = false; c.backgroundColor = .systemOrange
                        attached.append(c)
                        windows[i].addChildWindow(c, ordered: .above)
                        emit("CHILD wid=\(c.windowNumber) t=\(nowNS())")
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
                        for s in attached { s.sheetParent?.endSheet(s) }    // a sheet holds up terminate
                        app.terminate(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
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

// wmtool — test utilities for driving and observing the desktop. Everything it
// reports comes from the WindowServer or the target app, never from miter.
//
//   wmtool list                         on-screen normal windows: wid pid owner x y w h
//   wmtool press <keycode> <mods>       synthetic key; mods = none or cmd,alt,ctrl,shift
//   wmtool move <x> <y>                 glide the pointer there (real mouseMoved events)
//   wmtool drag <x1> <y1> <x2> <y2> [n] press, drag (in n steps of 12 ms, 25 if not given), release
//   wmtool hold <x> <y> <ms>            press, keep the button down, release
//   wmtool space                        the main display's current Space: id type
//   wmtool focused <pid>                frontmost pid, and that app's focused/main window
//   wmtool watchnew <owner> <ms>        log new windows of <owner>: uptime-ms wid x y w h alpha
//   wmtool frontmost-to <pid>           make an app frontmost over AX (like Cmd+Tab)
//   wmtool displays                     active display bounds: x y w h
//   wmtool pressfocus <key> <mods> <ms> press, then wait until a different window has focus;
//                                       prints: ms-after-keypress new-pid new-wid
//   wmtool presswatch <key> <mods> <ms> press, then log every window change for <ms>:
//                                       ms-after-keypress wid x y w h alpha
//   wmtool close <pid> <wid>            press that window's close button

import AppKit
import ApplicationServices
import CoreGraphics

@_silgen_name("GetProcessForPID")
func wmGetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ e: AXUIElement, _ w: UnsafeMutablePointer<CGWindowID>) -> AXError

func nowMS() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

func windowList(_ options: CGWindowListOption) -> [[String: Any]] {
    (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
}

func bounds(_ w: [String: Any]) -> CGRect {
    CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary) ?? .zero
}

func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
}

func keyEvents(_ code: String, _ mods: String) -> (CGEvent, CGEvent) {
    var flags: CGEventFlags = []
    for m in mods.split(separator: ",") {
        switch m {
        case "cmd": flags.insert(.maskCommand)
        case "alt": flags.insert(.maskAlternate)
        case "ctrl": flags.insert(.maskControl)
        case "shift": flags.insert(.maskShift)
        default: break
        }
    }
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code)!, keyDown: true)!; down.flags = flags
    let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code)!, keyDown: false)!; up.flags = flags
    return (down, up)
}

/// A process's first posted event takes ~11 ms (it sets up the connection): post a no-op
/// first, so timings that start at a key press don't include it.
func warmUpPosting() {
    if let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 56, keyDown: false) {
        e.type = .flagsChanged; e.flags = []
        e.post(tap: .cghidEventTap)
    }
    usleep(40000)
}

/// Frontmost app (asked over AX, which is current without a run loop) and its focused window.
func focusedNow() -> (pid_t, CGWindowID) {
    var app: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &app) == .success,
          let app else { return (0, 0) }
    var pid: pid_t = 0
    AXUIElementGetPid(app as! AXUIElement, &pid)
    var win: CFTypeRef?; var wid: CGWindowID = 0
    if AXUIElementCopyAttributeValue(app as! AXUIElement, kAXFocusedWindowAttribute as CFString, &win) == .success, let win {
        _ = _AXUIElementGetWindow(win as! AXUIElement, &wid)
    }
    return (pid, wid)
}

var args = Array(CommandLine.arguments.dropFirst())
// --out FILE: write output to FILE (via FILE.part, renamed at exit), for runs
// launched by the daemon (`miter ctl exec …`) so they post events as Miter.app.
if args.first == "--out", args.count > 1 {
    let out = args[1]; args.removeFirst(2)
    freopen(out + ".part", "w", stdout)
    atexit_b { fflush(stdout); rename(out + ".part", out) }
}
guard let cmd = args.first else { print("usage: see header"); exit(2) }
let n = args.dropFirst().compactMap(Double.init)

switch cmd {
case "list":   // normal-layer windows, front to back (Miter's own left out: its borders)
    for w in windowList([.optionOnScreenOnly, .excludeDesktopElements]) where (w[kCGWindowLayer as String] as? Int) == 0 {
        if (w[kCGWindowOwnerName as String] as? String)?.lowercased() == "miter" { continue }
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowOwnerPID as String]!, (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_"),
              Int(b.minX), Int(b.minY), Int(b.width), Int(b.height))
    }
    // WMTOOL_HIDDEN_FAR=1 (tests with Miter's hide_in_space): a window hidden in a Space of Miter's
    // own (on no Space, not on screen) is listed far off screen, as a parked one is listed at its corner.
    if ProcessInfo.processInfo.environment["WMTOOL_HIDDEN_FAR"] == "1" {
        typealias MainConnFn = @convention(c) () -> Int32
        typealias SpacesFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        let cid = unsafeBitCast(dlsym(sl, "SLSMainConnectionID")!, to: MainConnFn.self)()
        let spacesFor = unsafeBitCast(dlsym(sl, "SLSCopySpacesForWindows")!, to: SpacesFn.self)
        typealias OrderedInFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Bool>) -> Int32
        let orderedIn = unsafeBitCast(dlsym(sl, "SLSWindowIsOrderedIn")!, to: OrderedInFn.self)
        let on = Set(windowList([.optionOnScreenOnly]).compactMap { $0[kCGWindowNumber as String] as? Int })
        for w in windowList([.excludeDesktopElements]) where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = w[kCGWindowNumber as String] as? Int, !on.contains(id),
                  (w[kCGWindowOwnerName as String] as? String)?.lowercased() != "miter" else { continue }
            let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let appHidden = pid != 0 && NSRunningApplication(processIdentifier: pid)?.isHidden == true
            var spaceHidden = false
            if !appHidden,
               let sp = spacesFor(cid, 7, [id] as CFArray)?.takeRetainedValue() as? [NSNumber], sp.isEmpty {
                var inOrder = false                     // ordered out (an app hiding it, closing it) isn't this
                if orderedIn(cid, UInt32(id), &inOrder) == 0, inOrder { spaceHidden = true }
            }
            guard appHidden || spaceHidden else { continue }
            let b = bounds(w)
            guard b.width > 1 && b.height > 1 else { continue }
            print(id, pid, (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_"),
                  -100000, -100000, Int(b.width), Int(b.height))
        }
    }

case "stack":   // every window on layers 0-8, front to back: wid pid owner layer x y w h alpha
    for w in windowList([.optionOnScreenOnly, .excludeDesktopElements]) where (0...8).contains(w[kCGWindowLayer as String] as? Int ?? -1) {
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowOwnerPID as String]!, (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_"),
              w[kCGWindowLayer as String]!, Int(b.minX), Int(b.minY), Int(b.width), Int(b.height),
              String(format: "%.2f", w[kCGWindowAlpha as String] as? Double ?? 1))
    }

case "orderwatch":   // orderwatch <ms> <a> <b>: polls the window order; prints each change in how many
    // windows lie between a and b (a in front: positive; "a=-1"/"b=-1": not on screen), with uptime ns
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(n[0] * 1e6)
    let (a, b) = (Int(n[1]), Int(n[2]))
    var last = ""
    while DispatchTime.now().uptimeNanoseconds < end {
        let ids = windowList([.optionOnScreenOnly, .excludeDesktopElements]).compactMap { $0[kCGWindowNumber as String] as? Int }
        let (i, j) = (ids.firstIndex(of: a), ids.firstIndex(of: b))
        let s = i == nil ? "a=-1" : j == nil ? "b=-1" : "\(j! - i!)"
        if s != last { print("ORD t=\(DispatchTime.now().uptimeNanoseconds) \(s)"); last = s }
        usleep(1000)
    }

case "ringlag":   // ringlag <ms> <window> <ring> <inset>: samples both windows' WindowServer bounds; for
    // each change of the window, how long until the ring sat <inset> px outside it again (ms), and
    // whether the ring was visible (alpha) then. Prints "LAG <ms> <alpha>" per change, "MISSED" if never.
    typealias MainConnFn = @convention(c) () -> Int32
    typealias BoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    let cid = unsafeBitCast(dlsym(sl, "SLSMainConnectionID")!, to: MainConnFn.self)()
    let getBounds = unsafeBitCast(dlsym(sl, "SLSGetWindowBounds")!, to: BoundsFn.self)
    let end = nowMS() + n[0]
    let (w, ring, inset) = (UInt32(n[1]), UInt32(n[2]), n[3])
    func b(_ id: UInt32) -> CGRect { var r = CGRect.zero; return getBounds(cid, id, &r) == 0 ? r : .null }
    func alpha() -> Double {
        windowList([.optionAll]).first { ($0[kCGWindowNumber as String] as? UInt32) == ring }?[kCGWindowAlpha as String] as? Double ?? -1
    }
    var last = b(w), pending: (t: Double, r: CGRect)? = nil
    while nowMS() < end {
        let cur = b(w)
        if cur != last {
            if pending != nil { print("MISSED"); fflush(stdout) }   // moved again before the ring caught up
            pending = (nowMS(), cur); last = cur
        }
        if let p = pending {
            let r = b(ring)
            if abs(r.minX + inset - p.r.minX) < 1.5, abs(r.minY + inset - p.r.minY) < 1.5,
               abs(r.width - 2 * inset - p.r.width) < 1.5, abs(r.height - 2 * inset - p.r.height) < 1.5 {
                print(String(format: "LAG %.3f %.2f", nowMS() - p.t, alpha())); fflush(stdout); pending = nil
            }
        }
    }
    if pending != nil { print("MISSED") }

case "owned":   // owned <pid>: that app's on-screen windows on every layer: wid layer alpha x y w h
    for w in windowList([.optionOnScreenOnly]) where (w[kCGWindowOwnerPID as String] as? Int) == Int(args[1])! {
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowLayer as String]!, String(format: "%.2f", w[kCGWindowAlpha as String] as? Double ?? 1),
              Int(b.minX), Int(b.minY), Int(b.width), Int(b.height))
    }

case "axwatch":   // axwatch <pid> <secs>: print the app's AX window notifications as they arrive
    let pid = pid_t(args[1])!, secs = Double(args[2])!
    let app = AXUIElementCreateApplication(pid)
    var obs: AXObserver?
    AXObserverCreate(pid, { _, el, note, _ in
        var wid: CGWindowID = 0; _ = _AXUIElementGetWindow(el, &wid)
        print(String(format: "%.1f", nowMS()), note as String, wid); fflush(stdout)
    }, &obs)
    for n in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification,
              kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
              kAXWindowMiniaturizedNotification, kAXApplicationShownNotification, kAXTitleChangedNotification,
              kAXFocusedUIElementChangedNotification] {
        AXObserverAddNotification(obs!, app, n as CFString, nil)
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs!), .defaultMode)
    CFRunLoopRunInMode(.defaultMode, secs, false)

case "greenbutton":   // greenbutton <pid> [wid]: press a window's green (fullscreen) button; no wid: the fullscreen one's
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    for w in (v as? [AXUIElement]) ?? [] {
        var wid: CGWindowID = 0
        _ = _AXUIElementGetWindow(w, &wid)
        var fs: CFTypeRef?
        AXUIElementCopyAttributeValue(w, "AXFullScreen" as CFString, &fs)
        let match = args.count > 2 ? wid == CGWindowID(args[2])! : (fs as? Bool) == true
        guard match else { continue }
        var button: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXFullScreenButtonAttribute as CFString, &button)
        if let b = button { print("press", AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString).rawValue) }
        break
    }

case "press":
    let key = CGKeyCode(args[1])!
    var flags: CGEventFlags = []
    for m in args[2].split(separator: ",") {
        switch m {
        case "cmd": flags.insert(.maskCommand)
        case "alt": flags.insert(.maskAlternate)
        case "ctrl": flags.insert(.maskControl)
        case "shift": flags.insert(.maskShift)
        default: break
        }
    }
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)!; down.flags = flags
    let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)!; up.flags = flags
    print(String(format: "%.1f", nowMS()))          // t0 for latency measurements
    down.post(tap: .cghidEventTap); usleep(20000); up.post(tap: .cghidEventTap)

case "move":
    let start = CGEvent(source: nil)!.location, to = CGPoint(x: n[0], y: n[1])
    for i in 1...20 {
        let t = Double(i) / 20
        post(.mouseMoved, CGPoint(x: start.x + (to.x - start.x) * t, y: start.y + (to.y - start.y) * t))
        usleep(8000)
    }

case "releasemods":   // post 'key up' for every modifier, so none stays held system-wide
    let src = CGEventSource(stateID: .hidSystemState)
    for key: CGKeyCode in [58, 61, 55, 54, 59, 62, 56, 60, 63] {      // option, cmd, ctrl, shift (left/right), fn
        if let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) {
            e.type = .flagsChanged; e.flags = []
            e.post(tap: .cghidEventTap)
        }
        usleep(2000)
    }
    print(String(CGEventSource.flagsState(.hidSystemState).rawValue, radix: 16))

case "rightclick":   // rightclick <x> <y>
    let p = CGPoint(x: n[0], y: n[1])
    post(.mouseMoved, p); usleep(30000)
    CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: p, mouseButton: .right)!.post(tap: .cghidEventTap)
    usleep(40000)
    CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right)!.post(tap: .cghidEventTap)

case "click":   // click <x> <y>: a real left click there (macOS raises the window under it)
    let p = CGPoint(x: n[0], y: n[1])
    post(.mouseMoved, p); usleep(30000)
    post(.leftMouseDown, p); usleep(40000); post(.leftMouseUp, p)

case "drag":
    let p1 = CGPoint(x: n[0], y: n[1]), p2 = CGPoint(x: n[2], y: n[3])
    post(.mouseMoved, p1); usleep(60000)
    post(.leftMouseDown, p1); usleep(80000)
    let steps = n.count > 4 ? max(1, Int(n[4])) : 25
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        post(.leftMouseDragged, CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t))
        usleep(12000)
    }
    usleep(80000); post(.leftMouseUp, p2)

case "space":   // space: the Space the main display shows, and its type (0 a desktop, 4 a fullscreen app's)
    typealias Cur = @convention(c) (Int32, CFString) -> UInt64
    typealias Typ = @convention(c) (Int32, UInt64) -> Int32
    let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    let cid = unsafeBitCast(dlsym(sl, "SLSMainConnectionID"), to: (@convention(c) () -> Int32).self)()
    let uuid = CFUUIDCreateString(nil, CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID())!.takeRetainedValue())!
    let s = unsafeBitCast(dlsym(sl, "SLSManagedDisplayGetCurrentSpace"), to: Cur.self)(cid, uuid)
    print(s, unsafeBitCast(dlsym(sl, "SLSSpaceGetType"), to: Typ.self)(cid, s))

case "hold":   // hold <x> <y> <ms>: the left button down there for a while, without moving
    let p = CGPoint(x: n[0], y: n[1])
    post(.mouseMoved, p); usleep(60000)
    post(.leftMouseDown, p); usleep(useconds_t(n[2] * 1000)); post(.leftMouseUp, p)

case "axlist":   // axlist <pid>: the app's AX windows, as miter's discovery sees them
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    var v: CFTypeRef?
    let t0 = DispatchTime.now().uptimeNanoseconds
    let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    print("AXWindows err \(err.rawValue) in \(Int(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)) ms")
    AXUIElementSetMessagingTimeout(app, 0.25)        // as miter does
    func attr(_ e: AXUIElement, _ a: String) -> String {
        var x: CFTypeRef?
        let t0 = DispatchTime.now().uptimeNanoseconds
        let r = AXUIElementCopyAttributeValue(e, a as CFString, &x)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let v = r == .success ? "\(x!)".replacingOccurrences(of: "\n", with: " ") : "err\(r.rawValue)"
        return ms > 20 ? "\(v)(\(Int(ms))ms)" : v
    }
    for w in (v as? [AXUIElement]) ?? [] {
        var wid: CGWindowID = 0
        _ = _AXUIElementGetWindow(w, &wid)
        print(wid, attr(w, "AXRole"), attr(w, "AXSubrole"), "min", attr(w, "AXMinimized"), "fs", attr(w, "AXFullScreen"),
              "main", attr(w, "AXMain"), "modal", attr(w, "AXModal"), "id", attr(w, "AXIdentifier"), "titlelen", String(describing: attr(w, "AXTitle")).count,
              "size", attr(w, "AXSize"), "pos", attr(w, "AXPosition"))   // no titles (privacy)
    }

case "axframe":   // axframe <pid> <wid> <x> <y> <w> <h>: set that window's frame over AX (size, position, size);
    // prints the AX errors and what AX reads back
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    AXUIElementSetMessagingTimeout(app, 1)
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    let target = CGWindowID(args[2])!
    guard let w = ((v as? [AXUIElement]) ?? []).first(where: { var id: CGWindowID = 0; _ = _AXUIElementGetWindow($0, &id); return id == target }) else {
        print("window \(target) not in the app's AX list"); break
    }
    var size = CGSize(width: n[4], height: n[5]), pos = CGPoint(x: n[2], y: n[3])
    let sv = AXValueCreate(.cgSize, &size)!, pv = AXValueCreate(.cgPoint, &pos)!
    let e1 = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    let e2 = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    let e3 = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    var gp: CFTypeRef?, gs: CFTypeRef?
    AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &gp)
    AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &gs)
    var rp = CGPoint.zero, rs = CGSize.zero
    if let gp { AXValueGetValue(gp as! AXValue, .cgPoint, &rp) }
    if let gs { AXValueGetValue(gs as! AXValue, .cgSize, &rs) }
    print("set errors \(e1.rawValue) \(e2.rawValue) \(e3.rawValue); AX reads \(Int(rp.x)),\(Int(rp.y)) \(Int(rs.width))x\(Int(rs.height))")

case "axeui":   // axeui <pid> [on|off]: the app's AXEnhancedUserInterface (and AXManualAccessibility), or set it
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    AXUIElementSetMessagingTimeout(app, 1)
    if args.count > 2 {
        let e = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, (args[2] == "on" ? kCFBooleanTrue : kCFBooleanFalse)!)
        print("set \(args[2]): \(e.rawValue)")
    }
    for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
        var v: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(app, name as CFString, &v)
        print(name, e == .success ? "\(v!)" : "error \(e.rawValue)")
    }

case "axwrite":   // axwrite <pid> <wid> <pos-size|size-pos|size|pos> <toggle-eui 0|1> <x> <y> <w> <h>: one frame write, as Miter's are
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    AXUIElementSetMessagingTimeout(app, 1)
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    let target = CGWindowID(args[2])!
    guard let w = ((v as? [AXUIElement]) ?? []).first(where: { var id: CGWindowID = 0; _ = _AXUIElementGetWindow($0, &id); return id == target }) else {
        print("window \(target) not in the app's AX list"); break
    }
    let f = args[5...8].map { Double($0)! }
    var pos = CGPoint(x: f[0], y: f[1]), size = CGSize(width: f[2], height: f[3])
    let toggle = args[4] == "1"
    if toggle { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
    func setPos() { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!) }
    func setSize() { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) }
    switch args[3] {
    case "pos-size": setPos(); setSize()
    case "size-pos": setSize(); setPos()
    case "size": setSize()
    default: setPos()
    }
    if toggle { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    print("wrote \(args[3]) toggle \(toggle ? 1 : 0) at \(String(format: "%.3f", Date().timeIntervalSince1970))")

case "axattrs":   // axattrs <pid>: the AX attribute names of the app's first window
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    if let w = (v as? [AXUIElement])?.first {
        var names: CFArray?
        AXUIElementCopyAttributeNames(w, &names)
        print(((names as? [String]) ?? []).sorted().joined(separator: " "))
    }

case "raise":   // raise <pid> <wid>: AX raise one window, report the result
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    let target = CGWindowID(args[2])!
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
    for w in (v as? [AXUIElement]) ?? [] {
        var wid: CGWindowID = 0
        _ = _AXUIElementGetWindow(w, &wid)
        if wid == target { print("raise err", AXUIElementPerformAction(w, kAXRaiseAction as CFString).rawValue) }
    }

case "focused":
    let pid = pid_t(args[1])!
    let app = AXUIElementCreateApplication(pid)
    func wid(_ attr: String) -> CGWindowID {
        var v: CFTypeRef?; var w: CGWindowID = 0
        if AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success, let v { _ = _AXUIElementGetWindow(v as! AXUIElement, &w) }
        return w
    }
    print(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, wid(kAXFocusedWindowAttribute), wid(kAXMainWindowAttribute))

case "watchnew":
    let owner = args[1], end = nowMS() + Double(args[2])!
    let initial = Set(windowList([.optionAll]).compactMap { $0[kCGWindowNumber as String] as? UInt32 })
    var last: [UInt32: String] = [:]
    while nowMS() < end {
        for w in windowList([.optionAll]) where (w[kCGWindowLayer as String] as? Int) == 0
            && (w[kCGWindowOwnerName as String] as? String)?.contains(owner) == true {
            guard let id = w[kCGWindowNumber as String] as? UInt32, !initial.contains(id) else { continue }
            let b = bounds(w); guard b.width > 100 else { continue }
            let s = "\(Int(b.minX)) \(Int(b.minY)) \(Int(b.width)) \(Int(b.height)) \(String(format: "%.2f", w[kCGWindowAlpha as String] as? Double ?? 1))"
            if last[id] != s { print(String(format: "%.1f", nowMS()), id, s); fflush(stdout); last[id] = s }
        }
        usleep(1000)
    }

case "displays":
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    for id in ids.prefix(Int(count)) { let b = CGDisplayBounds(id); print(Int(b.minX), Int(b.minY), Int(b.width), Int(b.height)) }

case "presspair":   // presspair <key1> <mods1> <gap ms> <key2> <mods2>: two presses a set time apart; prints both post times (uptime ms)
    let (d1, u1) = keyEvents(args[1], args[2]), (d2, u2) = keyEvents(args[4], args[5])
    warmUpPosting()
    let t1 = nowMS()
    d1.post(tap: .cghidEventTap)
    usleep(UInt32(Double(args[3])! * 1000))
    let t2 = nowMS()
    d2.post(tap: .cghidEventTap)
    usleep(15000); u1.post(tap: .cghidEventTap); u2.post(tap: .cghidEventTap)
    print(String(format: "%.3f %.3f", t1, t2))

case "pressfocus":
    let (down, up) = keyEvents(args[1], args[2])
    let before = focusedNow()
    let limit = Double(args[3])!
    warmUpPosting()
    let t0 = nowMS()
    down.post(tap: .cghidEventTap)
    var result = "timeout"
    while nowMS() - t0 < limit {
        let now = focusedNow()
        if now.1 != 0 && (now.0 != before.0 || now.1 != before.1) {
            result = String(format: "%.1f %d %u", nowMS() - t0, now.0, now.1); break
        }
        usleep(300)
    }
    up.post(tap: .cghidEventTap)
    print(result)

case "presswatch":
    let (down, up) = keyEvents(args[1], args[2])
    let limit = Double(args[3])!
    func snap() -> [UInt32: String] {
        var out: [UInt32: String] = [:]
        for w in windowList([.optionOnScreenOnly, .excludeDesktopElements]) where (w[kCGWindowLayer as String] as? Int) == 0 {
            let b = bounds(w)
            out[w[kCGWindowNumber as String] as! UInt32] =
                "\(Int(b.minX)) \(Int(b.minY)) \(Int(b.width)) \(Int(b.height)) \(String(format: "%.2f", w[kCGWindowAlpha as String] as? Double ?? 1))"
        }
        return out
    }
    warmUpPosting()
    var last = snap()
    for (id, f) in last { print("0.0", id, f, "initial") }
    let t0 = nowMS()
    down.post(tap: .cghidEventTap)
    var upSent = false
    while nowMS() - t0 < limit {
        if !upSent, nowMS() - t0 >= 15 { up.post(tap: .cghidEventTap); upSent = true }   // watch during the hold too
        let now = snap()
        for (id, f) in now where last[id] != f { print(String(format: "%.1f", nowMS() - t0), id, f) }
        for id in last.keys where now[id] == nil { print(String(format: "%.1f", nowMS() - t0), id, "gone") }
        last = now
        usleep(1000)
    }

case "close":
    let app = AXUIElementCreateApplication(pid_t(args[1])!)
    var v: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success, let wins = v as? [AXUIElement] {
        for w in wins {
            var id: CGWindowID = 0
            guard _AXUIElementGetWindow(w, &id) == .success, id == UInt32(args[2])! else { continue }
            var b: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &b) == .success, let b {
                print(AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success ? "closed" : "close failed")
            }
        }
    }

case "frontmost-to":
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid_t(args[1])!), kAXFrontmostAttribute as CFString, kCFBooleanTrue)

default:
    print("unknown command \(cmd)"); exit(2)
}

// Keys posted with modifier flags leave those modifiers held system-wide (the
// HID state never sees their release), which turns the user's typing into
// Option/Cmd characters and makes window drags tile. Always release them.
if ["press", "pressfocus", "presswatch", "presspair"].contains(cmd) {
    let src = CGEventSource(stateID: .hidSystemState)
    for key: CGKeyCode in [58, 61, 55, 54, 59, 62, 56, 60] {
        if let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) {
            e.type = .flagsChanged; e.flags = []
            e.post(tap: .cghidEventTap)
        }
    }
}

// wmtool — test utilities for driving and observing the desktop. Everything it
// reports comes from the WindowServer or the target app, never from miter.
//
//   wmtool list                         on-screen normal windows: wid pid owner x y w h
//   wmtool press <keycode> <mods>       synthetic key; mods = none or cmd,alt,ctrl,shift
//   wmtool move <x> <y>                 glide the pointer there (real mouseMoved events)
//   wmtool drag <x1> <y1> <x2> <y2>     press, drag, release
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
case "list":
    for w in windowList([.optionOnScreenOnly, .excludeDesktopElements]) where (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowOwnerPID as String]!, (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_"),
              Int(b.minX), Int(b.minY), Int(b.width), Int(b.height))
    }

case "owned":   // owned <pid>: that app's on-screen windows on every layer: wid layer alpha x y w h
    for w in windowList([.optionOnScreenOnly]) where (w[kCGWindowOwnerPID as String] as? Int) == Int(args[1])! {
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowLayer as String]!, String(format: "%.2f", w[kCGWindowAlpha as String] as? Double ?? 1),
              Int(b.minX), Int(b.minY), Int(b.width), Int(b.height))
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

case "click":   // click <x> <y>: a real left click there (macOS raises the window under it)
    let p = CGPoint(x: n[0], y: n[1])
    post(.mouseMoved, p); usleep(30000)
    post(.leftMouseDown, p); usleep(40000); post(.leftMouseUp, p)

case "drag":
    let p1 = CGPoint(x: n[0], y: n[1]), p2 = CGPoint(x: n[2], y: n[3])
    post(.mouseMoved, p1); usleep(60000)
    post(.leftMouseDown, p1); usleep(80000)
    for i in 1...25 {
        let t = Double(i) / 25
        post(.leftMouseDragged, CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t))
        usleep(12000)
    }
    usleep(80000); post(.leftMouseUp, p2)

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
              "main", attr(w, "AXMain"), "modal", attr(w, "AXModal"), "id", attr(w, "AXIdentifier"), "title", attr(w, "AXTitle"))
    }

case "focusexp":   // focusexp <pid> <fromWid> <toWid> <method> <gapMs>: one way of moving the keyboard
    // within/to an app; methods: current, yabai, yabai400, yabaiNoFront (see research notes).
    let pid = pid_t(args[1])!, from = CGWindowID(args[2])!, to = CGWindowID(args[3])!
    let method = args[4], gap = useconds_t((Double(args[5]) ?? 0) * 1000)
    let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
    let setFront = unsafeBitCast(dlsym(sl, "_SLPSSetFrontProcessWithOptions")!, to: SetFrontFn.self)
    let postRecord = unsafeBitCast(dlsym(sl, "SLPSPostEventRecordTo")!, to: PostFn.self)
    var psn = ProcessSerialNumber()
    _ = wmGetProcessForPID(pid, &psn)
    func record(_ type: UInt8, _ wid: CGWindowID, sub: UInt8? = nil, makeKey: Bool = false) {
        var e = [UInt8](repeating: 0, count: 0xf8)
        e[0x04] = 0xf8; e[0x08] = type
        if let sub { e[0x8a] = sub }
        withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e[0x3c + i] = b } }
        if makeKey { e[0x3a] = 0x10; for i in 0x20..<0x30 { e[i] = 0xff } }
        _ = postRecord(&psn, &e)
    }
    func makeKeyRecords(_ wid: CGWindowID) { record(0x01, wid, makeKey: true); record(0x02, wid, makeKey: true) }
    func element(_ wid: CGWindowID) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid); var v: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        return ((v as? [AXUIElement]) ?? []).first { var w: CGWindowID = 0; _ = _AXUIElementGetWindow($0, &w); return w == wid }
    }
    switch method {
    case "current":
        if let el = element(to) { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
        _ = setFront(&psn, to, 0x200); makeKeyRecords(to)
    case "yabai", "yabai400", "yabaiNoFront":
        record(0x0d, from, sub: 0x02)            // the app's key window resigns…
        usleep(gap)
        record(0x0d, to, sub: 0x01)              // …and the target becomes key, with no makeMain/raise
        if method == "yabai" { _ = setFront(&psn, to, 0x200) }
        if method == "yabai400" { _ = setFront(&psn, to, 0x400) }
        makeKeyRecords(to)
    default:
        print("unknown method \(method)")
    }
    print("done \(method)")

case "hopexp":   // hopexp <tilePid> <tileWid> <floatPid> <floatWid> <variant>: put a floating
    // window back in front of a tile that just got raised, keeping the keyboard on the tile.
    //   current : make F main + key (0x200 + records) + AX raise, 100 ms, tile back with 0x400 + records
    //   bare    : SetFront(F, 0x200) only, tile back with 0x400 + records at once
    //   bareWait: SetFront(F, 0x200) only, tile back as soon as F is in front (polled 1 ms, ≤ 150 ms)
    let tpid = pid_t(args[1])!, tw = CGWindowID(args[2])!, fpid = pid_t(args[3])!, fw = CGWindowID(args[4])!
    let variant = args[5]
    let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
    let setFront = unsafeBitCast(dlsym(sl, "_SLPSSetFrontProcessWithOptions")!, to: SetFrontFn.self)
    let postRecord = unsafeBitCast(dlsym(sl, "SLPSPostEventRecordTo")!, to: PostFn.self)
    var tpsn = ProcessSerialNumber(), fpsn = ProcessSerialNumber()
    _ = wmGetProcessForPID(tpid, &tpsn); _ = wmGetProcessForPID(fpid, &fpsn)
    func keyRecords(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID) {
        for type: UInt8 in [0x01, 0x02] {
            var e = [UInt8](repeating: 0, count: 0xf8)
            e[0x04] = 0xf8; e[0x08] = type; e[0x3a] = 0x10
            withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e[0x3c + i] = b } }
            for i in 0x20..<0x30 { e[i] = 0xff }
            _ = postRecord(&psn, &e)
        }
    }
    func fInFront() -> Bool {
        let ids = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]])
            .compactMap { ($0[kCGWindowLayer as String] as? Int) == 0 ? $0[kCGWindowNumber as String] as? CGWindowID : nil }
        guard let i = ids.firstIndex(of: fw), let j = ids.firstIndex(of: tw) else { return false }
        return i < j
    }
    func tileBack() { _ = setFront(&tpsn, tw, 0x400); keyRecords(&tpsn, tw) }
    switch variant {
    case "current":
        let app = AXUIElementCreateApplication(fpid); var v: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        let el = ((v as? [AXUIElement]) ?? []).first { var w: CGWindowID = 0; _ = _AXUIElementGetWindow($0, &w); return w == fw }
        if let el { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
        _ = setFront(&fpsn, fw, 0x200); keyRecords(&fpsn, fw)
        if let el { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        usleep(100_000); tileBack()
    case "bare":
        _ = setFront(&fpsn, fw, 0x200); tileBack()
    case "bareWait":
        _ = setFront(&fpsn, fw, 0x200)
        let t0 = DispatchTime.now().uptimeNanoseconds
        while !fInFront() && DispatchTime.now().uptimeNanoseconds - t0 < 150_000_000 { usleep(1000) }
        print("F in front after \(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) ms")
        tileBack()
    case "currentWait":
        let app = AXUIElementCreateApplication(fpid); var v: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        let el = ((v as? [AXUIElement]) ?? []).first { var w: CGWindowID = 0; _ = _AXUIElementGetWindow($0, &w); return w == fw }
        if let el { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
        _ = setFront(&fpsn, fw, 0x200); keyRecords(&fpsn, fw)
        if let el { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        while !fInFront() && DispatchTime.now().uptimeNanoseconds - t0 < 150_000_000 { usleep(1000) }
        print("F in front after \(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) ms")
        tileBack()
    case "keyNow":
        _ = setFront(&fpsn, fw, 0x200); keyRecords(&fpsn, fw); tileBack()
    case "keyWait":
        _ = setFront(&fpsn, fw, 0x200); keyRecords(&fpsn, fw)
        let t0 = DispatchTime.now().uptimeNanoseconds
        while !fInFront() && DispatchTime.now().uptimeNanoseconds - t0 < 150_000_000 { usleep(1000) }
        print("F in front after \(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6) ms")
        tileBack()
    default: print("unknown variant")
    }
    print("done \(variant)")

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

case "pressfocus":
    let (down, up) = keyEvents(args[1], args[2])
    let before = focusedNow()
    let limit = Double(args[3])!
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
    var last = snap()
    for (id, f) in last { print("0.0", id, f, "initial") }
    let t0 = nowMS()
    down.post(tap: .cghidEventTap); usleep(15000); up.post(tap: .cghidEventTap)
    while nowMS() - t0 < limit {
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
if ["press", "pressfocus", "presswatch"].contains(cmd) {
    let src = CGEventSource(stateID: .hidSystemState)
    for key: CGKeyCode in [58, 61, 55, 54, 59, 62, 56, 60] {
        if let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) {
            e.type = .flagsChanged; e.flags = []
            e.post(tap: .cghidEventTap)
        }
    }
}

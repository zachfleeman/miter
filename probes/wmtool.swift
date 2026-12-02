// wmtool — test utilities for driving and observing the desktop. Everything it
// reports comes from the WindowServer or the target app, never from macwm.
//
//   wmtool list                         on-screen normal windows: wid pid owner x y w h
//   wmtool press <keycode> <mods>       synthetic key; mods = none or cmd,alt,ctrl,shift
//   wmtool move <x> <y>                 glide the pointer there (real mouseMoved events)
//   wmtool drag <x1> <y1> <x2> <y2>     press, drag, release
//   wmtool focused <pid>                frontmost pid, and that app's focused/main window
//   wmtool watchnew <owner> <ms>        log new windows of <owner>: uptime-ms wid x y w h alpha
//   wmtool frontmost-to <pid>           make an app frontmost over AX (like Cmd+Tab)
//   wmtool displays                     active display bounds: x y w h

import AppKit
import ApplicationServices
import CoreGraphics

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

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { print("usage: see header"); exit(2) }
let n = args.dropFirst().compactMap(Double.init)

switch cmd {
case "list":
    for w in windowList([.optionOnScreenOnly, .excludeDesktopElements]) where (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = bounds(w)
        print(w[kCGWindowNumber as String]!, w[kCGWindowOwnerPID as String]!, (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_"),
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

case "frontmost-to":
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid_t(args[1])!), kAXFrontmostAttribute as CFString, kCFBooleanTrue)

default:
    print("unknown command \(cmd)"); exit(2)
}

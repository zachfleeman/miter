// focusbench — time focus switching between two windows of (usually) two apps.
//
//   focusbench <pidA> <widA> <pidB> <widB> <trials> <method>
//     method: ax    — AXMain=true + AXRaise + NSRunningApplication.activate()
//                     (AeroSpace's approach)
//             slps  — _SLPSSetFrontProcessWithOptions + 2× SLPSPostEventRecordTo
//                     (rift's make_key_window, yabai/Hammerspoon technique)
//
// For each switch it reports: how long the call took to return, and how long
// until the target is BOTH the front process and the topmost normal window
// (polled via _SLPSGetFrontProcess + CGWindowList ordering, independent of
// the method used).

import AppKit
import ApplicationServices
import Darwin

private let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
private func sym<T>(_ name: String, _: T.Type) -> T {
    guard let p = dlsym(sky, name) else { fatalError("missing \(name)") }
    return unsafeBitCast(p, to: T.self)
}
typealias SetFrontFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
typealias PostRecFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> Int32
typealias GetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> Int32
let _SLPSSetFrontProcessWithOptions = sym("_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
let SLPSPostEventRecordTo = sym("SLPSPostEventRecordTo", PostRecFn.self)
let _SLPSGetFrontProcess = sym("_SLPSGetFrontProcess", GetFrontFn.self)
@_silgen_name("GetProcessForPID")
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

struct Target {
    let pid: pid_t
    let wid: UInt32
    var psn = ProcessSerialNumber()
    let axWindow: AXUIElement
    let app: NSRunningApplication

    init?(pid: pid_t, wid: UInt32) {
        self.pid = pid
        self.wid = wid
        guard GetProcessForPID(pid, &psn) == 0 else { print("setup: GetProcessForPID failed \(pid)"); return nil }
        guard let app = NSRunningApplication(processIdentifier: pid) else { print("setup: no NSRunningApplication \(pid)"); return nil }
        self.app = app
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let wins = value as? [AXUIElement] else { print("setup: AXWindows err=\(err.rawValue) pid=\(pid)"); return nil }
        var hit: AXUIElement?
        for w in wins {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(w, &id) == .success, id == wid { hit = w; break }
        }
        guard let hit else { print("setup: wid \(wid) not among \(wins.count) AX windows of pid \(pid)"); return nil }
        AXUIElementSetMessagingTimeout(hit, 1.0)
        axWindow = hit
    }
}

func focusAX(_ t: Target) {
    AXUIElementSetAttributeValue(t.axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementPerformAction(t.axWindow, kAXRaiseAction as CFString)
    t.app.activate()
}

func focusSLPS(_ t: Target) {
    var psn = t.psn
    var e1 = [UInt8](repeating: 0, count: 0x100)
    e1[0x04] = 0xf8
    e1[0x08] = 0x01
    e1[0x3a] = 0x10
    withUnsafeBytes(of: t.wid.littleEndian) { for (i, b) in $0.enumerated() { e1[0x3c + i] = b } }
    for i in 0x20..<0x30 { e1[i] = 0xff }
    var e2 = e1
    e2[0x08] = 0x02
    _ = _SLPSSetFrontProcessWithOptions(&psn, t.wid, 0x200)
    _ = SLPSPostEventRecordTo(&psn, &e1)
    _ = SLPSPostEventRecordTo(&psn, &e2)
}

func focusRift(_ t: Target) {
    AXUIElementSetAttributeValue(t.axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
    focusSLPS(t)
    AXUIElementPerformAction(t.axWindow, kAXRaiseAction as CFString)
}

let raiseQueue = DispatchQueue(label: "raise")
func focusHybrid(_ t: Target) {
    focusSLPS(t)
    let w = t.axWindow
    raiseQueue.async { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
}

func isFocused(_ t: Target) -> (front: Bool, top: Bool) {
    var cur = ProcessSerialNumber()
    _ = _SLPSGetFrontProcess(&cur)
    let front = cur.highLongOfPSN == t.psn.highLongOfPSN && cur.lowLongOfPSN == t.psn.lowLongOfPSN
    var top = false
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
        if let first = list.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }) {
            top = (first[kCGWindowNumber as String] as? UInt32) == t.wid
        }
    }
    return (front, top)
}

let a = CommandLine.arguments
guard a.count >= 7, let A = Target(pid: pid_t(a[1])!, wid: UInt32(a[2])!),
      let B = Target(pid: pid_t(a[3])!, wid: UInt32(a[4])!) else {
    print("usage/setup failed (pid/wid not found via AX?)"); exit(1)
}
let trials = Int(a[5])!
let method = a[6]
let focus: (Target) -> Void = method == "slps" ? focusSLPS : method == "rift" ? focusRift : method == "hybrid" ? focusHybrid : focusAX

var callUS: [Double] = []
var doneUS: [Double] = []
var frontUS: [Double] = []
var topUS: [Double] = []
var timeouts = 0
var targets = [B, A]
focus(A); usleep(400_000)

for i in 0..<(trials * 2) {
    let t = targets[i % 2]
    let t0 = nowNS()
    focus(t)
    let t1 = nowNS()
    var done: UInt64 = 0, fr: UInt64 = 0, tp: UInt64 = 0
    while nowNS() - t0 < 1_000_000_000 {
        let s = isFocused(t)
        let n = nowNS()
        if s.front && fr == 0 { fr = n }
        if s.top && tp == 0 { tp = n }
        if s.front && s.top { done = n; break }
    }
    if fr > 0 { frontUS.append(Double(fr - t0) / 1e3) }
    if tp > 0 { topUS.append(Double(tp - t0) / 1e3) }
    callUS.append(Double(t1 - t0) / 1e3)
    if done > 0 { doneUS.append(Double(done - t0) / 1e3) } else { timeouts += 1 }
    usleep(250_000)
}

func stats(_ name: String, _ v: [Double]) {
    guard !v.isEmpty else { print("\(name): no samples"); return }
    let s = v.sorted()
    print(String(format: "%@ n=%d med=%.0fus p95=%.0fus max=%.0fus", name, s.count,
                 s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!))
}
print("FOCUS method=\(method) A=\(A.app.localizedName ?? "?") B=\(B.app.localizedName ?? "?")")
stats("  call-returns ", callUS)
stats("  front        ", frontUS)
stats("  top          ", topUS)
stats("  front+top    ", doneUS)
print("  never-focused-within-1s: \(timeouts)")

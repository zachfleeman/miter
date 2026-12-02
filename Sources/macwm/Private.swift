import ApplicationServices
import Darwin

// Private APIs. `_AXUIElementGetWindow` and `GetProcessForPID` link from
// ApplicationServices; the SkyLight process calls only exist in the private
// framework, which the linker can't see, so they are resolved at runtime.

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("GetProcessForPID")
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

enum SkyLight {
    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    typealias SetFrontFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostRecordFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> Int32

    typealias MainConnFn = @convention(c) () -> Int32
    typealias GetBoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private static let mainConnection = sym("SLSMainConnectionID", MainConnFn.self)
    private static let getWindowBounds = sym("SLSGetWindowBounds", GetBoundsFn.self)
    private static let cid: Int32 = mainConnection?() ?? 0

    /// What the WindowServer is actually showing for `wid` (global, top-left
    /// origin — same space as AX). ~12 µs, never touches the app. Verified to
    /// work cross-process with SIP on (reads only).
    static func bounds(_ wid: CGWindowID) -> CGRect? {
        guard let getWindowBounds else { return nil }
        var r = CGRect.zero
        return getWindowBounds(cid, wid, &r) == 0 ? r : nil
    }

    static let setFrontProcess = sym("_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
    static let postEventRecord = sym("SLPSPostEventRecordTo", PostRecordFn.self)

    /// Make `wid` the key window of process `pid` without going through AX.
    /// Measured ~19 ms to frontmost with a tight tail; it does not reliably
    /// raise, which tiled (non-overlapping) windows don't need.
    @discardableResult
    static func makeKeyWindow(pid: pid_t, wid: CGWindowID) -> Bool {
        guard let setFrontProcess, let postEventRecord else { return false }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        // Event-record layout from Hammerspoon issue #370 (also used by yabai, rift).
        var e1 = [UInt8](repeating: 0, count: 0x100)
        e1[0x04] = 0xf8
        e1[0x08] = 0x01
        e1[0x3a] = 0x10
        withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e1[0x3c + i] = b } }
        for i in 0x20..<0x30 { e1[i] = 0xff }
        var e2 = e1
        e2[0x08] = 0x02
        guard setFrontProcess(&psn, wid, 0x200) == 0 else { return false }
        _ = postEventRecord(&psn, &e1)
        _ = postEventRecord(&psn, &e2)
        return true
    }
}

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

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
    nonisolated(unsafe) private static let handle = dlopen(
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

    /// What the WindowServer is showing for `wid` (same coordinates as AX).
    /// Never touches the app. SLS reads work across processes; SLS writes to
    /// other apps' windows are silently ignored, which is why moves go via AX.
    typealias CurrentSpaceFn = @convention(c) (Int32, CFString) -> UInt64
    private static let currentSpace = sym("SLSManagedDisplayGetCurrentSpace", CurrentSpaceFn.self)

    /// The Space each display is showing (a desktop, or a fullscreen app's).
    static func currentSpaces(_ displays: [CGDirectDisplayID]) -> Set<UInt64> {
        guard let currentSpace else { return [] }
        return Set(displays.compactMap { id -> UInt64? in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let str = CFUUIDCreateString(nil, uuid) else { return nil }
            let space = currentSpace(cid, str)
            return space == 0 ? nil : space
        })
    }

    static func bounds(_ wid: CGWindowID) -> CGRect? {
        guard let getWindowBounds else { return nil }
        var r = CGRect.zero
        return getWindowBounds(cid, wid, &r) == 0 ? r : nil
    }

    static let setFrontProcess = sym("_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
    static let postEventRecord = sym("SLPSPostEventRecordTo", PostRecordFn.self)

    /// Tell an app its key window changed (event type 0x0d: subtype 2 = `wid`
    /// resigned key, 1 = `wid` became key), as yabai does to switch between one
    /// app's windows without making the target main, which raises it.
    @discardableResult
    static func postKeyChange(pid: pid_t, wid: CGWindowID, becameKey: Bool) -> Bool {
        guard let postEventRecord else { return false }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        var e = [UInt8](repeating: 0, count: 0xf8)
        e[0x04] = 0xf8; e[0x08] = 0x0d; e[0x8a] = becameKey ? 0x01 : 0x02
        withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e[0x3c + i] = b } }
        return postEventRecord(&psn, &e) == 0
    }

    /// Make `wid` the key window of process `pid`. `raising: false` activates
    /// its app without bringing any window forward (kCPSNoWindows), which keeps
    /// a floating window raised just before still in front of it.
    @discardableResult
    static func makeKeyWindow(pid: pid_t, wid: CGWindowID, raising: Bool = true) -> Bool {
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
        guard setFrontProcess(&psn, wid, raising ? 0x200 : 0x400) == 0 else { return false }
        _ = postEventRecord(&psn, &e1)
        _ = postEventRecord(&psn, &e2)
        return true
    }
}

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

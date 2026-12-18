import AppKit
import ApplicationServices
import Darwin

// Private APIs. SkyLight calls are resolved at runtime (the linker can't see that framework).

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

    typealias QueryFn = @convention(c) (Int32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    typealias CopyFn = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    typealias AdvanceFn = @convention(c) (CFTypeRef) -> Bool
    typealias RadiiFn = @convention(c) (CFTypeRef) -> CGSize   // two doubles, returned in d0/d1
    private static let query = sym("SLSWindowQueryWindows", QueryFn.self)
    private static let copyWindows = sym("SLSWindowQueryResultCopyWindows", CopyFn.self)
    private static let advance = sym("SLSWindowIteratorAdvance", AdvanceFn.self)
    private static let radii = sym("SLSWindowIteratorGetResolvedCornerRadii", RadiiFn.self)

    /// The corner radius the WindowServer draws `wid` with (16 for app windows on macOS 27).
    static func cornerRadius(_ wid: CGWindowID) -> CGFloat? {
        guard let query, let copyWindows, let advance, let radii,
              let q = query(cid, [wid] as CFArray, 0)?.takeRetainedValue(),
              let it = copyWindows(q)?.takeRetainedValue(), advance(it) else { return nil }
        let r = radii(it).width
        return r.isFinite && r > 0 && r < 64 ? r : nil
    }

    /// The WindowServer's frame for `wid` (AX coordinates). Read-only; never touches the app.
    typealias CurrentSpaceFn = @convention(c) (Int32, CFString) -> UInt64
    private static let currentSpace = sym("SLSManagedDisplayGetCurrentSpace", CurrentSpaceFn.self)

    typealias SpaceTypeFn = @convention(c) (Int32, UInt64) -> Int32
    private static let spaceType = sym("SLSSpaceGetType", SpaceTypeFn.self)

    /// Is this Space a desktop (not a fullscreen app's)? True when it can't be told.
    static func isDesktop(_ space: UInt64) -> Bool { spaceType.map { $0(cid, space) == 0 } ?? true }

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

    typealias GetLevelFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private static let getWindowLevel = sym("SLSGetWindowLevel", GetLevelFn.self)

    /// The window level of `wid` (0 normal, 3 floating, 8 modal panel).
    static func level(_ wid: CGWindowID) -> Int? {
        guard let getWindowLevel else { return nil }
        var level: Int32 = 0
        return getWindowLevel(cid, wid, &level) == 0 ? Int(level) : nil
    }

    static let setFrontProcess = sym("_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
    typealias GetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> Int32
    private static let getFrontProcess = sym("_SLPSGetFrontProcess", GetFrontFn.self)

    /// Is `pid` the app in front, as the WindowServer has it? Safe on any thread.
    static func isFrontProcess(_ pid: pid_t) -> Bool {
        var front = ProcessSerialNumber(), mine = ProcessSerialNumber()
        guard let getFrontProcess, getFrontProcess(&front) == 0, GetProcessForPID(pid, &mine) == 0 else {
            return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        return front.highLongOfPSN == mine.highLongOfPSN && front.lowLongOfPSN == mine.lowLongOfPSN
    }
    static let postEventRecord = sym("SLPSPostEventRecordTo", PostRecordFn.self)

    /// Make `wid` key in `pid` (front process + two make-key records).
    @discardableResult
    static func makeKeyWindow(pid: pid_t, wid: CGWindowID) -> Bool {
        guard let setFrontProcess, let postEventRecord else { return false }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        // Event-record layout from Hammerspoon issue #370.
        var e1 = [UInt8](repeating: 0, count: 0x100)
        e1[0x04] = 0xf8
        e1[0x08] = 0x01
        e1[0x3a] = 0x10
        withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e1[0x3c + i] = b } }
        for i in 0x20..<0x30 { e1[i] = 0xff }
        var e2 = e1
        e2[0x08] = 0x02
        guard setFrontProcess(&psn, wid, 0x200) == 0 else { return false }   // kCPSUserGenerated
        _ = postEventRecord(&psn, &e1)
        _ = postEventRecord(&psn, &e2)
        return true
    }
}

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

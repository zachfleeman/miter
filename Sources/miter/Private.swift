import AppKit
@preconcurrency import ApplicationServices
import CMiterRuntime
import Darwin

// Private APIs. SkyLight calls are resolved at runtime (the linker can't see that framework).

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("GetProcessForPID")
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

/// Accessibility permission checks. On macOS 27.3+, Apple introduced per-app Accessibility grants,
/// so `AXIsProcessTrusted()` returns true even if only a single app was allowed; checking
/// `kAXTrustedCheckTargetAllApplications` verifies full window-manager access.
enum AXTrust {
    static func isTrustedForAllApps(prompt: Bool = false) -> Bool {
        if #available(macOS 27.3, *) {
            var opts: [String: Any] = [
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications
            ]
            if prompt {
                opts[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] = true
            }
            return AXIsProcessTrustedWithOptions(opts as CFDictionary)
        }
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }
}

/// Private `HIServices` Accessibility entry points resolved once via `dlsym`.
enum HIServices {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices", RTLD_LAZY)

    typealias CopyHierarchyFn = @convention(c) (AXUIElement, CFArray, CFDictionary?, UnsafeMutablePointer<CFTypeRef?>) -> AXError
    typealias AddNotificationAsyncFn = @convention(c) (AXObserver, AXUIElement, CFString, UnsafeMutableRawPointer?) -> AXError

    /// Single-IPC attribute hierarchy fetch (`AXCHAA`, `AXCHMD`, `AXCHRE`).
    static let copyHierarchy: CopyHierarchyFn? =
        handle.flatMap { dlsym($0, "AXUIElementCopyHierarchy") }.map { unsafeBitCast($0, to: CopyHierarchyFn.self) }

    /// Asynchronous variant of `AXObserverAddNotification` (identical 4-arg ABI, `sync = 0`).
    static let addNotificationAsync: AddNotificationAsyncFn? =
        handle.flatMap { dlsym($0, "AXObserverAddNotificationAsync") }.map { unsafeBitCast($0, to: AddNotificationAsyncFn.self) }
}

enum SkyLight {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    typealias SetFrontFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostRecordFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> Int32
    typealias ShowHideFn = @convention(c) (UnsafePointer<ProcessSerialNumber>) -> Int32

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

    typealias ConstraintsFn = @convention(c) (CFTypeRef, UnsafeMutablePointer<CGSize>, UnsafeMutablePointer<CGSize>, UnsafeMutablePointer<CGSize>) -> Void
    private static let constraints = sym("SLSWindowIteratorGetConstraints", ConstraintsFn.self)

    /// Reads a window's size limits (`NSWindow` min/max) and resolved corner radius in a single
    /// `SLSWindowQueryWindows` iterator (~0.24 ms total; call off-main).
    static func windowMetadata(_ wid: CGWindowID) -> (min: CGSize?, max: CGSize?, corner: CGFloat?)? {
        os_unfair_lock_lock(&queryCidLock)
        defer { os_unfair_lock_unlock(&queryCidLock) }
        guard let query, let copyWindows, let advance, queryCid != 0,
              let q = query(queryCid, [wid] as CFArray, 0)?.takeRetainedValue(),
              let it = copyWindows(q)?.takeRetainedValue(), advance(it) else { return nil }
        var minOut: CGSize? = nil
        var maxOut: CGSize? = nil
        if let constraints {
            var mn = CGSize.zero, mx = CGSize.zero, cur = CGSize.zero
            constraints(it, &mn, &mx, &cur)
            if mn.width.isFinite, mn.height.isFinite, mn.width >= 0, mn.height >= 0, mn.width < 100_000, mn.height < 100_000,
               mn.width > 1 || mn.height > 1 || mx.width < 100_000 || mx.height < 100_000 {
                minOut = mn
                maxOut = mx
            }
        }
        var cornerOut: CGFloat? = nil
        if let radii {
            let r = radii(it).width
            if r.isFinite && r > 0 && r < 64 { cornerOut = r }
        }
        return (minOut, maxOut, cornerOut)
    }

    /// The minimum and maximum frame size the app gives the WindowServer for `wid` (NSWindow
    /// minSize/maxSize, content limits, Auto Layout's), nil if it gives none. A maximum of 100000
    /// means none. Limits an app enforces only while resizing aren't here. ~0.24 ms: not on main.
    static func sizeLimits(_ wid: CGWindowID) -> (min: CGSize, max: CGSize)? {
        guard let meta = windowMetadata(wid), let mn = meta.min, let mx = meta.max else { return nil }
        return (mn, mx)
    }

    /// The corner radius the WindowServer draws `wid` with (16 for app windows on macOS 27).
    static func cornerRadius(_ wid: CGWindowID) -> CGFloat? {
        windowMetadata(wid)?.corner
    }

    /// The WindowServer's frame for `wid` (AX coordinates). Read-only; never touches the app.
    typealias CurrentSpaceFn = @convention(c) (Int32, CFString) -> UInt64
    private static let currentSpace = sym("SLSManagedDisplayGetCurrentSpace", CurrentSpaceFn.self)

    typealias SpaceTypeFn = @convention(c) (Int32, UInt64) -> Int32
    private static let spaceType = sym("SLSSpaceGetType", SpaceTypeFn.self)

    typealias IsOrderedInFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Bool>) -> Int32
    private static let windowIsOrderedIn = sym("SLSWindowIsOrderedIn", IsOrderedInFn.self)

    typealias NewConnFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32
    private static let newConnection = sym("SLSNewConnection", NewConnFn.self)
    nonisolated(unsafe) private static var queryCidLock = os_unfair_lock()
    nonisolated(unsafe) private static var listQueryLock = os_unfair_lock()

    /// Dedicated SkyLight query connection for off-main `isOrderedIn`/`windowMetadata`: never touches
    /// `SLSMainConnection` (`mainCid`) locks or `lastSLSCATransaction` (never has transactions committed on it).
    private static let queryCid: Int32 = {
        var c: Int32 = 0
        if let newConnection, newConnection(0, &c) == 0, c != 0 { return c }
        return cid
    }()

    /// Dedicated SkyLight connection for window-list reads (`onScreenWindowList` / `allWindowIDs`).
    private static let listCid: Int32 = {
        var c: Int32 = 0
        if let newConnection, newConnection(0, &c) == 0, c != 0 { return c }
        return queryCid
    }()

    typealias GetWindowListWithTagsFn = @convention(c) (
        Int32, Int32, Int32,
        UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>,
        Int32, UnsafePointer<UInt64>, UnsafePointer<UInt64>, Int32
    ) -> Int32
    typealias GetWindowListFn = @convention(c) (
        Int32, Int32, Int32,
        UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>
    ) -> Int32
    private static let getWindowListWithTags = sym("SLSGetWindowListWithTags", GetWindowListWithTagsFn.self)
    private static let getWindowList = sym("SLSGetWindowList", GetWindowListFn.self)

    /// On-screen windows front-to-back via `SLSGetWindowListWithTags(listCid, ..., options: 1)` (~0.35 ms),
    /// NEVER `CGWindowListCopyWindowInfo` or `SLSGetOnScreenWindowList` (disassembly 27.3.1: both call
    /// `SLSMainConnection` + `SLSConnectionSynchronizeSLSCATransaction` while holding `mainCid`'s lock,
    /// inverting with main's `CA::Transaction` into ~3 s stalls; whereas `SLSGetWindowListWithTags` goes
    /// straight to `CGSGetConnectionPortById(listCid)` -> `_CGSGetWindowListWithTags` with zero `mainCid`
    /// sync, exact on-screen/Space filtering, and includes Miter's own raw SkyLight border windows).
    nonisolated static func onScreenWindowList(layers: Set<Int>? = nil) -> [(wid: CGWindowID, pid: pid_t, layer: Int)] {
        guard let getWindowListWithTags, let getWindowLevel, let getWindowOwner, let connectionGetPID,
              listCid != 0 else { return [] }
        let sharedWithQuery = listCid == queryCid
        if sharedWithQuery { os_unfair_lock_lock(&queryCidLock) } else { os_unfair_lock_lock(&listQueryLock) }
        var rawWids: [UInt32] = []
        var setTags: UInt64 = 0, clearTags: UInt64 = 0
        for cap in [512, 4096] {
            var buf = [UInt32](repeating: 0, count: cap)
            var count: Int32 = 0
            let rc = buf.withUnsafeMutableBufferPointer { ptr in
                getWindowListWithTags(listCid, 0, Int32(cap), ptr.baseAddress!, &count, 1, &setTags, &clearTags, 64)
            }
            guard rc == 0 else { break }
            let n = min(max(0, Int(count)), cap)
            if n < cap || cap == 4096 {
                rawWids = Array(buf.prefix(n))
                break
            }
        }
        var filtered: [(wid: CGWindowID, ownerCid: Int32, layer: Int)] = []
        filtered.reserveCapacity(min(rawWids.count, 32))
        for wid in rawWids {
            var lvl: Int32 = 0
            guard getWindowLevel(listCid, wid, &lvl) == 0 else { continue }
            let layer = Int(lvl)
            if let layers, !layers.contains(layer) { continue }
            var ownerCid: Int32 = 0
            guard getWindowOwner(listCid, wid, &ownerCid) == 0, ownerCid != 0 else { continue }
            filtered.append((wid: wid, ownerCid: ownerCid, layer: layer))
        }
        if sharedWithQuery { os_unfair_lock_unlock(&queryCidLock) } else { os_unfair_lock_unlock(&listQueryLock) }
        var out: [(wid: CGWindowID, pid: pid_t, layer: Int)] = []
        out.reserveCapacity(filtered.count)
        for item in filtered {
            var pid: pid_t = 0
            if connectionGetPID(item.ownerCid, &pid) == 0, pid > 0 {
                out.append((wid: item.wid, pid: pid, layer: item.layer))
            }
        }
        return out
    }

    /// All existing windows (on-screen, hidden-in-Space, minimized) in `layers` via `SLSGetWindowList`
    /// on dedicated `listCid` (disassembly 27.3.1: zero `SLSMainConnection` / zero `mainCid` sync).
    nonisolated static func allWindowIDs(layers: Set<Int>) -> Set<CGWindowID> {
        guard let getWindowList, let getWindowLevel, listCid != 0 else { return [] }
        let sharedWithQuery = listCid == queryCid
        if sharedWithQuery { os_unfair_lock_lock(&queryCidLock) } else { os_unfair_lock_lock(&listQueryLock) }
        defer { if sharedWithQuery { os_unfair_lock_unlock(&queryCidLock) } else { os_unfair_lock_unlock(&listQueryLock) } }
        var rawWids: [UInt32] = []
        for cap in [512, 4096] {
            var buf = [UInt32](repeating: 0, count: cap)
            var count: Int32 = 0
            let rc = buf.withUnsafeMutableBufferPointer { ptr in
                getWindowList(listCid, 0, Int32(cap), ptr.baseAddress!, &count)
            }
            guard rc == 0 else { break }
            let n = min(max(0, Int(count)), cap)
            if n < cap || cap == 4096 {
                rawWids = Array(buf.prefix(n))
                break
            }
        }
        var out = Set<CGWindowID>()
        out.reserveCapacity(min(rawWids.count, 128))
        for wid in rawWids {
            var lvl: Int32 = 0
            if getWindowLevel(listCid, wid, &lvl) == 0, layers.contains(Int(lvl)) {
                out.insert(wid)
            }
        }
        return out
    }

    typealias GetOwnerFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    typealias ConnPIDFn = @convention(c) (Int32, UnsafeMutablePointer<pid_t>) -> Int32
    private static let getWindowOwner = sym("SLSGetWindowOwner", GetOwnerFn.self)
    private static let connectionGetPID = sym("SLSConnectionGetPID", ConnPIDFn.self)

    /// True when WindowServer has `wid` ordered into the on-screen scene (~17 µs, zero app IPC).
    /// Also maps `wid` into `queryCid`'s SkyLight client table so subsequent `SkyLight.bounds` reads
    /// (routed to the same `queryCid`) hit shared memory (~0.7 µs instead of 25–58 µs Mach RPC).
    static func isOrderedIn(_ wid: CGWindowID) -> Bool? {
        guard let windowIsOrderedIn, queryCid != 0 else { return nil }
        os_unfair_lock_lock(&queryCidLock)
        defer { os_unfair_lock_unlock(&queryCidLock) }
        var ordered = false
        return windowIsOrderedIn(queryCid, wid, &ordered) == 0 ? ordered : nil
    }

    /// Maps `wid` into this process's SkyLight shared-memory table once off-main so subsequent
    /// `SLSGetWindowBounds` calls drop from 25–58 µs RPC to ~0.7 µs shared-memory reads.
    static func primeWindowMapping(_ wid: CGWindowID) {
        _ = isOrderedIn(wid)
    }

    struct RefreshTiming: Sendable {
        let priorVBLNS: UInt64
        let intervalNS: UInt64
    }

    typealias GetRefreshTimingFn = @convention(c) (CGDirectDisplayID) -> miter_refresh_timing_t
    private static let getRefreshTiming = sym("SLSDisplayGetRefreshTiming", GetRefreshTimingFn.self)

    private static let machTimebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    /// Live per-display vblank clock (`SLSDisplayGetRefreshTiming`, ~0.17 µs, no display link needed).
    /// Extrapolates `priorVBL` forward by `intervalNS` when idle so phase math stays accurate to ~11 µs
    /// on 60 / 120 / 240 Hz displays.
    static func refreshTiming(_ displayID: CGDirectDisplayID) -> RefreshTiming? {
        guard let getRefreshTiming else { return nil }
        let raw = getRefreshTiming(displayID)
        guard raw.delta > 0, machTimebase.denom > 0 else { return nil }
        let numer = UInt64(machTimebase.numer)
        let denom = UInt64(machTimebase.denom)
        let intervalNS = raw.delta &* numer / denom
        let priorNS = raw.priorVBL &* numer / denom
        guard intervalNS >= 1_000_000, intervalNS <= 100_000_000 else { return nil }
        return RefreshTiming(priorVBLNS: priorNS, intervalNS: intervalNS)
    }

    /// Optimal send phase offset after vblank (in nanoseconds) for a display's live refresh interval:
    /// - 120 Hz (8.33 ms): `1.33 ms`; 100 Hz (10.0 ms): `3.00 ms` (previously measured sweeps)
    /// -  60 Hz (16.7 ms): `2.00 ms` (27.3.1 cross-app phase sweep: `4.17 ms` was worst with 31.9% tornVBL
    ///   and 20.8% halfVBL vs 18.0% tornVBL at `vbl + 2 ms`, matching `AppWorker` golden ingest window).
    /// - 144 Hz (6.94 ms): `1.00 ms`; 240 Hz (4.17 ms): `0.83 ms`.
    static func optimalSendPhaseNS(for intervalNS: UInt64) -> UInt64 {
        if intervalNS >= 13_000_000 {
            return min(2_000_000, UInt64(Double(intervalNS) * 0.12))
        } else if intervalNS >= 9_000_000 {
            return intervalNS &- 7_000_000
        } else if intervalNS >= 6_500_000 {
            return max(1_000_000, intervalNS &- 7_000_000)
        } else {
            return max(700_000, UInt64(Double(intervalNS) * 0.20))
        }
    }

    /// Sleeps until `targetNS` (`CLOCK_UPTIME_RAW`) using `mach_wait_until` (~5 µs wakeup jitter).
    static func sleepUntilUptimeNS(_ targetNS: UInt64) {
        let cur = nowNS()
        guard targetNS > cur, machTimebase.numer > 0 else { return }
        let deltaNS = min(targetNS &- cur, 100_000_000)
        let ticks = (deltaNS &* UInt64(machTimebase.denom)) / UInt64(machTimebase.numer)
        _ = mach_wait_until(mach_absolute_time() &+ ticks)
    }

    /// Promotes the current thread to macOS Real-Time (`THREAD_TIME_CONSTRAINT_POLICY`) for sub-15 µs
    /// animation wakeup precision (succeeds unprivileged with SIP on).
    @discardableResult
    static func promoteCurrentThreadRT(periodNS: UInt64, computationNS: UInt64 = 1_000_000, constraintNS: UInt64 = 2_500_000) -> Bool {
        guard machTimebase.numer > 0 else { return false }
        let toTicks: (UInt64) -> UInt32 = { ns in
            UInt32(min(UInt64(UInt32.max), (ns &* UInt64(machTimebase.denom)) / UInt64(machTimebase.numer)))
        }
        var policy: (UInt32, UInt32, UInt32, boolean_t) = (
            toTicks(max(2_000_000, periodNS)),
            toTicks(computationNS),
            toTicks(max(computationNS, constraintNS)),
            1
        )
        return withUnsafeMutablePointer(to: &policy) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: 4) { ip in
                // pthread_mach_thread_np returns a non-owned cached send right (mach_thread_self would leak +1).
                thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), ip, 4) == KERN_SUCCESS
            }
        }
    }

    /// Nanoseconds from `now` until the next `vblank + phaseNS` window on `displayID`.
    static func delayToNextPhaseNS(displayID: CGDirectDisplayID, phaseNS: UInt64? = nil) -> UInt64? {
        guard let timing = refreshTiming(displayID) else { return nil }
        let interval = timing.intervalNS
        let targetPhase = phaseNS ?? optimalSendPhaseNS(for: interval)
        let now = nowNS()
        let anchor = timing.priorVBLNS
        let elapsed = now >= anchor ? (now - anchor) : 0
        let posInFrame = elapsed % interval
        if posInFrame <= targetPhase {
            return targetPhase - posInFrame
        }
        return (interval - posInFrame) + targetPhase
    }

    /// Remaining nanoseconds until the next vblank on `displayID` and the live refresh interval.
    static func remainingToVBLNS(displayID: CGDirectDisplayID) -> (remainingNS: UInt64, intervalNS: UInt64)? {
        guard let timing = refreshTiming(displayID) else { return nil }
        let interval = timing.intervalNS
        let now = nowNS()
        let elapsed = now >= timing.priorVBLNS ? (now - timing.priorVBLNS) : 0
        let pos = elapsed % interval
        return (interval - pos, interval)
    }

    /// Next vblank timestamp on `displayID` that a write submitted now can still make
    /// (at least `leadNS` from now), plus the live refresh interval.
    static func nextPresentNS(displayID: CGDirectDisplayID, leadNS: UInt64 = 2_000_000) -> (presentNS: UInt64, intervalNS: UInt64)? {
        guard let timing = refreshTiming(displayID) else { return nil }
        let interval = timing.intervalNS
        let now = nowNS()
        let anchor = timing.priorVBLNS
        let elapsed = now >= anchor ? (now - anchor) : 0
        let k = (elapsed / interval) + 1
        var nextVBL = anchor &+ k &* interval
        if nextVBL <= now &+ leadNS {
            nextVBL &+= interval
        }
        return (nextVBL, interval)
    }

    typealias IsUnresponsiveFn = @convention(c) (Int32, UnsafePointer<ProcessSerialNumber>) -> Bool
    private static let isAppUnresponsiveFn = sym("SLSEventIsAppUnresponsive", IsUnresponsiveFn.self)

    /// Fast (~11 µs) WindowServer hung-app check (`SLSEventIsAppUnresponsive`).
    static func isAppUnresponsive(pid: pid_t) -> Bool {
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        return isAppUnresponsive(psn: psn)
    }

    static func isAppUnresponsive(psn: ProcessSerialNumber) -> Bool {
        guard let isAppUnresponsiveFn, cid != 0 else { return false }
        var p = psn
        return isAppUnresponsiveFn(cid, &p)
    }

    typealias GetConnForPSNFn = @convention(c) (Int32, UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<Int32>) -> Int32
    typealias CopyConnPropFn = @convention(c) (Int32, Int32, CFString, UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> Int32
    private static let getConnForPSN = sym("SLSGetConnectionIDForPSN", GetConnForPSNFn.self)
    private static let copyConnProperty = sym("SLSCopyConnectionProperty", CopyConnPropFn.self)

    nonisolated(unsafe) private static var ownerCidCache: [pid_t: Int32] = [:]

    static func forgetOwnerConnection(for pid: pid_t) {
        os_unfair_lock_lock(&cacheLock)
        ownerCidCache.removeValue(forKey: pid)
        os_unfair_lock_unlock(&cacheLock)
    }

    /// True when Miter's own process currently has a menu bar menu open (zero PSN/connection lookup).
    static func isSelfMenuBarTracking() -> Bool {
        guard let copyConnProperty, cid != 0 else { return false }
        var out: Unmanaged<CFTypeRef>?
        guard copyConnProperty(cid, cid, "kSLMenuBarTrackingIsActive" as CFString, &out) == 0,
              let val = out?.takeRetainedValue() else { return false }
        if let s = val as? String { return !s.isEmpty }
        if let b = val as? Bool { return b }
        return true
    }

    /// True when `pid` currently has a menu bar menu open (~6 µs cached, stops `focus_follows_mouse` from closing menus).
    static func isMenuBarTracking(pid: pid_t) -> Bool {
        guard let copyConnProperty, cid != 0 else { return false }
        if pid == getpid() { return isSelfMenuBarTracking() }
        os_unfair_lock_lock(&cacheLock)
        var ownerCid = ownerCidCache[pid] ?? 0
        os_unfair_lock_unlock(&cacheLock)
        if ownerCid == 0 {
            guard let getConnForPSN else { return false }
            var psn = ProcessSerialNumber()
            guard GetProcessForPID(pid, &psn) == 0 else { return false }
            guard getConnForPSN(cid, &psn, &ownerCid) == 0, ownerCid != 0 else { return false }
            os_unfair_lock_lock(&cacheLock)
            ownerCidCache[pid] = ownerCid
            os_unfair_lock_unlock(&cacheLock)
        }
        var out: Unmanaged<CFTypeRef>?
        let err = copyConnProperty(cid, ownerCid, "kSLMenuBarTrackingIsActive" as CFString, &out)
        if err != 0 {
            os_unfair_lock_lock(&cacheLock)
            if ownerCidCache[pid] == ownerCid { ownerCidCache.removeValue(forKey: pid) }
            os_unfair_lock_unlock(&cacheLock)
            return false
        }
        guard let val = out?.takeRetainedValue() else { return false }
        if let s = val as? String { return !s.isEmpty }
        if let b = val as? Bool { return b }
        return true
    }

    typealias HitTestWindowFn = @convention(c) (Int32, CGPoint) -> Unmanaged<AnyObject>?
    private static let routingRecords = sym("SLSCopyWindowRoutingRecordsForScreenLocation", HitTestWindowFn.self)

    /// WindowServer's click-through-aware hit-test target window ID at `point` (~37 µs measured).
    /// Verified 27.3.1: `SLSCopyWindowRoutingRecordsForScreenLocation` returns a CFDictionary
    /// `{"WindowID": <number>, "Routing Records": [...]}` (NOT a CFArray — casting to CFArray fails).
    /// Excludes click-through overlays (returns the underlying window's `wid`) and returns the
    /// overlay's own `wid` when that overlay receives mouse events at `point`.
    static func hitTestWindowID(at point: CGPoint) -> CGWindowID? {
        guard let routingRecords, cid != 0,
              let obj = routingRecords(cid, point)?.takeRetainedValue(),
              let dict = obj as? [String: Any] else { return nil }
        return (dict["WindowID"] as? NSNumber)?.uint32Value
    }

    typealias SetBrightnessFn = @convention(c) (Int32, UnsafePointer<UInt32>, UnsafePointer<Float>, Int) -> Int32
    private static let setBrightnessFn = sym("SLSSetWindowListBrightness", SetBrightnessFn.self)

    /// Native WindowServer per-window brightness (`-1.0` black, `0.0` normal, `1.0` bright).
    /// NOTE: Persists across caller crashes (`SIGKILL`), so callers MUST journal dimmed IDs for crash recovery.
    @discardableResult
    static func setWindowListBrightness(_ entries: [(CGWindowID, Float)]) -> Bool {
        guard let setBrightnessFn, cid != 0, !entries.isEmpty else { return false }
        var wids = entries.map(\.0)
        var levels = entries.map(\.1)
        return setBrightnessFn(cid, &wids, &levels, entries.count) == 0
    }

    typealias UpdateInfoBlock = @convention(block) (CFDictionary) -> Void
    typealias RegisterUpdateInfoFn = @convention(c) (UpdateInfoBlock) -> Void
    typealias UnregisterUpdateInfoFn = @convention(c) () -> Void
    private static let registerUpdateInfoFn = sym("SLSRegisterUpdateInformationHandler", RegisterUpdateInfoFn.self)
    private static let unregisterUpdateInfoFn = sym("SLSUnregisterUpdateInformationHandler", UnregisterUpdateInfoFn.self)

    /// Registers WindowServer's per-display-update telemetry handler (`ExpectedVBLTime`, `FrameDropped`, etc.).
    /// Use only for benchmarks/diagnostics because WindowServer does extra per-frame work while registered.
    static func registerUpdateInfoHandler(_ handler: @escaping UpdateInfoBlock) -> Bool {
        guard let registerUpdateInfoFn else { return false }
        registerUpdateInfoFn(handler)
        return true
    }

    static func unregisterUpdateInfoHandler() {
        unregisterUpdateInfoFn?()
    }

    /// Owning PID of `wid` directly from WindowServer (~20 µs, no `CGWindowListCopyWindowInfo`).
    static func ownerPID(_ wid: CGWindowID) -> pid_t? {
        guard let getWindowOwner, let connectionGetPID, queryCid != 0 else { return nil }
        var ownerCid: Int32 = 0
        os_unfair_lock_lock(&queryCidLock)
        let ok = getWindowOwner(queryCid, wid, &ownerCid)
        os_unfair_lock_unlock(&queryCidLock)
        guard ok == 0, ownerCid != 0 else { return nil }
        var pid: pid_t = 0
        return connectionGetPID(ownerCid, &pid) == 0 && pid > 0 ? pid : nil
    }

    nonisolated(unsafe) private static var cacheLock = os_unfair_lock()
    nonisolated(unsafe) private static var uuidCache: [CGDirectDisplayID: CFString] = [:]
    nonisolated(unsafe) private static var spaceCache: [CGDirectDisplayID: (space: UInt64, at: UInt64)] = [:]

    /// Clears cached display UUIDs and current-Space IDs (on display/Space/screen changes).
    static func invalidateSpacesCache(clearUUIDs: Bool = false) {
        os_unfair_lock_lock(&cacheLock)
        spaceCache.removeAll()
        if clearUUIDs { uuidCache.removeAll() }
        os_unfair_lock_unlock(&cacheLock)
    }

    static func displayUUIDString(_ id: CGDirectDisplayID) -> String? {
        cachedUUID(id) as String?
    }

    private static func cachedUUID(_ id: CGDirectDisplayID) -> CFString? {
        os_unfair_lock_lock(&cacheLock)
        if let hit = uuidCache[id] { os_unfair_lock_unlock(&cacheLock); return hit }
        os_unfair_lock_unlock(&cacheLock)
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let str = CFUUIDCreateString(nil, uuid) else { return nil }
        os_unfair_lock_lock(&cacheLock)
        uuidCache[id] = str
        os_unfair_lock_unlock(&cacheLock)
        return str
    }

    /// Is this Space a desktop (not a fullscreen app's)? True when it can't be told.
    static func isDesktop(_ space: UInt64) -> Bool { spaceType.map { $0(cid, space) == 0 } ?? true }

    /// The Space each display is showing (event-invalidated on Space/display/wake changes, 5 s fallback TTL).
    static func currentSpaces(_ displays: [CGDirectDisplayID]) -> Set<UInt64> {
        guard let currentSpace else { return [] }
        let now = nowNS()
        let ttl: UInt64 = 5_000_000_000
        var out = Set<UInt64>()
        for id in displays {
            os_unfair_lock_lock(&cacheLock)
            let cached = spaceCache[id]
            os_unfair_lock_unlock(&cacheLock)
            if let cached, now &- cached.at < ttl {
                if cached.space != 0 { out.insert(cached.space) }
                continue
            }
            guard let str = cachedUUID(id) else { continue }
            let space = currentSpace(cid, str)
            os_unfair_lock_lock(&cacheLock)
            spaceCache[id] = (space, now)
            os_unfair_lock_unlock(&cacheLock)
            if space != 0 { out.insert(space) }
        }
        return out
    }

    static func bounds(_ wid: CGWindowID) -> CGRect? {
        // Same `queryCid` table primed by `isOrderedIn`/`primeWindowMapping` (warm ~0.7 µs shared-memory hit),
        // and never touches `mainCid` locks when called off-main on worker queues.
        guard let getWindowBounds, queryCid != 0 else { return nil }
        os_unfair_lock_lock(&queryCidLock)
        defer { os_unfair_lock_unlock(&queryCidLock) }
        var r = CGRect.zero
        return getWindowBounds(queryCid, wid, &r) == 0 ? r : nil
    }

    typealias GetLevelFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private static let getWindowLevel = sym("SLSGetWindowLevel", GetLevelFn.self)

    /// The window level of `wid` (0 normal, 3 floating, 8 modal panel).
    static func level(_ wid: CGWindowID) -> Int? {
        guard let getWindowLevel, queryCid != 0 else { return nil }
        os_unfair_lock_lock(&queryCidLock)
        defer { os_unfair_lock_unlock(&queryCidLock) }
        var level: Int32 = 0
        return getWindowLevel(queryCid, wid, &level) == 0 ? Int(level) : nil
    }

    static let setFrontProcess = sym("_SLPSSetFrontProcessWithOptions", SetFrontFn.self)
    private static let postShowReq = sym("SLPSPostShowReq", ShowHideFn.self)

    /// Direct WindowServer show (`_CGSAppShowHideOp`, ~0.17 ms call, zero `launchservicesd` XPC).
    @discardableResult
    static func showProcess(pid: pid_t) -> Bool {
        guard let postShowReq else { return false }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        return postShowReq(&psn) == 0
    }

    /// Fast (~0.4 ms) user-generated process activation without `NSRunningApplication.activate()`'s 3-18 ms main-thread block.
    /// Flags (disassembled 27.3): `0x200` user-generated, `0x400` no windows, `0x800` don't unhide.
    @discardableResult
    static func activateProcess(pid: pid_t, wid: CGWindowID = 0, dontUnhide: Bool = false, noWindows: Bool = false) -> Bool {
        guard let setFrontProcess else { return false }
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        var opts: UInt32 = 0x200
        if noWindows { opts |= 0x400 }
        if dontUnhide { opts |= 0x800 }
        return setFrontProcess(&psn, wid, opts) == 0
    }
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
        var psn = ProcessSerialNumber()
        guard GetProcessForPID(pid, &psn) == 0 else { return false }
        return makeKeyWindow(psn: psn, wid: wid)
    }

    /// Call `_SLPSSetFrontProcessWithOptions` only (pass `wid = 0` on cross-app parallel focus so
    /// AppKit's `_handleActivatedEvent:` skips `_setMouseActivationInProgress:YES` and promotes the
    /// `AXMain`-primed window immediately without waiting for `SetFront` to return).
    @discardableResult
    static func setFrontProcessOnly(psn: ProcessSerialNumber, wid: CGWindowID, dontUnhide: Bool = false) -> Bool {
        guard let setFrontProcess else { return false }
        var psn = psn
        let opts: UInt32 = dontUnhide ? (0x200 | 0x800) : 0x200
        return setFrontProcess(&psn, wid, opts) == 0
    }

    /// Post the two `0x120`-byte `SLSEventRecord` make-key events (`kCGEventLeftMouseDown`/`Up` at
    /// `-1,000,000`, `NX_NONCOALESCEDMASK`) to `psn` for `wid`.
    @discardableResult
    static func postMakeKeyRecords(psn: ProcessSerialNumber, wid: CGWindowID) -> Bool {
        guard let postEventRecord else { return false }
        var psn = psn
        // `_SLEventRecordCreateData` reads a full 0x120-byte `SLSEventRecord`; allocate 0x120 bytes
        // (legacy header length field at +0x04 remains 0xf8).
        var e1 = [UInt8](repeating: 0, count: 0x120)
        e1[0x04] = 0xf8
        e1[0x08] = 0x01
        e1[0x3a] = 0x10
        withUnsafeBytes(of: wid.littleEndian) { for (i, b) in $0.enumerated() { e1[0x3c + i] = b } }
        for off in stride(from: 0x10, to: 0x30, by: 8) {
            withUnsafeBytes(of: (-1_000_000.0).bitPattern.littleEndian) { for (i, b) in $0.enumerated() { e1[off + i] = b } }
        }
        var e2 = e1
        e2[0x08] = 0x02
        _ = postEventRecord(&psn, &e1)
        _ = postEventRecord(&psn, &e2)
        return true
    }

    /// Make `wid` key using a pre-resolved `ProcessSerialNumber` (avoids repeated `GetProcessForPID`).
    @discardableResult
    static func makeKeyWindow(psn: ProcessSerialNumber, wid: CGWindowID, dontUnhide: Bool = false) -> Bool {
        guard setFrontProcessOnly(psn: psn, wid: wid, dontUnhide: dontUnhide) else { return false }
        return postMakeKeyRecords(psn: psn, wid: wid)
    }
}

func nowNS() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

@_silgen_name("notify_register_check")
private func notify_register_check(_ name: UnsafePointer<CChar>, _ token: UnsafeMutablePointer<Int32>) -> UInt32
@_silgen_name("notify_get_state")
private func notify_get_state(_ token: Int32, _ state: UnsafeMutablePointer<UInt64>) -> UInt32

/// A darwin notify key's state, read at any time (notify_register_check once, then notify_get_state).
final class NotifyState: @unchecked Sendable {
    private var token: Int32 = -1
    let name: String
    init(_ name: String) {
        self.name = name
        if notify_register_check(name, &token) != 0 { token = -1 }
    }
    var isSet: Bool {
        guard token >= 0 else { return false }
        var state: UInt64 = 0
        return notify_get_state(token, &state) == 0 && state != 0
    }
}

/// Non-blocking, reply-port-backed raw HIServices AX `SetAttributeValue` writes (`msgh_id` 860005).
/// Speaks standard `MAKE_SEND_ONCE` MIG AX IPC asynchronously (caller never waits for replies), with
/// runtime `LC_UUID` gating in `CMiterRuntime` so unsupported builds fall back to public AX calls.
enum RawAX {
    static let isSupported: Bool =
        ProcessInfo.processInfo.environment["MITER_RAW_AX"] != "0" && miter_raw_ax_supported()
    /// `MACH_SEND_TIMED_OUT` (target AX port momentarily full). `-1` from send means closed channel.
    static let sendTimedOut: Int32 = 0x10000004

    static func createChannel(for el: AXUIElement) -> UnsafeMutableRawPointer? {
        guard isSupported else { return nil }
        return miter_raw_ax_chan_create(Unmanaged.passUnretained(el).toOpaque())
    }

    static func destroyChannel(_ ch: UnsafeMutableRawPointer) {
        miter_raw_ax_chan_destroy(ch)
    }

    static func matches(_ ch: UnsafeMutableRawPointer, el: AXUIElement) -> Bool {
        miter_raw_ax_chan_matches(ch, Unmanaged.passUnretained(el).toOpaque())
    }

    /// Returns `mach_msg` return code (`0` = queued). `timeoutMs: 0` never blocks on a full AX queue.
    static func sendPos(_ ch: UnsafeMutableRawPointer, _ x: Double, _ y: Double, timeoutMs: UInt32) -> Int32 {
        Int32(miter_raw_ax_chan_send(ch, 0, x, y, timeoutMs))
    }

    static func sendSize(_ ch: UnsafeMutableRawPointer, _ w: Double, _ h: Double, timeoutMs: UInt32) -> Int32 {
        Int32(miter_raw_ax_chan_send(ch, 1, w, h, timeoutMs))
    }

    static func errorCount(_ ch: UnsafeMutableRawPointer) -> Int {
        var errs: Int32 = 0
        miter_raw_ax_chan_poll(ch, nil, &errs, nil)
        return Int(errs)
    }

    static func inFlight(_ ch: UnsafeMutableRawPointer) -> Int {
        var inflight: Int32 = 0
        miter_raw_ax_chan_poll(ch, &inflight, nil, nil)
        return Int(inflight)
    }
}

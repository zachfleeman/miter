import AppKit
import Carbon.HIToolbox
import Darwin

/// Dedicated WindowServer lifecycle notification listener on its own SkyLight connection (`cid3`)
/// and `.default`-QoS thread (`miter.window-events`), strictly isolated from `BorderFollower`'s
/// latency-critical `cid2` (`806`/`807`/`808`).
///
/// Subscribes to zero-entitlement WindowServer broadcasts verified on macOS 27.3 (SIP ON):
/// - **`1325`** (Space window added `{UInt64 spaceID, UInt32 wid}`): pre-filtered to Space-managed
///   windows; catches hidden→shown app windows (e.g. Shapr3D, Bear, Electron) without polling and
///   wakes `AppSwitchMailbox` as soon as an unhidden window maps onto screen.
/// - **`804`** (`kCGSWindowIsTerminated`, per-window): fires synchronously on `release_window` for
///   instant close-border dismissal (rescan is coalesced ~15 ms so native tab promotion finishes).
final class WindowEventMonitor: @unchecked Sendable {
    static let shared = WindowEventMonitor()

    private typealias NewConnFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias EventPortFn = @convention(c) (Int32, UnsafeMutablePointer<mach_port_t>) -> Int32
    private typealias NextEventFn = @convention(c) (Int32) -> Unmanaged<CGEvent>?
    private typealias PortOptionsFn = @convention(c) (CFMachPort, Int32) -> Void
    private typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterFn = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias RequestFn = @convention(c) (Int32, UnsafeMutablePointer<UInt32>?, Int32) -> Int32
    private typealias BoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias LevelFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias OwnerFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias ConnPIDFn = @convention(c) (Int32, UnsafeMutablePointer<pid_t>) -> Int32

    private struct API {
        let newConnection: NewConnFn, eventPort: EventPortFn, nextEvent: NextEventFn, portOptions: PortOptionsFn
        let register: RegisterFn, request: RequestFn, bounds: BoundsFn, level: LevelFn
        let owner: OwnerFn, connPID: ConnPIDFn
    }
    private let api: API? = {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func sym<T>(_ h: UnsafeMutableRawPointer?, _ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let a = sym(sl, "SLSNewConnection", NewConnFn.self), let b = sym(sl, "SLSGetEventPort", EventPortFn.self),
              let c = sym(sl, "SLEventCreateNextEvent", NextEventFn.self),
              let d = sym(UnsafeMutableRawPointer(bitPattern: -2), "_CFMachPortSetOptions", PortOptionsFn.self),
              let e = sym(sl, "SLSRegisterConnectionNotifyProc", RegisterFn.self),
              let f = sym(sl, "SLSRequestNotificationsForWindows", RequestFn.self),
              let g = sym(sl, "SLSGetWindowBounds", BoundsFn.self),
              let h = sym(sl, "SLSGetWindowLevel", LevelFn.self),
              let i = sym(sl, "SLSGetWindowOwner", OwnerFn.self),
              let j = sym(sl, "SLSConnectionGetPID", ConnPIDFn.self) else { return nil }
        return API(newConnection: a, eventPort: b, nextEvent: c, portOptions: d, register: e, request: f,
                   bounds: g, level: h, owner: i, connPID: j)
    }()

    private var lock = os_unfair_lock()
    private var cid3: Int32 = 0
    private var runLoop: CFRunLoop?
    private var started = false
    private var myPID = getpid()
    private var managed: Set<UInt32> = []
    private var requestedList: [UInt32] = []
    private var appliedList: [UInt32] = []
    private var screenUnreliable = false
    private var expectedHideUntil: [pid_t: UInt64] = [:]
    private var coalescedPIDs: Set<pid_t> = []
    private var fastPIDs: Set<pid_t> = []
    private var coalescedFastWids: Set<UInt32> = []
    private var coalescedRemovedWids: Set<UInt32> = []
    private var mappedWids: Set<UInt32> = []
    private var _secureInputActive: Bool = IsSecureEventInputEnabled()
    private let coalesceQueue = DispatchQueue(label: "miter.window-events-coalesce", qos: .userInitiated)

    /// True while macOS Secure Text Input is active (`752`/`753`), during which `CGEventTap` cannot see keys.
    var secureInputActive: Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return _secureInputActive
    }

    /// Fired on `@MainActor` when a managed window is destroyed (`804`).
    nonisolated(unsafe) var onWindowTerminated: ((UInt32) -> Void)?
    /// Fired on `@MainActor` (coalesced ~10 ms per PID) when an unmanaged app window maps onto a Space (`1325`).
    nonisolated(unsafe) var onSpaceWindowAdded: ((pid_t, UInt32, UInt64, Int32) -> Void)?
    /// Fired on `@MainActor` (coalesced 35 ms, verified `!isOrderedIn`) when a managed window leaves a Space (`1326`),
    /// catching `orderOut:` closes (e.g. Mac Catalyst Clock) that never emit `kAXUIElementDestroyed` or `804`.
    nonisolated(unsafe) var onSpaceWindowRemoved: ((UInt32) -> Void)?
    /// Fired directly on `cid3` (fast, lock-free safe) when any window maps onto a Space (`1325`)
    /// so `AppSwitchMailbox` and Space reveal waiters can wake immediately.
    nonisolated(unsafe) var onWindowMappedOffMain: ((UInt32, UInt64) -> Void)?
    /// Fired on `@MainActor` when Secure Text Input toggles (`752` on, `753` off).
    nonisolated(unsafe) var onSecureInputChanged: ((Bool) -> Void)?

    func start() {
        os_unfair_lock_lock(&lock); let first = !started; started = true; os_unfair_lock_unlock(&lock)
        guard let api, first else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            var c: Int32 = 0
            _ = api.newConnection(0, &c)
            var port: mach_port_t = 0
            guard c != 0, api.eventPort(c, &port) == 0,
                  let mp = CFMachPortCreateWithPort(nil, port, { _, _, _, _ in WindowEventMonitor.shared.drain() }, nil, nil) else {
                ready.signal(); return
            }
            api.portOptions(mp, 0x40)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, mp, 0), .defaultMode)
            // 1325: Space window added; 1326: Space window removed; 804: per-window terminated;
            // 1329: current Space changed (invalidates Space cache immediately);
            // 752/753: Secure Text Input on/off (key-tap visibility).
            for ev: UInt32 in [1325, 1326, 804, 1329, 752, 753] {
                _ = api.register(c, { ev, data, len, _ in WindowEventMonitor.shared.event(ev, data, len) }, ev, nil)
            }
            os_unfair_lock_lock(&lock)
            _secureInputActive = IsSecureEventInputEnabled()   // re-seed after registration to close init gap
            cid3 = c; runLoop = rl
            os_unfair_lock_unlock(&lock)
            ready.signal()
            rerequest(api)
            CFRunLoopRun()
        }
        thread.name = "miter.window-events"
        thread.qualityOfService = .userInitiated
        thread.start()
        _ = ready.wait(timeout: .now() + 1)
    }

    private func drain() {
        guard let api else { return }
        os_unfair_lock_lock(&lock); let c = cid3; os_unfair_lock_unlock(&lock)
        while let e = api.nextEvent(c) { e.release() }
    }

    /// Keep all managed windows registered on `cid3` so `804` (`kCGSWindowIsTerminated`) fires immediately on close,
    /// and prime SkyLight's in-process window mapping (`SLSWindowIsOrderedIn`, off-main) so later
    /// `SLSGetWindowBounds` calls drop from 25–58 µs RPC to ~0.7 µs shared-memory reads.
    func setManaged(_ windows: Set<UInt32>) {
        guard let api else { return }
        os_unfair_lock_lock(&lock)
        let same = windows == managed
        let newlyAdded = windows.subtracting(mappedWids)
        mappedWids.formIntersection(windows)
        mappedWids.formUnion(newlyAdded)
        managed = windows
        os_unfair_lock_unlock(&lock)
        if !newlyAdded.isEmpty {
            coalesceQueue.async {
                for wid in newlyAdded { SkyLight.primeWindowMapping(wid) }
            }
        }
        if !same { rerequest(api) }
    }

    func setScreenUnreliable(_ unreliable: Bool) {
        os_unfair_lock_lock(&lock)
        screenUnreliable = unreliable
        os_unfair_lock_unlock(&lock)
    }

    func markExpectedHideUnhide(_ pid: pid_t, until: UInt64) {
        os_unfair_lock_lock(&lock)
        expectedHideUntil[pid] = max(expectedHideUntil[pid] ?? 0, until)
        os_unfair_lock_unlock(&lock)
    }

    /// PIDs without a working `AXObserver` yet (cold-launching or retrying AX): `1325` dispatches
    /// immediately (0 ms coalesce) per distinct window so first-frame tiling never waits.
    func setFastPIDs(_ pids: Set<pid_t>) {
        os_unfair_lock_lock(&lock)
        fastPIDs = pids
        os_unfair_lock_unlock(&lock)
    }

    private func rerequest(_ api: API) {
        os_unfair_lock_lock(&lock)
        let list = Array(managed).sorted()
        let rl = runLoop
        let ask = rl != nil && list != requestedList
        if ask { requestedList = list }
        os_unfair_lock_unlock(&lock)
        guard ask, let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
            os_unfair_lock_lock(&lock)
            var current = requestedList
            let c = cid3
            let send = c != 0 && current != appliedList
            if send { appliedList = current }
            os_unfair_lock_unlock(&lock)
            guard send else { return }
            _ = current.isEmpty ? api.request(c, nil, 0) : api.request(c, &current, Int32(current.count))
        }
        CFRunLoopWakeUp(rl)
    }

    private func event(_ ev: UInt32, _ data: UnsafeMutableRawPointer?, _ len: Int) {
        if ev == 1329 {
            SkyLight.invalidateSpacesCache()
            return
        }
        if ev == 752 || ev == 753 {
            let on = (ev == 752)
            os_unfair_lock_lock(&lock)
            _secureInputActive = on
            os_unfair_lock_unlock(&lock)
            DispatchQueue.main.async { WindowEventMonitor.shared.onSecureInputChanged?(on) }
            return
        }
        guard let api, let data else { return }
        if ev == 804 {
            guard len >= 4 else { return }
            let wid = data.loadUnaligned(as: UInt32.self)
            os_unfair_lock_lock(&lock)
            let isManaged = managed.contains(wid)
            let unreliable = screenUnreliable
            os_unfair_lock_unlock(&lock)
            guard isManaged, !unreliable else { return }
            DispatchQueue.main.async { WindowEventMonitor.shared.onWindowTerminated?(wid) }
            return
        }
        if ev == 1326 {
            guard len >= 12 else { return }
            let wid = data.advanced(by: 8).loadUnaligned(as: UInt32.self)
            guard wid != 0 else { return }
            os_unfair_lock_lock(&lock)
            let c = cid3
            let isManaged = managed.contains(wid)
            let unreliable = screenUnreliable
            let first = isManaged && !unreliable && coalescedRemovedWids.insert(wid).inserted
            os_unfair_lock_unlock(&lock)
            guard c != 0, first else { return }
            coalesceQueue.asyncAfter(deadline: .now() + 0.035) { [self] in
                os_unfair_lock_lock(&lock)
                coalescedRemovedWids.remove(wid)
                let stillManaged = managed.contains(wid)
                let stillUnreliable = screenUnreliable
                os_unfair_lock_unlock(&lock)
                guard stillManaged, !stillUnreliable else { return }
                guard SkyLight.isOrderedIn(wid) == false else { return }
                DispatchQueue.main.async { WindowEventMonitor.shared.onSpaceWindowRemoved?(wid) }
            }
            return
        }
        if ev == 1325 {
            guard len >= 12 else { return }
            let sid = data.loadUnaligned(as: UInt64.self)
            let wid = data.advanced(by: 8).loadUnaligned(as: UInt32.self)
            guard wid != 0 else { return }
            // Wake `AppSwitchMailbox` and Space-reveal waiters unconditionally before filtering (17 µs path).
            onWindowMappedOffMain?(wid, sid)

            os_unfair_lock_lock(&lock)
            let c = cid3
            let alreadyManaged = managed.contains(wid)
            let unreliable = screenUnreliable
            os_unfair_lock_unlock(&lock)
            guard c != 0, !alreadyManaged, !unreliable else { return }

            // Filter off-main: only app layers [0, 3, 8], non-trivial bounds, non-Miter PID, not expected unhide.
            var lvl: Int32 = -1
            guard api.level(c, wid, &lvl) == 0, lvl == 0 || lvl == 3 || lvl == 8 else { return }
            var r = CGRect.zero
            guard api.bounds(c, wid, &r) == 0, r.width > 1, r.height > 1 else { return }
            var ownerCid: Int32 = 0
            guard api.owner(c, wid, &ownerCid) == 0, ownerCid != 0 else { return }
            var rawPid: pid_t = 0
            guard api.connPID(ownerCid, &rawPid) == 0, rawPid > 0, rawPid != myPID else { return }
            let pid = rawPid

            let now = nowNS()
            os_unfair_lock_lock(&lock)
            let expected = expectedHideUntil[pid].map { now < $0 } ?? false
            let isFast = !expected && fastPIDs.contains(pid)
            // Ignore tiny transient layer-3 tooltips/badges (e.g. Chromium hover AXHelpTag) for
            // already-running apps so hovering links/tabs never triggers full AXWindows rescans.
            if lvl == 3 && !isFast && (r.height < 45 || r.width < 120) {
                os_unfair_lock_unlock(&lock)
                return
            }
            let fireFast = isFast && coalescedFastWids.insert(wid).inserted
            let shouldSchedule = !expected && !isFast && coalescedPIDs.insert(pid).inserted
            os_unfair_lock_unlock(&lock)
            if fireFast {
                let capturedLvl = lvl
                DispatchQueue.main.async { WindowEventMonitor.shared.onSpaceWindowAdded?(pid, wid, sid, capturedLvl) }
                coalesceQueue.asyncAfter(deadline: .now() + 0.015) { [self] in
                    os_unfair_lock_lock(&lock)
                    coalescedFastWids.remove(wid)
                    os_unfair_lock_unlock(&lock)
                }
                return
            }
            guard shouldSchedule else { return }
            // Coalesce wake/Space-change bursts (~12 ms per PID) so silent hidden->shown windows
            // (Zoom/Shapr3D/Bear/Electron) are tiled immediately while `inspectInFlight` keeps
            // `kAXWindowCreatedNotification` 100% contention-free.
            let capturedLvl = lvl
            coalesceQueue.asyncAfter(deadline: .now() + 0.012) { [self] in
                os_unfair_lock_lock(&lock)
                coalescedPIDs.remove(pid)
                let stillExpected = expectedHideUntil[pid].map { nowNS() < $0 } ?? false
                let stillUnreliable = screenUnreliable
                let nowManaged = managed.contains(wid)
                os_unfair_lock_unlock(&lock)
                guard !stillExpected, !stillUnreliable, !nowManaged else { return }
                DispatchQueue.main.async { WindowEventMonitor.shared.onSpaceWindowAdded?(pid, wid, sid, capturedLvl) }
            }
        }
    }
}

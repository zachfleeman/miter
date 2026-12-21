import AppKit
import Darwin

/// Moves and resizes the border with its window in the same compositor frame. WindowServer
/// notifications (`806` moved, `807` resized, `808` reordered) arrive on a dedicated connection
/// (`cid2`) and thread immediately before WindowServer composites the next vsync frame, whatever
/// the main thread is doing.
///
/// - **Bounds reads** use `cid2` (~20 µs median, 62 µs max — avoids `mainCid` 2.75 ms stalls).
/// - **Moves (`806`):** translates the single GPU `CAContext` border window (~18 µs).
/// - **Resizes (`807`):** atomically updates `CALayer` squircle mask + `SLSTransactionSetWindowShape`
///   + `MoveWindowWithGroup` via `SLSTransactionCommitUsingMethod(txn, 3)` on the **exact same
///   single border window** (~33 µs, 0.17 ms observed lag, 0 120 Hz frame splits, zero fade-out).
/// - **Reorders (`808`):** immediately re-orders the border directly above `target` (~20 µs) and
///   notifies main to verify attached windows/sheets.
final class BorderFollower: @unchecked Sendable {
    static let shared = BorderFollower()

    private typealias NewConnFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias EventPortFn = @convention(c) (Int32, UnsafeMutablePointer<mach_port_t>) -> Int32
    private typealias NextEventFn = @convention(c) (Int32) -> Unmanaged<CGEvent>?
    private typealias PortOptionsFn = @convention(c) (CFMachPort, Int32) -> Void
    typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterFn = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias RequestFn = @convention(c) (Int32, UnsafeMutablePointer<UInt32>?, Int32) -> Int32
    private typealias BoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32

    private struct API {
        let newConnection: NewConnFn, eventPort: EventPortFn, nextEvent: NextEventFn, portOptions: PortOptionsFn
        let register: RegisterFn, request: RequestFn, bounds: BoundsFn
    }
    private let api: API? = {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func sym<T>(_ h: UnsafeMutableRawPointer?, _ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let a = sym(sl, "SLSNewConnection", NewConnFn.self), let b = sym(sl, "SLSGetEventPort", EventPortFn.self),
              let c = sym(sl, "SLEventCreateNextEvent", NextEventFn.self),
              let d = sym(UnsafeMutableRawPointer(bitPattern: -2), "_CFMachPortSetOptions", PortOptionsFn.self),
              let e = sym(sl, "SLSRegisterConnectionNotifyProc", RegisterFn.self),
              let f = sym(sl, "SLSRequestNotificationsForWindows", RequestFn.self),
              let g = sym(sl, "SLSGetWindowBounds", BoundsFn.self) else { return nil }
        return API(newConnection: a, eventPort: b, nextEvent: c, portOptions: d, register: e, request: f, bounds: g)
    }()

    private var lock = os_unfair_lock()
    // Guarded by `lock`:
    private var cid2: Int32 = 0
    private var runLoop: CFRunLoop?
    private var target: UInt32 = 0
    private var targetLevel: Int32 = 0
    private var targetSpace: UInt64 = 0
    private var surface: GPUBorderSurface?
    private var lastSize: CGSize = .zero
    private var paused = false
    private var watched: Set<UInt32> = []
    private var requestedList: [UInt32] = []
    private var appliedList: [UInt32] = []
    private var pendingChanged: Set<UInt32> = []
    private var moves = 0
    private var resizes = 0
    private var started = false

    /// Called on the main queue when a watched window (or the followed one) moved or resized.
    nonisolated(unsafe) var onFrameChanged: ((UInt32) -> Void)?
    /// Called on the main queue when the followed window changed place in the window order (808).
    nonisolated(unsafe) var onReordered: ((UInt32) -> Void)?

    var available: Bool { api != nil }

    /// Starts the event thread (once).
    func start() {
        os_unfair_lock_lock(&lock); let first = !started; started = true; os_unfair_lock_unlock(&lock)
        guard let api, first else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            var c: Int32 = 0
            _ = api.newConnection(0, &c)
            var port: mach_port_t = 0
            guard c != 0, api.eventPort(c, &port) == 0,
                  let mp = CFMachPortCreateWithPort(nil, port, { _, _, _, _ in BorderFollower.shared.drain() }, nil, nil) else {
                ready.signal(); return
            }
            api.portOptions(mp, 0x40)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, mp, 0), .defaultMode)
            for ev: UInt32 in [806, 807, 808] { _ = api.register(c, { ev, data, len, _ in BorderFollower.shared.event(ev, data, len) }, ev, nil) }
            os_unfair_lock_lock(&lock); cid2 = c; runLoop = rl; os_unfair_lock_unlock(&lock)
            ready.signal()
            rerequest(api)
            CFRunLoopRun()
        }
        thread.name = "miter.border-follower"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + 1)
    }

    private func drain() {
        guard let api else { return }
        os_unfair_lock_lock(&lock); let c = cid2; os_unfair_lock_unlock(&lock)
        while let e = api.nextEvent(c) { e.release() }
    }

    /// Follow `window` (0: nothing) with `surface`; `size` is the window's size as last placed.
    func follow(_ window: UInt32, surface: GPUBorderSurface?, size: CGSize, level: Int = 0, space: UInt64 = 0) {
        guard let api else { return }
        os_unfair_lock_lock(&lock)
        let prevSurface = self.surface
        target = window
        targetLevel = Int32(level)
        targetSpace = space
        self.surface = surface
        lastSize = size
        os_unfair_lock_unlock(&lock)
        if let prevSurface, prevSurface !== surface { prevSurface.setTarget(0) }
        surface?.setTarget(window)
        rerequest(api)
    }

    /// Updates the Space `BorderFollower` should keep the border in (e.g., when a window unfloats
    /// mid-animation from `floatSpace` back to its workspace Space).
    func updateSpace(_ space: UInt64) {
        guard space != 0 else { return }
        os_unfair_lock_lock(&lock)
        targetSpace = space
        os_unfair_lock_unlock(&lock)
    }

    /// Pauses direct border updates while a compositor Space-transform animation drives both the
    /// window's Space transform and the border in the exact same `SLSTransaction`.
    func setPaused(_ isPaused: Bool) {
        os_unfair_lock_lock(&lock)
        paused = isPaused
        os_unfair_lock_unlock(&lock)
    }

    /// Watch these windows' moves and resizes too (every tiled window showing).
    func watch(_ windows: Set<UInt32>) {
        guard let api else { return }
        os_unfair_lock_lock(&lock)
        let same = windows == watched
        watched = windows
        os_unfair_lock_unlock(&lock)
        if !same { rerequest(api) }
    }

    private func rerequest(_ api: API) {
        os_unfair_lock_lock(&lock)
        let list = Array(watched.union(target == 0 ? [] : [target])).sorted()
        let rl = runLoop
        let ask = rl != nil && list != requestedList
        if ask { requestedList = list }
        os_unfair_lock_unlock(&lock)
        guard ask, let rl else { return }
        // Run off the main thread on our follower run loop; rapid follow() + watch() calls coalesce.
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
            os_unfair_lock_lock(&lock)
            var current = requestedList
            let c = cid2
            let send = c != 0 && current != appliedList
            if send { appliedList = current }
            os_unfair_lock_unlock(&lock)
            guard send else { return }
            _ = current.isEmpty ? api.request(c, nil, 0) : api.request(c, &current, Int32(current.count))
        }
        CFRunLoopWakeUp(rl)
    }

    private func changed(_ wid: UInt32) {
        os_unfair_lock_lock(&lock)
        let first = pendingChanged.insert(wid).inserted
        os_unfair_lock_unlock(&lock)
        guard first else { return }
        DispatchQueue.main.async {
            os_unfair_lock_lock(&BorderFollower.shared.lock); BorderFollower.shared.pendingChanged.remove(wid); os_unfair_lock_unlock(&BorderFollower.shared.lock)
            BorderFollower.shared.onFrameChanged?(wid)
        }
    }

    func isFollowing(_ window: UInt32) -> Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return window != 0 && target == window && surface != nil && cid2 != 0
    }

    var summary: String {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return api == nil ? "unavailable" : cid2 == 0 ? "not started" : "following \(target == 0 ? "nothing" : String(target)), \(moves) move(s), \(resizes) GPU live-resize step(s)"
    }

    /// On the dedicated WindowServer event thread.
    private func event(_ ev: UInt32, _ data: UnsafeMutableRawPointer?, _ len: Int) {
        guard let api, len >= 4, let data else { return }
        let wid = data.loadUnaligned(as: UInt32.self)
        os_unfair_lock_lock(&lock)
        let c = cid2
        guard wid == target, target != 0, let surf = surface else {
            let watchedOne = watched.contains(wid)
            os_unfair_lock_unlock(&lock)
            if watchedOne, ev != 808 {
                if c != 0, SpaceHider.hasPendingClear(wid) {
                    var r = CGRect.zero
                    if api.bounds(c, wid, &r) == 0, r.width > 1, r.height > 1 {
                        _ = SpaceHider.clearTransformIfLanded(wid, bounds: r)
                    }
                }
                changed(wid)
            }
            return
        }
        let isPaused = paused, lvl = targetLevel, sp = targetSpace
        os_unfair_lock_unlock(&lock)

        if ev == 808 {
            if !isPaused {
                surf.order(above: wid, level: lvl, space: sp)
            }
            DispatchQueue.main.async { BorderFollower.shared.onReordered?(wid) }
            return
        }

        if isPaused {
            var r = CGRect.zero
            if c != 0, api.bounds(c, wid, &r) == 0, r.width > 1, r.height > 1 {
                if SpaceHider.clearTransformIfLanded(wid, bounds: r, borderSurface: surf) {
                    // `clearTransformIfLanded` already moved the border atomically inside `animSid`.
                    // Only rebuild shape (staying in `animSid`: space = 0) if the size also changed.
                    let bw = surf.outerPad
                    let outer = r.insetBy(dx: -bw, dy: -bw)
                    if surf.noteCommittedMove(outerOrigin: outer.origin, outerSize: outer.size) {
                        surf.liveResizeAndMove(to: outer, space: 0)
                    }
                }
            }
            changed(wid)
            return
        }

        // Read bounds on our dedicated `cid2` (~20 µs, avoids `mainCid` 2.75 ms stalls).
        var r = CGRect.zero
        guard c != 0, api.bounds(c, wid, &r) == 0, r.width > 1, r.height > 1 else { return }
        _ = SpaceHider.clearTransformIfLanded(wid, bounds: r)
        changed(wid)

        let bw = surf.outerPad
        if let resized = surf.liveTrack(for: wid, outer: r.insetBy(dx: -bw, dy: -bw), space: sp) {
            os_unfair_lock_lock(&lock)
            if resized {
                if target == wid { lastSize = r.size }
                resizes += 1
            } else {
                moves += 1
            }
            os_unfair_lock_unlock(&lock)
        }
    }
}

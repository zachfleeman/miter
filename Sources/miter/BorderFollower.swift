import AppKit
import Darwin

/// Moves the border with its window in the same frame. WindowServer "moved" events (806) for the
/// focused window arrive on a connection and thread of their own, 5–11 ms after the app's change,
/// whatever the main thread is doing; the border window (ours) is moved there by a SkyLight
/// transaction, which lands with the window (AppKit's setFrame from the same callback was a frame
/// late in a third to half of the steps). A resize isn't followed: main is told, and the border
/// takes the usual path. See CLAUDE.md, Border.
final class BorderFollower: @unchecked Sendable {
    static let shared = BorderFollower()

    private typealias NewConnFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias EventPortFn = @convention(c) (Int32, UnsafeMutablePointer<mach_port_t>) -> Int32
    private typealias NextEventFn = @convention(c) (Int32) -> Unmanaged<CGEvent>?
    private typealias PortOptionsFn = @convention(c) (CFMachPort, Int32) -> Void
    typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterFn = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias RequestFn = @convention(c) (Int32, UnsafeMutablePointer<UInt32>?, Int32) -> Int32
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias BoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias TxnCreateFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private typealias TxnMoveFn = @convention(c) (CFTypeRef, UInt32, CGPoint) -> Int32
    private typealias TxnCommitFn = @convention(c) (CFTypeRef, Int32) -> Int32

    private struct API {
        let newConnection: NewConnFn, eventPort: EventPortFn, nextEvent: NextEventFn, portOptions: PortOptionsFn
        let register: RegisterFn, request: RequestFn, bounds: BoundsFn
        let txnCreate: TxnCreateFn, txnMove: TxnMoveFn, txnCommit: TxnCommitFn
        let mainCid: Int32
    }
    private let api: API? = {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func sym<T>(_ h: UnsafeMutableRawPointer?, _ n: String, _: T.Type) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let a = sym(sl, "SLSNewConnection", NewConnFn.self), let b = sym(sl, "SLSGetEventPort", EventPortFn.self),
              let c = sym(sl, "SLEventCreateNextEvent", NextEventFn.self),
              let d = sym(UnsafeMutableRawPointer(bitPattern: -2), "_CFMachPortSetOptions", PortOptionsFn.self),   // RTLD_DEFAULT
              let e = sym(sl, "SLSRegisterConnectionNotifyProc", RegisterFn.self),
              let f = sym(sl, "SLSRequestNotificationsForWindows", RequestFn.self),
              let g = sym(sl, "SLSGetWindowBounds", BoundsFn.self), let h = sym(sl, "SLSTransactionCreate", TxnCreateFn.self),
              let i = sym(sl, "SLSTransactionMoveWindowWithGroup", TxnMoveFn.self), let j = sym(sl, "SLSTransactionCommit", TxnCommitFn.self),
              let m = sym(sl, "SLSMainConnectionID", MainConnFn.self) else { return nil }
        return API(newConnection: a, eventPort: b, nextEvent: c, portOptions: d, register: e, request: f, bounds: g,
                   txnCreate: h, txnMove: i, txnCommit: j, mainCid: m())
    }()

    private var lock = os_unfair_lock()
    // Guarded by `lock`:
    private var cid2: Int32 = 0
    private var target: UInt32 = 0
    private var ring: UInt32 = 0
    private var inset: CGFloat = 0
    private var size: CGSize = .zero
    private var stale = false
    private var moves = 0
    private var requested: UInt32 = 0
    private var started = false
    /// Called on the main queue when the followed window changed size (not followed here).
    nonisolated(unsafe) var onResized: ((UInt32) -> Void)?
    /// Called on the main queue when the followed window changed place in the window order (808),
    /// ~15 ms after a raise: the border's place is checked at once, not at the next poll.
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
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, mp, 0), .defaultMode)
            for ev: UInt32 in [806, 807, 808] { _ = api.register(c, { ev, data, len, _ in BorderFollower.shared.event(ev, data, len) }, ev, nil) }
            os_unfair_lock_lock(&lock); cid2 = c; os_unfair_lock_unlock(&lock)
            ready.signal()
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

    /// Follow `window` (0: nothing) with the border window `ring`, `inset` px outside it; `size` is
    /// the window's size as the border was last placed.
    func follow(_ window: UInt32, ring: UInt32, inset: CGFloat, size: CGSize) {
        guard let api else { return }
        os_unfair_lock_lock(&lock)
        target = window; self.ring = ring; self.inset = inset; self.size = size
        let c = cid2, ask = window != requested
        if ask { requested = window }
        os_unfair_lock_unlock(&lock)
        // The request replaces the list: only the followed window.
        if ask, c != 0 {
            var w = window
            _ = window == 0 ? api.request(c, nil, 0) : api.request(c, &w, 1)
        }
    }

    func isFollowing(_ window: UInt32) -> Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return window != 0 && target == window && cid2 != 0
    }

    /// The border window was moved here since AppKit last placed it: its frame is stale.
    func takeStale() -> Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let s = stale; stale = false; return s
    }

    var summary: String {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return api == nil ? "unavailable" : cid2 == 0 ? "not started" : "following \(target == 0 ? "nothing" : String(target)), \(moves) move(s) so far"
    }

    /// On the event thread.
    private func event(_ ev: UInt32, _ data: UnsafeMutableRawPointer?, _ len: Int) {
        guard let api, len >= 4, let data else { return }
        let wid = data.loadUnaligned(as: UInt32.self)
        os_unfair_lock_lock(&lock)
        guard wid == target, target != 0, ring != 0 else { os_unfair_lock_unlock(&lock); return }
        if ev == 808 {
            os_unfair_lock_unlock(&lock)
            DispatchQueue.main.async { BorderFollower.shared.onReordered?(wid) }
            return
        }
        var r = CGRect.zero
        guard api.bounds(api.mainCid, wid, &r) == 0 else { os_unfair_lock_unlock(&lock); return }
        if abs(r.width - size.width) > 0.5 || abs(r.height - size.height) > 0.5 {
            os_unfair_lock_unlock(&lock)
            DispatchQueue.main.async { BorderFollower.shared.onResized?(wid) }
            return
        }
        let ringID = ring, origin = CGPoint(x: r.minX - inset, y: r.minY - inset)
        stale = true; moves += 1
        os_unfair_lock_unlock(&lock)
        guard let t = api.txnCreate(api.mainCid)?.takeRetainedValue() else { return }
        _ = api.txnMove(t, ringID, origin)
        _ = api.txnCommit(t, 0)
    }
}

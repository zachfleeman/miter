import AppKit
import CMiterRuntime
import Darwin
import QuartzCore

/// An Int any thread can read.
final class AtomicCount: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var value = 0
    func set(_ n: Int) { os_unfair_lock_lock(&lock); value = n; os_unfair_lock_unlock(&lock) }
    func load() -> Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return value }
}

/// Manages Miter's private WindowServer Spaces (macOS 26+, SIP on, unprivileged):
/// 1. **Hidden workspace Space** (`hide` / `show`): takes off-workspace windows off screen without
///    corner parking; frames stay untouched and sheets/child windows follow.
/// 2. **Always-on-top floating Space** (`pinFloating` / `unpinFloating`): shown private Space at
///    `AbsoluteLevel = 1` — keeps floating windows permanently above all tiles and strictly below
///    the macOS menu bar, with zero focus-hopping.
/// 3. **Compositor tile clipping** (`clip` / `updateClip` / `unclip`): per-window shown private
///    Space clipped to the exact tile rect via `SLSTransactionSetSpaceShape` (~20 µs) so self-resizing
///    apps (Zoom) cannot overflow onto adjacent tiles for even a single frame.
/// 4. **Compositor workspace Spaces** (`workspaceSpace` / `switchWorkspace`): one private Space
///    per `(display, workspace)` switched atomically off-main via `SLSTransactionHideSpace` +
///    `ShowSpace` (~0.33 ms median, 0 frame splits, zero XPC on switch, <0.5 ms main thread).
/// 5. **Compositor GPU Space-transform animations** (`beginTransform` / `stepTranslation` /
///    `clearTransformIfLanded` / `endTransform`): GPU-translates a window's private Space via
///    `SLSTransactionSetSpaceTransform` (inverse matrix, committed on `txnQueue` after membership
///    confirmation) with its border in the same Space (0.000 px lockstep); `clearTransformIfLanded`
///    resets to `.identity` atomically on `806`/`807` before the next vsync (zero snap-back).
///
/// Crash safety: on `SIGKILL` or abnormal exit, WindowServer destroys all private Spaces owned by
/// Miter and automatically returns every foreign window to desktop Space 1 cleanly.
@MainActor
final class SpaceHider {
    static let shared = SpaceHider()

    private typealias SpaceCreateFn = @convention(c) (Int32, Int32, Int32) -> UInt64
    private typealias SpaceDestroyFn = @convention(c) (Int32, UInt64) -> Int32
    private typealias SpacesForFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias TxnCreateFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private typealias TxnCommitFn = @convention(c) (CFTypeRef, Int32) -> Int32
    private typealias TxnSpaceFn = @convention(c) (CFTypeRef, UInt64) -> Void
    private typealias TxnSpaceLevelFn = @convention(c) (CFTypeRef, UInt64, Int32) -> Void
    private typealias TxnSpaceShapeFn = @convention(c) (CFTypeRef, UInt64, CFTypeRef?) -> Void
    private typealias TxnSpaceAlphaFn = @convention(c) (CFTypeRef, UInt64, Float) -> Void
    private typealias TxnSpaceTransformFn = @convention(c) (CFTypeRef, UInt64, UInt32, CGAffineTransform) -> Void

    nonisolated private let create: SpaceCreateFn?
    nonisolated private let destroy: SpaceDestroyFn?
    nonisolated private let spacesFor: SpacesForFn?
    nonisolated private let txnCreate: TxnCreateFn?
    nonisolated private let txnCommit: TxnCommitFn?
    nonisolated private let txnShowSpace: TxnSpaceFn?
    nonisolated private let txnHideSpace: TxnSpaceFn?
    nonisolated private let txnSpaceLevel: TxnSpaceLevelFn?
    nonisolated private let txnSpaceShape: TxnSpaceShapeFn?
    nonisolated private let txnSpaceAlpha: TxnSpaceAlphaFn?
    nonisolated private let txnSpaceTransform: TxnSpaceTransformFn?
    nonisolated private let cid: Int32

    /// Dedicated P-core workloop for all `SLSTransaction*` Space commits so the main thread never
    /// stalls waiting on Mach IPC and launchd on battery never demotes switches to E-cores.
    nonisolated private let txnQueue = Workgroup.shared.makeWorkloop(label: "miter.space-txn")

    private var space: UInt64 = 0                                   // hidden Space
    private var floatSpace: UInt64 = 0                              // shown level-1 Space for floating windows
    private var scratchSpace: UInt64 = 0                            // level-2 Space for scratchpad slide/fade
    private var pinnedFloat = Set<CGWindowID>()                     // windows currently in floatSpace
    private var scratchWindows = Set<CGWindowID>()                  // windows currently in scratchSpace
    private var clipSpaces: [CGWindowID: UInt64] = [:]              // per-window shown clipped Space (level 0)
    private var clipRects: [CGWindowID: CGRect] = [:]
    private var animSpaces: [CGWindowID: UInt64] = [:]              // per-window shown Space for compositor transform animations
    private var animBorderWindows: [CGWindowID: UInt32] = [:]       // own border wid placed inside pure-translation animSpace
    private var spacePool: [UInt64] = []                            // pre-warmed idle private Spaces (saves 808 µs create/destroy)
    private var wsSpaces: [String: UInt64] = [:]                    // "\(display):\(ws)" -> private Space
    private var wsShown: [CGDirectDisplayID: UInt64] = [:]          // currently shown workspace Space per display
    private var wsWindows: [CGWindowID: String] = [:]               // wid -> ws key
    /// Private Space each foreign window currently resides in (used by `forget` / `show` to know
    /// whether a window lives in one of our private Spaces vs a native macOS Space).
    private var privateSpaceOf: [CGWindowID: UInt64] = [:]
    private var tearDownGeneration: UInt64 = 0
    /// `@MainActor`-only transform epochs (read at 120 Hz without locking `pendingClearLock`).
    private var localTransformEpoch: [CGWindowID: UInt64] = [:]

    /// Lock-guarded map of animating windows waiting for their final AX resize to land on `806`/`807`,
    /// so `BorderFollower` can clear the Space transform to identity BEFORE the next vsync frame!
    /// `pendingClearLock` is strictly nanosecond-short (map state only); `transformCommitLock`
    /// serializes only `stepTranslation`/`clearTransformIfLanded` `SLSTransactionCommit` calls.
    nonisolated(unsafe) private static var pendingClearLock = os_unfair_lock()
    nonisolated(unsafe) private static var transformCommitLock = os_unfair_lock()
    nonisolated(unsafe) private static var pendingClear: [UInt32: (sid: UInt64, from: CGRect, target: CGRect, epoch: UInt64)] = [:]
    nonisolated(unsafe) private static var clearedEpoch: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private static var moveGenLock = os_unfair_lock()
    nonisolated(unsafe) private static var moveGen: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private static var animBorderLock = os_unfair_lock()
    nonisolated(unsafe) private static var animBorderGen: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private static var showWaitGenLock = os_unfair_lock()
    nonisolated(unsafe) private static var showWaitGen: UInt64 = 0
    nonisolated private static let revealCond = NSCondition()
    nonisolated(unsafe) private static var revealMappedTick: UInt64 = 0
    nonisolated private static let watchdogCond = NSCondition()
    nonisolated(unsafe) private static var watchdogAsleep = false
    nonisolated(unsafe) private static var staticTxnCreate: TxnCreateFn?
    nonisolated(unsafe) private static var staticTxnCommit: TxnCommitFn?
    nonisolated(unsafe) private static var staticTxnSpaceShape: TxnSpaceShapeFn?
    nonisolated(unsafe) private static var staticTxnSpaceTransform: TxnSpaceTransformFn?
    nonisolated(unsafe) private static var staticCid: Int32 = 0

    /// Wakes any Space-reveal waiter immediately when `WindowEventMonitor` observes `1325` (`Space window added`).
    nonisolated static func signalWindowMapped(wid: UInt32, sid: UInt64) {
        revealCond.lock()
        revealMappedTick &+= 1
        revealCond.broadcast()
        revealCond.unlock()
    }

    nonisolated static func wakeWatchdog() {
        watchdogCond.lock()
        watchdogCond.signal()
        watchdogCond.unlock()
    }

    nonisolated static func setWatchdogAsleep(_ asleep: Bool) {
        watchdogCond.lock()
        watchdogAsleep = asleep
        if !asleep { watchdogCond.signal() }
        watchdogCond.unlock()
    }

    private static func nextMoveGen(for wid: CGWindowID) -> UInt64 {
        os_unfair_lock_lock(&moveGenLock)
        let g = (moveGen[wid] ?? 0) &+ 1
        moveGen[wid] = g
        os_unfair_lock_unlock(&moveGenLock)
        return g
    }

    nonisolated private static func isCurrentMoveGen(_ wid: CGWindowID, _ gen: UInt64) -> Bool {
        os_unfair_lock_lock(&moveGenLock)
        let ok = moveGen[wid] == gen
        os_unfair_lock_unlock(&moveGenLock)
        return ok
    }

    private static func nextAnimBorderGen(for wid: CGWindowID) -> UInt64 {
        os_unfair_lock_lock(&animBorderLock)
        let g = (animBorderGen[wid] ?? 0) &+ 1
        animBorderGen[wid] = g
        os_unfair_lock_unlock(&animBorderLock)
        return g
    }

    nonisolated private static func isCurrentAnimBorderGen(_ wid: CGWindowID, _ gen: UInt64) -> Bool {
        os_unfair_lock_lock(&animBorderLock)
        let ok = animBorderGen[wid] == gen
        os_unfair_lock_unlock(&animBorderLock)
        return ok
    }

    nonisolated private static func nextShowWaitGen() -> UInt64 {
        os_unfair_lock_lock(&showWaitGenLock)
        showWaitGen &+= 1
        let g = showWaitGen
        os_unfair_lock_unlock(&showWaitGenLock)
        return g
    }

    nonisolated private static func isCurrentShowWaitGen(_ g: UInt64) -> Bool {
        os_unfair_lock_lock(&showWaitGenLock)
        let ok = showWaitGen == g
        os_unfair_lock_unlock(&showWaitGenLock)
        return ok
    }

    /// Total windows currently placed inside any non-home Space managed here (for the watchdog).
    nonisolated let activeSpaceCount = AtomicCount()

    private init() {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
        func sym<T>(_ n: String, _: T.Type) -> T? { dlsym(sl, n).map { unsafeBitCast($0, to: T.self) } }
        create = sym("SLSSpaceCreate", SpaceCreateFn.self)
        destroy = sym("SLSSpaceDestroy", SpaceDestroyFn.self)
        spacesFor = sym("SLSCopySpacesForWindows", SpacesForFn.self)
        txnCreate = sym("SLSTransactionCreate", TxnCreateFn.self)
        txnCommit = sym("SLSTransactionCommit", TxnCommitFn.self)
        txnShowSpace = sym("SLSTransactionShowSpace", TxnSpaceFn.self)
        txnHideSpace = sym("SLSTransactionHideSpace", TxnSpaceFn.self)
        txnSpaceLevel = sym("SLSTransactionSetSpaceAbsoluteLevel", TxnSpaceLevelFn.self)
        txnSpaceShape = sym("SLSTransactionSetSpaceShape", TxnSpaceShapeFn.self)
        txnSpaceAlpha = sym("SLSTransactionSetSpaceAlpha", TxnSpaceAlphaFn.self)
        txnSpaceTransform = sym("SLSTransactionSetSpaceTransform", TxnSpaceTransformFn.self)
        // Dedicated SkyLight connection for SpaceHider's SLSTransaction commits/queries so `txnQueue`
        // and RT-thread commits never contend on `mainCid` locks with main-thread CA::Transaction flushes.
        typealias NewConnFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32
        var dedicatedCid: Int32 = 0
        if let newConn = sym("SLSNewConnection", NewConnFn.self), newConn(0, &dedicatedCid) == 0, dedicatedCid != 0 {
            cid = dedicatedCid
        } else {
            cid = sym("SLSMainConnectionID", MainConnFn.self)?() ?? 0
        }
        SpaceHider.staticTxnCreate = txnCreate
        SpaceHider.staticTxnCommit = txnCommit
        SpaceHider.staticTxnSpaceShape = txnSpaceShape
        SpaceHider.staticTxnSpaceTransform = txnSpaceTransform
        var readCid: Int32 = 0
        if let newConn = sym("SLSNewConnection", NewConnFn.self), newConn(0, &readCid) == 0, readCid != 0 {
            spaceReadCid = readCid
        } else {
            spaceReadCid = cid
        }
        SpaceHider.staticCid = cid
    }

    nonisolated let spaceReadCid: Int32

    private var bridgePermitted: Bool?
    private var bridgeFailUntil: UInt64 = 0

    private var symbolsPresent: Bool {
        create != nil && destroy != nil && spacesFor != nil && miter_space_bridge_available()
    }

    /// Spaces `wid` belongs to across both managed and private Space types (`SLSCopySpaces` mask 0xf).
    private func allSpaces(of wid: CGWindowID) -> [UInt64] {
        guard let spacesFor, let a = spacesFor(spaceReadCid, 0xf, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
        return a.map(\.uint64Value)
    }

    nonisolated private static func spaceListContains(_ cid: Int32, _ fn: SpacesForFn?, _ wid: CGWindowID, _ sid: UInt64) -> Bool {
        guard sid != 0, let fn, let a = fn(cid, 0xf, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return false }
        return a.contains { $0.uint64Value == sid }
    }

    nonisolated private static func inSpace(_ cid: Int32, _ fn: SpacesForFn?, _ wid: CGWindowID, _ sid: UInt64) -> Bool {
        spaceListContains(cid, fn, wid, sid)
    }

    /// Probes once on an invisible 1×1 raw SkyLight window owned by Miter (`alpha = 0`, never an
    /// `NSWindow`) that assigning into a fresh private Space AND back onto its home desktop Space both
    /// take effect on WindowServer. Verifies both directions before enabling `available`.
    func probePrivateSpaceBridge() -> Bool {
        if bridgePermitted == true { return true }
        if nowNS() < bridgeFailUntil { return false }
        guard symbolsPresent, let create, let destroy, miter_space_bridge_setup() == 0 else {
            bridgeFailUntil = nowNS() &+ 10_000_000_000
            return false
        }
        guard let newWin = RawWindowAPI.newWindowWithContext,
              let ctx = RawWindowAPI.createCAContext(),
              let shape = RawWindowAPI.makeRegion(CGRect(x: -100, y: -100, width: 1, height: 1)),
              let empty = RawWindowAPI.makeRegion(.zero) else {
            bridgeFailUntil = nowNS() &+ 10_000_000_000
            return false
        }
        var tags: UInt64 = RawWindowAPI.overlayTags | (1 << 32)
        var wid: UInt32 = 0
        guard newWin(cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &wid, ctx) == 0, wid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            bridgeFailUntil = nowNS() &+ 10_000_000_000
            return false
        }
        defer {
            _ = RawWindowAPI.releaseWindow?(cid, wid)
            RawWindowAPI.invalidateCAContext(ctx)
        }
        _ = RawWindowAPI.setSharingState?(cid, wid, 0)
        if let txn = RawWindowAPI.txnCreate?(cid)?.takeRetainedValue() {
            _ = RawWindowAPI.txnEventShape?(txn, wid, empty)
            _ = RawWindowAPI.txnAlpha?(txn, wid, 0)
            _ = RawWindowAPI.txnOrder?(txn, wid, 1, 0)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
        var homeSpaces: [UInt64] = []
        for _ in 0..<10 {
            homeSpaces = spaces(of: wid)
            if !homeSpaces.isEmpty { break }
            usleep(5_000)
        }
        let home = homeSpaces.first ?? 0
        let sid = create(cid, 1, 0)
        guard sid != 0, home != 0 else {
            if sid != 0 { _ = destroy(cid, sid) }
            bridgeFailUntil = nowNS() &+ 10_000_000_000
            return false
        }
        var probeWid = wid
        let intoOK = miter_space_assign(&probeWid, 1, sid, 15, 80) == 0 && allSpaces(of: wid).contains(sid)
        let backOK = intoOK && miter_space_assign(&probeWid, 1, home, 15, 80) == 0
            && spaces(of: wid).contains(home) && !allSpaces(of: wid).contains(sid)
        _ = destroy(cid, sid)
        miter_space_bridge_forget(wid)
        let ok = intoOK && backOK
        if ok { bridgePermitted = true } else { bridgeFailUntil = nowNS() &+ 10_000_000_000 }
        return ok
    }

    var available: Bool { symbolsPresent && probePrivateSpaceBridge() }

    /// Non-probing cached availability for UI/Settings (`SettingsModel.refresh` must never block `@MainActor` probing).
    var cachedAvailable: Bool { symbolsPresent && bridgePermitted == true }
    var cachedCompositorAvailable: Bool {
        cachedAvailable && txnCreate != nil && txnCommit != nil && txnShowSpace != nil && txnHideSpace != nil
            && txnSpaceLevel != nil && txnSpaceShape != nil
    }
    var cachedFloatSpaceAvailable: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let is273Plus = v.majorVersion > 27 || (v.majorVersion == 27 && v.minorVersion >= 3)
        if is273Plus && !CommandLine.arguments.contains("--float-space-pin") { return false }
        return cachedCompositorAvailable
    }
    var cachedTransformAvailable: Bool { cachedCompositorAvailable && txnSpaceTransform != nil }

    var compositorAvailable: Bool {
        available && txnCreate != nil && txnCommit != nil && txnShowSpace != nil && txnHideSpace != nil
            && txnSpaceLevel != nil && txnSpaceShape != nil
    }

    /// Shown level-1 float Space reports `isOnActiveSpace == false` to AppKit for visible floating
    /// windows. On macOS 27.3+ floating windows stay on native Space 1 unless `--float-space-pin` is set.
    var floatSpaceAvailable: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let is273Plus = v.majorVersion > 27 || (v.majorVersion == 27 && v.minorVersion >= 3)
        if is273Plus && !CommandLine.arguments.contains("--float-space-pin") { return false }
        return compositorAvailable
    }

    var transformAvailable: Bool {
        compositorAvailable && txnSpaceTransform != nil
    }

    /// Tests (`simulate-fault space-hide`): hiding does nothing, as if the operation stopped working.
    nonisolated static let failHides = AtomicCount()

    private func updateCount() {
        let n = pinnedFloat.count + scratchWindows.count + clipSpaces.count + animSpaces.count + wsWindows.count
        activeSpaceCount.set(n)
        if n > 0 { SpaceHider.wakeWatchdog() }
    }

    /// Pre-registers window lifecycle keys asynchronously off the hot switch path.
    func preregister(_ wids: [CGWindowID]) {
        guard cachedAvailable, !wids.isEmpty, SpaceHider.failHides.load() == 0 else { return }
        wids.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                miter_space_bridge_preregister(base, UInt32(buf.count))
            }
        }
    }

    private func destroyAsync(_ sid: UInt64) {
        let c = cid, fn = destroy
        txnQueue.async { _ = fn?(c, sid) }
    }

    /// Acquires an idle private Space from `spacePool` (or creates one once), ready at `level`.
    /// Saves ~808 µs `SLSSpaceCreate + Destroy` on every animation.
    private func acquireSpace(level: Int32 = 0, show: Bool = true) -> UInt64 {
        let sid: UInt64
        if let pooled = spacePool.popLast() {
            sid = pooled
        } else {
            guard let created = create?(cid, 1, 0), created != 0 else { return 0 }
            sid = created
        }
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, .identity)
                txnSpaceShape?(txn, sid, nil)
                txnSpaceAlpha?(txn, sid, 1.0)
                txnSpaceLevel?(txn, sid, level)
                if show { txnShowSpace?(txn, sid) } else { txnHideSpace?(txn, sid) }
                _ = txnCommit?(txn, 0)
            }
        }
        return sid
    }

    /// Resets and recycles `sid` back into `spacePool` (up to 6 warm Spaces; destroys overflow).
    private func releaseSpace(_ sid: UInt64, generation: UInt64? = nil) {
        guard sid != 0 else { return }
        if let generation, generation != tearDownGeneration {
            destroyAsync(sid)
            return
        }
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, .identity)
                txnSpaceShape?(txn, sid, nil)
                txnSpaceAlpha?(txn, sid, 1.0)
                txnSpaceLevel?(txn, sid, 0)
                txnHideSpace?(txn, sid)
                _ = txnCommit?(txn, 0)
            }
        }
        if spacePool.count < 6 {
            spacePool.append(sid)
        } else {
            destroyAsync(sid)
        }
    }

    private enum SpaceRole { case none, hidden, float, scratch, clip, anim, ws }

    /// Evicts `wid` from every private-Space tracking set except `keep`. Returns any per-window Spaces
    /// to destroy/recycle AFTER the caller's async `move(...)` has been dispatched.
    private func evictOtherSets(_ wid: CGWindowID, keep: SpaceRole, borderReturn: UInt64 = 0,
                                borderSurface: GPUBorderSurface? = nil) -> (clips: [UInt64], anims: [UInt64]) {
        var clips: [UInt64] = []
        var anims: [UInt64] = []
        if keep != .float { pinnedFloat.remove(wid) }
        if keep != .scratch { scratchWindows.remove(wid) }
        if keep != .clip, let cs = clipSpaces.removeValue(forKey: wid) {
            clipRects[wid] = nil
            clips.append(cs)
        }
        if keep != .anim, let asid = animSpaces.removeValue(forKey: wid) {
            let animBorder = animBorderWindows.removeValue(forKey: wid)
            _ = SpaceHider.nextAnimBorderGen(for: wid)
            cancelPendingClear(wid)
            if let animBorder, borderReturn != 0 {
                txnQueue.async {
                    if RawWindowAPI.evacuateOwnWindowIfIn(animBorder, space: asid, to: borderReturn) {
                        DispatchQueue.main.async { borderSurface?.syncSpaceIfMatching(asid, to: borderReturn) }
                    }
                }
            }
            anims.append(asid)
        }
        if keep != .ws { wsWindows[wid] = nil }
        return (clips, anims)
    }

    private func scheduleCleanup(clips: [UInt64], anims: [UInt64]) {
        guard !clips.isEmpty || !anims.isEmpty else { return }
        let gen = tearDownGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
            for cs in clips { destroyAsync(cs) }
            for asid in anims { releaseSpace(asid, generation: gen) }
        }
    }

    /// Pre-warms `count` idle private Spaces off the hot path at startup.
    func warmPool(_ count: Int = 3) {
        guard compositorAvailable, SpaceHider.failHides.load() == 0 else { return }
        while spacePool.count < count {
            guard let sid = create?(cid, 1, 0), sid != 0 else { break }
            spacePool.append(sid)
        }
    }

    // MARK: Hidden Space (off-workspace windows)

    var hiddenSpaceID: UInt64 { space }

    nonisolated static func windowInSpace(_ wid: CGWindowID, _ sid: UInt64) -> Bool {
        sid != 0 && miter_space_window_in_space(wid, sid)
    }

    /// Takes `wids` off screen, into our hidden Space (made once).
    func hide(_ wids: [CGWindowID], borderReturn: UInt64 = 0, borderSurface: GPUBorderSurface? = nil) {
        guard available, !wids.isEmpty, SpaceHider.failHides.load() == 0 else { return }
        if space == 0 { space = create?(cid, 1, 0) ?? 0 }
        guard space != 0 else { return }
        var clips: [UInt64] = [], anims: [UInt64] = []
        for w in wids {
            let ev = evictOtherSets(w, keep: .hidden, borderReturn: borderReturn, borderSurface: borderSurface)
            clips += ev.clips; anims += ev.anims
        }
        updateCount()
        move(wids, to: space, isPrivateTarget: true, confirm: false)
        scheduleCleanup(clips: clips, anims: anims)
    }

    /// Waits off `txnQueue` (on a cancellable `.userInitiated` waiter woken immediately by `1325`)
    /// until all `watchWids` confirm arrival on `target` via dedicated `gSBCid` (or 60 ms cap).
    nonisolated private static func waitForArrival(watchWids: [CGWindowID], target: UInt64, waitGen: UInt64,
                                                   startNS: UInt64,
                                                   onArrived: @escaping @MainActor @Sendable (Set<CGWindowID>) -> Void) {
        guard !watchWids.isEmpty, target != 0 else {
            DispatchQueue.main.async { MainActor.assumeIsolated { onArrived([]) } }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // Bounded from switch/show entry (~55 ms) so callback beats the 80 ms main failsafe cleanly.
            let deadline = min(startNS &+ 55_000_000, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ 8_000_000)
            var arrived = Set<CGWindowID>()
            arrived.reserveCapacity(watchWids.count)
            while SpaceHider.isCurrentShowWaitGen(waitGen) {
                for w in watchWids where !arrived.contains(w) {
                    if miter_space_window_in_space(w, target) { arrived.insert(w) }
                }
                if arrived.count == watchWids.count || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline {
                    if SpaceHider.isCurrentShowWaitGen(waitGen) {
                        let doneSet = arrived
                        DispatchQueue.main.async { MainActor.assumeIsolated { onArrived(doneSet) } }
                    }
                    return
                }
                revealCond.lock()
                revealCond.wait(until: Date(timeIntervalSinceNow: 0.002))
                revealCond.unlock()
            }
        }
    }

    /// Puts `wids` on `target` (a display's desktop Space). Never evicts a window placed in another role
    /// Space (`floatSpace`/`clipSpaces`/`wsSpaces`/`scratchSpace`/`animSpaces`).
    func show(_ wids: [CGWindowID], on target: UInt64, watchWids: [CGWindowID]? = nil,
              onArrived: (@MainActor @Sendable (Set<CGWindowID>) -> Void)? = nil) {
        showAndHide(shows: [(target, wids)], hides: [], watchWids: watchWids ?? wids, watchTarget: target, onArrived: onArrived)
    }

    /// Batches incoming desktop shows (ordered FIRST) and outgoing hidden-Space hides into ONE
    /// heterogeneous `WMXPCWindowTransaction` (`confirmTimeoutMs = 0`, zero head-of-line poll stalls).
    /// When `onArrived` is provided, waits *after* the XPC transaction runs (zero premature `1→2→1`
    /// triggers), checking ONLY `watchWids` that were actually targeted via dedicated `gSBCid` + `1325`.
    func showAndHide(shows: [(target: UInt64, wids: [CGWindowID])], hides: [CGWindowID],
                     borderReturn: UInt64 = 0, borderSurface: GPUBorderSurface? = nil,
                     watchWids: [CGWindowID] = [], watchTarget: UInt64 = 0,
                     onArrived: (@MainActor @Sendable (Set<CGWindowID>) -> Void)? = nil) {
        guard available, SpaceHider.failHides.load() == 0 else {
            if let onArrived { DispatchQueue.main.async { MainActor.assumeIsolated { onArrived([]) } } }
            return
        }
        let armStartNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var showOps: [(wid: CGWindowID, target: UInt64, gen: UInt64, prev: UInt64?)] = []
        var extraChecks: [(wid: CGWindowID, target: UInt64)] = []
        var movedToWatchTarget = Set<CGWindowID>()

        for (target, wids) in shows where target != 0 && !wids.isEmpty {
            for w in wids {
                if privateSpaceOf[w] == space {
                    let prev = privateSpaceOf[w]
                    privateSpaceOf[w] = nil
                    let g = SpaceHider.nextMoveGen(for: w)
                    showOps.append((w, target, g, prev))
                    if target == watchTarget { movedToWatchTarget.insert(w) }
                } else if space != 0, !pinnedFloat.contains(w), !scratchWindows.contains(w),
                          clipSpaces[w] == nil, animSpaces[w] == nil, wsWindows[w] == nil {
                    extraChecks.append((w, target))
                    if target == watchTarget { movedToWatchTarget.insert(w) }
                }
            }
        }

        var hideOps: [(wid: CGWindowID, gen: UInt64, prev: UInt64?)] = []
        var clips: [UInt64] = [], anims: [UInt64] = []
        var hiddenSid = space
        if !hides.isEmpty {
            if hiddenSid == 0 {
                hiddenSid = create?(cid, 1, 0) ?? 0
                space = hiddenSid
            }
            if hiddenSid != 0 {
                for w in hides {
                    let ev = evictOtherSets(w, keep: .hidden, borderReturn: borderReturn, borderSurface: borderSurface)
                    clips += ev.clips; anims += ev.anims
                    let prev = privateSpaceOf[w]
                    privateSpaceOf[w] = hiddenSid
                    let g = SpaceHider.nextMoveGen(for: w)
                    hideOps.append((w, g, prev))
                }
            }
        }

        updateCount()
        scheduleCleanup(clips: clips, anims: anims)

        let waitGen: UInt64 = onArrived != nil ? SpaceHider.nextShowWaitGen() : 0
        let watchSubset = watchWids.filter { movedToWatchTarget.contains($0) }
        guard !showOps.isEmpty || !extraChecks.isEmpty || !hideOps.isEmpty else {
            if let onArrived { DispatchQueue.main.async { MainActor.assumeIsolated { onArrived(Set(watchWids)) } } }
            return
        }

        let currentHiddenSid = hiddenSid
        let showSnap = showOps, extraSnap = extraChecks, hideSnap = hideOps
        txnQueue.async { [self] in
            guard SpaceHider.failHides.load() == 0 else { return }
            var ops: [miter_space_op_t] = []
            ops.reserveCapacity(showSnap.count + extraSnap.count + hideSnap.count)
            var activeShows: [(wid: CGWindowID, target: UInt64, gen: UInt64, prev: UInt64?)] = []
            var activeHides: [(wid: CGWindowID, gen: UInt64, prev: UInt64?)] = []

            for s in showSnap where SpaceHider.isCurrentMoveGen(s.wid, s.gen) {
                activeShows.append(s)
                ops.append(miter_space_op_t(wid: s.wid, targetSid: s.target, mask: 15))
            }
            if currentHiddenSid != 0 {
                for e in extraSnap where miter_space_window_in_space(e.wid, currentHiddenSid) {
                    ops.append(miter_space_op_t(wid: e.wid, targetSid: e.target, mask: 15))
                }
            }
            if currentHiddenSid != 0 {
                for h in hideSnap where SpaceHider.isCurrentMoveGen(h.wid, h.gen) {
                    activeHides.append(h)
                    ops.append(miter_space_op_t(wid: h.wid, targetSid: currentHiddenSid, mask: 15))
                }
            }

            if !ops.isEmpty {
                let rc = ops.withUnsafeBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return 0 }
                    return miter_space_assign_batch(base, UInt32(buf.count), 0)
                }
                // Only roll back on definitive pre-assign failure (nothing sent). Never retry inline on
                // txnQueue (avoid 500 ms double XPC head-of-line stalls that starve later moves) and never
                // restore `prev` role-Space SIDs that evictOtherSets + scheduleCleanup already destroyed or
                // pooled (+80 ms): restore only hidden Space membership or desktop (no key). Later flush /
                // verifyHidden retries naturally. `moveGen` ignores any superseded moves.
                if SpaceHider.isPreAssignFailure(rc) {
                    let sSnap = activeShows, hSnap = activeHides
                    DispatchQueue.main.async { [self] in
                        for s in sSnap where SpaceHider.isCurrentMoveGen(s.wid, s.gen) && privateSpaceOf[s.wid] == nil {
                            if s.prev == currentHiddenSid, currentHiddenSid != 0 {
                                privateSpaceOf[s.wid] = currentHiddenSid
                            } else {
                                privateSpaceOf.removeValue(forKey: s.wid)
                            }
                        }
                        for h in hSnap where SpaceHider.isCurrentMoveGen(h.wid, h.gen) && privateSpaceOf[h.wid] == currentHiddenSid {
                            if h.prev == currentHiddenSid, currentHiddenSid != 0 {
                                privateSpaceOf[h.wid] = currentHiddenSid
                            } else {
                                privateSpaceOf.removeValue(forKey: h.wid)
                            }
                        }
                        updateCount()
                    }
                }
            }

            if let onArrived {
                // Check ALL watchSubset windows physically (some may already be on target Space); passing
                // only `arrived` lets partial arrivals release independently without premature flashes.
                let toWait = watchSubset
                if toWait.isEmpty {
                    if SpaceHider.isCurrentShowWaitGen(waitGen) {
                        DispatchQueue.main.async { MainActor.assumeIsolated { onArrived([]) } }
                    }
                } else {
                    SpaceHider.waitForArrival(watchWids: toWait, target: watchTarget, waitGen: waitGen,
                                              startNS: armStartNS, onArrived: onArrived)
                }
            }
        }
    }

    /// True ONLY when `miter_space_assign_batch` failed before ANY assign was sent to WindowManager.
    /// Never true for `0`, `1` (confirm timeout), `-4` (send timeout), `-5` (assign NSError reply, possibly
    /// partial in mixed batches), or `-7` (post-send confirm alloc/exception).
    nonisolated private static func isPreAssignFailure(_ rc: Int32) -> Bool {
        rc == -2 || rc == -3 || rc == -6 || rc == -13 || rc == -14 || rc == -15 || rc == -20
    }

    /// The Spaces `wid` is on (empty while in a private Space).
    func spaces(of wid: CGWindowID) -> [UInt64] {
        guard let spacesFor, let a = spacesFor(spaceReadCid, 7, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
        return a.map(\.uint64Value)
    }

    // MARK: Always-on-top floating Space (AbsoluteLevel = 1, strictly below menu bar)

    var floatingSpaceID: UInt64 { floatSpace }
    var pinnedFloatingIDs: Set<CGWindowID> { pinnedFloat }
    var scratchWindowIDs: Set<CGWindowID> { scratchWindows }
    var privateWindowIDs: Set<CGWindowID> { Set(privateSpaceOf.keys) }
    var hasAnyAnimBorder: Bool { !animBorderWindows.isEmpty }
    func isPinnedFloating(_ wid: CGWindowID) -> Bool { pinnedFloat.contains(wid) }

    /// Pins showing floating window `wid` into our level-1 Space (above all tiles, below menu bar).
    func pinFloating(_ wid: CGWindowID, borderSurface: GPUBorderSurface? = nil) {
        guard compositorAvailable, SpaceHider.failHides.load() == 0 else { return }
        if floatSpace == 0 {
            let sid = create?(cid, 1, 0) ?? 0
            guard sid != 0 else { return }
            floatSpace = sid
            txnQueue.async { [self] in
                if let txn = txnCreate?(cid)?.takeRetainedValue() {
                    txnSpaceLevel?(txn, sid, 1)
                    txnShowSpace?(txn, sid)
                    _ = txnCommit?(txn, 0)
                }
            }
        }
        let inserted = pinnedFloat.insert(wid).inserted
        guard inserted || privateSpaceOf[wid] != floatSpace else { return }
        let ev = evictOtherSets(wid, keep: .float, borderReturn: floatSpace, borderSurface: borderSurface)
        updateCount()
        move([wid], to: floatSpace, isPrivateTarget: true)
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    /// Returns a pinned floating window back to `home` (desktop Space).
    func unpinFloating(_ wid: CGWindowID, to home: UInt64) {
        guard pinnedFloat.remove(wid) != nil else { return }
        updateCount()
        if home != 0 { move([wid], to: home, isPrivateTarget: false) }
        else { removeFromPrivateSpaceOnly(wid) }
    }

    /// Drops tracking when a window leaves Miter; returns it to `home` if it lived ONLY in a private
    /// Space so apps that "close" by hiding (`orderOut`, e.g. Shapr3D) reopen cleanly on desktop Space 1.
    /// Checks managed Space membership off-main on `txnQueue` (never blocking `@MainActor` on `mainCid`).
    func forget(_ wid: CGWindowID, returningTo home: UInt64 = 0, borderSurface: GPUBorderSurface? = nil) {
        let oldPrivate = privateSpaceOf.removeValue(forKey: wid)
        let ev = evictOtherSets(wid, keep: .none, borderReturn: home, borderSurface: borderSurface)
        let gen = SpaceHider.nextMoveGen(for: wid)
        updateCount()
        let sFn = spacesFor, c = cid
        txnQueue.async {
            if oldPrivate != nil, SpaceHider.failHides.load() == 0, SpaceHider.isCurrentMoveGen(wid, gen) {
                let onManaged = (sFn?(c, 7, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber])?.isEmpty == false
                var w = wid
                if onManaged || home == 0 {
                    _ = miter_space_assign(&w, 1, 0, 11, 0)
                } else {
                    _ = miter_space_assign(&w, 1, home, 15, 0)
                }
            }
            miter_space_bridge_forget(UInt32(wid))
        }
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    /// Removes `wid` from private Spaces only (empty target set + `mask = 11`: removes private Spaces
    /// while never touching managed desktop or native fullscreen `type = 4` Space memberships, and
    /// placing private-only windows back onto Space 1).
    func removeFromPrivateSpaceOnly(_ wid: CGWindowID, borderReturn: UInt64 = 0,
                                    borderSurface: GPUBorderSurface? = nil, forgetAfter: Bool = false) {
        let old = privateSpaceOf.removeValue(forKey: wid)
        let ev = evictOtherSets(wid, keep: .none, borderReturn: borderReturn, borderSurface: borderSurface)
        if old != nil || forgetAfter {
            txnQueue.async {
                if old != nil {
                    var w = wid
                    _ = miter_space_assign(&w, 1, 0, 11, 0)
                }
                // Scheduled on txnQueue AFTER the final assign so it can never be re-registered by that assign.
                if forgetAfter { miter_space_bridge_forget(UInt32(wid)) }
            }
        }
        updateCount()
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    // MARK: Compositor tile clipping (SLSTransactionSetSpaceShape) for self-resizing apps

    var clippedIDs: [CGWindowID] { Array(clipSpaces.keys).sorted() }
    func isClipped(_ wid: CGWindowID) -> Bool { clipSpaces[wid] != nil }

    /// Clips `wid` inside a shown level-0 private Space to `rect` (AX screen coords).
    /// Zero XPC on subsequent rect updates (~20 µs off-main `SLSTransactionSetSpaceShape`).
    func clip(_ wid: CGWindowID, to rect: CGRect, borderSurface: GPUBorderSurface? = nil) {
        guard compositorAvailable, SpaceHider.failHides.load() == 0, rect.width > 1, rect.height > 1 else { return }
        if let sid = clipSpaces[wid] {
            if privateSpaceOf[wid] != sid {
                move([wid], to: sid, isPrivateTarget: true)
            }
            guard clipRects[wid] != rect else { return }
            clipRects[wid] = rect
            txnQueue.async { [self] in
                if let txn = txnCreate?(cid)?.takeRetainedValue(), let reg = RawWindowAPI.makeRegion(rect) {
                    txnSpaceShape?(txn, sid, reg)
                    _ = txnCommit?(txn, 0)
                }
            }
            return
        }
        let sid = create?(cid, 1, 0) ?? 0
        guard sid != 0 else { return }
        let ev = evictOtherSets(wid, keep: .clip, borderReturn: sid, borderSurface: borderSurface)
        clipSpaces[wid] = sid
        clipRects[wid] = rect
        updateCount()
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue(), let reg = RawWindowAPI.makeRegion(rect) {
                txnSpaceShape?(txn, sid, reg)
                txnShowSpace?(txn, sid)
                _ = txnCommit?(txn, 0)
            }
        }
        move([wid], to: sid, isPrivateTarget: true)
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    /// Removes the compositor clip from `wid` and returns it to `home` (desktop Space).
    func unclip(_ wid: CGWindowID, to home: UInt64) {
        guard let sid = clipSpaces.removeValue(forKey: wid) else { return }
        clipRects[wid] = nil
        updateCount()
        if home != 0 { move([wid], to: home, isPrivateTarget: false) }
        else { removeFromPrivateSpaceOnly(wid) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
            destroyAsync(sid)
        }
    }

    // MARK: Compositor 120 FPS Space-Transform Animations (SLSTransactionSetSpaceTransform)

    func isTransforming(_ wid: CGWindowID) -> Bool { animSpaces[wid] != nil }
    func transformSpaceID(for wid: CGWindowID) -> UInt64? { animSpaces[wid] }
    func transformEpoch(for wid: CGWindowID) -> UInt64 { localTransformEpoch[wid] ?? 0 }

    /// Places `wid` into a pooled shown Space for GPU Space-transform animation.
    @discardableResult
    func beginTransform(_ wid: CGWindowID, level: Int32 = 0, includeBorder borderWid: UInt32 = 0,
                        borderFromSpace: UInt64 = 0, borderSurface: GPUBorderSurface? = nil,
                        onStartFailed: (@MainActor @Sendable ([CGWindowID]) -> Void)? = nil) -> UInt64 {
        beginTransforms([(wid, level, borderWid, borderFromSpace, borderSurface)], onStartFailed: onStartFailed)[wid] ?? 0
    }

    /// Batches multiple GPU Space-transform starts into ONE `miter_space_assign_batch(..., confirmTimeoutMs: 30)`
    /// transaction so multi-window swaps/reflows pay one ~5–10 ms setup instead of N serial ones.
    @discardableResult
    func beginTransforms(_ specs: [(wid: CGWindowID, level: Int32, borderWid: UInt32,
                                    borderFromSpace: UInt64, borderSurface: GPUBorderSurface?)],
                         onStartFailed: (@MainActor @Sendable ([CGWindowID]) -> Void)? = nil) -> [CGWindowID: UInt64] {
        guard transformAvailable, !specs.isEmpty, SpaceHider.failHides.load() == 0 else { return [:] }
        var out: [CGWindowID: UInt64] = [:]
        var clips: [UInt64] = [], anims: [UInt64] = []
        var moveEntries: [(wid: CGWindowID, sid: UInt64, gen: UInt64, prev: UInt64?)] = []
        var borderMoves: [(wid: CGWindowID, borderWid: UInt32, from: UInt64, to: UInt64, bGen: UInt64, surface: GPUBorderSurface?)] = []

        for spec in specs {
            let wid = spec.wid
            os_unfair_lock_lock(&SpaceHider.pendingClearLock)
            SpaceHider.pendingClear[wid] = nil
            os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
            localTransformEpoch[wid] = (localTransformEpoch[wid] ?? 0) &+ 1

            if let existing = animSpaces[wid] {
                if spec.borderWid != 0, animBorderWindows[wid] != spec.borderWid {
                    animBorderWindows[wid] = spec.borderWid
                    let bGen = SpaceHider.nextAnimBorderGen(for: wid)
                    borderMoves.append((wid, spec.borderWid, spec.borderFromSpace, existing, bGen, spec.borderSurface))
                    spec.borderSurface?.syncSpace(existing)
                    BorderFollower.shared.updateSpace(existing)
                }
                out[wid] = existing
                continue
            }
            let sid = acquireSpace(level: spec.level, show: true)
            guard sid != 0 else { continue }
            let ev = evictOtherSets(wid, keep: .anim)
            clips += ev.clips; anims += ev.anims
            animSpaces[wid] = sid
            if spec.borderWid != 0 {
                animBorderWindows[wid] = spec.borderWid
                let bGen = SpaceHider.nextAnimBorderGen(for: wid)
                borderMoves.append((wid, spec.borderWid, spec.borderFromSpace, sid, bGen, spec.borderSurface))
                spec.borderSurface?.syncSpace(sid)
                BorderFollower.shared.updateSpace(sid)
            }
            let prev = privateSpaceOf[wid]
            privateSpaceOf[wid] = sid
            let gen = SpaceHider.nextMoveGen(for: wid)
            moveEntries.append((wid, sid, gen, prev))
            out[wid] = sid
        }
        updateCount()
        if !borderMoves.isEmpty || !moveEntries.isEmpty {
            let bmSnap = borderMoves, meSnap = moveEntries
            let hiddenSpaceSid = space
            txnQueue.async { [self] in
                guard SpaceHider.failHides.load() == 0 else { return }
                let active = meSnap.filter { SpaceHider.isCurrentMoveGen($0.wid, $0.gen) }
                var rc: Int32 = 0
                if !active.isEmpty {
                    let ops = active.map { miter_space_op_t(wid: $0.wid, targetSid: $0.sid, mask: 15) }
                    rc = ops.withUnsafeBufferPointer { buf -> Int32 in
                        guard let base = buf.baseAddress else { return 0 }
                        return miter_space_assign_batch(base, UInt32(buf.count), 30)
                    }
                }
                if SpaceHider.isPreAssignFailure(rc) {
                    // Existing-anim retarget borders in bmSnap (never in `meSnap`) had their surface and
                    // follower already synced to `bm.to` on main: still move & order their border physically
                    // so those retargets complete without touching superseded `meSnap` windows.
                    let newIds = Set(meSnap.map(\.wid))
                    for bm in bmSnap where !newIds.contains(bm.wid) && SpaceHider.isCurrentAnimBorderGen(bm.wid, bm.bGen) {
                        if let surf = bm.surface, surf.trackedSpace != bm.to { continue }
                        RawWindowAPI.moveOwnWindows([bm.borderWid], from: bm.from, to: bm.to)
                        if let txn = txnCreate?(cid)?.takeRetainedValue() {
                            _ = RawWindowAPI.txnOrder?(txn, bm.borderWid, 1, bm.wid)
                            _ = txnCommit?(txn, 0)
                        }
                    }
                    DispatchQueue.main.async { [self] in
                        var failedWids: [CGWindowID] = [], failedSpaces: [UInt64] = []
                        for e in active where SpaceHider.isCurrentMoveGen(e.wid, e.gen)
                            && animSpaces[e.wid] == e.sid && privateSpaceOf[e.wid] == e.sid {
                            animSpaces.removeValue(forKey: e.wid)
                            animBorderWindows.removeValue(forKey: e.wid)
                            _ = SpaceHider.nextAnimBorderGen(for: e.wid)
                            os_unfair_lock_lock(&SpaceHider.pendingClearLock)
                            SpaceHider.pendingClear[e.wid] = nil
                            if let ep = localTransformEpoch[e.wid], ep != 0 { SpaceHider.clearedEpoch[e.wid] = ep }
                            os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
                            failedWids.append(e.wid)
                            failedSpaces.append(e.sid)
                            if let old = e.prev, old == hiddenSpaceSid, old != 0 {
                                privateSpaceOf[e.wid] = old
                            } else {
                                privateSpaceOf.removeValue(forKey: e.wid)
                            }
                            if let bm = bmSnap.first(where: { $0.wid == e.wid }), bm.from != 0 {
                                bm.surface?.syncSpaceIfMatching(e.sid, to: bm.from)
                                BorderFollower.shared.syncSpaceIfMatching(e.sid, to: bm.from)
                            }
                        }
                        guard !failedWids.isEmpty else { return }
                        if !hasAnyAnimBorder { BorderFollower.shared.setPaused(false) }
                        updateCount()
                        MainActor.assumeIsolated { onStartFailed?(failedWids) }
                        // Reset failed Spaces AFTER `onStartFailed` has drained `RTPacer` tracks and
                        // `clearedEpoch` blocked any queued `stepTranslations`, so no residual transform
                        // survives onto recycled Spaces.
                        let resetSpaces = failedSpaces
                        txnQueue.async { [self] in
                            os_unfair_lock_lock(&SpaceHider.transformCommitLock)
                            defer { os_unfair_lock_unlock(&SpaceHider.transformCommitLock) }
                            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                                for sid in resetSpaces {
                                    txnSpaceTransform?(txn, sid, 0, .identity)
                                    txnSpaceShape?(txn, sid, nil)
                                    txnSpaceAlpha?(txn, sid, 1.0)
                                }
                                _ = txnCommit?(txn, 0)
                            }
                        }
                        scheduleCleanup(clips: [], anims: failedSpaces)
                    }
                } else {
                    // Assign accepted/in flight: move animation borders into `animSid` AFTER window assigns
                    // so border and window arrive together (never border-only Space transforms on failure).
                    for bm in bmSnap where SpaceHider.isCurrentAnimBorderGen(bm.wid, bm.bGen) {
                        if let surf = bm.surface, surf.trackedSpace != bm.to { continue }
                        RawWindowAPI.moveOwnWindows([bm.borderWid], from: bm.from, to: bm.to)
                    }
                    // Order each animation border directly above its window once wid is inside animSid.
                    for bm in bmSnap where SpaceHider.isCurrentAnimBorderGen(bm.wid, bm.bGen) {
                        if let txn = txnCreate?(cid)?.takeRetainedValue() {
                            _ = RawWindowAPI.txnOrder?(txn, bm.borderWid, 1, bm.wid)
                            _ = txnCommit?(txn, 0)
                        }
                    }
                }
            }
        }
        scheduleCleanup(clips: clips, anims: anims)
        return out
    }

    /// Pure GPU translation (`sx = sy = 1`, zero text/UI stretching, ~25 µs off-main).
    func stepTranslation(_ wid: CGWindowID, dx: CGFloat, dy: CGFloat) {
        stepTranslations([(wid, dx, dy)])
    }

    /// Batches multiple Space translations into ONE `SLSTransaction` commit per animation tick
    /// (true mutual lockstep across all sliding windows and 1 MIG call instead of N).
    func stepTranslations(_ items: [(wid: CGWindowID, dx: CGFloat, dy: CGFloat)]) {
        var resolved: [(wid: UInt32, sid: UInt64, epoch: UInt64, dx: CGFloat, dy: CGFloat)] = []
        resolved.reserveCapacity(items.count)
        for item in items {
            guard let sid = animSpaces[item.wid] else { continue }
            resolved.append((item.wid, sid, localTransformEpoch[item.wid] ?? 0, item.dx, item.dy))
        }
        guard !resolved.isEmpty else { return }
        let snap = resolved
        txnQueue.async {
            SpaceHider.stepTranslationsDirect(snap)
        }
    }

    /// Lock-safe off-main batch commit usable directly by `txnQueue` AND `RTPacer.fastTracks`.
    nonisolated static func stepTranslationsDirect(_ items: [(wid: UInt32, sid: UInt64, epoch: UInt64, dx: CGFloat, dy: CGFloat)]) {
        guard !items.isEmpty else { return }
        os_unfair_lock_lock(&transformCommitLock)
        defer { os_unfair_lock_unlock(&transformCommitLock) }
        os_unfair_lock_lock(&pendingClearLock)
        var live: [(sid: UInt64, inv: CGAffineTransform)] = []
        live.reserveCapacity(items.count)
        for it in items {
            let stale = clearedEpoch[it.wid] == it.epoch && it.epoch != 0
            if !stale {
                live.append((it.sid, CGAffineTransform(translationX: -it.dx, y: -it.dy)))
            }
        }
        os_unfair_lock_unlock(&pendingClearLock)
        guard !live.isEmpty, let txn = staticTxnCreate?(staticCid)?.takeRetainedValue() else { return }
        for entry in live {
            staticTxnSpaceTransform?(txn, entry.sid, 0, entry.inv)
        }
        _ = staticTxnCommit?(txn, 0)
    }

    /// Uniform aspect-preserving scale around `center` + Space alpha (`~30 µs`), used for GPU
    /// close pop-out (`scale 1.0 → 0.94`, `alpha 1.0 → 0.0`) with zero text distortion.
    func stepPopout(_ wid: CGWindowID, center: CGPoint, scale: CGFloat, alpha: Float) {
        guard let sid = animSpaces[wid], scale > 0.05 else { return }
        let invS = 1.0 / scale
        let inv = CGAffineTransform(a: invS, b: 0, c: 0, d: invS,
                                    tx: center.x * (1.0 - invS),
                                    ty: center.y * (1.0 - invS))
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, inv)
                txnSpaceAlpha?(txn, sid, max(0, min(1, alpha)))
                _ = txnCommit?(txn, 0)
            }
        }
    }

    /// Arms zero-snap handoff: the microsecond `BorderFollower` receives `806`/`807` showing `wid`
    /// landed (before WindowServer composites the next vsync!), `clearTransformIfLanded`
    /// resets the Space transform to identity so there is zero snap-back frame.
    func armTransformLanding(_ wid: CGWindowID, from: CGRect, target: CGRect) {
        guard let sid = animSpaces[wid] else { return }
        let epoch = localTransformEpoch[wid] ?? 0
        SpaceHider.armTransformLandingDirect(wid, sid: sid, epoch: epoch, from: from, target: target)
    }

    nonisolated static func armTransformLandingDirect(_ wid: UInt32, sid: UInt64, epoch: UInt64,
                                                      from: CGRect, target: CGRect) {
        guard sid != 0 else { return }
        os_unfair_lock_lock(&pendingClearLock)
        pendingClear[wid] = (sid, from, target, epoch)
        os_unfair_lock_unlock(&pendingClearLock)
    }

    nonisolated private func cancelPendingClear(_ wid: CGWindowID) {
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        SpaceHider.pendingClear[wid] = nil
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
    }

    nonisolated static func hasPendingClear(_ wid: UInt32) -> Bool {
        os_unfair_lock_lock(&pendingClearLock)
        let has = pendingClear[wid] != nil
        os_unfair_lock_unlock(&pendingClearLock)
        return has
    }

    /// Called directly from `BorderFollower`'s event thread on `806`/`807` before next vsync.
    /// Matches both exact targets and cell-snapping windows (e.g., terminals) while waiting for
    /// both position and size writes when an animation changes both. When `borderSurface` is given,
    /// moves the border to `bounds` in the EXACT SAME `SLSTransaction` that resets the Space
    /// transform to `.identity` — zero landing jump frame for border-in-Space pure translations!
    nonisolated static func clearTransformIfLanded(_ wid: UInt32, bounds: CGRect,
                                                   borderSurface: GPUBorderSurface? = nil) -> Bool {
        os_unfair_lock_lock(&pendingClearLock)
        guard let entry = pendingClear[wid] else { os_unfair_lock_unlock(&pendingClearLock); return false }
        let exact = abs(bounds.minX - entry.target.minX) < 2 && abs(bounds.minY - entry.target.minY) < 2
            && abs(bounds.width - entry.target.width) < 2 && abs(bounds.height - entry.target.height) < 2
        let dxNeed = abs(entry.target.minX - entry.from.minX)
        let dyNeed = abs(entry.target.minY - entry.from.minY)
        let dwNeed = abs(entry.target.width - entry.from.width)
        let dhNeed = abs(entry.target.height - entry.from.height)
        let movedX = dxNeed <= 2 || abs(bounds.minX - entry.target.minX) < max(4, dxNeed * 0.5)
        let movedY = dyNeed <= 2 || abs(bounds.minY - entry.target.minY) < max(4, dyNeed * 0.5)
        let sizedW = dwNeed <= 2 || abs(bounds.width - entry.target.width) < max(4, dwNeed * 0.5)
        let sizedH = dhNeed <= 2 || abs(bounds.height - entry.target.height) < max(4, dhNeed * 0.5)
        let matched = exact || (movedX && movedY && sizedW && sizedH)
        os_unfair_lock_unlock(&pendingClearLock)
        guard matched else { return false }

        // Acquire `transformCommitLock` -> `pendingClearLock` (matching `stepTranslationsDirect` lock order!)
        // so `@MainActor` / `hasPendingClear` never blocks behind `SLSTransactionCommit` Mach IPC.
        os_unfair_lock_lock(&transformCommitLock)
        defer { os_unfair_lock_unlock(&transformCommitLock) }
        os_unfair_lock_lock(&pendingClearLock)
        guard let live = pendingClear[wid], live.epoch == entry.epoch else {
            os_unfair_lock_unlock(&pendingClearLock)
            return false
        }
        pendingClear[wid] = nil
        if live.epoch != 0 { clearedEpoch[wid] = live.epoch }
        os_unfair_lock_unlock(&pendingClearLock)

        if let txn = staticTxnCreate?(staticCid)?.takeRetainedValue() {
            staticTxnSpaceTransform?(txn, live.sid, 0, .identity)
            staticTxnSpaceShape?(txn, live.sid, nil)
            if let surf = borderSurface {
                let pad = surf.outerPad
                _ = RawWindowAPI.txnMove?(txn, surf.wid, CGPoint(x: bounds.minX - pad, y: bounds.minY - pad))
            }
            _ = staticTxnCommit?(txn, 0)
        }
        return true
    }

    /// Finishes the compositor Space-transform animation, restores any border moved into `animSid`,
    /// returns `wid` to `returnSpace`, and recycles `sid` back into `spacePool`.
    func endTransform(_ wid: CGWindowID, returningTo returnSpace: UInt64, isPrivateTarget: Bool = false,
                      workspace: (CGDirectDisplayID, Int)? = nil, restoreBorder: UInt32 = 0,
                      borderSurface: GPUBorderSurface? = nil) {
        cancelPendingClear(wid)
        guard let sid = animSpaces.removeValue(forKey: wid) else { return }
        let animBorder = animBorderWindows.removeValue(forKey: wid)
        _ = SpaceHider.nextAnimBorderGen(for: wid)
        if let (d, ws) = workspace, returnSpace != 0 {
            wsWindows[wid] = wsKey(d, ws)
        }
        updateCount()
        if restoreBorder != 0, returnSpace != 0 {
            txnQueue.async {
                RawWindowAPI.moveOwnWindows([restoreBorder], from: sid, to: returnSpace)
            }
            borderSurface?.syncSpace(returnSpace)
            BorderFollower.shared.updateSpace(returnSpace)
        } else if let animBorder, returnSpace != 0 {
            txnQueue.async {
                if RawWindowAPI.evacuateOwnWindowIfIn(animBorder, space: sid, to: returnSpace) {
                    DispatchQueue.main.async { borderSurface?.syncSpaceIfMatching(sid, to: returnSpace) }
                    BorderFollower.shared.syncSpaceIfMatching(sid, to: returnSpace)
                }
            }
        }
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, .identity)
                txnSpaceShape?(txn, sid, nil)
                txnSpaceAlpha?(txn, sid, 1.0)
                _ = txnCommit?(txn, 0)
            }
        }
        if returnSpace != 0 {
            move([wid], to: returnSpace, isPrivateTarget: isPrivateTarget, confirm: false)
        } else {
            removeFromPrivateSpaceOnly(wid)
        }
        // Release sid only after queued evacuation txn runs and confirms wid left; never pool a dirty Space.
        let gen = tearDownGeneration
        txnQueue.asyncAfter(deadline: .now() + 0.08) { [self] in
            if miter_space_window_in_space(wid, sid) {
                // Destroy returns any leftover window to Space 1 instead of contaminating spacePool.
                _ = destroy?(cid, sid)
            } else {
                DispatchQueue.main.async { [self] in releaseSpace(sid, generation: gen) }
            }
        }
    }

    // MARK: Per-workspace compositor Spaces + GPU slide/fade transitions

    private func wsKey(_ d: CGDirectDisplayID, _ ws: Int) -> String { "\(d):\(ws)" }

    /// Ensures a private Space exists for `(display, ws)` and returns its Space ID.
    func ensureWorkspaceSpace(display: CGDirectDisplayID, workspace: Int, shown: Bool) -> UInt64 {
        guard SpaceHider.failHides.load() == 0 else { return 0 }
        let key = wsKey(display, workspace)
        if let sid = wsSpaces[key] { return sid }
        guard compositorAvailable, let sid = create?(cid, 1, 0), sid != 0 else { return 0 }
        wsSpaces[key] = sid
        if shown {
            let prev = wsShown[display] ?? 0
            wsShown[display] = sid
            txnQueue.async { [self] in
                if let txn = txnCreate?(cid)?.takeRetainedValue() {
                    if prev != 0, prev != sid {
                        txnSpaceTransform?(txn, prev, 0, .identity)
                        txnSpaceAlpha?(txn, prev, 1.0)
                        txnSpaceShape?(txn, prev, nil)
                        txnHideSpace?(txn, prev)
                    }
                    txnShowSpace?(txn, sid)
                    _ = txnCommit?(txn, 0)
                }
            }
        }
        return sid
    }

    /// Assigns `wids` into the private Space for `(display, ws)`. Returns the subset newly moved.
    @discardableResult
    func assignToWorkspace(_ wids: [CGWindowID], display: CGDirectDisplayID, workspace: Int, shown: Bool,
                           borderSurface: GPUBorderSurface? = nil) -> [CGWindowID] {
        guard !wids.isEmpty, SpaceHider.failHides.load() == 0 else { return [] }
        let sid = ensureWorkspaceSpace(display: display, workspace: workspace, shown: shown)
        guard sid != 0 else { return [] }
        let key = wsKey(display, workspace)
        var toMove: [CGWindowID] = []
        var clips: [UInt64] = [], anims: [UInt64] = []
        for w in wids {
            if wsWindows[w] != key || privateSpaceOf[w] != sid {
                let ev = evictOtherSets(w, keep: .ws, borderReturn: sid, borderSurface: borderSurface)
                clips += ev.clips; anims += ev.anims
                wsWindows[w] = key
                toMove.append(w)
            }
        }
        guard !toMove.isEmpty else { return [] }
        updateCount()
        move(toMove, to: sid, isPrivateTarget: true)
        scheduleCleanup(clips: clips, anims: anims)
        if shown {
            // Some apps (Chromium/Brave) re-attach a brand-new window to Desktop Space 1 shortly
            // after creation; re-eject any stragglers 150 ms later so workspace switches stay atomic.
            let checkWids = toMove
            let gen = tearDownGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
                guard SpaceHider.failHides.load() == 0, gen == tearDownGeneration else { return }
                let stragglers = checkWids.filter { self.wsWindows[$0] == key && !self.spaces(of: $0).isEmpty }
                if !stragglers.isEmpty { self.move(stragglers, to: sid, isPrivateTarget: true) }
            }
        }
        return toMove
    }

    /// Forces `wid` out of Desktop Space 1 back into its workspace Space (used for late-attaching apps).
    func reassignToWorkspace(_ wid: CGWindowID, display: CGDirectDisplayID, workspace: Int, shown: Bool) {
        guard SpaceHider.failHides.load() == 0 else { return }
        let sid = ensureWorkspaceSpace(display: display, workspace: workspace, shown: shown)
        guard sid != 0 else { return }
        let ev = evictOtherSets(wid, keep: .ws, borderReturn: sid)
        wsWindows[wid] = wsKey(display, workspace)
        updateCount()
        move([wid], to: sid, isPrivateTarget: true)
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    /// Ensures `active`'s Space is shown on `display` when a workspace changes outside `switchWorkspace`.
    func syncActiveWorkspace(display: CGDirectDisplayID, active: Int) {
        guard compositorAvailable, SpaceHider.failHides.load() == 0 else { return }
        let target = wsSpaces[wsKey(display, active)] ?? 0
        let prev = wsShown[display] ?? 0
        guard prev != target else { return }
        wsShown[display] = target == 0 ? nil : target
        txnQueue.async { [self] in
            guard let txn = txnCreate?(cid)?.takeRetainedValue() else { return }
            if prev != 0 {
                txnSpaceTransform?(txn, prev, 0, .identity)
                txnSpaceAlpha?(txn, prev, 1.0)
                txnSpaceShape?(txn, prev, nil)
                txnHideSpace?(txn, prev)
            }
            if target != 0 {
                txnSpaceTransform?(txn, target, 0, .identity)
                txnSpaceAlpha?(txn, target, 1.0)
                txnSpaceShape?(txn, target, nil)
                txnShowSpace?(txn, target)
            }
            _ = txnCommit?(txn, 0)
        }
    }

    /// Atomically hides `fromWs` and shows `toWs` on `display` in ONE ~34 µs off-main `SLSTransaction`
    /// (measured 0.33 ms median, 0/30 frame splits, zero XPC, <0.5 ms main thread!).
    func switchWorkspace(display: CGDirectDisplayID, from fromWs: Int, to toWs: Int) {
        guard compositorAvailable, SpaceHider.failHides.load() == 0 else { return }
        let fromSid = wsSpaces[wsKey(display, fromWs)]
        let toSid = ensureWorkspaceSpace(display: display, workspace: toWs, shown: false)
        wsShown[display] = toSid == 0 ? nil : toSid
        txnQueue.async { [self] in
            guard let txn = txnCreate?(cid)?.takeRetainedValue() else { return }
            if let fromSid, fromSid != toSid {
                txnSpaceTransform?(txn, fromSid, 0, .identity)
                txnSpaceAlpha?(txn, fromSid, 1.0)
                txnSpaceShape?(txn, fromSid, nil)
                txnHideSpace?(txn, fromSid)
            }
            if toSid != 0 {
                txnSpaceTransform?(txn, toSid, 0, .identity)
                txnSpaceAlpha?(txn, toSid, 1.0)
                txnSpaceShape?(txn, toSid, nil)
                txnShowSpace?(txn, toSid)
            }
            _ = txnCommit?(txn, 0)
        }
    }

    /// Returns all windows in per-workspace Spaces back to their desktop Space and destroys `wsSpaces`
    /// (used when `workspace_spaces` is turned off on hot reload).
    func tearDownWorkspaceSpaces(returningTo homeFor: (CGWindowID) -> UInt64) {
        let keys = Array(wsWindows.keys)
        var byHome: [UInt64: [CGWindowID]] = [:]
        var noHome: [CGWindowID] = []
        for w in keys {
            let dest = homeFor(w)
            if dest != 0 { byHome[dest, default: []].append(w) } else { noHome.append(w) }
        }
        let sids = Array(Set(wsSpaces.values))
        wsSpaces.removeAll(); wsShown.removeAll(); wsWindows.removeAll()
        for (dest, group) in byHome { move(group, to: dest, isPrivateTarget: false) }
        for w in noHome { removeFromPrivateSpaceOnly(w) }
        updateCount()
        if !sids.isEmpty {
            // Destroy on txnQueue AFTER all queued evacuation moves complete (serial FIFO), not on a blind timer.
            txnQueue.async { [self] in
                for sid in sids { _ = destroy?(cid, sid) }
            }
        }
    }

    /// Evacuates and recycles workspace Spaces belonging to disconnected displays.
    func pruneOfflineWorkspaceSpaces(validDisplays: Set<CGDirectDisplayID>, homeFor: (CGWindowID) -> UInt64) {
        var deadKeys = Set<String>()
        for key in wsSpaces.keys {
            guard let head = key.split(separator: ":", maxSplits: 1).first,
                  let d = UInt32(head), validDisplays.contains(d) else {
                deadKeys.insert(key)
                continue
            }
        }
        for d in wsShown.keys where !validDisplays.contains(d) { wsShown.removeValue(forKey: d) }
        guard !deadKeys.isEmpty else { return }
        var sidsToDestroy: [UInt64] = []
        for k in deadKeys {
            if let sid = wsSpaces.removeValue(forKey: k) { sidsToDestroy.append(sid) }
        }
        let affected = wsWindows.compactMap { entry -> CGWindowID? in deadKeys.contains(entry.value) ? entry.key : nil }
        for w in affected {
            wsWindows[w] = nil
            let dest = homeFor(w)
            if dest != 0 { move([w], to: dest, isPrivateTarget: false) }
            else { removeFromPrivateSpaceOnly(w) }
        }
        updateCount()
        if !sidsToDestroy.isEmpty {
            let doomed = sidsToDestroy
            txnQueue.async { [self] in
                for sid in doomed { _ = destroy?(cid, sid) }
            }
        }
    }

    /// Starts an animated GPU workspace transition on `display` (both Spaces shown simultaneously
    /// during the slide/fade). Returns `(outSid, inSid)`.
    func beginWorkspaceTransition(display: CGDirectDisplayID, from fromWs: Int, to toWs: Int) -> (outSid: UInt64, inSid: UInt64) {
        guard transformAvailable, SpaceHider.failHides.load() == 0 else { return (0, 0) }
        let fromSid = wsSpaces[wsKey(display, fromWs)] ?? 0
        let toSid = ensureWorkspaceSpace(display: display, workspace: toWs, shown: false)
        if toSid != 0 { wsShown[display] = toSid }
        return (fromSid, toSid)
    }

    /// Updates both outgoing and incoming workspace Spaces (`Transform` + `Alpha` + hard display
    /// `Shape` clip) in ONE ~45 µs off-main `SLSTransaction`.
    func stepWorkspaceTransition(outSid: UInt64, inSid: UInt64,
                                 outDx: CGFloat, outAlpha: Float,
                                 inDx: CGFloat, inAlpha: Float,
                                 clipRect: CGRect) {
        guard transformAvailable else { return }
        txnQueue.async { [self] in
            guard let txn = txnCreate?(cid)?.takeRetainedValue() else { return }
            let clip = RawWindowAPI.makeRegion(clipRect)
            if outSid != 0 && outSid != inSid {
                txnShowSpace?(txn, outSid)
                txnSpaceTransform?(txn, outSid, 0, CGAffineTransform(translationX: -outDx, y: 0))
                txnSpaceAlpha?(txn, outSid, max(0, min(1, outAlpha)))
                if let clip { txnSpaceShape?(txn, outSid, clip) }
            }
            if inSid != 0 {
                txnShowSpace?(txn, inSid)
                txnSpaceTransform?(txn, inSid, 0, CGAffineTransform(translationX: -inDx, y: 0))
                txnSpaceAlpha?(txn, inSid, max(0, min(1, inAlpha)))
                if let clip { txnSpaceShape?(txn, inSid, clip) }
            }
            _ = txnCommit?(txn, 0)
        }
    }

    /// Completes a workspace transition: resets transforms/alpha/clip to identity and hides `outSid`.
    func finishWorkspaceTransition(outSid: UInt64, inSid: UInt64, hideOutgoing: Bool = true) {
        guard transformAvailable else { return }
        txnQueue.async { [self] in
            guard let txn = txnCreate?(cid)?.takeRetainedValue() else { return }
            if outSid != 0 && outSid != inSid {
                txnSpaceTransform?(txn, outSid, 0, .identity)
                txnSpaceAlpha?(txn, outSid, 1.0)
                txnSpaceShape?(txn, outSid, nil)
                if hideOutgoing { txnHideSpace?(txn, outSid) }
            }
            if inSid != 0 {
                txnSpaceTransform?(txn, inSid, 0, .identity)
                txnSpaceAlpha?(txn, inSid, 1.0)
                txnSpaceShape?(txn, inSid, nil)
                txnShowSpace?(txn, inSid)
            }
            _ = txnCommit?(txn, 0)
        }
    }

    // MARK: Dedicated Level-2 Scratchpad Space (special workspace slide/fade)

    var scratchSpaceID: UInt64 { scratchSpace }
    func isInScratchSpace(_ wid: CGWindowID) -> Bool { scratchWindows.contains(wid) }

    /// Assigns scratchpad windows into a dedicated level-2 private Space (above tiles & floating,
    /// strictly below the macOS menu bar).
    func assignToScratchSpace(_ wids: [CGWindowID], shown: Bool, borderSurface: GPUBorderSurface? = nil) {
        guard transformAvailable, !wids.isEmpty, SpaceHider.failHides.load() == 0 else { return }
        if scratchSpace == 0 {
            let sid = create?(cid, 1, 0) ?? 0
            guard sid != 0 else { return }
            scratchSpace = sid
            txnQueue.async { [self] in
                if let txn = txnCreate?(cid)?.takeRetainedValue() {
                    txnSpaceLevel?(txn, sid, 2)
                    if shown { txnShowSpace?(txn, sid) } else { txnHideSpace?(txn, sid) }
                    _ = txnCommit?(txn, 0)
                }
            }
        }
        var toMove: [CGWindowID] = []
        var clips: [UInt64] = [], anims: [UInt64] = []
        for w in wids {
            let ev = evictOtherSets(w, keep: .scratch, borderReturn: scratchSpace, borderSurface: borderSurface)
            clips += ev.clips; anims += ev.anims
            if scratchWindows.insert(w).inserted || privateSpaceOf[w] != scratchSpace {
                toMove.append(w)
            }
        }
        guard !toMove.isEmpty else { return }
        updateCount()
        move(toMove, to: scratchSpace, isPrivateTarget: true, confirm: true)
        scheduleCleanup(clips: clips, anims: anims)
    }

    func removeFromScratchSpace(_ wid: CGWindowID, to home: UInt64) {
        guard scratchWindows.remove(wid) != nil else { return }
        updateCount()
        if home != 0 { move([wid], to: home, isPrivateTarget: false) }
        else { removeFromPrivateSpaceOnly(wid) }
    }

    /// Animates the scratchpad Space (`dy` slide + subtle uniform `scale` + `alpha`) in ONE ~30 µs txn.
    func stepScratchpad(dy: CGFloat, scale: CGFloat, center: CGPoint, alpha: Float) {
        guard scratchSpace != 0, scale > 0.05 else { return }
        let sid = scratchSpace
        let invS = 1.0 / scale
        // Screen -> source: first undo screen translation (dy), then uniform scale around center.
        let inv = CGAffineTransform(a: invS, b: 0, c: 0, d: invS,
                                    tx: center.x * (1.0 - invS),
                                    ty: center.y * (1.0 - invS) - dy * invS)
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceLevel?(txn, sid, 2)
                txnShowSpace?(txn, sid)
                txnSpaceTransform?(txn, sid, 0, inv)
                txnSpaceAlpha?(txn, sid, max(0, min(1, alpha)))
                _ = txnCommit?(txn, 0)
            }
        }
    }

    /// Settles scratchpad Space to `.identity` + `alpha = 1.0` (and hides it if `!visible`).
    func finishScratchpad(visible: Bool) {
        guard scratchSpace != 0 else { return }
        let sid = scratchSpace
        txnQueue.async { [self] in
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, .identity)
                txnSpaceAlpha?(txn, sid, 1.0)
                if visible { txnShowSpace?(txn, sid) } else { txnHideSpace?(txn, sid) }
                _ = txnCommit?(txn, 0)
            }
        }
    }

    /// Space ID that a border window should live in to order directly above `wid`.
    /// Pure-translation animations place the border inside `animSpaces[wid]` (`animBorderWindows[wid] != nil`)
    /// for 0.000 ms hardware lockstep; scale animations keep it outside to avoid scaling border width.
    func borderSpace(for wid: CGWindowID, home: UInt64) -> UInt64 {
        if scratchWindows.contains(wid), scratchSpace != 0 { return scratchSpace }
        if animBorderWindows[wid] != nil, let asid = animSpaces[wid], asid != 0 { return asid }
        if pinnedFloat.contains(wid), floatSpace != 0 { return floatSpace }
        if let cs = clipSpaces[wid], cs != 0 { return cs }
        if let key = wsWindows[wid], let ws = wsSpaces[key], ws != 0 { return ws }
        return home
    }

    /// While windows live in our Spaces or Miter-hidden apps, a main thread that stops answering
    /// for `seconds` runs `onHang` (unhiding apps) and exits on purpose so WindowServer restores
    /// Spaces and launchd restarts Miter (KeepAlive on a failed exit).
    /// Parks on `watchdogCond` while disarmed or asleep (zero idle wakeups) and pings every 3 s when armed.
    nonisolated func startWatchdog(seconds: Double, armed: @escaping @Sendable () -> Bool,
                                   onHang: (@Sendable () -> Void)? = nil) {
        let pong = AtomicCount()                       // when main last answered, in ms
        pong.set(Int(nowNS() / 1_000_000))
        Thread.detachNewThread {
            var wasArmed = false
            while true {
                SpaceHider.watchdogCond.lock()
                let asleep = SpaceHider.watchdogAsleep
                let isArmed = !asleep && armed()
                if !isArmed {
                    wasArmed = false
                    // Wake periodically as a safety backstop (15 s) or immediately when signaled.
                    SpaceHider.watchdogCond.wait(until: Date(timeIntervalSinceNow: 15.0))
                    SpaceHider.watchdogCond.unlock()
                    continue
                }
                SpaceHider.watchdogCond.unlock()

                if !wasArmed { pong.set(Int(nowNS() / 1_000_000)) }
                DispatchQueue.main.async { pong.set(Int(nowNS() / 1_000_000)) }
                wasArmed = true

                // Poll every <= 3 s while healthy, scaled below `seconds` so `--grace-scale` test
                // daemons (e.g. `seconds = 2.5`) never out-sleep their own hang threshold.
                let healthyPoll = max(0.25, min(3.0, seconds * 0.4))
                let silentNow = Double(Int(nowNS() / 1_000_000) - pong.load()) / 1000
                let sleepSec = silentNow > healthyPoll + 0.5 ? min(1.0, healthyPoll) : healthyPoll
                SpaceHider.watchdogCond.lock()
                SpaceHider.watchdogCond.wait(until: Date(timeIntervalSinceNow: sleepSec))
                let asleepAfter = SpaceHider.watchdogAsleep
                SpaceHider.watchdogCond.unlock()
                guard !asleepAfter else { wasArmed = false; continue }

                let silent = Double(Int(nowNS() / 1_000_000) - pong.load()) / 1000
                if silent > seconds, armed() {
                    // Unhide first: stdout errors/broken pipes must never prevent recovery.
                    onHang?()
                    let msg = "main thread not answering for \(Int(silent)) s with hidden windows: restoring and exiting\n"
                    if let bytes = msg.data(using: .utf8) {
                        _ = bytes.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
                    }
                    _exit(3)
                }
            }
        }
    }

    /// Returns all windows in floating, scratchpad, animating, clipped, and workspace Spaces back to
    /// their per-window home desktop Space, then destroys our Spaces (after async XPC moves settle).
    func tearDown(returningTo homeFor: (CGWindowID) -> UInt64, borderSurface: GPUBorderSurface? = nil, destroySpaces: Bool = true) {
        tearDownGeneration &+= 1
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        SpaceHider.pendingClear.removeAll()
        SpaceHider.clearedEpoch.removeAll()
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
        let all = Set(privateSpaceOf.keys).union(pinnedFloat).union(scratchWindows)
            .union(clipSpaces.keys).union(animSpaces.keys).union(wsWindows.keys)
        var byHome: [UInt64: [CGWindowID]] = [:]
        for w in all {
            let dest = homeFor(w)
            if dest != 0 { byHome[dest, default: []].append(w) }
        }
        // Evacuate any animation border windows back to their home Spaces before destroying animSpaces.
        for (w, bWid) in animBorderWindows {
            _ = SpaceHider.nextAnimBorderGen(for: w)
            if let asid = animSpaces[w] {
                let dest = homeFor(w)
                if dest != 0 {
                    txnQueue.async {
                        if RawWindowAPI.evacuateOwnWindowIfIn(bWid, space: asid, to: dest) {
                            DispatchQueue.main.async { borderSurface?.syncSpaceIfMatching(asid, to: dest) }
                        }
                    }
                }
            }
        }
        var sidsToDestroy: [UInt64] = []
        sidsToDestroy += clipSpaces.values
        sidsToDestroy += animSpaces.values
        sidsToDestroy += spacePool
        sidsToDestroy += wsSpaces.values
        if scratchSpace != 0 { sidsToDestroy.append(scratchSpace); scratchSpace = 0 }
        if floatSpace != 0 { sidsToDestroy.append(floatSpace); floatSpace = 0 }
        if space != 0 { sidsToDestroy.append(space); space = 0 }
        pinnedFloat.removeAll()
        scratchWindows.removeAll()
        clipSpaces.removeAll(); clipRects.removeAll()
        animSpaces.removeAll(); animBorderWindows.removeAll()
        spacePool.removeAll()
        wsSpaces.removeAll(); wsShown.removeAll(); wsWindows.removeAll()
        privateSpaceOf.removeAll()
        if !byHome.isEmpty {
            var ops: [miter_space_op_t] = []
            for (dest, group) in byHome {
                for w in group {
                    _ = SpaceHider.nextMoveGen(for: w)
                    ops.append(miter_space_op_t(wid: w, targetSid: dest, mask: 15))
                }
            }
            if !ops.isEmpty {
                let opsSnap = ops
                txnQueue.async {
                    opsSnap.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress { _ = miter_space_assign_batch(base, UInt32(buf.count), 0) }
                    }
                }
            }
        }
        updateCount()
        if destroySpaces, !sidsToDestroy.isEmpty {
            if byHome.isEmpty {
                for sid in sidsToDestroy { destroyAsync(sid) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in
                    for sid in sidsToDestroy { destroyAsync(sid) }
                }
            }
        }
    }

    func tearDown(returningTo home: UInt64 = 0, borderSurface: GPUBorderSurface? = nil, destroySpaces: Bool = true) {
        tearDown(returningTo: { _ in home }, borderSurface: borderSurface, destroySpaces: destroySpaces)
    }

    /// Moves `wids` to `sid` via the WindowManager transaction Space-assignment bridge (`mask = 15`).
    /// Pass `confirm: true` ONLY when a subsequent Space transform depends on immediate membership
    /// (`beginTransform`, `assignToScratchSpace`) — never on `hide`/`show`, which avoids 5–30 ms
    /// `txnQueue` head-of-line blocking on rapid workspace switches.
    private func move(_ wids: [CGWindowID], to sid: UInt64, isPrivateTarget: Bool,
                      confirm: Bool = false, forgetAfter: Bool = false) {
        guard sid != 0, !wids.isEmpty else { return }
        let entries: [(wid: CGWindowID, gen: UInt64, prev: UInt64?)] = wids.map { w in
            let old = privateSpaceOf[w]
            privateSpaceOf[w] = isPrivateTarget ? sid : nil
            return (w, SpaceHider.nextMoveGen(for: w), old)
        }
        updateCount()
        let confirmMs: UInt32 = confirm ? 30 : 0
        let hiddenSpaceSid = space
        txnQueue.async {
            guard SpaceHider.failHides.load() == 0 else { return }
            let active = entries.filter { SpaceHider.isCurrentMoveGen($0.wid, $0.gen) }
            if !active.isEmpty {
                let activeWids = active.map(\.wid)
                let rc = activeWids.withUnsafeBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return 0 }
                    return miter_space_assign(base, UInt32(buf.count), sid, 15, confirmMs)
                }
                if forgetAfter {
                    for w in wids { miter_space_bridge_forget(UInt32(w)) }
                    return
                }
                // Roll back ONLY on definitive pre-send failures (`isPreAssignFailure`), never restoring
                // evicted role-Space SIDs (only hidden Space membership or desktop absence). No inline
                // retry on txnQueue: `txnQueue` stays responsive and callers re-flush cleanly.
                guard SpaceHider.isPreAssignFailure(rc) else { return }
                DispatchQueue.main.async { [self] in
                    let intended: UInt64? = isPrivateTarget ? sid : nil
                    for e in active where SpaceHider.isCurrentMoveGen(e.wid, e.gen) && privateSpaceOf[e.wid] == intended {
                        if let old = e.prev, old == hiddenSpaceSid, old != 0 {
                            privateSpaceOf[e.wid] = old
                        } else {
                            privateSpaceOf.removeValue(forKey: e.wid)
                        }
                    }
                    updateCount()
                }
            } else if forgetAfter {
                for w in wids { miter_space_bridge_forget(UInt32(w)) }
            }
        }
    }
}

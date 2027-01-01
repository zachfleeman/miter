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

    /// Dedicated serial high-priority queue for all `SLSTransaction*` Space commits so the main
    /// thread never stalls waiting on Mach IPC during workspace switches or clip updates.
    nonisolated private let txnQueue = DispatchQueue(label: "miter.space-txn", qos: .userInteractive)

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

    /// Lock-guarded map of animating windows waiting for their final AX resize to land on `806`/`807`,
    /// so `BorderFollower` can clear the Space transform to identity BEFORE the next vsync frame!
    nonisolated(unsafe) private static var pendingClearLock = os_unfair_lock()
    nonisolated(unsafe) private static var pendingClear: [UInt32: (sid: UInt64, from: CGRect, target: CGRect, epoch: UInt64)] = [:]
    nonisolated(unsafe) private static var transformEpoch: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private static var clearedEpoch: [UInt32: UInt64] = [:]
    nonisolated(unsafe) private static var staticTxnCreate: TxnCreateFn?
    nonisolated(unsafe) private static var staticTxnCommit: TxnCommitFn?
    nonisolated(unsafe) private static var staticTxnSpaceShape: TxnSpaceShapeFn?
    nonisolated(unsafe) private static var staticTxnSpaceTransform: TxnSpaceTransformFn?
    nonisolated(unsafe) private static var staticCid: Int32 = 0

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
        cid = sym("SLSMainConnectionID", MainConnFn.self)?() ?? 0
        SpaceHider.staticTxnCreate = txnCreate
        SpaceHider.staticTxnCommit = txnCommit
        SpaceHider.staticTxnSpaceShape = txnSpaceShape
        SpaceHider.staticTxnSpaceTransform = txnSpaceTransform
        SpaceHider.staticCid = cid
    }

    private var bridgePermitted: Bool?
    private var bridgeFailUntil: UInt64 = 0

    private var symbolsPresent: Bool {
        create != nil && destroy != nil && spacesFor != nil && miter_space_bridge_available()
    }

    /// Spaces `wid` belongs to across both managed and private Space types (`SLSCopySpaces` mask 0xf).
    private func allSpaces(of wid: CGWindowID) -> [UInt64] {
        guard let spacesFor, let a = spacesFor(cid, 0xf, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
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
        activeSpaceCount.set(pinnedFloat.count + scratchWindows.count + clipSpaces.count + animSpaces.count + wsWindows.count)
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
            cancelPendingClear(wid)
            if let animBorder, borderReturn != 0 {
                if RawWindowAPI.evacuateOwnWindowIfIn(animBorder, space: asid, to: borderReturn) {
                    borderSurface?.syncSpaceIfMatching(asid, to: borderReturn)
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
        move(wids, to: space, isPrivateTarget: true)
        scheduleCleanup(clips: clips, anims: anims)
    }

    /// Puts `wids` on `target` (a display's desktop Space). Never evicts a window placed in another role
    /// Space (`floatSpace`/`clipSpaces`/`wsSpaces`/`scratchSpace`/`animSpaces`), and never filters out a
    /// window still physically inside our hidden `space` just because optimistic `privateSpaceOf` differed.
    /// Optional `onArrived` fires once on main (early when all confirmed on `target`, else after 60 ms cap),
    /// polled off `txnQueue` on a global thread so pending Space moves never queue behind confirmation.
    func show(_ wids: [CGWindowID], on target: UInt64, onArrived: (@MainActor @Sendable (Set<CGWindowID>) -> Void)? = nil) {
        guard available, !wids.isEmpty, target != 0 else {
            if let onArrived { DispatchQueue.main.async { MainActor.assumeIsolated { onArrived([]) } } }
            return
        }
        var stillHidden: [CGWindowID] = []
        var extraCheck: [CGWindowID] = []
        for w in wids {
            if privateSpaceOf[w] == space {
                stillHidden.append(w)
            } else if space != 0, !pinnedFloat.contains(w), !scratchWindows.contains(w), clipSpaces[w] == nil,
                      animSpaces[w] == nil, wsWindows[w] == nil {
                extraCheck.append(w)
            }
        }
        if !stillHidden.isEmpty { move(stillHidden, to: target, isPrivateTarget: false) }
        if !extraCheck.isEmpty {
            // Physical membership check runs OFF main on serial txnQueue (queued after earlier moves
            // and before any later hide on FIFO, so a newer hide still wins). Never run
            // SLSCopySpacesForWindows on @MainActor here (measured up to 8.82 ms switch `flush` stall).
            let hiddenSid = space, sFn = spacesFor, c = cid
            txnQueue.async {
                guard SpaceHider.failHides.load() == 0 else { return }
                let stranded = extraCheck.filter { SpaceHider.inSpace(c, sFn, $0, hiddenSid) }
                guard !stranded.isEmpty else { return }
                stranded.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress { _ = miter_space_assign(base, UInt32(buf.count), target, 15, 0) }
                }
            }
        }
        guard !stillHidden.isEmpty || !extraCheck.isEmpty else {
            if let onArrived { DispatchQueue.main.async { MainActor.assumeIsolated { onArrived(Set(wids)) } } }
            return
        }
        guard let onArrived else { return }
        let toCheck = wids
        let sFn = spacesFor, c = cid
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ 60_000_000
            while true {
                var arrived = Set<CGWindowID>()
                for w in toCheck where SpaceHider.inSpace(c, sFn, w, target) { arrived.insert(w) }
                if arrived.count == toCheck.count || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline {
                    DispatchQueue.main.async { MainActor.assumeIsolated { onArrived(arrived) } }
                    return
                }
                Thread.sleep(forTimeInterval: 0.003)
            }
        }
    }

    /// The Spaces `wid` is on (empty while in a private Space).
    func spaces(of wid: CGWindowID) -> [UInt64] {
        guard let spacesFor, let a = spacesFor(cid, 7, [wid] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return [] }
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
    /// If `wid` is already on a managed macOS Space (e.g. native fullscreen `type = 4`), strips ONLY our
    /// private Space so mask-7 never yanks a fullscreen window back to Desktop Space 1.
    func forget(_ wid: CGWindowID, returningTo home: UInt64 = 0, borderSurface: GPUBorderSurface? = nil) {
        let oldPrivate = privateSpaceOf[wid]
        if oldPrivate != nil, !spaces(of: wid).isEmpty {
            removeFromPrivateSpaceOnly(wid, borderReturn: home, borderSurface: borderSurface, forgetAfter: true)
            return
        }
        let ev = evictOtherSets(wid, keep: .none, borderReturn: home, borderSurface: borderSurface)
        if oldPrivate != nil, home != 0 {
            move([wid], to: home, isPrivateTarget: false, forgetAfter: true)
        } else if oldPrivate != nil {
            removeFromPrivateSpaceOnly(wid, borderReturn: home, borderSurface: borderSurface, forgetAfter: true)
            scheduleCleanup(clips: ev.clips, anims: ev.anims)
            return
        } else {
            privateSpaceOf[wid] = nil
            txnQueue.async { miter_space_bridge_forget(UInt32(wid)) }
        }
        updateCount()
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

    /// Places `wid` into a pooled shown Space for GPU Space-transform animation.
    /// When `includeBorder` is non-zero (pure translations where `sx == sy == 1`, zero thickness
    /// distortion), also places the border window inside the exact same Space for 0.000 ms lockstep!
    @discardableResult
    func beginTransform(_ wid: CGWindowID, level: Int32 = 0, includeBorder borderWid: UInt32 = 0,
                        borderFromSpace: UInt64 = 0, borderSurface: GPUBorderSurface? = nil) -> UInt64 {
        guard transformAvailable, SpaceHider.failHides.load() == 0 else { return 0 }
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        SpaceHider.pendingClear[wid] = nil
        SpaceHider.transformEpoch[wid] = (SpaceHider.transformEpoch[wid] ?? 0) &+ 1
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
        if let existing = animSpaces[wid] {
            if borderWid != 0, animBorderWindows[wid] != borderWid {
                animBorderWindows[wid] = borderWid
                txnQueue.async {
                    RawWindowAPI.moveOwnWindows([borderWid], from: borderFromSpace, to: existing)
                }
                borderSurface?.syncSpace(existing)
                BorderFollower.shared.updateSpace(existing)
            }
            return existing
        }
        let sid = acquireSpace(level: level, show: true)
        guard sid != 0 else { return 0 }
        let ev = evictOtherSets(wid, keep: .anim)
        animSpaces[wid] = sid
        if borderWid != 0 {
            animBorderWindows[wid] = borderWid
            // Enqueued after acquireSpace's show txn on serial txnQueue so border never lands in a hidden Space.
            txnQueue.async {
                RawWindowAPI.moveOwnWindows([borderWid], from: borderFromSpace, to: sid)
            }
            borderSurface?.syncSpace(sid)
            BorderFollower.shared.updateSpace(sid)
        }
        updateCount()
        move([wid], to: sid, isPrivateTarget: true)
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
        return sid
    }

    /// Pure GPU translation (`sx = sy = 1`, zero text/UI stretching, ~25 µs off-main).
    /// Translates `wid` (and its border if placed in `animSid`) by `(dx, dy)` in screen coords.
    func stepTranslation(_ wid: CGWindowID, dx: CGFloat, dy: CGFloat) {
        guard let sid = animSpaces[wid] else { return }
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        let epoch = SpaceHider.transformEpoch[wid] ?? 0
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
        let inv = CGAffineTransform(translationX: -dx, y: -dy)
        txnQueue.async { [self] in
            // Hold pendingClearLock across stale check AND commit so clearTransformIfLanded's
            // identity reset cannot land between our check and our commit.
            os_unfair_lock_lock(&SpaceHider.pendingClearLock)
            let stale = SpaceHider.clearedEpoch[wid] == epoch && epoch != 0
            if !stale, let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, inv)
                _ = txnCommit?(txn, 0)
            }
            os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
        }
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
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        let epoch = SpaceHider.transformEpoch[wid] ?? 0
        SpaceHider.pendingClear[wid] = (sid, from, target, epoch)
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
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
        guard matched else { os_unfair_lock_unlock(&pendingClearLock); return false }
        pendingClear[wid] = nil
        if entry.epoch != 0 { clearedEpoch[wid] = entry.epoch }
        if let txn = staticTxnCreate?(staticCid)?.takeRetainedValue() {
            staticTxnSpaceTransform?(txn, entry.sid, 0, .identity)
            staticTxnSpaceShape?(txn, entry.sid, nil)
            if let surf = borderSurface {
                let pad = surf.outerPad
                _ = RawWindowAPI.txnMove?(txn, surf.wid, CGPoint(x: bounds.minX - pad, y: bounds.minY - pad))
            }
            _ = staticTxnCommit?(txn, 0)
        }
        os_unfair_lock_unlock(&pendingClearLock)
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
                }
            }
            BorderFollower.shared.updateSpace(returnSpace)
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
            move([wid], to: returnSpace, isPrivateTarget: isPrivateTarget)
        } else {
            removeFromPrivateSpaceOnly(wid)
        }
        // Release sid only after queued evacuation txn runs and confirms wid left; never pool a dirty Space.
        let gen = tearDownGeneration
        txnQueue.asyncAfter(deadline: .now() + 0.08) { [self] in
            let w = wid
            let spaces = spacesFor?(cid, 0xf, [w] as CFArray)?.takeRetainedValue() as? [NSNumber] ?? []
            if spaces.contains(where: { $0.uint64Value == sid }) {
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
        move(toMove, to: scratchSpace, isPrivateTarget: true)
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
    nonisolated func startWatchdog(seconds: Double, armed: @escaping @Sendable () -> Bool,
                                   onHang: (@Sendable () -> Void)? = nil) {
        let pong = AtomicCount()                       // when main last answered, in ms
        pong.set(Int(nowNS() / 1_000_000))
        Thread.detachNewThread {
            var wasArmed = false
            while true {
                let isArmed = armed()
                if isArmed {
                    if !wasArmed { pong.set(Int(nowNS() / 1_000_000)) }
                    DispatchQueue.main.async { pong.set(Int(nowNS() / 1_000_000)) }
                }
                wasArmed = isArmed
                Thread.sleep(forTimeInterval: 1)
                guard isArmed else { continue }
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
    func tearDown(returningTo homeFor: (CGWindowID) -> UInt64, destroySpaces: Bool = true) {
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
        for (dest, group) in byHome { move(group, to: dest, isPrivateTarget: false) }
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

    func tearDown(returningTo home: UInt64 = 0, destroySpaces: Bool = true) {
        tearDown(returningTo: { _ in home }, destroySpaces: destroySpaces)
    }

    /// Moves `wids` to `sid` via the WindowManager transaction Space-assignment bridge (`mask = 15`
    /// leaves each window ONLY in `sid`, removing managed and prior private Space memberships in one
    /// step). Dispatches on `txnQueue`; for private targets `txnQueue` confirms WindowServer membership
    /// before later GPU Space-transform commits queued behind it can run.
    private func move(_ wids: [CGWindowID], to sid: UInt64, isPrivateTarget: Bool, forgetAfter: Bool = false) {
        guard sid != 0, !wids.isEmpty else { return }
        let prev: [CGWindowID: UInt64?] = Dictionary(uniqueKeysWithValues: wids.map { ($0, privateSpaceOf[$0]) })
        for w in wids { privateSpaceOf[w] = isPrivateTarget ? sid : nil }
        updateCount()
        let confirmMs: UInt32 = isPrivateTarget ? 30 : 0
        txnQueue.async {
            guard SpaceHider.failHides.load() == 0 else { return }
            let rc = wids.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return miter_space_assign(base, UInt32(buf.count), sid, 15, confirmMs)
            }
            if forgetAfter {
                for w in wids { miter_space_bridge_forget(UInt32(w)) }
            }
            // Roll back privateSpaceOf ONLY when no assign was accepted: -2 setup failure, -3 exception
            // before send, -5 server NSError rejection, -20 bad args. NEVER roll back on rc == 1 (confirm
            // timeout AFTER assign was acked — window still lands shortly, measured max ~22 ms), -4
            // (send timeout, may still land), or -7 (post-send confirm alloc): rolling back on those
            // desynced privateSpaceOf from compositor and stranded windows invisibly in hidden Space.
            guard rc == -2 || rc == -3 || rc == -5 || rc == -20 else { return }
            DispatchQueue.main.async { [self] in
                let intended: UInt64? = isPrivateTarget ? sid : nil
                for (w, old) in prev where privateSpaceOf[w] == intended {
                    if let old { privateSpaceOf[w] = old } else { privateSpaceOf.removeValue(forKey: w) }
                }
                updateCount()
            }
        }
    }
}

import AppKit
import MachO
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
/// 5. **Compositor 120 fps Space-transform animations** (`beginTransform` / `stepTransform` /
///    `clearTransformIdentity` / `endTransform`): GPU-transforms a window's private Space via
///    `SLSTransactionSetSpaceTransform` (inverse matrix) + `SLSTransactionSetSpaceShape` +
///    `GPUBorderSurface` in ONE `SLSTransactionCommitUsingMethod(txn, 3)` (~71 µs/frame, 0.000 ms lag).
///
/// Crash safety: on `SIGKILL` or abnormal exit, WindowServer destroys all private Spaces owned by
/// Miter and automatically returns every foreign window to desktop Space 1 cleanly.
@MainActor
final class SpaceHider {
    static let shared = SpaceHider()

    private typealias PerformFn = @convention(c) (AnyObject) -> Void
    private typealias InitFn = @convention(c) (AnyObject, Selector, UInt64, NSArray, UInt32) -> Unmanaged<AnyObject>?
    private typealias InitRemoveFn = @convention(c) (AnyObject, Selector, NSArray, NSArray) -> Unmanaged<AnyObject>?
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

    nonisolated private let perform: PerformFn?
    nonisolated private let initOp: InitFn?
    nonisolated private let initRemoveOp: InitRemoveFn?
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
    /// Private Space each foreign window currently resides in (so moving it elsewhere also calls
    /// `SLSBridgedRemoveWindowsFromSpacesOperation` — mask 7 only removes managed desktop Spaces).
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
        perform = SpaceHider.localSymbol("SkyLight.framework",
            "__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation")
            .map { unsafeBitCast($0, to: PerformFn.self) }
        initOp = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend").map { unsafeBitCast($0, to: InitFn.self) }
        initRemoveOp = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend").map { unsafeBitCast($0, to: InitRemoveFn.self) }
        SpaceHider.staticTxnCreate = txnCreate
        SpaceHider.staticTxnCommit = txnCommit
        SpaceHider.staticTxnSpaceShape = txnSpaceShape
        SpaceHider.staticTxnSpaceTransform = txnSpaceTransform
        SpaceHider.staticCid = cid
    }

    private var bridgedPermitted: Bool?

    private var symbolsPresent: Bool {
        perform != nil && initOp != nil && create != nil && spacesFor != nil
            && NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation") != nil
    }

    /// Probes once on an invisible 1×1 raw SkyLight window of Miter's own whether `WindowManager`
    /// permits bridged Space operations on this OS (~4 ms when permitted on macOS 26–27.2, ~40 ms
    /// when rejected on macOS 27.3+). Uses a raw `SLSNewWindowWithOpaqueShapeAndContext` released via
    /// `SLSReleaseWindow` so no `NSWindow` is ever created or lingers in screen-share pickers.
    func probeBridgedPermission() -> Bool {
        if let cached = bridgedPermitted { return cached }
        guard symbolsPresent, let create, let destroy, let perform, let initOp,
              let cls = NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation") as? NSObject.Type else {
            bridgedPermitted = false
            return false
        }
        guard let newWin = RawWindowAPI.newWindowWithContext,
              let ctx = RawWindowAPI.createCAContext(),
              let shape = RawWindowAPI.makeRegion(CGRect(x: -100, y: -100, width: 1, height: 1)),
              let empty = RawWindowAPI.makeRegion(.zero) else {
            return true   // defer decision to runtime verifyHidden
        }
        var tags: UInt64 = RawWindowAPI.overlayTags | (1 << 32)
        var wid: UInt32 = 0
        guard newWin(cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &wid, ctx) == 0, wid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return true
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
        var before: [UInt64] = []
        for _ in 0..<5 {
            before = spaces(of: wid)
            if !before.isEmpty { break }
            usleep(10_000)
        }
        guard !before.isEmpty else {
            return true   // e.g. lock screen: defer decision to runtime verifyHidden
        }
        let sid = create(cid, 1, 0)
        var ok = false
        if sid != 0,
           let alloc = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
           let op = initOp(alloc, NSSelectorFromString("initWithSpaceID:windows:options:"),
                           sid, [NSNumber(value: wid)] as NSArray, 7)?.takeRetainedValue() {
            perform(op)
            for _ in 0..<8 {
                usleep(5_000)
                if spaces(of: wid).contains(sid) { ok = true; break }
            }
        }
        if sid != 0 { _ = destroy(cid, sid) }
        bridgedPermitted = ok
        return ok
    }

    /// Everything it needs is there and permitted (macOS 26–27.2; macOS 27.3 rejects bridged ops).
    var available: Bool { symbolsPresent && probeBridgedPermission() }

    var compositorAvailable: Bool {
        available && txnCreate != nil && txnCommit != nil && txnShowSpace != nil && txnHideSpace != nil
            && txnSpaceLevel != nil && txnSpaceShape != nil
            && NSClassFromString("SLSBridgedRemoveWindowsFromSpacesOperation") != nil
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

    /// Puts `wids` on `target` (a display's desktop Space). Only moves windows still in our hidden `space`
    /// so a deferred reveal can never evict a window already placed in `floatSpace`/`clipSpaces`/`wsSpaces`/`scratchSpace`/`animSpaces`.
    func show(_ wids: [CGWindowID], on target: UInt64) {
        guard available, !wids.isEmpty, target != 0 else { return }
        let stillHidden = space != 0 ? wids.filter { privateSpaceOf[$0] == space } : wids
        guard !stillHidden.isEmpty else { return }
        move(stillHidden, to: target, isPrivateTarget: false)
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
    }

    /// Drops tracking when a window leaves Miter; returns it to `home` if it lived ONLY in a private
    /// Space so apps that "close" by hiding (`orderOut`, e.g. Shapr3D) reopen cleanly on desktop Space 1.
    /// If `wid` is already on a managed macOS Space (e.g. native fullscreen `type = 4`), strips ONLY our
    /// private Space so mask-7 never yanks a fullscreen window back to Desktop Space 1.
    func forget(_ wid: CGWindowID, returningTo home: UInt64 = 0, borderSurface: GPUBorderSurface? = nil) {
        let oldPrivate = privateSpaceOf[wid]
        if oldPrivate != nil, !spaces(of: wid).isEmpty {
            removeFromPrivateSpaceOnly(wid, borderReturn: home, borderSurface: borderSurface)
            return
        }
        let ev = evictOtherSets(wid, keep: .none, borderReturn: home, borderSurface: borderSurface)
        if oldPrivate != nil, home != 0 {
            move([wid], to: home, isPrivateTarget: false)
        } else {
            privateSpaceOf[wid] = nil
        }
        updateCount()
        scheduleCleanup(clips: ev.clips, anims: ev.anims)
    }

    /// Removes `wid` ONLY from its previous private Space via `SLSBridgedRemoveWindowsFromSpacesOperation`
    /// without touching managed desktop or native fullscreen (`type = 4`) Spaces.
    func removeFromPrivateSpaceOnly(_ wid: CGWindowID, borderReturn: UInt64 = 0,
                                    borderSurface: GPUBorderSurface? = nil) {
        let old = privateSpaceOf.removeValue(forKey: wid)
        let ev = evictOtherSets(wid, keep: .none, borderReturn: borderReturn, borderSurface: borderSurface)
        if let old, old != 0, let perform, let initRemoveOp,
           let remCls = NSClassFromString("SLSBridgedRemoveWindowsFromSpacesOperation") as? NSObject.Type,
           let allocRem = remCls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
           let remOp = initRemoveOp(allocRem, NSSelectorFromString("initWithWindows:spaces:"),
                                    [NSNumber(value: wid)] as NSArray,
                                    [NSNumber(value: old)] as NSArray)?.takeRetainedValue() {
            perform(remOp)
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
                        borderFromSpace: UInt64 = 0) -> UInt64 {
        guard transformAvailable, SpaceHider.failHides.load() == 0 else { return 0 }
        os_unfair_lock_lock(&SpaceHider.pendingClearLock)
        SpaceHider.pendingClear[wid] = nil
        SpaceHider.transformEpoch[wid] = (SpaceHider.transformEpoch[wid] ?? 0) &+ 1
        os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
        if let existing = animSpaces[wid] {
            if borderWid != 0, animBorderWindows[wid] != borderWid {
                animBorderWindows[wid] = borderWid
                RawWindowAPI.moveOwnWindows([borderWid], from: borderFromSpace, to: existing)
            }
            return existing
        }
        let sid = acquireSpace(level: level, show: true)
        guard sid != 0 else { return 0 }
        let ev = evictOtherSets(wid, keep: .anim)
        animSpaces[wid] = sid
        if borderWid != 0 {
            animBorderWindows[wid] = borderWid
            RawWindowAPI.moveOwnWindows([borderWid], from: borderFromSpace, to: sid)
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
            os_unfair_lock_lock(&SpaceHider.pendingClearLock)
            let stale = SpaceHider.clearedEpoch[wid] == epoch && epoch != 0
            os_unfair_lock_unlock(&SpaceHider.pendingClearLock)
            guard !stale else { return }
            if let txn = txnCreate?(cid)?.takeRetainedValue() {
                txnSpaceTransform?(txn, sid, 0, inv)
                _ = txnCommit?(txn, 0)
            }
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
        if matched {
            pendingClear[wid] = nil
            if entry.epoch != 0 { clearedEpoch[wid] = entry.epoch }
        }
        os_unfair_lock_unlock(&pendingClearLock)
        guard matched else { return false }
        if let txn = staticTxnCreate?(staticCid)?.takeRetainedValue() {
            staticTxnSpaceTransform?(txn, entry.sid, 0, .identity)
            staticTxnSpaceShape?(txn, entry.sid, nil)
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
        if let (d, ws) = workspace, returnSpace != 0 {
            wsWindows[wid] = wsKey(d, ws)
        }
        updateCount()
        if restoreBorder != 0, returnSpace != 0 {
            RawWindowAPI.moveOwnWindows([restoreBorder], from: sid, to: returnSpace)
        } else if let animBorder, returnSpace != 0 {
            if RawWindowAPI.evacuateOwnWindowIfIn(animBorder, space: sid, to: returnSpace) {
                borderSurface?.syncSpaceIfMatching(sid, to: returnSpace)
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
            move([wid], to: returnSpace, isPrivateTarget: isPrivateTarget)
        }
        let gen = tearDownGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [self] in
            releaseSpace(sid, generation: gen)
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
        var byHome: [UInt64: [CGWindowID]] = [:]
        for w in wsWindows.keys {
            let dest = homeFor(w)
            if dest != 0 { byHome[dest, default: []].append(w) }
        }
        let sids = Array(wsSpaces.values)
        wsSpaces.removeAll(); wsShown.removeAll(); wsWindows.removeAll()
        for (dest, group) in byHome { move(group, to: dest, isPrivateTarget: false) }
        updateCount()
        if !sids.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
                for sid in sids { destroyAsync(sid) }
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
            while true {
                Thread.sleep(forTimeInterval: 1)
                DispatchQueue.main.async { pong.set(Int(nowNS() / 1_000_000)) }
                let silent = Double(Int(nowNS() / 1_000_000) - pong.load()) / 1000
                if silent > seconds, armed() {
                    let msg = "main thread not answering for \(Int(silent)) s with hidden windows: restoring and exiting\n"
                    FileHandle.standardOutput.write(msg.data(using: .utf8)!)
                    onHang?()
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

    /// Moves `wids` to `sid`: adds to `sid` (removing managed desktop Spaces via mask 7), then
    /// explicitly removes each window from any previous private Space via
    /// `SLSBridgedRemoveWindowsFromSpacesOperation` (mask 7 never removes private Spaces).
    private func move(_ wids: [CGWindowID], to sid: UInt64, isPrivateTarget: Bool) {
        guard let perform, let initOp,
              let cls = NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation") as? NSObject.Type,
              let allocated = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let op = initOp(allocated, NSSelectorFromString("initWithSpaceID:windows:options:"), sid,
                              wids.map { NSNumber(value: $0) } as NSArray, 7)?.takeRetainedValue() else { return }
        perform(op)

        var toRemove: [UInt64: [CGWindowID]] = [:]
        for w in wids {
            if let old = privateSpaceOf[w], old != sid {
                toRemove[old, default: []].append(w)
            }
            privateSpaceOf[w] = isPrivateTarget ? sid : nil
        }
        if !toRemove.isEmpty, let initRemoveOp,
           let remCls = NSClassFromString("SLSBridgedRemoveWindowsFromSpacesOperation") as? NSObject.Type {
            for (oldSid, group) in toRemove {
                guard let allocRem = remCls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
                      let remOp = initRemoveOp(allocRem, NSSelectorFromString("initWithWindows:spaces:"),
                                               group.map { NSNumber(value: $0) } as NSArray,
                                               [NSNumber(value: oldSid)] as NSArray)?.takeRetainedValue() else { continue }
                perform(remOp)
            }
        }
    }

    /// A symbol that isn't exported, from the image's symbol table (as yabai and JankyBorders find it).
    private static func localSymbol(_ imageSuffix: String, _ name: String) -> UnsafeMutableRawPointer? {
        for i in 0..<_dyld_image_count() {
            guard let cname = _dyld_get_image_name(i), String(cString: cname).hasSuffix(imageSuffix + "/Versions/A/SkyLight")
                    || String(cString: cname).contains(imageSuffix),
                  let header = _dyld_get_image_header(i) else { continue }
            let slide = _dyld_get_image_vmaddr_slide(i)
            var cmd = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            var linkedit: UnsafePointer<segment_command_64>?, symtab: UnsafePointer<symtab_command>?
            for _ in 0..<header.pointee.ncmds {
                let lc = cmd.assumingMemoryBound(to: load_command.self)
                if lc.pointee.cmd == UInt32(LC_SEGMENT_64) {
                    let seg = cmd.assumingMemoryBound(to: segment_command_64.self)
                    if withUnsafeBytes(of: seg.pointee.segname, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "__LINKEDIT" { linkedit = seg }
                } else if lc.pointee.cmd == UInt32(LC_SYMTAB) {
                    symtab = cmd.assumingMemoryBound(to: symtab_command.self)
                }
                cmd = cmd.advanced(by: Int(lc.pointee.cmdsize))
            }
            guard let linkedit, let symtab,
                  let base = UnsafeRawPointer(bitPattern: Int(linkedit.pointee.vmaddr) - Int(linkedit.pointee.fileoff) + slide) else { return nil }
            let syms = base.advanced(by: Int(symtab.pointee.symoff)).assumingMemoryBound(to: nlist_64.self)
            let strs = base.advanced(by: Int(symtab.pointee.stroff)).assumingMemoryBound(to: CChar.self)
            for s in 0..<Int(symtab.pointee.nsyms) {
                let entry = syms[s]
                if strcmp(strs.advanced(by: Int(entry.n_un.n_strx)), name) == 0 {
                    return UnsafeMutableRawPointer(bitPattern: Int(entry.n_value) + slide)
                }
            }
            return nil
        }
        return nil
    }
}

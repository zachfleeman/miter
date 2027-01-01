import AppKit
import ConfigText
import Darwin
import LayoutCore
import QuartzCore

/// Low-level SkyLight and QuartzCore window/transaction helpers shared by `Border`,
/// `BorderFollower`, and `SpaceHider`.
///
/// Borders are backed by raw `SLSNewWindowWithOpaqueShapeAndContext` windows with
/// `backingType = 5` (`CAContext`): zero CPU backing store (WindowServer skips
/// `_CGXBackingStoreResize`), zero `NSWindow` / `WMClientWindow` registration (~2.4 KB
/// compositor footprint), off-main ordering in ~20 µs, and atomic GPU resize + shape + move
/// via `commitFenced` (`SLSTransactionCommitUsingMethod(txn, 4)` inside the open `CATransaction`).
enum RawWindowAPI {
    typealias MainConnFn = @convention(c) () -> Int32
    typealias NewRegionFn = @convention(c) (UnsafeMutablePointer<CGRect>, UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> Int32
    typealias NewWinWithContextFn = @convention(c) (
        Int32, Int32, Float, Float, CFTypeRef, CFTypeRef, Int32,
        UnsafeMutablePointer<UInt64>, Int32, UnsafeMutablePointer<UInt32>, AnyObject
    ) -> Int32
    typealias ReleaseWinFn = @convention(c) (Int32, UInt32) -> Int32
    typealias SetOpacityFn = @convention(c) (Int32, UInt32, Bool) -> Int32
    typealias SetResFn = @convention(c) (Int32, UInt32, Double) -> Int32
    typealias SetSharingFn = @convention(c) (Int32, UInt32, Int32) -> Int32
    typealias TxnCreateFn = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    typealias TxnCommitFn = @convention(c) (CFTypeRef, Int32) -> Int32
    typealias TxnCommitMethodFn = @convention(c) (CFTypeRef, Int32) -> Int32
    typealias TxnFenceFn = @convention(c) (CFTypeRef) -> Unmanaged<AnyObject>?
    typealias TxnLevelFn = @convention(c) (CFTypeRef, UInt32, Int32) -> Int32
    typealias TxnOrderFn = @convention(c) (CFTypeRef, UInt32, Int32, UInt32) -> Int32
    typealias TxnMoveFn = @convention(c) (CFTypeRef, UInt32, CGPoint) -> Int32
    typealias TxnShapeFn = @convention(c) (CFTypeRef, UInt32, CFTypeRef) -> Int32
    typealias TxnAlphaFn = @convention(c) (CFTypeRef, UInt32, Float) -> Int32
    typealias TxnEventShapeFn = @convention(c) (CFTypeRef, UInt32, CFTypeRef) -> Int32
    typealias SpaceAddOwnFn = @convention(c) (Int32, UInt64, CFArray, Int32) -> Void
    typealias SpaceRemoveOwnFn = @convention(c) (Int32, CFArray, CFArray) -> Void
    typealias CopySpacesOwnFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?

    private typealias CreateCAContextFn = @convention(c) (AnyObject, Selector, Int32, NSDictionary) -> Unmanaged<AnyObject>?
    private typealias SetLayerFn = @convention(c) (AnyObject, Selector, CALayer?) -> Void
    private typealias InvalidateFn = @convention(c) (AnyObject, Selector) -> Void
    private typealias NewFenceFn = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
    private typealias AddFenceFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias AllocFn = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
    private typealias InitBridgedWinFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32) -> Unmanaged<AnyObject>?
    private typealias BridgedSetLevelFn = @convention(c) (AnyObject, Selector, Int32) -> Void
    private typealias BridgedOrderFn = @convention(c) (AnyObject, Selector, Int32, UInt32, AnyObject?, ObjCBool) -> Void

    nonisolated(unsafe) private static let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        dlsym(sl, name).map { unsafeBitCast($0, to: T.self) }
    }
    nonisolated(unsafe) private static let msgSendRaw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")

    static let cid: Int32 = sym("SLSMainConnectionID", MainConnFn.self)?() ?? 0
    static let newRegion = sym("CGSNewRegionWithRect", NewRegionFn.self)
    static let newWindowWithContext = sym("SLSNewWindowWithOpaqueShapeAndContext", NewWinWithContextFn.self)
    static let releaseWindow = sym("SLSReleaseWindow", ReleaseWinFn.self)
    static let setOpacity = sym("SLSSetWindowOpacity", SetOpacityFn.self)
    static let setResolution = sym("SLSSetWindowResolution", SetResFn.self)
    static let setSharingState = sym("SLSSetWindowSharingState", SetSharingFn.self)
    /// Overlay tags matching `NSWindow(collectionBehavior: [.transient, .ignoresCycle], hasShadow: false, ignoresMouseEvents: true)`
    /// plus bit 36 (`1 << 36`), excluding raw `CAContext` overlays from `+[NSWindow windowNumbersWithOptions:]`
    /// (Zoom's window picker), Exposé, Mission Control, and Stage Manager while preserving exact level-0
    /// `SLSWMBridgedWindow` z-ordering and `CGWindowListCopyWindowInfo` visibility for Miter's own ordering.
    static let overlayTags: UInt64 = (1 << 1) | (1 << 9) | (1 << 13) | (1 << 18) | (1 << 19) | (1 << 36) | (1 << 37)
    static let txnCreate = sym("SLSTransactionCreate", TxnCreateFn.self)
    static let txnCommit = sym("SLSTransactionCommit", TxnCommitFn.self)
    static let txnCommitMethod = sym("SLSTransactionCommitUsingMethod", TxnCommitMethodFn.self)
    static let txnFencingContext = sym("SLSTransactionGetFencingContext", TxnFenceFn.self)
    static let txnLevel = sym("SLSTransactionSetWindowLevel", TxnLevelFn.self)
    static let txnOrder = sym("SLSTransactionOrderWindow", TxnOrderFn.self)
    static let txnMove = sym("SLSTransactionMoveWindowWithGroup", TxnMoveFn.self)
    static let txnShape = sym("SLSTransactionSetWindowShape", TxnShapeFn.self)
    static let txnAlpha = sym("SLSTransactionSetWindowAlpha", TxnAlphaFn.self)
    static let txnEventShape = sym("SLSTransactionSetWindowEventShape", TxnEventShapeFn.self)
    static let spaceAddOwn = sym("SLSSpaceAddWindowsAndRemoveFromSpaces", SpaceAddOwnFn.self)
    static let spaceRemoveOwn = sym("SLSRemoveWindowsFromSpaces", SpaceRemoveOwnFn.self)
    static let copySpacesOwn = sym("SLSCopySpacesForWindows", CopySpacesOwnFn.self)

    /// Commits a `CATransaction` (already begun by the caller) and `SLSTransaction` atomically in
    /// the exact same compositor vsync frame using Apple's `CAFenceHandle` entanglement protocol.
    /// Verified on 27.3.1 (`sls_transaction_commit_ca`): method 4 enqueues `setPayload:` command 8
    /// into the thread's CURRENT open `CATransaction` (so it MUST be called before `CATransaction.commit()`
    /// or layers land in T1 and `SLSTxn` in a separate unfenced T2). `method 4` (unlike `method 3`)
    /// never sets `conn->lastSLSCATransaction`, so `SLSWindowIsOrderedIn` never waits on it.
    /// `method 0/1/2` must never be used with `TxnFencingContext` (`__assert_rtn` on `fencingRequested`).
    nonisolated(unsafe) private static var commitLock = os_unfair_lock()
    private static let clsCAFenceHandle: AnyClass? = NSClassFromString("CAFenceHandle")
    private static let clsCAContext: AnyClass? = NSClassFromString("CAContext")
    static let clsBridgedWindow: AnyClass? = NSClassFromString("SLSWMBridgedWindow")
    private static let selNewFence = NSSelectorFromString("newFenceFromDefaultServer")
    private static let selAddFence = NSSelectorFromString("addFence:")
    private static let selInvalidate = NSSelectorFromString("invalidate")
    private static let selContextWithCGS = NSSelectorFromString("contextWithCGSConnection:options:")
    private static let selSetLayer = NSSelectorFromString("setLayer:")
    private static let selAlloc = NSSelectorFromString("alloc")
    private static let selInitWithWindowID = NSSelectorFromString("initWithWindowID:")
    private static let selSetWindowLevel = NSSelectorFromString("setWindowLevel:")
    private static let selOrderWindow = NSSelectorFromString("orderWindow:relativeToID:relativeTo:orderGroup:")

    static func commitFenced(_ txn: CFTypeRef, caContext: AnyObject) {
        // Create and invalidate the CAFenceHandle outside `commitLock` to keep the critical
        // section strictly minimal across Border.queue, cid2 (liveResizeAndMove), and dimQueue.
        let fence = createFence()
        os_unfair_lock_lock(&commitLock)
        if let fence, let fc = txnFencingContext?(txn)?.takeUnretainedValue() {
            addFence(fence, to: fc)
            addFence(fence, to: caContext)
            if let method = txnCommitMethod {
                _ = method(txn, 4)   // enqueue SLSTxn payload inside this open CATransaction
            }
            CATransaction.commit()
            CATransaction.flush()
            if txnCommitMethod == nil { _ = txnCommit?(txn, 0) }
        } else {
            CATransaction.commit()
            _ = txnCommit?(txn, 0)
            CATransaction.flush()
        }
        os_unfair_lock_unlock(&commitLock)
        if let fence { invalidateFence(fence) }
    }

    private static func createFence() -> AnyObject? {
        guard let msgSendRaw, let cls = clsCAFenceHandle else { return nil }
        let fn = unsafeBitCast(msgSendRaw, to: NewFenceFn.self)
        return fn(cls, selNewFence)?.takeRetainedValue()
    }

    private static func addFence(_ fence: AnyObject, to context: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: AddFenceFn.self)
        fn(context, selAddFence, fence)
    }

    private static func invalidateFence(_ fence: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: InvalidateFn.self)
        fn(fence, selInvalidate)
    }

    /// Creates a `CAContext` bound to `cid` with hit-testing disabled and bottom-left origin.
    static func createCAContext() -> AnyObject? {
        guard cid != 0, let msgSendRaw, let cls = clsCAContext else { return nil }
        let fn = unsafeBitCast(msgSendRaw, to: CreateCAContextFn.self)
        let opts: NSDictionary = [
            "ignoresHitTest": true,
            "coordinateOrigin": "bottomLeft",
        ]
        // +contextWithCGSConnection:options: returns an autoreleased (+0) instance.
        return fn(cls, selContextWithCGS, cid, opts)?.takeUnretainedValue()
    }

    static func setCAContextLayer(_ ctx: AnyObject, _ layer: CALayer?) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: SetLayerFn.self)
        fn(ctx, selSetLayer, layer)
    }

    static func invalidateCAContext(_ ctx: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: InvalidateFn.self)
        fn(ctx, selInvalidate)
    }

    /// Creates SkyLight's `SLSWMBridgedWindow` proxy for a `backingType = 5` window tagged with
    /// `1 << 32` (`kCGSWindowTagWMManaged`) so `WindowManager.app` honors exact relative ordering
    /// (putting a border directly above its target and behind any window in front of the target).
    static func createBridgedWindow(_ wid: UInt32) -> AnyObject? {
        guard wid != 0, let msgSendRaw, let cls = clsBridgedWindow else { return nil }
        let allocFn = unsafeBitCast(msgSendRaw, to: AllocFn.self)
        let initFn = unsafeBitCast(msgSendRaw, to: InitBridgedWinFn.self)
        guard let raw = allocFn(cls, selAlloc) else { return nil }
        return initFn(raw, selInitWithWindowID, wid)?.takeRetainedValue()
    }

    static func bridgedSetLevel(_ bw: AnyObject, level: Int32) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: BridgedSetLevelFn.self)
        fn(bw, selSetWindowLevel, level)
    }

    static func bridgedOrder(_ bw: AnyObject, op: Int32, relativeTo target: UInt32) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: BridgedOrderFn.self)
        fn(bw, selOrderWindow, op, target, nil, ObjCBool(false))
    }

    nonisolated(unsafe) private static var moveLock = os_unfair_lock()

    /// Moves Miter's OWN windows cleanly to `newSpace` (~25 µs), removing them from EVERY other
    /// Space (including private `type = 1` Spaces like `floatSpace` / `animSid`) using
    /// `SLSCopySpacesForWindows(cid, 0xff, ...)` so a border can never stay stranded in two Spaces.
    static func moveOwnWindows(_ wids: [UInt32], from oldSpace: UInt64 = 0, to newSpace: UInt64) {
        guard cid != 0, newSpace != 0, !wids.isEmpty, let spaceAddOwn else { return }
        os_unfair_lock_lock(&moveLock)
        defer { os_unfair_lock_unlock(&moveLock) }
        let arr = wids.map { NSNumber(value: $0) } as CFArray
        var toRemove = Set<UInt64>()
        if oldSpace != 0 && oldSpace != newSpace { toRemove.insert(oldSpace) }
        if let cur = copySpacesOwn?(cid, 0xff, arr)?.takeRetainedValue() as? [NSNumber] {
            for s in cur where s.uint64Value != 0 && s.uint64Value != newSpace {
                toRemove.insert(s.uint64Value)
            }
        }
        spaceAddOwn(cid, newSpace, arr, 7)
        if !toRemove.isEmpty {
            spaceRemoveOwn?(cid, arr, toRemove.map { NSNumber(value: $0) } as CFArray)
        }
    }

    /// Moves Miter's own window `wid` out of `space` to `newSpace` ONLY if it is currently still in `space`.
    /// Returns true if moved. Prevents yanking a border that already moved to another window's Space.
    @discardableResult
    static func evacuateOwnWindowIfIn(_ wid: UInt32, space: UInt64, to newSpace: UInt64) -> Bool {
        guard cid != 0, wid != 0, space != 0, newSpace != 0, space != newSpace,
              let spaceAddOwn, let copySpacesOwn else { return false }
        os_unfair_lock_lock(&moveLock)
        defer { os_unfair_lock_unlock(&moveLock) }
        let arr = [NSNumber(value: wid)] as CFArray
        guard let cur = copySpacesOwn(cid, 0xff, arr)?.takeRetainedValue() as? [NSNumber] else { return false }
        let spaces = cur.map(\.uint64Value)
        guard spaces.contains(space) else { return false }
        var toRemove = Set(spaces.filter { $0 != 0 && $0 != newSpace })
        toRemove.insert(space)
        spaceAddOwn(cid, newSpace, arr, 7)
        if !toRemove.isEmpty {
            spaceRemoveOwn?(cid, arr, toRemove.map { NSNumber(value: $0) } as CFArray)
        }
        return true
    }

    static func makeRegion(_ rect: CGRect) -> CFTypeRef? {
        guard let newRegion else { return nil }
        var r = rect
        var out: Unmanaged<CFTypeRef>?
        guard newRegion(&r, &out) == 0 else { return nil }
        return out?.takeRetainedValue()
    }
}

/// Thread-safe pure GPU border window shared directly by `Border` (main/border queue) and
/// `BorderFollower` (dedicated WindowServer event thread).
///
/// Backed by a `CAContext` raw `SLSWindow` (`backingType = 5`) rendering a `CAGradientLayer`
/// masked by a `kCACornerCurveContinuous` squircle `CALayer` ring (zero CPU bitmap, zero
/// `CGPath` allocation per frame). All mutations serialize on `lock` for ~18–35 µs.
final class GPUBorderSurface: @unchecked Sendable {
    let wid: UInt32
    let ringWidth: CGFloat
    let glowPad: CGFloat
    var outerPad: CGFloat { ringWidth + glowPad }

    private static func noActions() -> [String: CAAction] {
        [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "cornerRadius": NSNull(), "path": NSNull(), "contents": NSNull(), "mask": NSNull(),
            "shadowPath": NSNull(), "opacity": NSNull(),
        ]
    }

    /// Fast metadata-only lock (nanoseconds, never held across CA/SLS/XPC) so `@MainActor`
    /// never blocks on off-main `CATransaction.flush()` or `SLSWMBridgedWindow` commits.
    private var stateLock = os_unfair_lock()
    /// Off-main render/commit lock (acquired only on `Border.queue` and `BorderFollower` `cid2`).
    /// Lock order when both are needed is ALWAYS `renderLock` → `stateLock`.
    private var renderLock = os_unfair_lock()
    let caContext: AnyObject
    private var bridgedWindow: AnyObject?
    private let rootLayer: CALayer
    private let glowLayer: CALayer?
    private let gradLayer: CAGradientLayer
    private let squircleMask: CALayer

    private var currentOrigin: CGPoint = .zero
    private var currentSize: CGSize = CGSize(width: 2, height: 2)
    private var currentCorner: CGFloat = 16
    private var currentSpace: UInt64 = 0
    private var currentLevel: Int32
    private var currentAlpha: Float = 0
    private var liveFrame: CGRect?
    private var placeToken: UInt64 = 0
    private var targetWID: UInt32 = 0
    private var glideAnimating = false
    private var closed = false

    init?(width: Double, colors: [HexColor], angle: Double, scale: Double, level: Int32,
          glowRadius: Double = 0, glowOpacity: Double = 0.45) {
        guard RawWindowAPI.cid != 0,
              let newWin = RawWindowAPI.newWindowWithContext,
              let ctx = RawWindowAPI.createCAContext(),
              let shape = RawWindowAPI.makeRegion(CGRect(x: 0, y: 0, width: 2, height: 2)),
              let empty = RawWindowAPI.makeRegion(.zero) else { return nil }

        // Keep total outer margin <= 20 px so window-border matching remains exact.
        let gPad: CGFloat = glowRadius > 0.1 ? min(max(0, 20 - width), ceil(glowRadius * 1.5)) : 0

        let root = CALayer()
        root.actions = GPUBorderSurface.noActions()
        root.contentsScale = scale
        root.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        root.masksToBounds = false

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cgColors: [CGColor] = colors.map { CGColor(colorSpace: cs, components: [$0.r, $0.g, $0.b, $0.a])! }

        var gLayer: CALayer? = nil
        if gPad > 0, let primary = cgColors.first {
            let gl = CALayer()
            gl.actions = GPUBorderSurface.noActions()
            gl.contentsScale = scale
            gl.frame = root.bounds
            gl.backgroundColor = nil
            gl.borderWidth = width
            gl.borderColor = primary
            gl.cornerRadius = 16 + width
            gl.cornerCurve = .continuous
            gl.shadowColor = primary
            gl.shadowRadius = glowRadius
            gl.shadowOpacity = Float(glowOpacity)
            gl.shadowOffset = .zero
            root.addSublayer(gl)
            gLayer = gl
        }

        let grad = CAGradientLayer()
        grad.actions = GPUBorderSurface.noActions()
        grad.contentsScale = scale
        grad.frame = root.bounds
        grad.colors = cgColors.count == 1 ? [cgColors[0], cgColors[0]] : cgColors
        let (s, e) = Border.gradientPoints(angle: angle)
        grad.startPoint = s
        grad.endPoint = e

        let mask = CALayer()
        mask.actions = GPUBorderSurface.noActions()
        mask.contentsScale = scale
        mask.frame = grad.bounds
        mask.backgroundColor = nil
        mask.borderWidth = width
        mask.borderColor = CGColor(gray: 1, alpha: 1)
        mask.cornerRadius = 16 + width
        mask.cornerCurve = .continuous
        grad.mask = mask
        root.addSublayer(grad)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        RawWindowAPI.setCAContextLayer(ctx, root)
        CATransaction.commit()
        CATransaction.flush()

        // Bit 32 (`1 << 32`) marks the window WM-managed (matching `SLSNewWindow` and `NSWindow`),
        // paired with `SLSWMBridgedWindow` so `WindowManager.app` honors exact relative z-ordering.
        // Combine with `overlayTags` (including bit 36) + `kCGWindowSharingNone` (0) so Zoom's
        // `NSWindow.windowNumbersWithOptions:` picker, `SCContentSharingPicker`/`SCShareableContent`,
        // and Exposé exclude the border (legacy `CGWindowListCopyWindowInfo` callers may still see it).
        let useBridged = RawWindowAPI.clsBridgedWindow != nil
        var tags: UInt64 = RawWindowAPI.overlayTags | (useBridged ? (1 << 32) : 0)
        var outWid: UInt32 = 0
        guard newWin(RawWindowAPI.cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &outWid, ctx) == 0, outWid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return nil
        }
        _ = RawWindowAPI.setSharingState?(RawWindowAPI.cid, outWid, 0)
        _ = RawWindowAPI.setOpacity?(RawWindowAPI.cid, outWid, false)
        _ = RawWindowAPI.setResolution?(RawWindowAPI.cid, outWid, scale)
        let bw = useBridged ? RawWindowAPI.createBridgedWindow(outWid) : nil

        // Ordered in at alpha 0 so a hidden border stays in the window list transparent (closeslowcheck).
        // Zero layer mutations here: plain `txnCommit` avoids taking `commitLock` on `@MainActor`.
        if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
            _ = RawWindowAPI.txnEventShape?(txn, outWid, empty)
            _ = RawWindowAPI.txnLevel?(txn, outWid, level)
            _ = RawWindowAPI.txnAlpha?(txn, outWid, 0)
            _ = RawWindowAPI.txnOrder?(txn, outWid, 1, 0)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
        if let bw {
            RawWindowAPI.bridgedSetLevel(bw, level: level)
            RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: 0)
        }

        self.wid = outWid
        self.ringWidth = width
        self.glowPad = gPad
        self.caContext = ctx
        self.bridgedWindow = bw
        self.currentLevel = level
        self.rootLayer = root
        self.glowLayer = gLayer
        self.gradLayer = grad
        self.squircleMask = mask
    }

    var trackedSpace: UInt64 {
        os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }
        return currentSpace
    }

    func syncSpace(_ sid: UInt64) {
        os_unfair_lock_lock(&stateLock); currentSpace = sid; os_unfair_lock_unlock(&stateLock)
    }

    /// Invalidates a cancelled glide's queued `startServerGlide` (`placeToken` check). Call only
    /// from `cancelBorderGlide()` when `borderGlide != nil` — never on a no-op cancel.
    func invalidateGlide() {
        os_unfair_lock_lock(&stateLock)
        placeToken &+= 1
        os_unfair_lock_unlock(&stateLock)
    }

    func syncSpaceIfMatching(_ expected: UInt64, to newSpace: UInt64) {
        os_unfair_lock_lock(&stateLock)
        if currentSpace == expected { currentSpace = newSpace }
        os_unfair_lock_unlock(&stateLock)
    }

    /// Updates cached origin and `liveFrame` after an external atomic transaction (e.g. `clearTransformIfLanded`)
    /// already moved `wid` in the WindowServer. Returns true if the surface's size differs from `outerSize`.
    @discardableResult
    func noteCommittedMove(outerOrigin: CGPoint, outerSize: CGSize) -> Bool {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return false }
        placeToken &+= 1
        liveFrame = CGRect(origin: outerOrigin, size: currentSize).insetBy(dx: outerPad, dy: outerPad)
        os_unfair_lock_unlock(&stateLock)
        currentOrigin = outerOrigin
        return abs(outerSize.width - currentSize.width) > 0.25 || abs(outerSize.height - currentSize.height) > 0.25
    }

    /// Inner (window) frame last updated live by `BorderFollower`, or nil once `Border.place` syncs.
    var liveInnerFrame: CGRect? {
        os_unfair_lock_lock(&stateLock); defer { os_unfair_lock_unlock(&stateLock) }
        return liveFrame
    }

    /// Sets which target window `BorderFollower` is currently allowed to live-track on this surface.
    func setTarget(_ wid: UInt32) {
        os_unfair_lock_lock(&stateLock)
        targetWID = wid
        os_unfair_lock_unlock(&stateLock)
    }

    /// Reserves a monotonic placement epoch on the caller thread so older queued `Border.queue`
    /// placements cannot overwrite fresher `BorderFollower` frames or newer `Border.show` calls.
    @discardableResult
    func beginPlacement(clearLive: Bool = true) -> UInt64 {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        if clearLive { liveFrame = nil }
        placeToken &+= 1
        return placeToken
    }

    func clearLiveFrame() {
        os_unfair_lock_lock(&stateLock); liveFrame = nil; os_unfair_lock_unlock(&stateLock)
    }

    /// Unified live-tracking update called from `BorderFollower` on `806`/`807`. Compares `outer.size`
    /// directly against `currentSize` under `renderLock` so size never desyncs with `Border.queue` placements.
    /// Returns `true` if resized, `false` if moved only, or `nil` if skipped (closed/hidden/stale/no-op).
    func liveTrack(for target: UInt32, outer: CGRect, space: UInt64 = 0) -> Bool? {
        guard outer.width > 1, outer.height > 1 else { return nil }
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed, currentAlpha > 0.5, target != 0, targetWID == target else {
            os_unfair_lock_unlock(&stateLock); return nil
        }
        let sizeChanged = glideAnimating
            || abs(outer.width - currentSize.width) > 0.25 || abs(outer.height - currentSize.height) > 0.25
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        if !sizeChanged && moveSpace == 0 {
            if abs(outer.origin.x - currentOrigin.x) < 0.25 && abs(outer.origin.y - currentOrigin.y) < 0.25 {
                os_unfair_lock_unlock(&stateLock); return nil
            }
            placeToken &+= 1
            liveFrame = CGRect(origin: outer.origin, size: currentSize).insetBy(dx: outerPad, dy: outerPad)
            os_unfair_lock_unlock(&stateLock)
            currentOrigin = outer.origin
            let id = self.wid
            autoreleasepool {
                guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
                _ = RawWindowAPI.txnMove?(txn, id, outer.origin)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            return false
        }
        placeToken &+= 1
        let prevSpace = currentSpace
        liveFrame = outer.insetBy(dx: outerPad, dy: outerPad)
        os_unfair_lock_unlock(&stateLock)
        currentOrigin = outer.origin
        currentSize = outer.size
        let id = self.wid, corner = currentCorner
        autoreleasepool {
            if moveSpace != 0 {
                RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace)
                os_unfair_lock_lock(&stateLock)
                if !closed, currentSpace == prevSpace { currentSpace = moveSpace }
                os_unfair_lock_unlock(&stateLock)
            }
            if sizeChanged {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let local = CGRect(origin: .zero, size: outer.size)
                layoutLayers(local: local, corner: corner)
                if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue(),
                   let sh = RawWindowAPI.makeRegion(local) {
                    _ = RawWindowAPI.txnShape?(txn, id, sh)
                    _ = RawWindowAPI.txnMove?(txn, id, outer.origin)
                    RawWindowAPI.commitFenced(txn, caContext: caContext)
                } else {
                    CATransaction.commit()
                    CATransaction.flush()
                }
            } else if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                _ = RawWindowAPI.txnMove?(txn, id, outer.origin)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
        }
        return sizeChanged
    }

    /// Fast move-only path called from `BorderFollower` on `806` (~18 µs, skips CA commit).
    func liveMove(to outerOrigin: CGPoint) {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed, currentAlpha > 0.5, !glideAnimating else { os_unfair_lock_unlock(&stateLock); return }
        if abs(outerOrigin.x - currentOrigin.x) < 0.25 && abs(outerOrigin.y - currentOrigin.y) < 0.25 {
            os_unfair_lock_unlock(&stateLock); return
        }
        placeToken &+= 1
        liveFrame = CGRect(origin: outerOrigin, size: currentSize).insetBy(dx: outerPad, dy: outerPad)
        os_unfair_lock_unlock(&stateLock)
        currentOrigin = outerOrigin
        let id = wid
        autoreleasepool {
            guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
            _ = RawWindowAPI.txnMove?(txn, id, outerOrigin)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
    }

    /// Updates `rootLayer`, `glowLayer`, `gradLayer`, and `squircleMask` inside an active `CATransaction`.
    private func layoutLayers(local: CGRect, corner: CGFloat) {
        glideAnimating = false
        glowLayer?.removeAllAnimations()
        gradLayer.removeAllAnimations()
        squircleMask.removeAllAnimations()
        rootLayer.frame = local
        let ringRect = glowPad > 0 ? local.insetBy(dx: glowPad, dy: glowPad) : local
        let ringBounds = CGRect(origin: .zero, size: ringRect.size)
        let r = min(corner + ringWidth, min(ringBounds.width, ringBounds.height) / 2)
        if let gl = glowLayer {
            gl.frame = ringRect
            gl.cornerRadius = r
        }
        gradLayer.frame = ringRect
        squircleMask.frame = ringBounds
        squircleMask.cornerRadius = r
    }

    /// Per-axis initial velocities in pt/s (global AX coords: +X right, +Y down) carried on retarget.
    struct GlideVelocity: Sendable {
        let vx: Double
        let vy: Double
        let vw: Double
        let vh: Double
        static let zero = GlideVelocity(vx: 0, vy: 0, vw: 0, vh: 0)
    }

    private static let focusGlideOmega: Double = (2.0 * Double.pi) / Spring.focusGlide.response
    private static let focusGlideStiffness: CGFloat = CGFloat(focusGlideOmega * focusGlideOmega)
    private static let focusGlideDamping: CGFloat = CGFloat(2.0 * Spring.focusGlide.dampingRatio * focusGlideOmega)

    /// Exact settling duration of `Spring.focusGlide` in CoreAnimation (used to schedule the post-glide shrink).
    static let focusGlideSettlingDuration: CFTimeInterval = {
        let a = CASpringAnimation(keyPath: "position.x")
        a.mass = 1.0
        a.stiffness = focusGlideStiffness
        a.damping = focusGlideDamping
        return max(0.14, min(0.25, a.settlingDuration))
    }()

    private static func makeGlideSpring(_ keyPath: String, from: CGFloat, to: CGFloat,
                                        velocityPtsPerSec: Double, range: CAFrameRateRange) -> CASpringAnimation {
        let a = CASpringAnimation(keyPath: keyPath)
        a.mass = 1.0
        a.stiffness = focusGlideStiffness
        a.damping = focusGlideDamping
        a.fromValue = from
        a.toValue = to
        let delta = Double(to - from)
        if abs(delta) > 0.5 && velocityPtsPerSec.isFinite && abs(velocityPtsPerSec) > 0.1 {
            // CoreAnimation's `initialVelocity` is normalized by `(to - from)` per second.
            a.initialVelocity = CGFloat(max(-30.0, min(30.0, velocityPtsPerSec / delta)))
        }
        a.duration = a.settlingDuration
        a.fillMode = .backwards
        a.isRemovedOnCompletion = true
        a.preferredFrameRateRange = range
        return a
    }

    /// One-commit render-server `CASpringAnimation` focus-border glide inside our `CAContext`.
    /// Uses exact `Spring.focusGlide` physics (`ω = 2π/response`, `stiffness = ω²`, `damping = 2ζω`)
    /// and per-axis normalized `initialVelocity` on mid-glide retargets. When `orderAbove` is non-zero,
    /// folds `txnLevel` + `txnOrder` into the same `commitFenced` (method 4) transaction and posts
    /// `SLSWMBridgedWindow` ordering AFTER commit so WindowManager XPC never delays glide start.
    @discardableResult
    func startServerGlide(fromOuter: CGRect, fromCorner: CGFloat, toOuter: CGRect, toCorner: CGFloat,
                          velocity: GlideVelocity = .zero,
                          orderAbove target: UInt32 = 0, level: Int32 = 0,
                          space: UInt64, frameRateRange: CAFrameRateRange, expectedToken: UInt64) -> CFTimeInterval {
        guard fromOuter.width > 1, fromOuter.height > 1, toOuter.width > 1, toOuter.height > 1 else { return 0 }
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return 0 }
        if expectedToken != placeToken {
            let keepOrder = target != 0 && targetWID == target
            os_unfair_lock_unlock(&stateLock)
            // If `BorderFollower.liveTrack` preempted this glide, still ensure border z-order above `target`.
            if keepOrder {
                let levelChanged = level != currentLevel
                currentLevel = level
                let id = wid, bw = bridgedWindow
                autoreleasepool {
                    if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                        _ = RawWindowAPI.txnLevel?(txn, id, level)
                        _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                        _ = RawWindowAPI.txnCommit?(txn, 0)
                    }
                    if let bw {
                        if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                        RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
                    }
                }
            }
            return 0
        }
        liveFrame = nil
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        let prevSpace = currentSpace
        os_unfair_lock_unlock(&stateLock)

        let rawUnion = fromOuter.union(toOuter)
        let canvas = CGRect(
            x: floor(rawUnion.minX), y: floor(rawUnion.minY),
            width: ceil(rawUnion.maxX) - floor(rawUnion.minX),
            height: ceil(rawUnion.maxY) - floor(rawUnion.minY)
        )
        guard canvas.width > 1, canvas.height > 1 else { return 0 }

        // Convert top-left global AX rects into bottom-left local `CAContext` coordinates.
        func ringRect(for outer: CGRect) -> CGRect {
            let lx = outer.minX - canvas.minX
            let ly = canvas.maxY - outer.maxY
            return CGRect(x: lx + glowPad, y: ly + glowPad,
                          width: max(2, outer.width - 2 * glowPad),
                          height: max(2, outer.height - 2 * glowPad))
        }
        let fromRing = ringRect(for: fromOuter)
        let toRing = ringRect(for: toOuter)
        let fromBounds = CGRect(origin: .zero, size: fromRing.size)
        let toBounds = CGRect(origin: .zero, size: toRing.size)
        let fromR = min(fromCorner + ringWidth, min(fromBounds.width, fromBounds.height) / 2)
        let toR = min(toCorner + ringWidth, min(toBounds.width, toBounds.height) / 2)

        // Center velocity in bottom-left local coordinates (+X right, +Y up):
        // midX = x + w/2 -> vMidX = vx + vw/2
        // localMidY = canvas.maxY - (y + h/2) -> vLocalMidY = -(vy + vh/2)
        let vCenterX = velocity.vx + velocity.vw * 0.5
        let vCenterY = -(velocity.vy + velocity.vh * 0.5)

        let levelChanged = target != 0 && level != currentLevel
        if target != 0 { currentLevel = level }
        currentOrigin = canvas.origin
        currentSize = canvas.size
        currentCorner = toCorner
        currentAlpha = 1.0
        glideAnimating = true
        let id = wid
        let bw = bridgedWindow
        var settling: CFTimeInterval = Self.focusGlideSettlingDuration

        autoreleasepool {
            if moveSpace != 0 {
                RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace)
                os_unfair_lock_lock(&stateLock)
                if !closed, currentSpace == prevSpace { currentSpace = moveSpace }
                os_unfair_lock_unlock(&stateLock)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let local = CGRect(origin: .zero, size: canvas.size)
            rootLayer.frame = local
            glowLayer?.removeAllAnimations()
            gradLayer.removeAllAnimations()
            squircleMask.removeAllAnimations()

            gradLayer.frame = toRing
            squircleMask.frame = toBounds
            squircleMask.cornerRadius = toR
            if let gl = glowLayer {
                gl.frame = toRing
                gl.cornerRadius = toR
            }

            let axPosX = Self.makeGlideSpring("position.x", from: fromRing.midX, to: toRing.midX, velocityPtsPerSec: vCenterX, range: frameRateRange)
            let axPosY = Self.makeGlideSpring("position.y", from: fromRing.midY, to: toRing.midY, velocityPtsPerSec: vCenterY, range: frameRateRange)
            let axW = Self.makeGlideSpring("bounds.size.width", from: fromRing.width, to: toRing.width, velocityPtsPerSec: velocity.vw, range: frameRateRange)
            let axH = Self.makeGlideSpring("bounds.size.height", from: fromRing.height, to: toRing.height, velocityPtsPerSec: velocity.vh, range: frameRateRange)
            settling = max(axPosX.duration, max(axPosY.duration, max(axW.duration, axH.duration)))

            gradLayer.add(axPosX, forKey: "glidePosX")
            gradLayer.add(axPosY, forKey: "glidePosY")
            gradLayer.add(axW, forKey: "glideW")
            gradLayer.add(axH, forKey: "glideH")

            squircleMask.add(Self.makeGlideSpring("position.x", from: fromBounds.midX, to: toBounds.midX, velocityPtsPerSec: velocity.vw * 0.5, range: frameRateRange), forKey: "glidePosX")
            squircleMask.add(Self.makeGlideSpring("position.y", from: fromBounds.midY, to: toBounds.midY, velocityPtsPerSec: velocity.vh * 0.5, range: frameRateRange), forKey: "glidePosY")
            squircleMask.add(Self.makeGlideSpring("bounds.size.width", from: fromBounds.width, to: toBounds.width, velocityPtsPerSec: velocity.vw, range: frameRateRange), forKey: "glideW")
            squircleMask.add(Self.makeGlideSpring("bounds.size.height", from: fromBounds.height, to: toBounds.height, velocityPtsPerSec: velocity.vh, range: frameRateRange), forKey: "glideH")
            if abs(fromR - toR) > 0.1 {
                squircleMask.add(Self.makeGlideSpring("cornerRadius", from: fromR, to: toR, velocityPtsPerSec: 0, range: frameRateRange), forKey: "glideCorner")
            }

            if let gl = glowLayer {
                gl.add(Self.makeGlideSpring("position.x", from: fromRing.midX, to: toRing.midX, velocityPtsPerSec: vCenterX, range: frameRateRange), forKey: "glidePosX")
                gl.add(Self.makeGlideSpring("position.y", from: fromRing.midY, to: toRing.midY, velocityPtsPerSec: vCenterY, range: frameRateRange), forKey: "glidePosY")
                gl.add(Self.makeGlideSpring("bounds.size.width", from: fromRing.width, to: toRing.width, velocityPtsPerSec: velocity.vw, range: frameRateRange), forKey: "glideW")
                gl.add(Self.makeGlideSpring("bounds.size.height", from: fromRing.height, to: toRing.height, velocityPtsPerSec: velocity.vh, range: frameRateRange), forKey: "glideH")
                if abs(fromR - toR) > 0.1 {
                    gl.add(Self.makeGlideSpring("cornerRadius", from: fromR, to: toR, velocityPtsPerSec: 0, range: frameRateRange), forKey: "glideCorner")
                }
            }

            if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue(),
               let sh = RawWindowAPI.makeRegion(local) {
                _ = RawWindowAPI.txnShape?(txn, id, sh)
                _ = RawWindowAPI.txnMove?(txn, id, canvas.origin)
                _ = RawWindowAPI.txnAlpha?(txn, id, 1.0)
                if target != 0 {
                    _ = RawWindowAPI.txnLevel?(txn, id, level)
                    _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                }
                RawWindowAPI.commitFenced(txn, caContext: caContext)
            } else {
                CATransaction.commit()
                CATransaction.flush()
            }
            if target != 0, let bw {
                if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
            }
        }
        return settling
    }

    /// Pure GPU atomic resize + move called from `BorderFollower` on `807` (~33 µs, 0.17 ms lag,
    /// 0 frame splits, continuous squircle gradient preserved across every pixel of the resize).
    func liveResizeAndMove(to outer: CGRect, space: UInt64 = 0) {
        guard outer.width > 1, outer.height > 1 else { return }
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed, currentAlpha > 0.5 else { os_unfair_lock_unlock(&stateLock); return }
        placeToken &+= 1
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        let prevSpace = currentSpace
        liveFrame = outer.insetBy(dx: outerPad, dy: outerPad)
        os_unfair_lock_unlock(&stateLock)
        currentOrigin = outer.origin
        currentSize = outer.size
        let id = wid, corner = currentCorner
        autoreleasepool {
            if moveSpace != 0 {
                RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace)
                os_unfair_lock_lock(&stateLock)
                if !closed, currentSpace == prevSpace { currentSpace = moveSpace }
                os_unfair_lock_unlock(&stateLock)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let local = CGRect(origin: .zero, size: outer.size)
            layoutLayers(local: local, corner: corner)
            if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue(),
               let sh = RawWindowAPI.makeRegion(local) {
                _ = RawWindowAPI.txnShape?(txn, id, sh)
                _ = RawWindowAPI.txnMove?(txn, id, outer.origin)
                RawWindowAPI.commitFenced(txn, caContext: caContext)
            } else {
                CATransaction.commit()
                CATransaction.flush()
            }
        }
    }

    /// Full placement (size, origin, corner radius, reveal alpha, Space, and optional atomic z-order).
    /// When `expectedToken` is supplied and no longer matches `placeToken`, a newer placement or
    /// fresher `BorderFollower` live-resize already superseded this frame, so skip overwriting it.
    func place(outer: CGRect, corner: CGFloat, reveal: Bool, space: UInt64,
               orderAbove target: UInt32 = 0, level: Int32 = 0, expectedToken: UInt64? = nil) {
        guard outer.width > 1, outer.height > 1 else { return }
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return }
        if let expectedToken, expectedToken != placeToken {
            let keepOrder = target != 0 && targetWID == target
            os_unfair_lock_unlock(&stateLock)
            if keepOrder {
                let levelChanged = level != currentLevel
                currentLevel = level
                let id = wid, bw = bridgedWindow
                autoreleasepool {
                    if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                        _ = RawWindowAPI.txnLevel?(txn, id, level)
                        _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                        _ = RawWindowAPI.txnCommit?(txn, 0)
                    }
                    if let bw {
                        if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                        RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
                    }
                }
            }
            return
        }
        liveFrame = nil
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        let prevSpace = currentSpace
        os_unfair_lock_unlock(&stateLock)
        let wasGliding = glideAnimating
        let needShape = wasGliding || abs(outer.width - currentSize.width) > 0.05 || abs(outer.height - currentSize.height) > 0.05
        let needOrigin = wasGliding || abs(outer.origin.x - currentOrigin.x) > 0.05 || abs(outer.origin.y - currentOrigin.y) > 0.05
        let needCorner = wasGliding || abs(corner - currentCorner) > 0.05
        let needLayers = needShape || needCorner
        let targetAlpha: Float = reveal ? 1.0 : currentAlpha
        let needAlpha = abs(targetAlpha - currentAlpha) > 0.01
        let needOrder = target != 0
        let levelChanged = needOrder && level != currentLevel
        guard needShape || needOrigin || needLayers || needAlpha || needOrder || moveSpace != 0 else { return }
        if needOrder { currentLevel = level }
        currentOrigin = outer.origin
        currentSize = outer.size
        currentCorner = corner
        currentAlpha = targetAlpha
        let id = wid
        let bw = bridgedWindow

        autoreleasepool {
            if moveSpace != 0 {
                RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace)
                os_unfair_lock_lock(&stateLock)
                if !closed, currentSpace == prevSpace { currentSpace = moveSpace }
                os_unfair_lock_unlock(&stateLock)
            }
            if needLayers {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let local = CGRect(origin: .zero, size: outer.size)
                layoutLayers(local: local, corner: corner)
                if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                    if needShape, let sh = RawWindowAPI.makeRegion(local) {
                        _ = RawWindowAPI.txnShape?(txn, id, sh)
                    }
                    _ = RawWindowAPI.txnMove?(txn, id, outer.origin)
                    if needAlpha { _ = RawWindowAPI.txnAlpha?(txn, id, targetAlpha) }
                    if needOrder {
                        _ = RawWindowAPI.txnLevel?(txn, id, level)
                        _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                    }
                    RawWindowAPI.commitFenced(txn, caContext: caContext)
                } else {
                    CATransaction.commit()
                    CATransaction.flush()
                }
            } else if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                if needOrigin { _ = RawWindowAPI.txnMove?(txn, id, outer.origin) }
                if needAlpha { _ = RawWindowAPI.txnAlpha?(txn, id, targetAlpha) }
                if needOrder {
                    _ = RawWindowAPI.txnLevel?(txn, id, level)
                    _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                }
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            if needOrder, let bw {
                if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
            }
        }
    }

    func setAlpha(_ alpha: Float, expectedToken: UInt64? = nil) {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return }
        if let expectedToken, expectedToken != placeToken { os_unfair_lock_unlock(&stateLock); return }
        os_unfair_lock_unlock(&stateLock)
        if abs(currentAlpha - alpha) < 0.01 { return }
        currentAlpha = alpha
        let id = wid
        autoreleasepool {
            guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
            _ = RawWindowAPI.txnAlpha?(txn, id, alpha)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
    }

    func order(above target: UInt32, level: Int32, space: UInt64 = 0) {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return }
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        let prevSpace = currentSpace
        os_unfair_lock_unlock(&stateLock)
        let levelChanged = level != currentLevel
        currentLevel = level
        let id = wid
        let bw = bridgedWindow

        autoreleasepool {
            if moveSpace != 0 {
                RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace)
                os_unfair_lock_lock(&stateLock)
                if !closed, currentSpace == prevSpace { currentSpace = moveSpace }
                os_unfair_lock_unlock(&stateLock)
            }
            if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                _ = RawWindowAPI.txnLevel?(txn, id, level)
                _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            if let bw {
                if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
            }
        }
    }

    func close() {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return }
        closed = true
        os_unfair_lock_unlock(&stateLock)
        let id = wid
        let ctx = caContext
        autoreleasepool { bridgedWindow = nil }
        autoreleasepool {
            _ = RawWindowAPI.releaseWindow?(RawWindowAPI.cid, id)
            RawWindowAPI.invalidateCAContext(ctx)
        }
    }
}

/// Lightweight pure-GPU dark squircle overlay ordered directly above an unfocused tile via
/// `SLSWMBridgedWindow` (`dim_inactive`): pure-GPU dimming without wallpaper transparency
/// bleed, zero Space moves, zero offscreen mask texture (~18 µs).
final class GPUDimSurface: @unchecked Sendable {
    let wid: UInt32
    private var lock = os_unfair_lock()
    private let caContext: AnyObject
    private var bridgedWindow: AnyObject?
    private let layer: CALayer
    private var currentFrame: CGRect = .zero
    private var currentCorner: CGFloat = 16
    private var currentSpace: UInt64 = 0
    private var currentLevel: Int32 = 0
    private var currentTarget: UInt32 = 0
    private var currentLayerOpacity: Float = 0
    private var fadeGen: UInt64 = 0
    private var orderedIn = false
    private var closed = false

    init?(strength: Double, scale: Double) {
        guard RawWindowAPI.cid != 0,
              let newWin = RawWindowAPI.newWindowWithContext,
              let ctx = RawWindowAPI.createCAContext(),
              let shape = RawWindowAPI.makeRegion(CGRect(x: 0, y: 0, width: 2, height: 2)),
              let empty = RawWindowAPI.makeRegion(.zero) else { return nil }

        let l = CALayer()
        l.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "cornerRadius": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull(),
        ]
        l.contentsScale = scale
        l.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        l.backgroundColor = CGColor(gray: 0, alpha: strength)
        l.cornerRadius = 16
        l.cornerCurve = .continuous
        l.opacity = 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        RawWindowAPI.setCAContextLayer(ctx, l)
        CATransaction.commit()
        CATransaction.flush()

        let useBridged = RawWindowAPI.clsBridgedWindow != nil
        var tags: UInt64 = RawWindowAPI.overlayTags | (useBridged ? (1 << 32) : 0)
        var outWid: UInt32 = 0
        guard newWin(RawWindowAPI.cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &outWid, ctx) == 0, outWid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return nil
        }
        _ = RawWindowAPI.setSharingState?(RawWindowAPI.cid, outWid, 0)
        _ = RawWindowAPI.setOpacity?(RawWindowAPI.cid, outWid, false)
        _ = RawWindowAPI.setResolution?(RawWindowAPI.cid, outWid, scale)
        let bw = useBridged ? RawWindowAPI.createBridgedWindow(outWid) : nil
        if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
            _ = RawWindowAPI.txnEventShape?(txn, outWid, empty)
            _ = RawWindowAPI.txnLevel?(txn, outWid, 0)
            _ = RawWindowAPI.txnAlpha?(txn, outWid, 0)
            _ = RawWindowAPI.txnOrder?(txn, outWid, 0, 0)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
        if let bw {
            RawWindowAPI.bridgedSetLevel(bw, level: 0)
        }
        self.wid = outWid
        self.caContext = ctx
        self.bridgedWindow = bw
        self.layer = l
    }

    /// Shows (and optionally render-server crossfades in) the dim overlay over `target`.
    func show(over target: UInt32, frame: CGRect, corner: CGFloat, level: Int32, space: UInt64,
              fadeDuration: CFTimeInterval = 0, frameRateRange: CAFrameRateRange? = nil) {
        guard frame.width > 1, frame.height > 1 else { return }
        os_unfair_lock_lock(&lock)
        guard !closed else { os_unfair_lock_unlock(&lock); return }
        fadeGen &+= 1
        let needShape = abs(frame.width - currentFrame.width) > 0.25 || abs(frame.height - currentFrame.height) > 0.25
        let needOrigin = abs(frame.minX - currentFrame.minX) > 0.25 || abs(frame.minY - currentFrame.minY) > 0.25
        let needCorner = abs(corner - currentCorner) > 0.25
        let needOpacity = currentLayerOpacity < 0.99
        let needOrder = !orderedIn || target != currentTarget || level != currentLevel
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        guard needShape || needOrigin || needCorner || needOpacity || needOrder || moveSpace != 0 else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let prevSpace = currentSpace
        let prevOpacity = currentLayerOpacity
        let levelChanged = level != currentLevel
        if moveSpace != 0 { currentSpace = moveSpace }
        currentFrame = frame
        currentCorner = corner
        currentLevel = level
        currentTarget = target
        currentLayerOpacity = 1.0
        orderedIn = true
        let id = wid, bw = bridgedWindow
        autoreleasepool {
            if moveSpace != 0 { RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace) }
            if needShape || needCorner || needOpacity {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let local = CGRect(origin: .zero, size: frame.size)
                if needShape { layer.frame = local }
                if needShape || needCorner { layer.cornerRadius = min(corner, min(local.width, local.height) / 2) }
                if needOpacity {
                    layer.removeAnimation(forKey: "dimFade")
                    layer.opacity = 1.0
                    if fadeDuration > 0.005 {
                        let anim = CABasicAnimation(keyPath: "opacity")
                        anim.fromValue = prevOpacity
                        anim.toValue = Float(1.0)
                        anim.duration = fadeDuration
                        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        if let frameRateRange { anim.preferredFrameRateRange = frameRateRange }
                        layer.add(anim, forKey: "dimFade")
                    }
                }
                if needShape || needCorner {
                    if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                        if needShape, let sh = RawWindowAPI.makeRegion(local) { _ = RawWindowAPI.txnShape?(txn, id, sh) }
                        if needShape || needOrigin { _ = RawWindowAPI.txnMove?(txn, id, frame.origin) }
                        if needOrder {
                            _ = RawWindowAPI.txnLevel?(txn, id, level)
                            _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                        }
                        _ = RawWindowAPI.txnAlpha?(txn, id, 1.0)
                        RawWindowAPI.commitFenced(txn, caContext: caContext)
                    } else {
                        CATransaction.commit(); CATransaction.flush()
                    }
                } else {
                    // Opacity-only fade: avoid taking `RawWindowAPI.commitLock` across `CATransaction.flush()`.
                    CATransaction.commit()
                    CATransaction.flush()
                    if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                        if needOrigin { _ = RawWindowAPI.txnMove?(txn, id, frame.origin) }
                        if needOrder {
                            _ = RawWindowAPI.txnLevel?(txn, id, level)
                            _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                        }
                        _ = RawWindowAPI.txnAlpha?(txn, id, 1.0)
                        _ = RawWindowAPI.txnCommit?(txn, 0)
                    }
                }
            } else if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                if needOrigin { _ = RawWindowAPI.txnMove?(txn, id, frame.origin) }
                if needOrder {
                    _ = RawWindowAPI.txnLevel?(txn, id, level)
                    _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                }
                _ = RawWindowAPI.txnAlpha?(txn, id, 1.0)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            if needOrder, let bw {
                if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    /// One-commit render-server opacity fade-out, ordering out (or closing) automatically once settled.
    /// Zero `CADisplayLink` wakeups; cancelled cleanly if `show(...)` is called again before settle.
    func fadeOut(duration: CFTimeInterval, frameRateRange: CAFrameRateRange?, close: Bool, queue: DispatchQueue,
                 onHidden: (@Sendable () -> Void)? = nil) {
        os_unfair_lock_lock(&lock)
        guard !closed else { os_unfair_lock_unlock(&lock); return }
        fadeGen &+= 1
        let gen = fadeGen
        if !orderedIn || duration <= 0.005 || currentLayerOpacity <= 0.005 {
            if close {
                closed = true
                let id = wid, ctx = caContext
                os_unfair_lock_unlock(&lock)
                autoreleasepool { bridgedWindow = nil }
                autoreleasepool {
                    _ = RawWindowAPI.releaseWindow?(RawWindowAPI.cid, id)
                    RawWindowAPI.invalidateCAContext(ctx)
                }
            } else {
                let wasIn = orderedIn
                orderedIn = false
                currentLayerOpacity = 0
                let id = wid
                os_unfair_lock_unlock(&lock)
                if wasIn {
                    autoreleasepool {
                        guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
                        _ = RawWindowAPI.txnAlpha?(txn, id, 0)
                        _ = RawWindowAPI.txnOrder?(txn, id, 0, 0)
                        _ = RawWindowAPI.txnCommit?(txn, 0)
                    }
                }
                onHidden?()
            }
            return
        }
        let prevOpacity = currentLayerOpacity
        currentLayerOpacity = 0
        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "dimFade")
            layer.opacity = 0
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = prevOpacity
            anim.toValue = Float(0.0)
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if let frameRateRange { anim.preferredFrameRateRange = frameRateRange }
            layer.add(anim, forKey: "dimFade")
            CATransaction.commit()
            CATransaction.flush()
        }
        os_unfair_lock_unlock(&lock)

        queue.asyncAfter(deadline: .now() + duration + 0.025) { [self] in
            os_unfair_lock_lock(&lock)
            guard !closed, fadeGen == gen else { os_unfair_lock_unlock(&lock); return }
            if close {
                closed = true
                let id = wid, ctx = caContext
                os_unfair_lock_unlock(&lock)
                autoreleasepool { bridgedWindow = nil }
                autoreleasepool {
                    _ = RawWindowAPI.releaseWindow?(RawWindowAPI.cid, id)
                    RawWindowAPI.invalidateCAContext(ctx)
                }
            } else {
                orderedIn = false
                let id = wid
                os_unfair_lock_unlock(&lock)
                autoreleasepool {
                    guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
                    _ = RawWindowAPI.txnAlpha?(txn, id, 0)
                    _ = RawWindowAPI.txnOrder?(txn, id, 0, 0)
                    _ = RawWindowAPI.txnCommit?(txn, 0)
                }
                onHidden?()
            }
        }
    }

    func hide() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard !closed else { return }
        fadeGen &+= 1
        guard orderedIn || currentLayerOpacity > 0.005 else { return }
        orderedIn = false
        currentLayerOpacity = 0
        let id = wid
        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "dimFade")
            layer.opacity = 0
            CATransaction.commit()
            CATransaction.flush()
            guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
            _ = RawWindowAPI.txnAlpha?(txn, id, 0)
            _ = RawWindowAPI.txnOrder?(txn, id, 0, 0)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
    }

    func close() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard !closed else { return }
        closed = true
        let id = wid, ctx = caContext
        autoreleasepool { bridgedWindow = nil }
        autoreleasepool {
            _ = RawWindowAPI.releaseWindow?(RawWindowAPI.cid, id)
            RawWindowAPI.invalidateCAContext(ctx)
        }
    }
}

/// A window's border: a pure GPU `CAContext` continuous-squircle gradient ring in a raw SkyLight
/// window (`SLSNewWindowWithOpaqueShapeAndContext`, `backingType = 5`). All updates and ordering
/// run off the main thread (~20–35 µs, 0 ms on main), and `BorderFollower` updates the exact same
/// single GPU window directly on `806`/`807` events with ~0.17 ms lag and zero fade-out.
@MainActor
final class Border {
    private static let queue = Workgroup.shared.makeWorkloop(label: "miter.border")

    let surface: GPUBorderSurface?
    private let width: Double
    /// Fixed corner radius from the config; nil: the window's own (`corner`).
    private let radius: Double?
    private let colors: [HexColor]
    private let angle: Double
    /// The focused window's corner radius.
    private var corner: CGFloat = 16
    private var closed = false

    nonisolated(unsafe) private static var costLock = os_unfair_lock()
    nonisolated(unsafe) private static var costs: [Double] = []

    init(width: Double, radius: Double?, colors: [HexColor], angle: Double,
         glowRadius: Double = 0, glowOpacity: Double = 0.45) {
        self.width = width
        self.radius = radius
        self.colors = colors
        self.angle = angle
        let scale = Double(NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
        self.surface = GPUBorderSurface(width: width, colors: colors, angle: angle, scale: scale,
                                        level: 0, glowRadius: glowRadius, glowOpacity: glowOpacity)
    }

    /// Gradient endpoints in the unit square for `angle` degrees (0 = left to right, 90 = bottom to top).
    nonisolated static func gradientPoints(angle: Double) -> (CGPoint, CGPoint) {
        let r = angle * .pi / 180
        let dx = cos(r) / 2, dy = sin(r) / 2
        return (CGPoint(x: 0.5 - dx, y: 0.5 - dy), CGPoint(x: 0.5 + dx, y: 0.5 + dy))
    }

    var ringWidth: CGFloat { width }
    var outerPadding: CGFloat { surface?.outerPad ?? CGFloat(width) }
    var windowID: CGWindowID { surface?.wid ?? 0 }
    var resolvedCorner: CGFloat { CGFloat(radius ?? corner) }

    /// Puts the ring directly above `target` (at `level`, the target's), off the main thread.
    /// When `space` is non-zero and differs from the ring's current Space, moves the ring into `space` first.
    func order(above target: CGWindowID, level: Int, space: UInt64 = 0) {
        guard !closed, let surface else { return }
        let lvl = Int32(level)
        Border.queue.async {
            let t0 = nowNS()
            surface.order(above: target, level: lvl, space: space)
            let ms = Double(nowNS() - t0) / 1e6
            os_unfair_lock_lock(&Border.costLock)
            Border.costs.append(ms)
            if Border.costs.count > 2000 { Border.costs.removeFirst(1000) }
            os_unfair_lock_unlock(&Border.costLock)
        }
    }

    /// For `dump`: what the last order calls cost (off-main SkyLight transactions).
    static var orderSummary: String {
        os_unfair_lock_lock(&costLock)
        let s = costs.sorted()
        os_unfair_lock_unlock(&costLock)
        guard !s.isEmpty else { return "none" }
        return String(format: "%d, median %.2f ms, p90 %.2f, max %.1f", s.count, s[s.count / 2], s[s.count * 9 / 10], s[s.count - 1])
    }

    /// Remove the border window for good.
    func close() {
        guard !closed else { return }
        closed = true
        guard let surface else { return }
        Border.queue.async { surface.close() }
    }

    /// Outline `frame` (AX coordinates) now; nil hides it (alpha 0, stays in window list).
    /// When `orderAbove` is non-zero, folds `txnLevel` + `txnOrder` into the same off-main commit.
    func show(around frame: CGRect?, corner: CGFloat? = nil, space: UInt64 = 0,
              orderAbove target: CGWindowID = 0, level: Int = 0) {
        guard !closed, let surface else { return }
        guard let frame else {
            hidden = true
            glideExpanded = false
            placed = nil
            placedSpace = 0
            placedTarget = 0
            surface.setTarget(0)
            let tok = surface.beginPlacement(clearLive: true)
            Border.queue.async { surface.setAlpha(0, expectedToken: tok) }
            return
        }
        let nextCorner = corner ?? self.corner
        let sameOrder = target == 0 || (target == placedTarget && level == placedLevel)
        if !hidden, !glideExpanded, sameOrder, let p = placed,
           abs(p.minX - frame.minX) < 0.05, abs(p.minY - frame.minY) < 0.05,
           abs(p.width - frame.width) < 0.05, abs(p.height - frame.height) < 0.05,
           abs(nextCorner - self.corner) < 0.05,
           (space == 0 || space == placedSpace),
           surface.liveInnerFrame == nil {
            return   // identical placement: skip redundant Border.queue dispatch
        }
        glideExpanded = false
        if let corner { self.corner = corner }
        if target != 0 { placedTarget = target; placedLevel = level }
        place(frame, reveal: true, space: space, orderAbove: target, level: level)
        hidden = false
    }

    /// Coalesces ordering and render-server `CASpringAnimation` focus-border glide into ONE
    /// `commitFenced` (method 4) commit on the workgroup-backed `Border.queue` (`bridgedOrder` after).
    func orderAndGlideServer(above target: CGWindowID, level: Int,
                             from rawFrom: CGRect, fromCorner: CGFloat, to rawTo: CGRect, toCorner: CGFloat,
                             velocity: GPUBorderSurface.GlideVelocity = .zero,
                             space: UInt64, displayID: CGDirectDisplayID,
                             onTiming: (@Sendable (_ queuedNS: UInt64, _ startNS: UInt64, _ committedNS: UInt64) -> Void)? = nil) {
        guard !closed, let surface else { return }
        let from = CGRect(x: rawFrom.minX.rounded(), y: rawFrom.minY.rounded(),
                          width: rawFrom.width.rounded(), height: rawFrom.height.rounded())
        let to = CGRect(x: rawTo.minX.rounded(), y: rawTo.minY.rounded(),
                        width: rawTo.width.rounded(), height: rawTo.height.rounded())
        let pad = surface.outerPad
        let fromOuter = from.insetBy(dx: -pad, dy: -pad)
        let toOuter = to.insetBy(dx: -pad, dy: -pad)
        guard fromOuter.width > 1, fromOuter.height > 1, toOuter.width > 1, toOuter.height > 1 else { return }
        self.corner = toCorner
        placed = to
        placedSpace = space
        hidden = false
        glideExpanded = true
        let tok = surface.beginPlacement(clearLive: true)
        let cFrom = CGFloat(radius ?? fromCorner)
        let cTo = CGFloat(radius ?? toCorner)
        let range = DisplayLinkTicker.frameRateRange(for: displayID)
        let lvl = Int32(level)
        let queued = nowNS()
        Border.queue.async {
            let started = nowNS()
            _ = surface.startServerGlide(fromOuter: fromOuter, fromCorner: cFrom,
                                         toOuter: toOuter, toCorner: cTo,
                                         velocity: velocity,
                                         orderAbove: target, level: lvl,
                                         space: space, frameRateRange: range, expectedToken: tok)
            let committed = nowNS()
            let ms = Double(committed &- started) / 1e6
            os_unfair_lock_lock(&Border.costLock)
            Border.costs.append(ms)
            if Border.costs.count > 2000 { Border.costs.removeFirst(1000) }
            os_unfair_lock_unlock(&Border.costLock)
            onTiming?(queued, started, committed)
        }
    }

    /// Steps the border smoothly during a fallback focus-border glide (~33 µs off-main).
    func glideStep(to rawFrame: CGRect, corner: CGFloat, space: UInt64) {
        guard !closed, let surface else { return }
        let frame = CGRect(x: rawFrame.minX.rounded(), y: rawFrame.minY.rounded(),
                           width: rawFrame.width.rounded(), height: rawFrame.height.rounded())
        self.corner = corner
        let pad = surface.outerPad
        let outer = frame.insetBy(dx: -pad, dy: -pad)
        guard outer.width > 1, outer.height > 1 else { return }
        placed = frame
        placedSpace = space
        hidden = false
        glideExpanded = false
        let tok = surface.beginPlacement(clearLive: true)
        let c = resolvedCorner
        Border.queue.async {
            surface.place(outer: outer, corner: c, reveal: true, space: space, expectedToken: tok)
        }
    }

    /// The frame the ring is around (nil while hidden).
    var placedFrame: CGRect? { hidden ? nil : (surface?.liveInnerFrame ?? placed) }

    /// Points along the straight parts of the ring's centre line, in AX coordinates.
    var drawnSamples: [CGPoint] {
        guard let frame = placedFrame else { return [] }
        let outer = frame.insetBy(dx: -width, dy: -width)
        let mid = outer.insetBy(dx: width / 2, dy: width / 2)
        var pts: [CGPoint] = []
        guard mid.maxX - ringRadius > mid.minX + ringRadius, mid.maxY - ringRadius > mid.minY + ringRadius else { return pts }
        for x in stride(from: mid.minX + ringRadius, to: mid.maxX - ringRadius, by: 3) {
            pts += [CGPoint(x: x, y: mid.minY), CGPoint(x: x, y: mid.maxY)]
        }
        for y in stride(from: mid.minY + ringRadius, to: mid.maxY - ringRadius, by: 3) {
            pts += [CGPoint(x: mid.minX, y: y), CGPoint(x: mid.maxX, y: y)]
        }
        return pts
    }

    /// For `miter ctl dump`.
    var debugSummary: String {
        if hidden { return "border: hidden" }
        guard let frame = placedFrame else { return "border: not placed" }
        return "border: around \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) ring samples \(drawnSamples.count), corner \(Int(ringRadius - width / 2))"
    }

    private var ringRadius: CGFloat { CGFloat(radius ?? corner) + width / 2 }
    private var placed: CGRect?
    private var placedSpace: UInt64 = 0
    private var placedTarget: CGWindowID = 0
    private var placedLevel: Int = 0
    private var hidden = true
    private var glideExpanded = false

    private func place(_ frame: CGRect, reveal: Bool, space: UInt64,
                       orderAbove target: CGWindowID = 0, level: Int = 0) {
        guard let surface else { return }
        let pad = surface.outerPad
        let outer = frame.insetBy(dx: -pad, dy: -pad)
        guard outer.width > 1, outer.height > 1 else { return }
        placed = frame
        placedSpace = space
        let tok = surface.beginPlacement(clearLive: true)
        let c = resolvedCorner
        let lvl = Int32(level)
        Border.queue.async {
            surface.place(outer: outer, corner: c, reveal: reveal, space: space,
                          orderAbove: target, level: lvl, expectedToken: tok)
        }
    }
}

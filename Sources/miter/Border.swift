import AppKit
import ConfigText
import Darwin
import QuartzCore

/// Low-level SkyLight and QuartzCore window/transaction helpers shared by `Border`,
/// `BorderFollower`, and `SpaceHider`.
///
/// Borders are backed by raw `SLSNewWindowWithOpaqueShapeAndContext` windows with
/// `backingType = 5` (`CAContext`): zero CPU backing store (WindowServer skips
/// `_CGXBackingStoreResize`), zero `NSWindow` / `WMClientWindow` registration (~2.4 KB
/// compositor footprint), off-main ordering in ~20 µs, and atomic GPU resize + shape + move
/// via `SLSTransactionCommitUsingMethod(txn, 3)` (`sls_transaction_commit_ca`, ~33 µs).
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
    /// the exact same compositor vsync frame using Apple's `CAFenceHandle` entanglement protocol
    /// (`WindowManager.app`): entangle both `SLSTransactionGetFencingContext(txn)` and `caContext`
    /// with the same `CAFenceHandle`, commit `CATransaction` BEFORE `SLSTransactionCommitUsingMethod(3)`,
    /// then flush `CATransaction` and invalidate the handle.
    static func commitFenced(_ txn: CFTypeRef, caContext: AnyObject) {
        let fence = createFence()
        if let fence, let fc = txnFencingContext?(txn)?.takeUnretainedValue() {
            addFence(fence, to: fc)
            addFence(fence, to: caContext)
            CATransaction.commit()
            if let method = txnCommitMethod {
                _ = method(txn, 3)
            } else {
                _ = txnCommit?(txn, 0)
            }
            CATransaction.flush()
            invalidateFence(fence)
        } else {
            CATransaction.commit()
            _ = txnCommit?(txn, 0)
            CATransaction.flush()
            if let fence { invalidateFence(fence) }
        }
    }

    private static func createFence() -> AnyObject? {
        guard let msgSendRaw, let cls = NSClassFromString("CAFenceHandle") else { return nil }
        let fn = unsafeBitCast(msgSendRaw, to: NewFenceFn.self)
        return fn(cls, NSSelectorFromString("newFenceFromDefaultServer"))?.takeRetainedValue()
    }

    private static func addFence(_ fence: AnyObject, to context: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: AddFenceFn.self)
        fn(context, NSSelectorFromString("addFence:"), fence)
    }

    private static func invalidateFence(_ fence: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: InvalidateFn.self)
        fn(fence, NSSelectorFromString("invalidate"))
    }

    /// Creates a `CAContext` bound to `cid` with hit-testing disabled and bottom-left origin.
    static func createCAContext() -> AnyObject? {
        guard cid != 0, let msgSendRaw, let cls = NSClassFromString("CAContext") else { return nil }
        let fn = unsafeBitCast(msgSendRaw, to: CreateCAContextFn.self)
        let opts: NSDictionary = [
            "ignoresHitTest": true,
            "coordinateOrigin": "bottomLeft",
        ]
        // +contextWithCGSConnection:options: returns an autoreleased (+0) instance.
        return fn(cls, NSSelectorFromString("contextWithCGSConnection:options:"), cid, opts)?.takeUnretainedValue()
    }

    static func setCAContextLayer(_ ctx: AnyObject, _ layer: CALayer?) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: SetLayerFn.self)
        fn(ctx, NSSelectorFromString("setLayer:"), layer)
    }

    static func invalidateCAContext(_ ctx: AnyObject) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: InvalidateFn.self)
        fn(ctx, NSSelectorFromString("invalidate"))
    }

    /// Creates SkyLight's `SLSWMBridgedWindow` proxy for a `backingType = 5` window tagged with
    /// `1 << 32` (`kCGSWindowTagWMManaged`) so `WindowManager.app` honors exact relative ordering
    /// (putting a border directly above its target and behind any window in front of the target).
    static func createBridgedWindow(_ wid: UInt32) -> AnyObject? {
        guard wid != 0, let msgSendRaw, let cls = NSClassFromString("SLSWMBridgedWindow") else { return nil }
        let allocFn = unsafeBitCast(msgSendRaw, to: AllocFn.self)
        let initFn = unsafeBitCast(msgSendRaw, to: InitBridgedWinFn.self)
        guard let raw = allocFn(cls, NSSelectorFromString("alloc")) else { return nil }
        return initFn(raw, NSSelectorFromString("initWithWindowID:"), wid)?.takeRetainedValue()
    }

    static func bridgedSetLevel(_ bw: AnyObject, level: Int32) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: BridgedSetLevelFn.self)
        fn(bw, NSSelectorFromString("setWindowLevel:"), level)
    }

    static func bridgedOrder(_ bw: AnyObject, op: Int32, relativeTo target: UInt32) {
        guard let msgSendRaw else { return }
        let fn = unsafeBitCast(msgSendRaw, to: BridgedOrderFn.self)
        fn(bw, NSSelectorFromString("orderWindow:relativeToID:relativeTo:orderGroup:"), op, target, nil, ObjCBool(false))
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
        let useBridged = NSClassFromString("SLSWMBridgedWindow") != nil
        var tags: UInt64 = useBridged ? (1 << 32) : 0
        var outWid: UInt32 = 0
        guard newWin(RawWindowAPI.cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &outWid, ctx) == 0, outWid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return nil
        }
        _ = RawWindowAPI.setOpacity?(RawWindowAPI.cid, outWid, false)
        _ = RawWindowAPI.setResolution?(RawWindowAPI.cid, outWid, scale)
        let bw = useBridged ? RawWindowAPI.createBridgedWindow(outWid) : nil

        // Ordered in at alpha 0 so a hidden border stays in the window list transparent (closeslowcheck).
        if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            _ = RawWindowAPI.txnEventShape?(txn, outWid, empty)
            _ = RawWindowAPI.txnLevel?(txn, outWid, level)
            _ = RawWindowAPI.txnAlpha?(txn, outWid, 0)
            _ = RawWindowAPI.txnOrder?(txn, outWid, 1, 0)
            RawWindowAPI.commitFenced(txn, caContext: ctx)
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
        let sizeChanged = abs(outer.width - currentSize.width) > 0.25 || abs(outer.height - currentSize.height) > 0.25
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
        guard !closed, currentAlpha > 0.5 else { os_unfair_lock_unlock(&stateLock); return }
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

    /// Full placement (size, origin, corner radius, reveal alpha, Space).
    /// When `expectedToken` is supplied and no longer matches `placeToken`, a newer placement or
    /// fresher `BorderFollower` live-resize already superseded this frame, so skip overwriting it.
    func place(outer: CGRect, corner: CGFloat, reveal: Bool, space: UInt64, expectedToken: UInt64? = nil) {
        guard outer.width > 1, outer.height > 1 else { return }
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        os_unfair_lock_lock(&stateLock)
        guard !closed else { os_unfair_lock_unlock(&stateLock); return }
        if let expectedToken, expectedToken != placeToken { os_unfair_lock_unlock(&stateLock); return }
        liveFrame = nil
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        let prevSpace = currentSpace
        os_unfair_lock_unlock(&stateLock)
        let needShape = abs(outer.width - currentSize.width) > 0.05 || abs(outer.height - currentSize.height) > 0.05
        let needOrigin = abs(outer.origin.x - currentOrigin.x) > 0.05 || abs(outer.origin.y - currentOrigin.y) > 0.05
        let needCorner = abs(corner - currentCorner) > 0.05
        let needLayers = needShape || needCorner
        let targetAlpha: Float = reveal ? 1.0 : currentAlpha
        let needAlpha = abs(targetAlpha - currentAlpha) > 0.01
        guard needShape || needOrigin || needLayers || needAlpha || moveSpace != 0 else { return }
        currentOrigin = outer.origin
        currentSize = outer.size
        currentCorner = corner
        currentAlpha = targetAlpha
        let id = wid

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
                    RawWindowAPI.commitFenced(txn, caContext: caContext)
                } else {
                    CATransaction.commit()
                    CATransaction.flush()
                }
            } else if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                if needOrigin { _ = RawWindowAPI.txnMove?(txn, id, outer.origin) }
                if needAlpha { _ = RawWindowAPI.txnAlpha?(txn, id, targetAlpha) }
                _ = RawWindowAPI.txnCommit?(txn, 0)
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
    private var currentAlpha: Float = 0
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

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        RawWindowAPI.setCAContextLayer(ctx, l)
        CATransaction.commit()
        CATransaction.flush()

        let useBridged = NSClassFromString("SLSWMBridgedWindow") != nil
        var tags: UInt64 = useBridged ? (1 << 32) : 0
        var outWid: UInt32 = 0
        guard newWin(RawWindowAPI.cid, 5, 0, 0, shape, empty, 0xd, &tags, 64, &outWid, ctx) == 0, outWid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return nil
        }
        _ = RawWindowAPI.setOpacity?(RawWindowAPI.cid, outWid, false)
        _ = RawWindowAPI.setResolution?(RawWindowAPI.cid, outWid, scale)
        let bw = useBridged ? RawWindowAPI.createBridgedWindow(outWid) : nil
        if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            _ = RawWindowAPI.txnEventShape?(txn, outWid, empty)
            _ = RawWindowAPI.txnLevel?(txn, outWid, 0)
            _ = RawWindowAPI.txnAlpha?(txn, outWid, 0)
            _ = RawWindowAPI.txnOrder?(txn, outWid, 0, 0)
            RawWindowAPI.commitFenced(txn, caContext: ctx)
        }
        if let bw {
            RawWindowAPI.bridgedSetLevel(bw, level: 0)
        }
        self.wid = outWid
        self.caContext = ctx
        self.bridgedWindow = bw
        self.layer = l
    }

    func show(over target: UInt32, frame: CGRect, corner: CGFloat, level: Int32, space: UInt64, alpha: Float = 1.0) {
        guard frame.width > 1, frame.height > 1 else { return }
        os_unfair_lock_lock(&lock)
        guard !closed else { os_unfair_lock_unlock(&lock); return }
        let clampedAlpha = max(0, min(1, alpha))
        let needShape = abs(frame.width - currentFrame.width) > 0.25 || abs(frame.height - currentFrame.height) > 0.25
        let needOrigin = abs(frame.minX - currentFrame.minX) > 0.25 || abs(frame.minY - currentFrame.minY) > 0.25
        let needCorner = abs(corner - currentCorner) > 0.25
        let needAlpha = abs(clampedAlpha - currentAlpha) > 0.005
        let needOrder = !orderedIn || target != currentTarget || level != currentLevel
        let moveSpace: UInt64 = (space != 0 && space != currentSpace) ? space : 0
        guard needShape || needOrigin || needCorner || needAlpha || needOrder || moveSpace != 0 else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let prevSpace = currentSpace
        let levelChanged = level != currentLevel
        if moveSpace != 0 { currentSpace = moveSpace }
        currentFrame = frame
        currentCorner = corner
        currentLevel = level
        currentTarget = target
        currentAlpha = clampedAlpha
        orderedIn = true
        let id = wid, bw = bridgedWindow
        autoreleasepool {
            if moveSpace != 0 { RawWindowAPI.moveOwnWindows([id], from: prevSpace, to: moveSpace) }
            if needShape || needCorner {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let local = CGRect(origin: .zero, size: frame.size)
                layer.frame = local
                layer.cornerRadius = min(corner, min(local.width, local.height) / 2)
                if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                    if let sh = RawWindowAPI.makeRegion(local) { _ = RawWindowAPI.txnShape?(txn, id, sh) }
                    _ = RawWindowAPI.txnMove?(txn, id, frame.origin)
                    _ = RawWindowAPI.txnLevel?(txn, id, level)
                    _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                    if needAlpha { _ = RawWindowAPI.txnAlpha?(txn, id, clampedAlpha) }
                    RawWindowAPI.commitFenced(txn, caContext: caContext)
                } else {
                    CATransaction.commit(); CATransaction.flush()
                }
            } else if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                if needOrigin { _ = RawWindowAPI.txnMove?(txn, id, frame.origin) }
                if needOrder {
                    _ = RawWindowAPI.txnLevel?(txn, id, level)
                    _ = RawWindowAPI.txnOrder?(txn, id, 1, target)
                }
                if needAlpha { _ = RawWindowAPI.txnAlpha?(txn, id, clampedAlpha) }
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            if needOrder, let bw {
                if levelChanged { RawWindowAPI.bridgedSetLevel(bw, level: level) }
                RawWindowAPI.bridgedOrder(bw, op: 1, relativeTo: target)
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    /// Updates dim opacity (~18 µs). When `alpha <= 0.005`, orders the surface OUT so it never
    /// lingers in the on-screen window list at alpha 0.
    func setAlpha(_ alpha: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard !closed else { return }
        let clamped = max(0, min(1, alpha))
        if clamped <= 0.005 {
            guard orderedIn || currentAlpha > 0.005 else { return }
            currentAlpha = 0
            orderedIn = false
            let id = wid
            autoreleasepool {
                guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
                _ = RawWindowAPI.txnAlpha?(txn, id, 0)
                _ = RawWindowAPI.txnOrder?(txn, id, 0, 0)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            return
        }
        guard abs(clamped - currentAlpha) > 0.005 else { return }
        currentAlpha = clamped
        let id = wid
        autoreleasepool {
            guard let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() else { return }
            _ = RawWindowAPI.txnAlpha?(txn, id, clamped)
            _ = RawWindowAPI.txnCommit?(txn, 0)
        }
    }

    func hide() {
        setAlpha(0)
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
    private static let queue = DispatchQueue(label: "miter.border", qos: .userInteractive)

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
    func show(around frame: CGRect?, corner: CGFloat? = nil, space: UInt64 = 0) {
        guard !closed, let surface else { return }
        guard let frame else {
            hidden = true
            placed = nil
            placedSpace = 0
            surface.setTarget(0)
            let tok = surface.beginPlacement(clearLive: true)
            Border.queue.async { surface.setAlpha(0, expectedToken: tok) }
            return
        }
        let nextCorner = corner ?? self.corner
        if !hidden, let p = placed,
           abs(p.minX - frame.minX) < 0.05, abs(p.minY - frame.minY) < 0.05,
           abs(p.width - frame.width) < 0.05, abs(p.height - frame.height) < 0.05,
           abs(nextCorner - self.corner) < 0.05,
           (space == 0 || space == placedSpace),
           surface.liveInnerFrame == nil {
            return   // identical placement: skip redundant Border.queue dispatch
        }
        if let corner { self.corner = corner }
        place(frame, reveal: true, space: space)
        hidden = false
    }

    /// Steps the border smoothly during a pure-GPU 120 Hz focus-border glide (~33 µs off-main).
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
    private var hidden = true

    private func place(_ frame: CGRect, reveal: Bool, space: UInt64) {
        guard let surface else { return }
        let pad = surface.outerPad
        let outer = frame.insetBy(dx: -pad, dy: -pad)
        guard outer.width > 1, outer.height > 1 else { return }
        placed = frame
        placedSpace = space
        let tok = surface.beginPlacement(clearLive: true)
        let c = resolvedCorner
        Border.queue.async {
            surface.place(outer: outer, corner: c, reveal: reveal, space: space, expectedToken: tok)
        }
    }
}

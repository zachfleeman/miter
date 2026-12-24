import AppKit
import CoreMedia
import CoreVideo
import os
import QuartzCore
@preconcurrency import ScreenCaptureKit

/// Raw GPU `CAContext` full-display curtain surface (`backingType = 5`, `level = 1` strictly below
/// the macOS menu bar, `ignoresHitTest = true`) backed directly by a zero-copy `IOSurface` (or
/// `CGImage`) from `SCScreenshotManager`.
///
/// Ordered out and destroyed immediately once the transition settles so zero alpha-0 curtain
/// windows ever linger in the WindowServer window list.
final class WorkspaceCurtainSurface: @unchecked Sendable {
    let wid: UInt32
    private var lock = os_unfair_lock()
    private let caContext: AnyObject
    private let rootLayer: CALayer
    private let contentLayer: CALayer
    private var baseOrigin: CGPoint
    private var closed = false

    init?(frame: CGRect, contents: Any, scale: Double) {
        guard RawWindowAPI.cid != 0,
              frame.width > 1, frame.height > 1,
              let newWin = RawWindowAPI.newWindowWithContext,
              let ctx = RawWindowAPI.createCAContext(),
              let shape = RawWindowAPI.makeRegion(CGRect(origin: .zero, size: frame.size)),
              let empty = RawWindowAPI.makeRegion(.zero) else { return nil }

        let noActions: [String: CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "contents": NSNull(), "opacity": NSNull(), "transform": NSNull(),
        ]
        let local = CGRect(origin: .zero, size: frame.size)
        let root = CALayer()
        root.actions = noActions
        root.contentsScale = scale
        root.frame = local
        root.masksToBounds = true

        let content = CALayer()
        content.actions = noActions
        content.contentsScale = scale
        content.frame = local
        content.contentsGravity = .resize
        content.contents = contents
        root.addSublayer(content)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        RawWindowAPI.setCAContextLayer(ctx, root)
        CATransaction.commit()
        CATransaction.flush()

        var tags: UInt64 = 0
        var outWid: UInt32 = 0
        guard newWin(RawWindowAPI.cid, 5, Float(frame.minX), Float(frame.minY), shape, empty, 0xd, &tags, 64, &outWid, ctx) == 0,
              outWid != 0 else {
            RawWindowAPI.invalidateCAContext(ctx)
            return nil
        }
        _ = RawWindowAPI.setOpacity?(RawWindowAPI.cid, outWid, false)
        _ = RawWindowAPI.setResolution?(RawWindowAPI.cid, outWid, scale)

        if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            _ = RawWindowAPI.txnEventShape?(txn, outWid, empty)
            _ = RawWindowAPI.txnLevel?(txn, outWid, 1)    // above normal tiles (0), strictly below menu bar (24)
            _ = RawWindowAPI.txnMove?(txn, outWid, frame.origin)
            _ = RawWindowAPI.txnAlpha?(txn, outWid, 1.0)
            _ = RawWindowAPI.txnOrder?(txn, outWid, 1, 0)
            RawWindowAPI.commitFenced(txn, caContext: ctx)
        }

        self.wid = outWid
        self.caContext = ctx
        self.rootLayer = root
        self.contentLayer = content
        self.baseOrigin = frame.origin
    }

    /// Pure-GPU slide + fade update (~25 µs off-main, clipped strictly to the display rect).
    func step(dx: CGFloat, alpha: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard !closed else { return }
        let id = wid
        let clamped = max(0, min(1, alpha))
        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.transform = abs(dx) > 0.1 ? CATransform3DMakeTranslation(dx, 0, 0) : CATransform3DIdentity
            if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                _ = RawWindowAPI.txnAlpha?(txn, id, clamped)
                RawWindowAPI.commitFenced(txn, caContext: caContext)
            } else {
                CATransaction.commit()
                CATransaction.flush()
            }
        }
    }

    /// Immediately orders the curtain out, clears the IOSurface reference, and destroys the window.
    func close() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard !closed else { return }
        closed = true
        let id = wid
        let ctx = caContext
        autoreleasepool {
            if let txn = RawWindowAPI.txnCreate?(RawWindowAPI.cid)?.takeRetainedValue() {
                _ = RawWindowAPI.txnAlpha?(txn, id, 0)
                _ = RawWindowAPI.txnOrder?(txn, id, 0, 0)
                _ = RawWindowAPI.txnCommit?(txn, 0)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.contents = nil
            RawWindowAPI.setCAContextLayer(ctx, nil)
            CATransaction.commit()
            CATransaction.flush()
            _ = RawWindowAPI.releaseWindow?(RawWindowAPI.cid, id)
            RawWindowAPI.invalidateCAContext(ctx)
        }
    }
}

/// Strictly opt-in `ScreenCaptureKit` → zero-copy `IOSurface` → `CAContext` workspace transition
/// curtain (`[settings] screen_capture_transitions = true`, OFF by default).
///
/// Guarantees:
/// - Never calls `SCShareableContent` or `SCScreenshotManager` unless opted in AND
///   `CGPreflightScreenCaptureAccess()` is already granted (zero unexpected TCC prompts).
/// - Caches `SCDisplay` per `CGDirectDisplayID` (refreshed only on enable / `displaysChanged`).
/// - Captures display-local `visibleRect` with `showsCursor = false` and a hard `25 ms` deadline
///   (falls back cleanly to an instant switch on cold start, display sleep, or GPU load).
final class WorkspaceCurtain: @unchecked Sendable {
    static let shared = WorkspaceCurtain()

    private struct SendableDisplay: @unchecked Sendable { let value: SCDisplay }
    private struct CacheState: Sendable {
        var cachedDisplays: [CGDirectDisplayID: SendableDisplay] = [:]
        var warming = false
    }

    private let queue = DispatchQueue(label: "miter.curtain", qos: .userInteractive)
    private let state = OSAllocatedUnfairLock(initialState: CacheState())

    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// Refreshes cached `SCDisplay` handles off-main (only if Screen Recording is already granted).
    func warmDisplays() {
        guard hasPermission else { return }
        let start = state.withLock { s -> Bool in
            guard !s.warming else { return false }
            s.warming = true
            return true
        }
        guard start else { return }

        Task.detached(priority: .userInitiated) { [self] in
            defer { state.withLock { $0.warming = false } }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
                return
            }
            var raw: [CGDirectDisplayID: SendableDisplay] = [:]
            for d in content.displays { raw[d.displayID] = SendableDisplay(value: d) }
            let map = raw
            state.withLock { $0.cachedDisplays = map }
        }
    }

    func clearCache() {
        state.withLock { $0.cachedDisplays.removeAll() }
    }

    /// Captures `visibleRect` of `displayID` into a zero-copy `IOSurface`-backed `WorkspaceCurtainSurface`,
    /// invoking `done` exactly once (with `nil` if permission isn't granted, display isn't cached, or
    /// capture exceeds `timeoutMs`).
    func captureDisplay(_ displayID: CGDirectDisplayID, visibleRect: CGRect, displayFrame: CGRect,
                        timeoutMs: Int = 25, done: @escaping @Sendable (WorkspaceCurtainSurface?) -> Void) {
        guard #available(macOS 14.0, *), hasPermission else {
            done(nil)
            return
        }
        guard let scDisplay = state.withLock({ $0.cachedDisplays[displayID]?.value }) else {
            warmDisplays()
            done(nil)
            return
        }

        // Single-fire completion box enforcing the hard capture deadline.
        final class Once: @unchecked Sendable {
            private var lock = os_unfair_lock()
            private var fired = false
            private let fn: @Sendable (WorkspaceCurtainSurface?) -> Void
            init(_ fn: @escaping @Sendable (WorkspaceCurtainSurface?) -> Void) { self.fn = fn }
            func fire(_ surface: WorkspaceCurtainSurface?) -> Bool {
                os_unfair_lock_lock(&lock)
                if fired { os_unfair_lock_unlock(&lock); return false }
                fired = true
                os_unfair_lock_unlock(&lock)
                fn(surface)
                return true
            }
        }

        let once = Once(done)
        queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
            _ = once.fire(nil)
        }

        // Display-local sourceRect (critical for secondary displays with non-zero global origins).
        let localRect = CGRect(
            x: max(0, visibleRect.minX - displayFrame.minX),
            y: max(0, visibleRect.minY - displayFrame.minY),
            width: min(visibleRect.width, displayFrame.width),
            height: min(visibleRect.height, displayFrame.height)
        )
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = localRect
        // Cap pixel width at 2560 px so 4K/5K external displays stay well under the 25 ms budget.
        let scale = min(2.0, 2560.0 / max(1.0, localRect.width))
        cfg.width = max(2, Int((localRect.width * scale).rounded()))
        cfg.height = max(2, Int((localRect.height * scale).rounded()))
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.capturesAudio = false

        Task.detached(priority: .userInitiated) {
            do {
                let sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg)
                let contents: Any?
                if let pb = CMSampleBufferGetImageBuffer(sampleBuffer),
                   let ioRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
                    contents = unsafeBitCast(ioRef, to: IOSurface.self)
                } else {
                    contents = nil
                }
                guard let contents,
                      let surface = WorkspaceCurtainSurface(frame: visibleRect, contents: contents, scale: scale) else {
                    _ = once.fire(nil)
                    return
                }
                if !once.fire(surface) {
                    // Timed out before capture returned: destroy immediately so no stray curtain leaks.
                    surface.close()
                }
            } catch {
                _ = once.fire(nil)
            }
        }
    }
}

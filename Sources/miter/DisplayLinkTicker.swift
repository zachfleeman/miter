import AppKit
import QuartzCore

/// Hardware-vsync animation clock (`CADisplayLink` via `NSScreen.displayLink` on macOS 14+;
/// clean dispatch-timer fallback on earlier macOS or when no screen is attached).
///
/// Adapts dynamically to each display's native `maximumFramesPerSecond` (60 / 120 / 144 / 240 Hz)
/// so ProMotion promotes cleanly during motion and external high-refresh monitors run natively,
/// then invalidates when idle.
///
/// Also supports off-vblank send-phase alignment (`+1.0–2.3 ms` after vblank, scaled to the display's
/// live refresh interval via `SLSDisplayGetRefreshTiming`) so AX window moves land in the 0%-miss
/// phase window instead of right on the vblank edge.
@MainActor
final class DisplayLinkTicker: NSObject {
    typealias Callback = @MainActor (_ now: CFTimeInterval, _ target: CFTimeInterval, _ dt: Double) -> Void

    @MainActor
    private final class Proxy: NSObject {
        weak var owner: DisplayLinkTicker?
        init(_ owner: DisplayLinkTicker) { self.owner = owner }
        @available(macOS 14.0, *)
        @objc func tick(_ dl: CADisplayLink) {
            guard let owner else { dl.invalidate(); return }
            owner.onDisplayLink(dl)
        }
    }

    private var linkObj: AnyObject?
    private var proxy: Proxy?
    private var fallbackTimer: DispatchSourceTimer?
    private var phaseWorkItem: DispatchWorkItem?
    private var lastTimestamp: CFTimeInterval = 0
    private var boundDisplayID: CGDirectDisplayID?
    private var boundMaxFPS: Double = 120.0
    private var callback: Callback?

    var isRunning: Bool { linkObj != nil || fallbackTimer != nil }

    /// Native maximum refresh rate (Hz) of `displayID` (or main screen), never hardcoded to 120 Hz.
    static func maxFramesPerSecond(for displayID: CGDirectDisplayID?) -> Float {
        if let scr = screen(for: displayID) {
            return Float(max(60, scr.maximumFramesPerSecond))
        }
        return 60
    }

    /// Optimal `CAFrameRateRange` for `displayID` (60 Hz → 60; 120 Hz ProMotion → 80..120; 240 Hz → 120..240).
    static func frameRateRange(for displayID: CGDirectDisplayID?) -> CAFrameRateRange {
        let maxFPS = maxFramesPerSecond(for: displayID)
        let minFPS = maxFPS > 120 ? min(120, maxFPS) : min(80, maxFPS)
        return CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
    }

    private static func screen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        if let displayID,
           let match = NSScreen.screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
           }) {
            return match
        }
        return NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    func start(for displayID: CGDirectDisplayID? = nil, _ callback: @escaping Callback) {
        self.callback = callback
        if isRunning {
            // Rebind if animating on a different display so its own refresh rate drives vsync.
            if let displayID, boundDisplayID != displayID {
                stop()
                self.callback = callback
            } else {
                return
            }
        }
        lastTimestamp = 0

        if #available(macOS 14.0, *), let screen = DisplayLinkTicker.screen(for: displayID) {
            let p = Proxy(self)
            let dl = screen.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
            let maxFPS = Float(max(60, screen.maximumFramesPerSecond))
            let minFPS = maxFPS > 120 ? min(120, maxFPS) : min(80, maxFPS)
            dl.preferredFrameRateRange = CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
            dl.add(to: .main, forMode: .common)
            proxy = p
            linkObj = dl
            boundMaxFPS = Double(maxFPS)
            boundDisplayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        } else {
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.onFallbackTick() }
            }
            fallbackTimer = t
            boundMaxFPS = 120.0
            boundDisplayID = nil
            t.resume()
        }
    }

    /// Rebinds the `CADisplayLink` to a live screen if displays changed mid-animation.
    func rebindIfRunning() {
        guard isRunning, let cb = callback else { return }
        let target = boundDisplayID
        stop()
        start(for: target, cb)
    }

    func stop() {
        phaseWorkItem?.cancel()
        phaseWorkItem = nil
        if #available(macOS 14.0, *), let dl = linkObj as? CADisplayLink {
            dl.invalidate()
        }
        linkObj = nil
        proxy = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
        boundDisplayID = nil
        callback = nil
        lastTimestamp = 0
    }

    @available(macOS 14.0, *)
    private func onDisplayLink(_ dl: CADisplayLink) {
        let now = dl.timestamp
        let fallbackInterval = 1.0 / max(60.0, boundMaxFPS)
        let target = dl.targetTimestamp > now ? dl.targetTimestamp : now + fallbackInterval
        let interval = max(0.002, min(0.05, target - now))
        let rawDt = lastTimestamp > 0 ? (now - lastTimestamp) : interval
        let dt = min(0.05, max(0.001, rawDt))
        lastTimestamp = now

        // Shift callback ~1.3–2.3 ms past vblank (scaled to the live refresh interval) so AX sends
        // avoid the near-vblank miss zone (landprobe C: 5.0% → 0.0% missed refreshes).
        let phaseSec = Double(SkyLight.optimalSendPhaseNS(for: UInt64(interval * 1e9))) / 1e9
        let sinceVBL = CACurrentMediaTime() - now
        let wait = phaseSec - max(0, sinceVBL)
        phaseWorkItem?.cancel()
        if wait > 0.0003, wait < interval * 0.45 {
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.phaseWorkItem = nil
                    self.callback?(now, target, dt)
                }
            }
            phaseWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
        } else {
            phaseWorkItem = nil
            callback?(now, target, dt)
        }
    }

    private func onFallbackTick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, lastTimestamp > 0 ? now - lastTimestamp : 1.0 / 120.0))
        lastTimestamp = now
        callback?(now, now + dt, dt)
    }
}

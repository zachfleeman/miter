import AppKit
import QuartzCore

/// Hardware-vsync 120 Hz ProMotion animation clock (`CADisplayLink` via `NSScreen.displayLink` on
/// macOS 14+; clean 8 ms dispatch-timer fallback on earlier macOS or when no screen is attached).
///
/// Actively requests `preferredFrameRateRange = (80...120, preferred: 120)` while running so
/// ProMotion ramps immediately to 120 Hz during animations, then invalidates when idle so the
/// display drops cleanly back to low-power refresh rates.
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
    private var lastTimestamp: CFTimeInterval = 0
    private var callback: Callback?

    var isRunning: Bool { linkObj != nil || fallbackTimer != nil }

    func start(_ callback: @escaping Callback) {
        self.callback = callback
        guard !isRunning else { return }
        lastTimestamp = 0

        if #available(macOS 14.0, *),
           let screen = NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
               ?? NSScreen.main ?? NSScreen.screens.first {
            let p = Proxy(self)
            let dl = screen.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
            let maxFPS = Float(max(60, min(120, screen.maximumFramesPerSecond)))
            dl.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, maxFPS), maximum: maxFPS, preferred: maxFPS)
            dl.add(to: .main, forMode: .common)
            proxy = p
            linkObj = dl
        } else {
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.onFallbackTick() }
            }
            fallbackTimer = t
            t.resume()
        }
    }

    /// Rebinds the `CADisplayLink` to a live screen if displays changed mid-animation.
    func rebindIfRunning() {
        guard isRunning, let cb = callback else { return }
        stop()
        start(cb)
    }

    func stop() {
        if #available(macOS 14.0, *), let dl = linkObj as? CADisplayLink {
            dl.invalidate()
        }
        linkObj = nil
        proxy = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
        callback = nil
        lastTimestamp = 0
    }

    @available(macOS 14.0, *)
    private func onDisplayLink(_ dl: CADisplayLink) {
        let now = dl.timestamp
        let target = dl.targetTimestamp > now ? dl.targetTimestamp : now + 1.0 / 120.0
        let rawDt = lastTimestamp > 0 ? (now - lastTimestamp) : (target - now)
        let dt = min(0.05, max(0.001, rawDt))
        lastTimestamp = now
        callback?(now, target, dt)
    }

    private func onFallbackTick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, lastTimestamp > 0 ? now - lastTimestamp : 1.0 / 120.0))
        lastTimestamp = now
        callback?(now, now + dt, dt)
    }
}

import AppKit
import QuartzCore

/// Calls back once per display refresh (CADisplayLink, macOS 14+), with the
/// time the coming frame will be shown and the refresh period. Falls back to an
/// 8 ms timer on older systems. Runs only while something is animating.
final class DisplayTicker: NSObject {
    /// (target display time in ns of CLOCK_UPTIME_RAW, refresh period in ns)
    var onFrame: ((UInt64, UInt64) -> Void)?
    private var link: AnyObject?
    private var timer: DispatchSourceTimer?
    private(set) var running = false

    func start() {
        guard !running else { return }
        running = true
        if #available(macOS 14.0, *), let screen = NSScreen.main {
            let l = screen.displayLink(target: self, selector: #selector(step(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        } else {
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.onFrame?(nowNS() + 8_333_333, 8_333_333) }
            timer = t
            t.resume()
        }
    }

    func stop() {
        guard running else { return }
        running = false
        if #available(macOS 14.0, *) { (link as? CADisplayLink)?.invalidate() }
        link = nil
        timer?.cancel()
        timer = nil
    }

    @available(macOS 14.0, *)
    @objc private func step(_ l: CADisplayLink) {
        // CACurrentMediaTime and CLOCK_UPTIME_RAW share mach_absolute_time.
        let target = UInt64(max(0, l.targetTimestamp) * 1e9)
        let period = UInt64(max(0.004, l.targetTimestamp - l.timestamp) * 1e9)
        onFrame?(target, period)
    }
}

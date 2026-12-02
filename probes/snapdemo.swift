// snapdemo — compares two ways to animate a tiled resize, on windows this app owns.
//
//   A) "stepped" (what macwm does today): set the real window frame on every
//      animation tick. Each resize blocks while the app re-lays-out, so a slow
//      app shows only a few steps.
//   B) "snapshot" (Hyprland-style): capture each window as an image, animate
//      the images on the GPU (Core Animation, display rate), resize the real
//      windows once underneath, then fade the images out.
//
// Capturing your own windows needs no permission. In the real daemon, the
// windows belong to other apps, so capture needs Screen Recording permission.
//
//   snapdemo [rounds]     runs: stepped-fast, stepped-slow, snapshot-slow

import AppKit
import QuartzCore

func nowMS() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

/// Omarchy's window curve: easeOutQuint (0.23, 1, 0.32, 1).
func ease(_ x: Double) -> Double {
    let (x1, y1, x2, y2) = (0.23, 1.0, 0.32, 1.0)
    func c(_ t: Double, _ a: Double, _ b: Double) -> Double { let u = 1 - t; return 3*u*u*t*a + 3*u*t*t*b + t*t*t }
    var lo = 0.0, hi = 1.0, t = x
    for _ in 0..<40 { let v = c(t, x1, x2); if abs(v - x) < 1e-5 { break }; if v < x { lo = t } else { hi = t }; t = (lo + hi) / 2 }
    return c(t, y1, y2)
}

/// Content that is deliberately slow to resize, like a heavy app's relayout.
final class SlowView: NSView {
    var slowMS: Double = 0
    var resizes = 0
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            resizes += 1
            if slowMS > 0 { usleep(useconds_t(slowMS * 1000)) }
        }
    }
}

final class Demo: NSObject, NSApplicationDelegate {
    var a: NSWindow!, b: NSWindow!
    var labels: [NSTextField] = []
    var overlay: NSWindow!
    let duration = 0.303
    var rounds = 1
    let screen = NSScreen.main!.visibleFrame
    lazy var top = screen.maxY - 120
    let height: CGFloat = 820
    lazy var left: CGFloat = screen.minX + 300
    let total: CGFloat = 2400, gap: CGFloat = 8

    func applicationDidFinishLaunching(_ n: Notification) {
        a = makeWindow(title: "A", color: NSColor(calibratedRed: 0.16, green: 0.33, blue: 0.55, alpha: 1))
        b = makeWindow(title: "B", color: NSColor(calibratedRed: 0.55, green: 0.25, blue: 0.20, alpha: 1))
        layout(split: 0.5)
        overlay = NSWindow(contentRect: NSScreen.main!.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.ignoresMouseEvents = true
        overlay.level = .floating
        overlay.hasShadow = false
        overlay.contentView!.wantsLayer = true
        overlay.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.run(step: 0) }
    }

    func makeWindow(title: String, color: NSColor) -> NSWindow {
        // Not .resizable, so a tiling WM treats it as floating and leaves it alone.
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "snapdemo \(title)"
        let v = SlowView()
        v.wantsLayer = true
        v.layer?.backgroundColor = color.cgColor
        let label = NSTextField(labelWithString: "")
        label.font = .boldSystemFont(ofSize: 34)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        let body = NSTextField(wrappingLabelWithString: String(repeating:
            "The quick brown fox jumps over the lazy dog. Text reflows as the window changes width — watch these lines rewrap. ", count: 14))
        body.font = .systemFont(ofSize: 20)
        body.textColor = NSColor.white.withAlphaComponent(0.85)
        body.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label); v.addSubview(body)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: v.topAnchor, constant: 24),
            label.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 28),
            label.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -28),
            body.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 20),
            body.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 28),
            body.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -28),
        ])
        w.contentView = v
        labels.append(label)
        w.orderFrontRegardless()
        return w
    }

    func frames(split: CGFloat) -> (NSRect, NSRect) {
        let aw = ((total - gap) * split).rounded()
        return (NSRect(x: left, y: top - height, width: aw, height: height),
                NSRect(x: left + aw + gap, y: top - height, width: total - gap - aw, height: height))
    }

    func layout(split: CGFloat) {
        let (fa, fb) = frames(split: split)
        a.setFrame(fa, display: true)
        b.setFrame(fb, display: true)
    }

    func setSlow(_ ms: Double) {
        (a.contentView as! SlowView).slowMS = ms
        (b.contentView as! SlowView).slowMS = ms
    }

    func setLabel(_ s: String) { for l in labels { l.stringValue = s } }

    // MARK: Demo sequence

    // Per-window delay is half the per-step cost: both windows share this
    // app's main thread, whereas the daemon resizes different apps in parallel.
    let plan: [(name: String, mode: String, slow: Double)] = [
        ("1/3  Current approach — fast app (~10 ms per resize, like Ghostty)", "stepped", 5),
        ("2/3  Current approach — slow app (~90 ms per resize, like Music)", "stepped", 45),
        ("3/3  Screenshot approach — same slow app", "snapshot", 45),
    ]
    var preCaptured: [CGImage?] = []
    var captureMS = 0.0

    func run(step: Int) {
        let i = step / 4                 // 4 moves per mode: grow, back, grow, back
        guard i < plan.count else {
            if rounds > 1 { rounds -= 1; DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.run(step: 0) }; return }
            setLabel("Done — closing in 3 s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
            return
        }
        let p = plan[i]
        setLabel(p.name)
        setSlow(0)                       // relabel/redraw without the slow penalty
        a.display(); b.display()
        setSlow(p.slow)
        let (from, to): (CGFloat, CGFloat) = step % 2 == 0 ? (0.5, 0.72) : (0.72, 0.5)
        if p.mode == "snapshot" {
            let c0 = nowMS()
            preCaptured = [capture(a), capture(b)]
            captureMS = nowMS() - c0
        }
        let done = { DispatchQueue.main.asyncAfter(deadline: .now() + (step % 4 == 3 ? 1.6 : 0.7)) { self.run(step: step + 1) } }
        if p.mode == "stepped" { stepped(from: from, to: to, done: done) } else { snapshot(from: from, to: to, done: done) }
    }

    /// Today's approach: write the real frame on every tick. Ticks pile up behind
    /// slow resizes, so a slow app shows few, large steps.
    func stepped(from: CGFloat, to: CGFloat, done: @escaping () -> Void) {
        let start = nowMS()
        let r0 = (a.contentView as! SlowView).resizes
        func tick() {
            let p = min(1, (nowMS() - start) / (duration * 1000))
            layout(split: from + (to - from) * CGFloat(ease(p)))
            if p < 1 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.008, execute: tick) }
            else {
                let steps = (a.contentView as! SlowView).resizes - r0
                print(String(format: "stepped  slow=%3.0f ms: %2d visible steps in %.0f ms (target %.0f ms)",
                             (a.contentView as! SlowView).slowMS * 2, steps, nowMS() - start, duration * 1000)); fflush(stdout)
                done()
            }
        }
        tick()
    }

    /// Screenshot approach: GPU-animate captured images; resize real windows once
    /// underneath; fade the images out when the real windows are ready.
    func snapshot(from: CGFloat, to: CGFloat, done: @escaping () -> Void) {
        let t0 = nowMS()
        let (fa0, fb0) = frames(split: from)
        let (fa1, fb1) = frames(split: to)
        let host = overlay.contentView!.layer!
        let origin = overlay.frame.origin
        func local(_ r: NSRect) -> CGRect { r.offsetBy(dx: -origin.x, dy: -origin.y) }

        var layers: [CALayer] = []
        for (idx, (w, f0, f1)) in [(a!, fa0, fa1), (b!, fb0, fb1)].enumerated() {
            let image = preCaptured[idx]
            let l = CALayer()
            l.contents = image
            l.contentsGravity = .resize            // stretch, like Hyprland
            l.contentsScale = w.backingScaleFactor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            l.frame = local(f0)
            host.addSublayer(l)
            CATransaction.commit()
            layers.append(l)
            // Animate to the target on the render server (keeps going even if
            // the main thread is blocked by the slow real resize below).
            let fn = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            let target = local(f1)
            for (key, fromV, toV) in [("position", NSValue(point: NSPoint(x: l.frame.midX, y: l.frame.midY)),
                                       NSValue(point: NSPoint(x: target.midX, y: target.midY))),
                                      ("bounds", NSValue(rect: CGRect(origin: .zero, size: l.frame.size)),
                                       NSValue(rect: CGRect(origin: .zero, size: target.size)))] {
                let anim = CABasicAnimation(keyPath: key)
                anim.fromValue = fromV
                anim.toValue = toV
                anim.duration = duration
                anim.timingFunction = fn
                l.add(anim, forKey: key)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            l.frame = target
            CATransaction.commit()
        }
        CATransaction.flush()
        let captured = nowMS() - t0   // overlay set-up only; capture happened before the move

        // The real windows jump to their final frames once, hidden under the images.
        layout(split: to)
        let resized = nowMS() - t0

        // Fade the images out once the animation is over and the real windows have drawn.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, duration - (nowMS() - t0) / 1000) + 0.02) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.08)
            CATransaction.setCompletionBlock { layers.forEach { $0.removeFromSuperlayer() } }
            layers.forEach { $0.opacity = 0 }
            CATransaction.commit()
            print(String(format: "snapshot slow=%3.0f ms: motion starts %.1f ms after keypress, GPU at display rate; real windows resized once underneath (%.0f ms); demo capture took %.0f ms beforehand",
                         (self.a.contentView as! SlowView).slowMS * 2, captured, resized - captured, self.captureMS)); fflush(stdout)
            done()
        }
    }

    /// Render this window (frame + content) into an image. Own windows only;
    /// the daemon would use ScreenCaptureKit for other apps' windows.
    func capture(_ w: NSWindow) -> CGImage? {
        guard let frameView = w.contentView?.superview else { return nil }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        frameView.cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let demo = Demo()
demo.rounds = Int(CommandLine.arguments.dropFirst().first ?? "1") ?? 1
app.delegate = demo
app.run()

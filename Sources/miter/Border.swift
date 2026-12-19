import AppKit
import ConfigText

/// Stays where it's put: ordering a window makes AppKit keep it below the menu bar, 2 px off
/// for a window that touches it.
private final class RingWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// A window's border: a gradient ring drawn by our own window in the gap around it. The
/// ring's window sits directly above that window in the window order (`order(above:)`), so
/// whatever is in front of the window is in front of the ring. (Or, with `ordered` off, above
/// all normal windows, with the windows in front cut out of the ring.)
@MainActor
final class Border {
    private let window: NSWindow
    private let gradient = CAGradientLayer()
    private let mask = CAShapeLayer()
    private let width: Double
    /// Fixed corner radius from the config; nil: the window's own (`corner`).
    private let radius: Double?
    /// The focused window's corner radius.
    private var corner: CGFloat = 16

    private let ordered: Bool

    init(width: Double, radius: Double?, colors: [HexColor], angle: Double, ordered: Bool) {
        self.width = width
        self.radius = radius
        self.ordered = ordered
        window = RingWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        // Not ordered: above all normal windows.
        if !ordered { window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1) }
        window.collectionBehavior = [.ignoresCycle, .stationary, .fullScreenAuxiliary]
        let v = NSView()
        v.wantsLayer = true
        window.contentView = v
        // The default gradient.
        let cg = colors.map { NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: $0.a).cgColor }
        gradient.colors = cg.count == 1 ? [cg[0], cg[0]] : cg
        let (start, end) = Border.gradientPoints(angle: angle)
        gradient.startPoint = start
        gradient.endPoint = end
        mask.fillColor = NSColor.black.cgColor        // a filled ring, minus holes
        mask.strokeColor = nil
        gradient.mask = mask
        v.layer?.addSublayer(gradient)
    }

    /// Gradient endpoints in the unit square for `angle` degrees (0 = left to right, 90 = bottom to top).
    nonisolated static func gradientPoints(angle: Double) -> (CGPoint, CGPoint) {
        let r = angle * .pi / 180
        let dx = cos(r) / 2, dy = sin(r) / 2
        return (CGPoint(x: 0.5 - dx, y: 0.5 - dy), CGPoint(x: 0.5 + dx, y: 0.5 + dy))
    }

    /// The ring's width (it sits this far outside the window).
    var ringWidth: CGFloat { width }

    /// Our window's id.
    var windowID: CGWindowID { CGWindowID(window.windowNumber) }

    /// Puts the ring directly above `target` (at `level`, the target's). Repeating it is
    /// harmless. Only AppKit's call does this: raw SkyLight ordering is ignored for an
    /// AppKit window (see CLAUDE.md).
    func order(above target: CGWindowID, level: Int) {
        guard ordered, window.isVisible else { return }
        let t0 = DispatchTime.now().uptimeNanoseconds
        if window.level.rawValue != level { window.level = NSWindow.Level(rawValue: level) }
        window.order(.above, relativeTo: Int(target))
        Border.costs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        if Border.costs.count > 2000 { Border.costs.removeFirst(1000) }
    }
    private static var costs: [Double] = []
    /// For `dump`: what the last order calls cost (a WindowServer round trip on the main thread).
    static var orderSummary: String {
        guard !costs.isEmpty else { return "none" }
        let s = costs.sorted()
        return String(format: "%d, median %.2f ms, p90 %.2f, max %.1f", s.count, s[s.count / 2], s[s.count * 9 / 10], s[s.count - 1])
    }

    /// Remove the border window for good.
    func close() {
        window.orderOut(nil)
        window.close()
    }

    /// Outline `frame` (AX coordinates) now, minus `holes`; nil hides it.
    func show(around frame: CGRect?, holes: [CGRect] = [], corner: CGFloat? = nil) {
        guard let frame else { setAlpha(0, over: 0); hidden = true; return }
        if let corner { self.corner = corner }
        place(frame, holes: holes)
        setAlpha(1, over: 0)
        hidden = false
    }

    /// Recompute the holes at the current frame.
    func setHoles(_ holes: [CGRect]) {
        guard let frame = placed else { return }
        place(frame, holes: holes)
    }

    /// Fade out while the focused window animates.
    func fadeOut(over seconds: Double = 0.02) { setAlpha(0, over: seconds) }

    /// Move to `frame` while invisible, then fade in.
    func fadeIn(around frame: CGRect, holes: [CGRect] = [], corner: CGFloat? = nil, over seconds: Double = 0.18) {
        if let corner { self.corner = corner }
        setAlpha(0, over: 0)
        place(frame, holes: holes)
        setAlpha(1, over: seconds)
        hidden = false
    }

    /// The frame the ring is around (nil while hidden).
    var placedFrame: CGRect? { hidden ? nil : placed }

    /// Points along the straight parts of the ring's centre line, in the layer's coordinates.
    private func samplePoints(_ outer: CGRect) -> [CGPoint] {
        let mid = CGRect(origin: .zero, size: outer.size).insetBy(dx: width / 2, dy: width / 2)
        var pts: [CGPoint] = []
        for x in stride(from: mid.minX + ringRadius, to: mid.maxX - ringRadius, by: 3) { pts += [CGPoint(x: x, y: mid.minY), CGPoint(x: x, y: mid.maxY)] }
        for y in stride(from: mid.minY + ringRadius, to: mid.maxY - ringRadius, by: 3) { pts += [CGPoint(x: mid.minX, y: y), CGPoint(x: mid.maxX, y: y)] }
        return pts
    }

    /// Sample points where the ring is drawn, in AX coordinates.
    var drawnSamples: [CGPoint] {
        guard !hidden, let frame = placed, let path = mask.path else { return [] }
        let outer = frame.insetBy(dx: -width, dy: -width)
        return samplePoints(outer).filter { path.contains($0) }.map { CGPoint(x: outer.minX + $0.x, y: outer.maxY - $0.y) }
    }

    /// For `miter ctl dump`: the holes, and a check that the ring is drawn outside them and cut inside.
    var debugSummary: String {
        if hidden { return "border: hidden" }
        guard let frame = placed, let path = mask.path else { return "border: not placed" }
        let outer = frame.insetBy(dx: -width, dy: -width)
        var drawnInHole = 0, cutOutside = 0, samples = 0
        let pts = samplePoints(outer)
        let locals = placedHoles.map { CGRect(x: $0.minX - outer.minX, y: outer.maxY - $0.maxY, width: $0.width, height: $0.height) }
        for p in pts {
            samples += 1
            let inHole = locals.contains { $0.insetBy(dx: corner, dy: corner).contains(p) }
            let nearHole = locals.contains { $0.insetBy(dx: -1, dy: -1).contains(p) }
            let drawn = path.contains(p)
            if inHole && drawn { drawnInHole += 1 }
            if !nearHole && !drawn { cutOutside += 1 }
        }
        let holes = placedHoles.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }
        return "border: around \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) holes [\(holes.joined(separator: "; "))] ring samples \(samples): drawn inside holes \(drawnInHole), cut outside holes \(cutOutside), corner \(Int(ringRadius - width / 2))"
    }

    private var ringRadius: CGFloat { CGFloat(radius ?? corner) + width / 2 }
    private var placed: CGRect?
    private var hidden = false
    private var placedHoles: [CGRect] = []
    private func place(_ frame: CGRect, holes: [CGRect]) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let outer = frame.insetBy(dx: -width, dy: -width)
        let appKit = NSRect(x: outer.minX, y: primaryHeight - outer.maxY, width: outer.width, height: outer.height)
        let relevant = holes.filter { $0.intersects(outer) }
        // Moved by the follower since: AppKit's frame says otherwise, set it whatever it says.
        let stale = BorderFollower.shared.takeStale()
        guard stale || window.frame != appKit || relevant != placedHoles else { return }
        placed = frame; placedHoles = relevant
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if stale || window.frame != appKit { window.setFrame(appKit, display: false) }
        let bounds = CGRect(origin: .zero, size: appKit.size)
        gradient.frame = bounds
        // The ring's centre line is half a width outside the window: its radius is the window's plus that.
        let r = ringRadius
        let ring = CGPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2),
                          cornerWidth: r, cornerHeight: r, transform: nil)
            .copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        if relevant.isEmpty {
            mask.path = ring
        } else {
            // AX frames (top-left origin) → this layer (bottom-left origin).
            let cut = CGMutablePath()
            for h in relevant {
                let local = CGRect(x: h.minX - outer.minX, y: outer.maxY - h.maxY, width: h.width, height: h.height)
                cut.addRoundedRect(in: local, cornerWidth: corner, cornerHeight: corner)   // windows in front: same corners
            }
            mask.path = ring.subtracting(cut)
        }
        CATransaction.commit()
    }

    /// All alpha changes go through the animator. Hidden by alpha, never ordered out.
    private func setAlpha(_ alpha: CGFloat, over seconds: Double) {
        if !window.isVisible { window.alphaValue = 0; window.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = seconds
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = alpha
        }
    }
}

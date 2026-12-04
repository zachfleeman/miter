import AppKit
import ConfigText

/// Omarchy's active-window border: a gradient outline drawn by a window of our
/// own just outside the focused window, in the gap, so it covers no tile.
/// Floating windows in front of the focused window cover it, as in Hyprland:
/// they're cut out of the outline (our window sits above all normal windows,
/// so it can't simply be ordered behind them).
@MainActor
final class Border {
    private let window: NSWindow
    private let gradient = CAGradientLayer()
    private let mask = CAShapeLayer()
    private let width: Double
    private let radius: Double

    init(width: Double, radius: Double, colors: [HexColor], angle: Double) {
        self.width = width
        self.radius = radius
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        // One layer above normal windows: always on top of tiles without an
        // ordering call per focus change (ordering a background app's window
        // above the active app's doesn't take effect, and AppKit's blocks ~7 ms).
        // Floating panels and menus sit higher and still cover it.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1)
        window.collectionBehavior = [.ignoresCycle, .stationary, .fullScreenAuxiliary]
        let v = NSView()
        v.wantsLayer = true
        window.contentView = v
        // Omarchy's default: rgba(33ccffee) → rgba(00ff99ee) at 45°.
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

    /// Unit-square gradient ends for `angle` degrees (0 = left to right, 90 =
    /// bottom to top), through the centre.
    nonisolated static func gradientPoints(angle: Double) -> (CGPoint, CGPoint) {
        let r = angle * .pi / 180
        let dx = cos(r) / 2, dy = sin(r) / 2
        return (CGPoint(x: 0.5 - dx, y: 0.5 - dy), CGPoint(x: 0.5 + dx, y: 0.5 + dy))
    }

    /// Take the border window away for good (the border settings changed).
    func close() {
        window.orderOut(nil)
        window.close()
    }

    /// Outline `frame` (AX coordinates) at once, minus `holes` (AX frames of
    /// windows in front of it); nil hides at once.
    func show(around frame: CGRect?, holes: [CGRect] = []) {
        guard let frame else { setAlpha(0, over: 0); hidden = true; return }
        place(frame, holes: holes)
        setAlpha(1, over: 0)
        hidden = false
    }

    /// New holes for the outline where it is (a floating window moved).
    func setHoles(_ holes: [CGRect]) {
        guard let frame = placed else { return }
        place(frame, holes: holes)
    }

    /// Fade out (while the focused window animates: a border drawn by another
    /// process can't keep pace with it, so it steps aside instead).
    func fadeOut(over seconds: Double = 0.02) { setAlpha(0, over: seconds) }

    /// Move to `frame` while invisible, then fade in.
    func fadeIn(around frame: CGRect, holes: [CGRect] = [], over seconds: Double = 0.18) {
        setAlpha(0, over: 0)
        place(frame, holes: holes)
        setAlpha(1, over: seconds)
        hidden = false
    }

    /// For `miter ctl dump`: the holes, and a self-check of the cut outline:
    /// points sampled along the ring every 3 px must be drawn outside the
    /// holes and cut inside them (well inside, past their rounded corners).
    var debugSummary: String {
        if hidden { return "border: hidden" }
        guard let frame = placed, let path = mask.path else { return "border: not placed" }
        let outer = frame.insetBy(dx: -width, dy: -width)
        let b = CGRect(origin: .zero, size: outer.size)
        var drawnInHole = 0, cutOutside = 0, samples = 0
        let mid = b.insetBy(dx: width / 2, dy: width / 2)
        var pts: [CGPoint] = []
        for x in stride(from: mid.minX + radius, to: mid.maxX - radius, by: 3) { pts += [CGPoint(x: x, y: mid.minY), CGPoint(x: x, y: mid.maxY)] }
        for y in stride(from: mid.minY + radius, to: mid.maxY - radius, by: 3) { pts += [CGPoint(x: mid.minX, y: y), CGPoint(x: mid.maxX, y: y)] }
        let locals = placedHoles.map { CGRect(x: $0.minX - outer.minX, y: outer.maxY - $0.maxY, width: $0.width, height: $0.height) }
        for p in pts {
            samples += 1
            let inHole = locals.contains { $0.insetBy(dx: Border.windowCorner, dy: Border.windowCorner).contains(p) }
            let nearHole = locals.contains { $0.insetBy(dx: -1, dy: -1).contains(p) }
            let drawn = path.contains(p)
            if inHole && drawn { drawnInHole += 1 }
            if !nearHole && !drawn { cutOutside += 1 }
        }
        let holes = placedHoles.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }
        return "border: around \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)) holes [\(holes.joined(separator: "; "))] ring samples \(samples): drawn inside holes \(drawnInHole), cut outside holes \(cutOutside)"
    }

    private var placed: CGRect?
    private var hidden = false
    private var placedHoles: [CGRect] = []
    /// macOS windows' corner radius (Tahoe), for the cut-outs.
    private static let windowCorner: CGFloat = 12

    private func place(_ frame: CGRect, holes: [CGRect]) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let outer = frame.insetBy(dx: -width, dy: -width)
        let appKit = NSRect(x: outer.minX, y: primaryHeight - outer.maxY, width: outer.width, height: outer.height)
        let relevant = holes.filter { $0.intersects(outer) }
        guard window.frame != appKit || relevant != placedHoles else { return }
        placed = frame; placedHoles = relevant
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if window.frame != appKit { window.setFrame(appKit, display: false) }
        let bounds = CGRect(origin: .zero, size: appKit.size)
        gradient.frame = bounds
        let ring = CGPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2),
                          cornerWidth: radius, cornerHeight: radius, transform: nil)
            .copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
        if relevant.isEmpty {
            mask.path = ring
        } else {
            // AX frames (top-left origin) → this layer (bottom-left origin).
            let cut = CGMutablePath()
            for h in relevant {
                let local = CGRect(x: h.minX - outer.minX, y: outer.maxY - h.maxY, width: h.width, height: h.height)
                cut.addRoundedRect(in: local, cornerWidth: Border.windowCorner, cornerHeight: Border.windowCorner)
            }
            mask.path = ring.subtracting(cut)
        }
        CATransaction.commit()
    }

    /// Every alpha change goes through the animator, so an instant one also
    /// replaces a fade still running. Hidden by alpha, never ordered out, so
    /// showing never waits on the WindowServer.
    private func setAlpha(_ alpha: CGFloat, over seconds: Double) {
        if !window.isVisible { window.alphaValue = 0; window.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = seconds
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = alpha
        }
    }
}

import AppKit

/// Omarchy's active-window border: a gradient outline drawn by a window of our
/// own just outside the focused window, in the gap, so it covers no tile.
@MainActor
final class Border {
    private let window: NSWindow
    private let gradient = CAGradientLayer()
    private let mask = CAShapeLayer()
    private let width: Double
    private let radius: Double

    init(width: Double, radius: Double) {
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
        // Omarchy: rgba(33ccffee) → rgba(00ff99ee) at 45°.
        gradient.colors = [NSColor(srgbRed: 0x33 / 255.0, green: 0xcc / 255.0, blue: 1, alpha: 0.93).cgColor,
                           NSColor(srgbRed: 0, green: 1, blue: 0x99 / 255.0, alpha: 0.93).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
        mask.fillColor = nil
        mask.strokeColor = NSColor.black.cgColor
        mask.lineWidth = width
        gradient.mask = mask
        v.layer?.addSublayer(gradient)
    }

    /// Outline `frame` (AX coordinates) at once; nil hides at once.
    func show(around frame: CGRect?) {
        guard let frame else { setAlpha(0, over: 0); return }
        place(frame)
        setAlpha(1, over: 0)
    }

    /// Fade out (while the focused window animates: a border drawn by another
    /// process can't keep pace with it, so it steps aside instead).
    func fadeOut(over seconds: Double = 0.02) { setAlpha(0, over: seconds) }

    /// Move to `frame` while invisible, then fade in.
    func fadeIn(around frame: CGRect, over seconds: Double = 0.18) {
        setAlpha(0, over: 0)
        place(frame)
        setAlpha(1, over: seconds)
    }

    private func place(_ frame: CGRect) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let outer = frame.insetBy(dx: -width, dy: -width)
        let appKit = NSRect(x: outer.minX, y: primaryHeight - outer.maxY, width: outer.width, height: outer.height)
        guard window.frame != appKit else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.setFrame(appKit, display: false)
        let bounds = CGRect(origin: .zero, size: appKit.size)
        gradient.frame = bounds
        mask.path = CGPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2),
                           cornerWidth: radius, cornerHeight: radius, transform: nil)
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

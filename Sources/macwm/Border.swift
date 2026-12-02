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

    /// Outline `frame` (AX coordinates); nil hides. Hidden by alpha, not
    /// ordered out, so showing never waits on the WindowServer.
    func show(around frame: CGRect?) {
        guard let frame else { window.alphaValue = 0; return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let outer = frame.insetBy(dx: -width, dy: -width)
        let appKit = NSRect(x: outer.minX, y: primaryHeight - outer.maxY, width: outer.width, height: outer.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if window.frame != appKit {
            window.setFrame(appKit, display: false)
            let bounds = CGRect(origin: .zero, size: appKit.size)
            gradient.frame = bounds
            mask.path = CGPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2),
                               cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        CATransaction.commit()
        if !window.isVisible { window.orderFrontRegardless() }
        window.alphaValue = 1
    }
}

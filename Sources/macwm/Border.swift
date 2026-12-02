import AppKit

/// Omarchy's active-window border: a gradient outline drawn by a window of our
/// own just outside the focused window and ordered directly above it, so
/// windows stacked over the focused one still cover it.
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

    /// Outline `frame` (AX coordinates) and sit just above window `wid`; nil hides.
    func show(around frame: CGRect?, above wid: CGWindowID) {
        guard let frame else { window.orderOut(nil); return }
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
        window.order(.above, relativeTo: Int(wid))
    }
}

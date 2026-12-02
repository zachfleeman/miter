import AppKit
import LayoutCore

/// Covers the sliver macOS leaves visible of a parked window (most apps: a
/// 1 px column, 32 px tall, at the display's bottom corner) with a thin window
/// of our own showing the desktop wallpaper behind it. The wallpaper comes from
/// the wallpaper image file, laid out the way macOS draws it — no screen capture.
/// The strip sits inside the outer gap, so it never covers a tiled window.
final class ParkingCovers {
    static let stripWidth: Double = 2
    static let stripHeight: Double = 34

    private var covers: [CGDirectDisplayID: NSWindow] = [:]
    private var wallpapers: [CGDirectDisplayID: URL] = [:]
    private var images: [URL: CGImage] = [:]          // decoded off the main thread

    /// Build a cover per display ahead of time (invisible), decoding the
    /// wallpaper in the background, so a workspace switch never pays for it.
    func prepare(displays: [Display], leftCorner: @escaping (Display) -> Bool) {
        for d in displays where covers[d.id] == nil {
            let w = makeWindow()
            w.alphaValue = 0
            covers[d.id] = w
            place(w, d, left: leftCorner(d))
            w.orderFrontRegardless()
        }
        let urls = Set(NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0) })
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var decoded: [URL: CGImage] = [:]
            for url in urls {
                decoded[url] = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.images.merge(decoded) { a, _ in a }
                for d in displays { if let w = self.covers[d.id] { self.paint(w, display: d) } }
            }
        }
    }

    /// Show a cover on each display in `parked`, hide the rest.
    /// `corner(d)` says which bottom corner that display parks into.
    /// Fade covers in on displays in `parked`, out elsewhere. Windows stay put
    /// (ordering a window in/out costs a WindowServer round trip; alpha doesn't).
    func update(displays: [Display], parked: Set<CGDirectDisplayID>, leftCorner: @escaping (Display) -> Bool) {
        prepare(displays: displays, leftCorner: leftCorner)   // no-op unless a display is new
        for d in displays {
            guard let w = covers[d.id] else { continue }
            place(w, d, left: leftCorner(d))
            w.alphaValue = parked.contains(d.id) ? 1 : 0
        }
        for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
            w.orderOut(nil)
            covers[id] = nil
        }
    }

    func hideAll() { covers.values.forEach { $0.alphaValue = 0 } }

    private func place(_ w: NSWindow, _ d: Display, left: Bool) {
        let rect = Rect(x: left ? d.frame.x : d.frame.maxX - Self.stripWidth,
                        y: d.frame.maxY - Self.stripHeight,
                        width: Self.stripWidth, height: Self.stripHeight)
        let frame = appKitRect(rect)
        if w.frame != frame {
            w.setFrame(frame, display: false)
            paint(w, display: d)
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .floating                  // above parked (normal-level) windows
        w.isOpaque = true
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView()
        v.wantsLayer = true
        v.layer?.masksToBounds = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        w.contentView = v
        return w
    }

    /// Lay the wallpaper out over the whole display, offset so the strip shows
    /// exactly the part of it that's behind the strip.
    private func paint(_ w: NSWindow, display d: Display) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.id
        }), let host = w.contentView?.layer else { return }
        let ws = NSWorkspace.shared
        guard let url = ws.desktopImageURL(for: screen) else { return }
        let opts = ws.desktopImageOptions(for: screen) ?? [:]
        guard let image = images[url] else { return }       // still decoding; painted when ready
        let wall: CALayer
        if let existing = host.sublayers?.first, wallpapers[d.id] == url {
            wall = existing
        } else {
            host.sublayers?.forEach { $0.removeFromSuperlayer() }
            wall = CALayer()
            wall.contents = image
            host.addSublayer(wall)
            wallpapers[d.id] = url
        }
        if let fill = opts[.fillColor] as? NSColor { host.backgroundColor = fill.cgColor }
        let scaling = (opts[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) }
        let allowClipping = (opts[.allowClipping] as? NSNumber)?.boolValue ?? true
        switch (scaling, allowClipping) {
        case (.scaleAxesIndependently?, _): wall.contentsGravity = .resize
        case (.scaleNone?, _): wall.contentsGravity = .center
        case (_, false): wall.contentsGravity = .resizeAspect
        default: wall.contentsGravity = .resizeAspectFill     // macOS default: fill screen
        }
        wall.contentsScale = screen.backingScaleFactor
        // Wallpaper layer = the whole screen, positioned relative to the strip.
        let sf = screen.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wall.frame = CGRect(x: sf.minX - w.frame.minX, y: sf.minY - w.frame.minY, width: sf.width, height: sf.height)
        CATransaction.commit()
    }

    /// AX (top-left origin) → AppKit (bottom-left origin) screen rect.
    private func appKitRect(_ r: Rect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.x, y: primaryHeight - r.y - r.height, width: r.width, height: r.height)
    }
}

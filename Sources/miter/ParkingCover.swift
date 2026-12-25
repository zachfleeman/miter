import AppKit
import ImageIO
import LayoutCore

/// Paints the desktop wallpaper over the sliver a parked window leaves on screen.
/// Rendered from the wallpaper file, no screen capture.
@MainActor
final class ParkingCovers {
    nonisolated static let stripWidth: Double = 2
    nonisolated static let stripHeight: Double = 34

    private var covers: [CGDirectDisplayID: NSWindow] = [:]
    private var painted: [CGDirectDisplayID: String] = [:]   // url + corner per display
    private var paintPending: Set<CGDirectDisplayID> = []
    /// What the last update saw; an unchanged one is skipped (workspace switches mostly).
    private var lastLayout: String?
    private var lastParked: Set<CGDirectDisplayID> = []

    /// Build each display's cover ahead of time and render its strip in the background.
    func prepare(displays: [Display], leftCorner: @escaping (Display) -> Bool) {
        for d in displays {
            let left = leftCorner(d)
            if covers[d.id] == nil {
                let w = makeWindow()
                w.alphaValue = 0
                covers[d.id] = w
                w.orderFrontRegardless()
            }
            if let w = covers[d.id] { place(w, d, left: left) }
        }
    }

    /// Fade covers in on displays in `parked`, out elsewhere (alpha only, no ordering).
    /// Lazily skips wallpaper lookups completely when nothing is parked (zero startup/idle XPC).
    func update(displays: [Display], parked: Set<CGDirectDisplayID>, leftCorner: @escaping (Display) -> Bool) {
        if parked.isEmpty {
            if !lastParked.isEmpty {
                for id in lastParked { covers[id]?.alphaValue = 0 }
                lastParked = []
            }
            for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
                w.orderOut(nil)
                covers[id] = nil
                painted[id] = nil
            }
            return
        }
        let layout = displays.map { "\($0.id) \($0.frame)" }.joined(separator: ";")
        let missingCover = parked.contains { covers[$0] == nil }
        if layout != lastLayout || missingCover {
            prepare(displays: displays, leftCorner: leftCorner)
            lastLayout = layout
            lastParked = []
            for d in displays { covers[d.id]?.alphaValue = parked.contains(d.id) ? 1 : 0 }
        } else {
            for d in displays where parked.contains(d.id) != lastParked.contains(d.id) {
                covers[d.id]?.alphaValue = parked.contains(d.id) ? 1 : 0
            }
        }
        lastParked = parked
        for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
            w.orderOut(nil)
            covers[id] = nil
            painted[id] = nil
        }
    }

    func hideAll() { covers.values.forEach { $0.alphaValue = 0 } }

    private func stripRect(_ d: Display, left: Bool) -> Rect {
        Rect(x: left ? d.frame.x : d.frame.maxX - Self.stripWidth, y: d.frame.maxY - Self.stripHeight,
             width: Self.stripWidth, height: Self.stripHeight)
    }

    private func place(_ w: NSWindow, _ d: Display, left: Bool) {
        let frame = appKitRect(stripRect(d, left: left))
        if w.frame != frame { w.setFrame(frame, display: false) }
        // Defer WallpaperAgent XPC (`desktopImageURL` / `desktopImageOptions`, 15-24 ms cold)
        // off the hot path so unhiding or switching workspaces never stalls the main thread.
        guard paintPending.insert(d.id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.paintPending.remove(d.id)
            self.paintWallpaper(d, left: left)
        }
    }

    private struct SendableScreen: @unchecked Sendable { let value: NSScreen }

    private func paintWallpaper(_ d: Display, left: Bool) {
        guard covers[d.id] != nil,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.id
              }) else { return }
        let scale = screen.backingScaleFactor
        let strip = stripRect(d, left: left)
        let display = d.frame
        let id = d.id
        let previousKey = painted[id]
        let box = SendableScreen(value: screen)
        // Run WallpaperAgent XPC (`desktopImageURL` / `desktopImageOptions`) and thumbnail decoding
        // completely off `@MainActor` so a cold WallpaperAgent wake never stalls input or switches.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let url = NSWorkspace.shared.desktopImageURL(for: box.value) else { return }
            let opts = NSWorkspace.shared.desktopImageOptions(for: box.value) ?? [:]
            let layout = WallpaperLayout(
                scaling: (opts[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) },
                clip: (opts[.allowClipping] as? NSNumber)?.boolValue ?? true,
                fill: (opts[.fillColor] as? NSColor)?.cgColor ?? NSColor.black.cgColor)
            let key = "\(url.path)|\(left)|\(Int(display.width))x\(Int(display.height))@\(scale)|\(layout.scaling?.rawValue ?? 0)|\(layout.clip)"
            guard previousKey != key else { return }
            let image = ParkingCovers.renderStrip(url: url, layout: layout, display: display, strip: strip, scale: scale)
            DispatchQueue.main.async {
                guard let self, let cover = self.covers[id] else { return }
                self.painted[id] = key
                cover.contentView?.layer?.contents = image
            }
        }
    }

    /// Render the wallpaper strip as macOS lays it out on `display`.
    struct WallpaperLayout: @unchecked Sendable {   // CGColor is immutable
        let scaling: NSImageScaling?
        let clip: Bool
        let fill: CGColor
    }

    nonisolated private static func renderStrip(url: URL, layout: WallpaperLayout,
                                                display: Rect, strip: Rect, scale: CGFloat) -> CGImage? {
        let dw = display.width * scale, dh = display.height * scale
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: Int(max(dw, dh)),
              ] as CFDictionary) else { return nil }
        let iw = Double(image.width), ih = Double(image.height)
        var sx = 1.0, sy = 1.0
        switch (layout.scaling, layout.clip) {
        case (.scaleAxesIndependently?, _): sx = dw / iw; sy = dh / ih
        case (.scaleNone?, _): break
        case (_, false): sx = min(dw / iw, dh / ih); sy = sx
        default: sx = max(dw / iw, dh / ih); sy = sx                 // macOS default: fill
        }
        // Image rect in display pixels, bottom-left origin, centred.
        let imgRect = CGRect(x: (dw - iw * sx) / 2, y: (dh - ih * sy) / 2, width: iw * sx, height: ih * sy)
        let pw = Int((strip.width * scale).rounded()), ph = Int((strip.height * scale).rounded())
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.setFillColor(layout.fill)
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        // Strip origin in display pixels, bottom-left origin.
        let ox = (strip.x - display.x) * scale
        let oy = (display.maxY - strip.maxY) * scale
        ctx.draw(image, in: imgRect.offsetBy(dx: -ox, dy: -oy))
        return ctx.makeImage()
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .floating                  // above parked (normal-level) windows
        w.isOpaque = true
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        if #available(macOS 27.3, *) { w.disablesDirectTouchSystemGestures = true }
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        v.layer?.contentsGravity = .resize
        w.contentView = v
        return w
    }

    /// AX (top-left origin) → AppKit (bottom-left origin) screen rect.
    private func appKitRect(_ r: Rect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.x, y: primaryHeight - r.y - r.height, width: r.width, height: r.height)
    }
}

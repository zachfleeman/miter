import AppKit
import ImageIO
import LayoutCore

/// Paints the desktop wallpaper over the sliver a parked window leaves on screen.
/// Rendered from the wallpaper file, no screen capture.
@MainActor
final class ParkingCovers {
    nonisolated static let stripWidth: Double = 2
    /// Default height covers standard macOS titlebars (32 px), Chromium/Electron (40 px), and Finder (52 px)
    /// without bouncing cover height across workspace switches.
    nonisolated static let stripHeight: Double = 56
    nonisolated static let maxStripHeight: Double = 120

    private var covers: [CGDirectDisplayID: NSWindow] = [:]
    private var painted: [CGDirectDisplayID: String] = [:]   // url + corner + size per display
    private var paintGen: [CGDirectDisplayID: UInt64] = [:]
    private var heights: [CGDirectDisplayID: Double] = [:]
    /// What the last update saw; an unchanged one is skipped (workspace switches mostly).
    private var lastLayout: String?
    private var lastParked: [CGDirectDisplayID: Double] = [:]

    /// Build each display's cover ahead of time and render its strip in the background.
    func prepare(displays: [Display], heights: [CGDirectDisplayID: Double] = [:], leftCorner: @escaping (Display) -> Bool) {
        for d in displays {
            let left = leftCorner(d)
            let h = min(Self.maxStripHeight, max(Self.stripHeight, heights[d.id] ?? self.heights[d.id] ?? Self.stripHeight))
            self.heights[d.id] = h
            if covers[d.id] == nil {
                let w = makeWindow()
                w.alphaValue = 0
                covers[d.id] = w
                w.orderFrontRegardless()
            }
            if let w = covers[d.id] { place(w, d, left: left, height: h) }
        }
    }

    /// Fade covers in on displays in `parked` (with per-display required heights), out elsewhere.
    /// `hideRemoved = false` turns newly needed covers ON immediately before an unhide without
    /// hiding outgoing covers prematurely (those clear in `afterSwitch` once app-hide finishes).
    /// Lazily skips wallpaper lookups completely when nothing is parked (zero startup/idle XPC).
    func update(displays: [Display], parked: [CGDirectDisplayID: Double],
                hideRemoved: Bool = true, leftCorner: @escaping (Display) -> Bool) {
        let normalized: [CGDirectDisplayID: Double] = parked.mapValues {
            min(Self.maxStripHeight, max(Self.stripHeight, ceil($0)))
        }
        if normalized.isEmpty {
            if hideRemoved && !lastParked.isEmpty {
                for id in lastParked.keys { covers[id]?.alphaValue = 0 }
                lastParked = [:]
            }
            for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
                w.orderOut(nil)
                covers[id] = nil
                painted[id] = nil
                paintGen[id] = nil
                heights[id] = nil
            }
            return
        }
        let layout = displays.map { "\($0.id) \($0.frame)" }.joined(separator: ";")
        let layoutChanged = layout != lastLayout
        if layoutChanged { heights.removeAll() }
        let missingCover = normalized.keys.contains { covers[$0] == nil }
        // Only grow cover height monotonically within a display layout so switching between
        // taller/shorter titlebar clamps never triggers `NSWindow.setFrame` + wallpaper repaint stalls.
        var effective = normalized
        var heightGrew = false
        for (id, h) in normalized {
            let cur = heights[id] ?? Self.stripHeight
            if h > cur + 0.5 {
                heightGrew = true
            } else {
                effective[id] = cur
            }
        }
        if layoutChanged || missingCover || heightGrew {
            prepare(displays: displays, heights: effective, leftCorner: leftCorner)
            lastLayout = layout
            for d in displays {
                if normalized[d.id] != nil {
                    if let w = covers[d.id] {
                        if !w.isVisible { w.orderFrontRegardless() }
                        w.alphaValue = 1
                    }
                } else if hideRemoved {
                    covers[d.id]?.alphaValue = 0
                }
            }
        } else {
            for d in displays {
                let want = normalized[d.id] != nil
                let had = lastParked[d.id] != nil
                if want {
                    if let w = covers[d.id] {
                        if !w.isVisible { w.orderFrontRegardless() }
                        if !had || w.alphaValue < 0.99 { w.alphaValue = 1 }
                    }
                } else if had && hideRemoved {
                    covers[d.id]?.alphaValue = 0
                }
            }
        }
        if hideRemoved {
            lastParked = normalized
        } else {
            for (id, h) in normalized { lastParked[id] = h }
        }
        for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
            w.orderOut(nil)
            covers[id] = nil
            painted[id] = nil
            paintGen[id] = nil
            heights[id] = nil
        }
    }

    func hideAll() {
        covers.values.forEach { $0.alphaValue = 0 }
        lastParked = [:]
    }

    private func stripRect(_ d: Display, left: Bool, height: Double) -> Rect {
        Rect(x: left ? d.frame.x : d.frame.maxX - Self.stripWidth, y: d.frame.maxY - height,
             width: Self.stripWidth, height: height)
    }

    private func place(_ w: NSWindow, _ d: Display, left: Bool, height: Double) {
        let frame = appKitRect(stripRect(d, left: left, height: height))
        if w.frame != frame { w.setFrame(frame, display: false) }
        // Paint immediately off `@MainActor` (zero main-thread stall, zero 120 ms solid-black bar flash).
        paintWallpaper(d, left: left, height: height)
    }

    private struct SendableScreen: @unchecked Sendable { let value: NSScreen }

    private func paintWallpaper(_ d: Display, left: Bool, height: Double) {
        guard covers[d.id] != nil,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.id
              }) else { return }
        let scale = screen.backingScaleFactor
        let strip = stripRect(d, left: left, height: height)
        let display = d.frame
        let id = d.id
        let previousKey = painted[id]
        paintGen[id] = (paintGen[id] ?? 0) &+ 1
        let gen = paintGen[id]!
        let box = SendableScreen(value: screen)
        // Run WallpaperAgent XPC (`desktopImageURL` / `desktopImageOptions`) and thumbnail decoding
        // completely off `@MainActor` so a cold WallpaperAgent wake never stalls input or switches.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if ParkingCovers.usesDynamicWallpaperProvider() {
                let key = "dynamic|\(left)|\(Int(display.width))x\(Int(display.height))x\(Int(height))@\(scale)"
                guard previousKey != key else { return }
                DispatchQueue.main.async {
                    guard let self, self.paintGen[id] == gen, let cover = self.covers[id] else { return }
                    self.painted[id] = key
                    cover.contentView?.layer?.contents = nil
                    cover.contentView?.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1).cgColor
                }
                return
            }
            guard let url = NSWorkspace.shared.desktopImageURL(for: box.value) else { return }
            let opts = NSWorkspace.shared.desktopImageOptions(for: box.value) ?? [:]
            let fillColor = (opts[.fillColor] as? NSColor)?.usingColorSpace(.sRGB)?.cgColor
                ?? CGColor(gray: 0, alpha: 1)
            let layout = WallpaperLayout(
                scaling: (opts[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) },
                clip: (opts[.allowClipping] as? NSNumber)?.boolValue ?? true,
                fill: fillColor)
            let key = "\(url.path)|\(left)|\(Int(display.width))x\(Int(display.height))x\(Int(height))@\(scale)|\(layout.scaling?.rawValue ?? 0)|\(layout.clip)"
            guard previousKey != key else { return }
            let image = ParkingCovers.renderStrip(url: url, layout: layout, display: display, strip: strip, scale: scale)
            DispatchQueue.main.async {
                guard let self, self.paintGen[id] == gen, let cover = self.covers[id] else { return }
                self.painted[id] = key
                cover.contentView?.layer?.contents = image
            }
        }
    }

    /// Inspects macOS's `com.apple.wallpaper/Store/Index.plist` off-main to detect aerial/video/dynamic
    /// wallpaper providers where `NSWorkspace.desktopImageURL` returns a stale static image.
    nonisolated static func usesDynamicWallpaperProvider() -> Bool {
        let path = NSString(string: "~/Library/Application Support/com.apple.wallpaper/Store/Index.plist").expandingTildeInPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let allSpaces = root["AllSpacesAndDisplays"] as? [String: Any],
              let desktop = allSpaces["Desktop"] as? [String: Any],
              let content = desktop["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]],
              let provider = choices.first?["Provider"] as? String else { return false }
        return provider.contains("aerials") || provider.contains("video") || provider.contains("macintosh")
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
        w.canHide = false                    // keep covers ordered in when `NSApp.hide(nil)` closes Settings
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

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
    private var paintedGeom: [CGDirectDisplayID: String] = [:]  // geometry of last completed paint
    private var wantGeom: [CGDirectDisplayID: String] = [:]      // geometry currently placed on cover
    private var paintGen: [CGDirectDisplayID: UInt64] = [:]
    private var paintingGeom: [CGDirectDisplayID: String] = [:]  // geometry currently painting off-main
    private var cachedScale: [CGDirectDisplayID: CGFloat] = [:]  // last known backingScaleFactor per display

    nonisolated private static let imageCacheLock = NSLock()
    nonisolated(unsafe) private static var imageCache: [String: CGImage] = [:]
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
            }
            if let w = covers[d.id] { place(w, d, left: left, height: h) }
        }
    }

    private func show(_ id: CGDirectDisplayID, want: Bool) {
        guard let w = covers[id] else { return }
        if !want {
            w.alphaValue = 0
            if w.isVisible { w.orderOut(nil) }
            return
        }
        if !w.isVisible { w.orderFrontRegardless() }
        // Never show an unpainted black or stale-size strip: `paintWallpaper` raises alpha to 1 in
        // the exact main-thread block that installs the matching strip contents.
        w.alphaValue = (painted[id] != nil && paintedGeom[id] == wantGeom[id]) ? 1 : 0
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
                for id in lastParked.keys { show(id, want: false) }
                lastParked = [:]
            }
            for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
                w.orderOut(nil)
                covers[id] = nil
                painted[id] = nil
                paintedGeom[id] = nil
                wantGeom[id] = nil
                paintGen[id] = nil
                paintingGeom[id] = nil
                cachedScale[id] = nil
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
                    show(d.id, want: true)
                } else if hideRemoved {
                    show(d.id, want: false)
                }
            }
        } else {
            for d in displays {
                let want = normalized[d.id] != nil
                let had = lastParked[d.id] != nil
                if want {
                    show(d.id, want: true)
                } else if had && hideRemoved {
                    show(d.id, want: false)
                }
            }
        }
        if hideRemoved {
            lastParked = normalized
        } else {
            for (id, h) in normalized { lastParked[id] = h }
        }
        // Repaint anything placed whose strip content hasn't landed yet (e.g. an earlier paint attempt
        // hit a transient missing NSScreen during display hotplug), deduplicating in-flight paints.
        for d in displays where normalized[d.id] != nil {
            if painted[d.id] == nil || paintedGeom[d.id] != wantGeom[d.id] {
                let h = heights[d.id] ?? Self.stripHeight
                paintWallpaper(d, left: leftCorner(d), height: h)
            }
        }
        for (id, w) in covers where !displays.contains(where: { $0.id == id }) {
            w.orderOut(nil)
            covers[id] = nil
            painted[id] = nil
            paintedGeom[id] = nil
            wantGeom[id] = nil
            paintGen[id] = nil
            paintingGeom[id] = nil
            cachedScale[id] = nil
            heights[id] = nil
        }
    }

    func hideAll() {
        covers.values.forEach { $0.alphaValue = 0; $0.orderOut(nil) }
        lastParked = [:]
    }

    private func stripRect(_ d: Display, left: Bool, height: Double) -> Rect {
        Rect(x: left ? d.frame.x : d.frame.maxX - Self.stripWidth, y: d.frame.maxY - height,
             width: Self.stripWidth, height: height)
    }

    private func geomKey(_ d: Display, left: Bool, height: Double, scale: CGFloat) -> String {
        "\(left)|\(Int(d.frame.width))x\(Int(d.frame.height))x\(Int(height))@\(scale)|\(stripRect(d, left: left, height: height))"
    }

    private func place(_ w: NSWindow, _ d: Display, left: Bool, height: Double) {
        let frame = appKitRect(stripRect(d, left: left, height: height))
        if w.frame != frame { w.setFrame(frame, display: false) }
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.id
        }) {
            cachedScale[d.id] = screen.backingScaleFactor
        }
        // Always advance wantGeom on geometry change (using last-known scale if NSScreen transiently
        // missing) so `show` never reveals stretched/stale strip contents at alpha 1.
        let scale = cachedScale[d.id] ?? 2.0
        wantGeom[d.id] = geomKey(d, left: left, height: height, scale: scale)
        // Paint immediately off `@MainActor` (zero main-thread stall); cover alpha rises on completion.
        paintWallpaper(d, left: left, height: height)
    }

    private struct SendableScreen: @unchecked Sendable { let value: NSScreen }

    private func paintWallpaper(_ d: Display, left: Bool, height: Double) {
        let id = d.id
        guard covers[id] != nil else { paintingGeom[id] = nil; return }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }) else {
            // Transiently missing NSScreen: clear in-flight marker so `update` retries once it returns.
            paintingGeom[id] = nil
            return
        }
        cachedScale[id] = screen.backingScaleFactor
        let scale = screen.backingScaleFactor
        let strip = stripRect(d, left: left, height: height)
        let display = d.frame
        let geom = geomKey(d, left: left, height: height, scale: scale)
        wantGeom[id] = geom
        // Deduplicate identical in-flight paints while allowing re-paint once completed geom is stale.
        if paintingGeom[id] == geom { return }
        paintingGeom[id] = geom
        let previousKey = painted[id]
        let alreadyPaintedGeom = paintedGeom[id] == geom
        paintGen[id] = (paintGen[id] ?? 0) &+ 1
        let gen = paintGen[id]!
        let box = SendableScreen(value: screen)
        // Run WallpaperAgent XPC (`desktopImageURL` / `desktopImageOptions`) and thumbnail decoding
        // off `@MainActor` at `.userInitiated` QoS so cold corner-park covers paint promptly without stalling input.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let wpOpts = NSWorkspace.shared.desktopImageOptions(for: box.value) ?? [:]
            let wpFill = (wpOpts[.fillColor] as? NSColor)?.usingColorSpace(.sRGB)?.cgColor
                ?? CGColor(gray: 0.08, alpha: 1)
            // Stable float components, never `CGColor` object description (which embeds an address).
            let fillStr = (wpFill.components ?? []).map { String(format: "%.4f", Double($0)) }.joined(separator: ",")
            if ParkingCovers.usesDynamicWallpaperProvider(forDisplayID: id) {
                let key = "dynamic|\(geom)|\(fillStr)"
                if previousKey == key && alreadyPaintedGeom {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.paintGen[id] == gen else { return }
                            if self.paintingGeom[id] == geom { self.paintingGeom[id] = nil }
                            guard let cover = self.covers[id] else { return }
                            if self.lastParked[id] != nil { cover.alphaValue = 1 }
                        }
                    }
                    return
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.paintGen[id] == gen else { return }
                        if self.paintingGeom[id] == geom { self.paintingGeom[id] = nil }
                        guard let cover = self.covers[id] else { return }
                        self.painted[id] = key
                        self.paintedGeom[id] = geom
                        cover.contentView?.layer?.contents = nil
                        cover.contentView?.layer?.backgroundColor = wpFill
                        if self.lastParked[id] != nil { cover.alphaValue = 1 }
                    }
                }
                return
            }
            guard let url = NSWorkspace.shared.desktopImageURL(for: box.value) else {
                // Fall back to the wallpaper fill color rather than ever flashing pure black.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.paintGen[id] == gen else { return }
                        if self.paintingGeom[id] == geom { self.paintingGeom[id] = nil }
                        guard let cover = self.covers[id] else { return }
                        let key = "fill|\(geom)"
                        self.painted[id] = key
                        self.paintedGeom[id] = geom
                        cover.contentView?.layer?.contents = nil
                        cover.contentView?.layer?.backgroundColor = wpFill
                        if self.lastParked[id] != nil { cover.alphaValue = 1 }
                    }
                }
                return
            }
            let fillColor = wpFill
            let layout = WallpaperLayout(
                scaling: (wpOpts[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) },
                clip: (wpOpts[.allowClipping] as? NSNumber)?.boolValue ?? true,
                fill: fillColor)
            let key = "\(url.path)|\(geom)|\(layout.scaling?.rawValue ?? 0)|\(layout.clip)"
            if previousKey == key && alreadyPaintedGeom {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.paintGen[id] == gen else { return }
                        if self.paintingGeom[id] == geom { self.paintingGeom[id] = nil }
                        guard let cover = self.covers[id] else { return }
                        if self.lastParked[id] != nil { cover.alphaValue = 1 }
                    }
                }
                return
            }
            let image = ParkingCovers.renderStrip(url: url, layout: layout, display: display, strip: strip, scale: scale)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.paintGen[id] == gen else { return }
                    if self.paintingGeom[id] == geom { self.paintingGeom[id] = nil }
                    guard let cover = self.covers[id] else { return }
                    self.painted[id] = key
                    self.paintedGeom[id] = geom
                    cover.contentView?.layer?.contents = image
                    cover.contentView?.layer?.backgroundColor = fillColor
                    if self.lastParked[id] != nil { cover.alphaValue = 1 }
                }
            }
        }
    }

    nonisolated private static let indexCacheLock = NSLock()
    nonisolated(unsafe) private static var indexCache: (mtime: TimeInterval, size: UInt64, root: [String: Any])?

    /// Inspects `Index.plist` off-main for THIS display's active `"Desktop"` aerial/video providers
    /// only (never `"Idle"` screensaver providers!), caching the parsed plist by `(mtime, size)`.
    nonisolated static func usesDynamicWallpaperProvider(forDisplayID displayID: CGDirectDisplayID) -> Bool {
        let path = NSString(string: "~/Library/Application Support/com.apple.wallpaper/Store/Index.plist").expandingTildeInPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        indexCacheLock.lock()
        let cached = indexCache
        indexCacheLock.unlock()
        let root: [String: Any]
        if let cached, cached.mtime == mtime, cached.size == size {
            root = cached.root
        } else {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
            indexCacheLock.lock()
            indexCache = (mtime, size, parsed)
            indexCacheLock.unlock()
            root = parsed
        }
        let uuid = SkyLight.displayUUIDString(displayID) ?? ""
        return hasDynamicWallpaperProvider(root: root, displayUUID: uuid)
    }

    nonisolated static func hasDynamicWallpaperProvider(root: [String: Any], displayUUID uuid: String) -> Bool {
        func providers(in node: Any?) -> [String] {
            guard let node else { return [] }
            var out: [String] = []
            func walk(_ n: Any) {
                if let dict = n as? [String: Any] {
                    for (k, v) in dict {
                        if k == "Provider", let p = v as? String { out.append(p.lowercased()) }
                        else { walk(v) }
                    }
                } else if let arr = n as? [Any] {
                    for v in arr { walk(v) }
                }
            }
            walk(node)
            return out
        }
        func desktopProviders(in entry: Any?) -> [String] {
            guard let dict = entry as? [String: Any] else { return [] }
            return providers(in: dict["Desktop"])
        }
        func isDynamic(_ p: String) -> Bool {
            p.contains("aerial") || p.contains("video") || p.contains("macintosh")
        }
        // Strictly check ONLY `"Desktop"` subtrees (never `"Idle"` screensaver configs) in
        // precedence order: Displays[uuid] → Spaces → AllSpacesAndDisplays → SystemDefault.
        if !uuid.isEmpty, let displays = root["Displays"] as? [String: Any] {
            let p = desktopProviders(in: displays[uuid])
            if !p.isEmpty { return p.contains(where: isDynamic) }
        }
        if let spaces = root["Spaces"] as? [String: Any] {
            var spaceProvs: [String] = []
            for entry in spaces.values {
                guard let spDict = entry as? [String: Any] else { continue }
                if !uuid.isEmpty, let spDisps = spDict["Displays"] as? [String: Any] {
                    spaceProvs += desktopProviders(in: spDisps[uuid])
                }
                if spaceProvs.isEmpty {
                    spaceProvs += desktopProviders(in: spDict["Default"])
                }
            }
            if !spaceProvs.isEmpty { return spaceProvs.contains(where: isDynamic) }
        }
        let allSpaces = desktopProviders(in: root["AllSpacesAndDisplays"])
        if !allSpaces.isEmpty { return allSpaces.contains(where: isDynamic) }
        return desktopProviders(in: root["SystemDefault"]).contains(where: isDynamic)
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
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
        let pxW = (props?[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0
        let pxH = (props?[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0
        let nativeMax = max(pxW, pxH)
        // Never request a thumbnail larger than the source image (5760 px upscale of 3840 px PNG).
        let thumbMax = nativeMax > 0 ? min(Int(max(dw, dh).rounded(.up)), nativeMax) : Int(max(dw, dh).rounded(.up))
        let cacheKey = "\(url.path)|\(thumbMax)" as NSString
        imageCacheLock.lock()
        if let cached = imageCache[cacheKey as String] {
            imageCacheLock.unlock()
            return stripContext(image: cached, layout: layout, display: display, strip: strip, scale: scale)
        }
        imageCacheLock.unlock()
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbMax,
        ] as CFDictionary) else { return nil }
        imageCacheLock.lock()
        if imageCache.count >= 3 { imageCache.removeAll() }
        imageCache[cacheKey as String] = image
        imageCacheLock.unlock()
        return stripContext(image: image, layout: layout, display: display, strip: strip, scale: scale)
    }

    nonisolated private static func stripContext(image: CGImage, layout: WallpaperLayout,
                                                 display: Rect, strip: Rect, scale: CGFloat) -> CGImage? {
        let dw = display.width * scale, dh = display.height * scale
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

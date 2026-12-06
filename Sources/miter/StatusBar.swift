import AppKit

/// Menu bar workspace list (Omarchy-style): the focused display's occupied workspaces, active highlighted.
@MainActor
final class StatusBar: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var last: (active: Int, occupied: [Int])?
    /// Workspaces 1…N always shown, empty or not.
    var persistent = 0 { didSet { if persistent != oldValue, let l = last { last = nil; show(active: l.active, occupied: l.occupied) } } }

    /// Right-click menu (left-click on a number switches to that workspace).
    private var menu = NSMenu()
    private var tiling = false
    /// Each shown number's x-range within the title, and its workspace (0-based).
    private var segments: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []

    /// Starts showing the glyph (not tiling yet); `setTiling(true)` switches to the numbers.
    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // Clicks land on this view, not the button: the button would flash its highlight on
        // every workspace click. Acting on mouse-down is also quicker.
        if let button = item.button {
            let catcher = ClickCatcher(frame: button.bounds)
            catcher.autoresizingMask = [.width, .height]
            catcher.onDown = { [weak self] e in self?.pressed(e) }
            button.addSubview(catcher)
        }
        setTiling(false)
    }

    /// A clear view over the button that takes its mouse-downs.
    private final class ClickCatcher: NSView {
        var onDown: ((NSEvent) -> Void)?
        override func mouseDown(with e: NSEvent) { onDown?(e) }
        override func rightMouseDown(with e: NSEvent) { onDown?(e) }
    }

    /// Accessibility's press (VoiceOver) still goes to the button: open the menu.
    @objc private func clicked() { popMenu() }

    private func pressed(_ e: NSEvent) {
        guard let button = item.button else { return }
        let wantsMenu = e.type == .rightMouseDown || e.modifierFlags.contains(.control) || !tiling
        // Where the pointer is, in the button (an event's own location may not be in this window).
        guard !wantsMenu, let win = button.window,
              let ws = workspace(at: button.convert(win.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil).x) else { return popMenu() }
        manager.run(.switchWorkspace(ws))
    }

    /// The workspace whose number is at `x` in the button (nearest, within the gaps).
    private func workspace(at x: CGFloat) -> Int? {
        guard let button = item.button, !segments.isEmpty else { return nil }
        let left = (button.bounds.width - button.attributedTitle.size().width) / 2
        let t = x - left
        return segments.min { abs(($0.x0 + $0.x1) / 2 - t) < abs(($1.x0 + $1.x1) / 2 - t) }?.ws
    }

    private func popMenu() {
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    /// Tiling: the workspace numbers and the full menu. Not tiling (waiting for or
    /// lost Accessibility permission): the glyph, and a menu that says why.
    func setTiling(_ on: Bool) {
        tiling = on
        let menu = NSMenu()
        if on {
            menu.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
            menu.addItem(withTitle: "Open Config File", action: #selector(openConfig), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Reload Config", action: #selector(reload), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Retile", action: #selector(retile), keyEquivalent: "").target = self
            item.button?.image = nil
            last = nil
            item.button?.toolTip = nil
        } else {
            let why = menu.addItem(withTitle: "Not tiling: Miter needs Accessibility permission", action: nil, keyEquivalent: "")
            why.isEnabled = false
            menu.addItem(withTitle: "Open Accessibility Settings…", action: #selector(openAccessibility), keyEquivalent: "").target = self
            item.button?.image = StatusBar.glyph
            item.button?.attributedTitle = NSAttributedString()
            item.button?.toolTip = "Miter isn't tiling: it needs Accessibility permission"
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Miter", action: #selector(quit), keyEquivalent: "").target = self
        self.menu = menu
        item.menu = nil
        segments = []
        if on { show(active: 0, occupied: []) }
    }

    /// `active` and `occupied` are 0-based workspace indices.
    func show(active: Int, occupied: [Int]) {
        guard item.button?.image == nil else { return }       // not tiling: the glyph stays
        if let last, last.active == active, last.occupied == occupied { return }
        last = (active, occupied)
        let shown = Set(occupied).union([active]).union(0..<persistent).sorted()
        let full = Set(occupied)
        let title = NSMutableAttributedString()
        var segs: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []
        for (n, i) in shown.enumerated() {
            if n > 0 { title.append(NSAttributedString(string: " ")) }
            let isActive = i == active
            let start = title.size().width
            title.append(NSAttributedString(string: "\(i + 1)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: isActive ? .bold : .regular),
                .foregroundColor: isActive ? NSColor.labelColor : full.contains(i) ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
            ]))
            segs.append((start, title.size().width, i))
        }
        segments = segs
        item.button?.attributedTitle = title
    }

    /// The app icon's mitre joint as a template image (follows the menu bar's colour).
    static let glyph: NSImage = {
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let t: CGFloat = 4.2, seam: CGFloat = 0.9, lo: CGFloat = 1.5, hi: CGFloat = 14.5
            let top = NSBezierPath()
            top.move(to: NSPoint(x: lo + seam, y: hi)); top.line(to: NSPoint(x: hi, y: hi))
            top.line(to: NSPoint(x: hi, y: hi - t)); top.line(to: NSPoint(x: lo + t + seam, y: hi - t)); top.close()
            let left = NSBezierPath()
            left.move(to: NSPoint(x: lo, y: hi - seam)); left.line(to: NSPoint(x: lo + t, y: hi - t - seam))
            left.line(to: NSPoint(x: lo + t, y: lo)); left.line(to: NSPoint(x: lo, y: lo)); left.close()
            NSColor.black.setFill(); top.fill(); left.fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

    @objc private func reload() { manager.run(.reload) }
    @objc private func settings() { manager.run(.openSettings) }
    @objc private func openConfig() { SettingsWindow.openInEditor(manager.config.file) }
    @objc private func retile() { manager.run(.retile) }
    /// For `dump`: what the menu bar shows.
    var summary: String {
        guard item.button?.image == nil, let button = item.button, let win = button.window else { return "glyph (not tiling)" }
        // Each number's centre in screen coordinates (top-left origin), for tests that click it.
        let left = (button.bounds.width - button.attributedTitle.size().width) / 2
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let spots = segments.map { s -> String in
            let p = win.convertPoint(toScreen: button.convert(NSPoint(x: left + (s.x0 + s.x1) / 2, y: button.bounds.midY), to: nil))
            return "\(s.ws + 1)@\(Int(p.x)),\(Int(primary - p.y))"
        }
        return "\"\(button.attributedTitle.string)\" " + spots.joined(separator: " ") + (button.isHighlighted ? " highlighted" : "")
    }

    @objc private func quit() { if manager == nil { exit(0) } else { manager.run(.quit) } }
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

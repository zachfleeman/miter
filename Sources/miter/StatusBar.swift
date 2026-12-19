import AppKit

/// Menu bar workspace list: each display's workspaces (or the display in use's), the ones
/// showing in bold, the one in use brightest.
@MainActor
final class StatusBar: NSObject {
    struct Group: Equatable {
        var display: UInt32
        var name: String
        var workspaces: [Int]          // shown, 0-based
        var occupied: Set<Int>
        var active: Int
        var focused: Bool
    }
    struct State: Equatable {
        var groups: [Group]
        var style: Config.BarDisplays
        var main: UInt32                // the display with the menu bar
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var last: State?

    /// Right-click menu (left-click on a number switches to that workspace).
    private var menu = NSMenu()
    private var tiling = false
    private var tilingSet = false
    /// Each shown number's x-range within the title, and its workspace (0-based).
    private var segments: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []

    /// Starts showing the glyph (not tiling yet); `setTiling(true)` switches to the numbers.
    override init() {
        super.init()
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        setTiling(false)
    }

    @objc private func clicked() {
        guard let button = item.button, let e = NSApp.currentEvent else { return }
        let wantsMenu = e.type == .rightMouseUp || e.modifierFlags.contains(.control) || !tiling
        // Where the pointer is, in the button (an event's own location may not be in this window).
        guard !wantsMenu, let win = button.window,
              let ws = workspace(at: button.convert(win.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil).x) else { return popMenu() }
        manager.run(.switchWorkspace(ws), from: "menu bar")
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
        guard !tilingSet || on != tiling else { return }   // called again whenever an app's AX recovers
        tilingSet = true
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
        if on, manager != nil { show(manager.barState()) }
    }

    func show(_ state: State) {
        guard item.button?.image == nil else { return }       // not tiling: the glyph stays
        if last == state { return }
        last = state
        let title = NSMutableAttributedString()
        var segs: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []
        func add(_ i: Int, of g: Group, underline: Bool) {
            let showing = i == g.active
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: showing ? .bold : .regular),
                .foregroundColor: showing && g.focused ? NSColor.labelColor
                    : showing || g.occupied.contains(i) ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
            ]
            if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            let start = title.size().width
            title.append(NSAttributedString(string: "\(i + 1)", attributes: attrs))
            segs.append((start, title.size().width, i))
        }
        let space = NSAttributedString(string: " ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)])
        if state.style == .underline, state.groups.count > 1 {
            // One row by number; workspaces on displays other than the main one underlined.
            let all = state.groups.flatMap { g in g.workspaces.map { (i: $0, g: g) } }.sorted { $0.i < $1.i }
            for (n, e) in all.enumerated() {
                if n > 0 { title.append(space) }
                add(e.i, of: e.g, underline: e.g.display != state.main)
            }
        } else {
            for (k, g) in state.groups.enumerated() {
                if k > 0 {
                    title.append(NSAttributedString(string: "  ⏐  ", attributes: [
                        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor, .baselineOffset: 1]))
                }
                for (n, i) in g.workspaces.enumerated() {
                    if n > 0 { title.append(space) }
                    add(i, of: g, underline: false)
                }
            }
        }
        segments = segs
        item.button?.attributedTitle = title
        item.button?.toolTip = state.groups.count > 1
            ? state.groups.map { "\($0.name): " + $0.workspaces.map { "\($0 + 1)" }.joined(separator: " ") }.joined(separator: "\n") : nil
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
        return "\"\(button.attributedTitle.string)\" " + spots.joined(separator: " ")
    }

    @objc private func quit() { if manager == nil { exit(0) } else { manager.run(.quit) } }
    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

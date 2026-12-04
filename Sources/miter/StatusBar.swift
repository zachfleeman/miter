import AppKit

/// Menu bar workspace list (Omarchy-style): the focused display's occupied workspaces, active highlighted.
@MainActor
final class StatusBar: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var last: (active: Int, occupied: [Int])?

    override init() {
        super.init()
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Open Config File", action: #selector(openConfig), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Reload Config", action: #selector(reload), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Retile", action: #selector(retile), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Miter", action: #selector(quit), keyEquivalent: "").target = self
        item.menu = menu
        item.button?.image = StatusBar.glyph
        item.button?.imagePosition = .imageLeading
        show(active: 0, occupied: [])
    }

    /// `active` and `occupied` are 0-based workspace indices.
    func show(active: Int, occupied: [Int]) {
        if let last, last.active == active, last.occupied == occupied { return }
        last = (active, occupied)
        let shown = Set(occupied).union([active]).sorted()
        let title = NSMutableAttributedString(string: " ")     // gap after the glyph
        for (n, i) in shown.enumerated() {
            if n > 0 { title.append(NSAttributedString(string: " ")) }
            let isActive = i == active
            title.append(NSAttributedString(string: "\(i + 1)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: isActive ? .bold : .regular),
                .foregroundColor: isActive ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ]))
        }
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
    @objc private func quit() { manager.run(.quit) }
}

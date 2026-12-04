import AppKit

/// Menu bar indicator, like Omarchy's workspace list: the workspaces of the
/// focused display that have windows, with the showing one highlighted.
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
        show(active: 0, occupied: [])
    }

    /// `active` and `occupied` are 0-based workspace indices.
    func show(active: Int, occupied: [Int]) {
        if let last, last.active == active, last.occupied == occupied { return }
        last = (active, occupied)
        let shown = Set(occupied).union([active]).sorted()
        let title = NSMutableAttributedString()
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

    @objc private func reload() { manager.run(.reload) }
    @objc private func settings() { manager.run(.openSettings) }
    @objc private func openConfig() { SettingsWindow.openInEditor(manager.config.file) }
    @objc private func retile() { manager.run(.retile) }
    @objc private func quit() { manager.run(.quit) }
}

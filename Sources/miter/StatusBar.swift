import AppKit
import ObjectiveC

/// Menu bar workspace list backed by one native `NSStatusItem`.
///
/// In per-display mode on 2+ displays, Miter uses AppKit's native `NSStatusItemDelegate`
/// (`createReplicantViewOfStatusItem:`) to supply a real `NSStatusBarButton` inside each
/// display's Apple-managed `NSStatusBarWindow` replicant — zero custom overlay windows, exact
/// native positioning, height, baseline, vibrancy, notch avoidance, and fullscreen hiding.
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
        var perDisplay: Bool = false
        var away: Set<UInt32> = []
    }

    private final class ReplicantButton: NSStatusBarButton {
        var onAttach: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onAttach?() }
        }
    }

    /// Implements AppKit's private `NSStatusItemDelegate` (`createReplicantViewOfStatusItem:` and
    /// `statusItemContentViewsDidChange:`) so each display's native `NSStatusBarWindow` renders
    /// its own `NSStatusBarButton` instead of a mirrored snapshot.
    @MainActor
    private final class ReplicantDelegate: NSObject {
        weak var owner: StatusBar?
        init(_ owner: StatusBar) { self.owner = owner }

        @objc(createReplicantViewOfStatusItem:)
        func createReplicantView(of statusItem: NSObject) -> NSView? {
            let b = ReplicantButton(frame: .zero)
            b.isBordered = false
            b.alignment = .center
            b.imagePosition = .noImage
            b.setAccessibilityLabel("Miter workspaces")
            b.onAttach = { [weak owner] in
                DispatchQueue.main.async { owner?.syncReplicantViews() }
            }
            DispatchQueue.main.async { [weak owner] in owner?.syncReplicantViews() }
            return b
        }

        @objc(statusItemContentViewsDidChange:)
        func contentViewsDidChange(_ statusItem: NSObject) {
            DispatchQueue.main.async { [weak owner] in owner?.syncReplicantViews() }
        }
    }

    private struct RenderedGroup {
        let display: UInt32
        let uuid: String?
        let group: Group
        let title: NSAttributedString
        let width: CGFloat
        let toolTip: String
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var replicantDelegate: ReplicantDelegate?
    private var last: State?

    var preManagerConfigPath: String?
    var preManagerFallbackMod: CGEventFlags = .maskAlternate
    private var tiling = false
    private var tilingSet = false
    /// Per-display rendered titles (keyed by display ID and display UUID); click segments computed lazily.
    private var renderedByDisplay: [UInt32: RenderedGroup] = [:]
    private var renderedByUUID: [String: RenderedGroup] = [:]
    private var fallbackRendered: RenderedGroup?
    private var windowObservers: [NSObjectProtocol] = []
    private var observedStatusWindow: NSWindow?
    private var screenObserver: NSObjectProtocol?

    /// Starts showing the glyph (not tiling yet); `setTiling(true)` switches to the numbers.
    override init() {
        super.init()
        let del = ReplicantDelegate(self)
        replicantDelegate = del
        let setDel = NSSelectorFromString("setDelegate:")
        if item.responds(to: setDel) { _ = item.perform(setDel, with: del) }
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncReplicantViews() }
        }
        setTiling(false)
    }

    private func observeStatusWindowIfNeeded() {
        guard let win = item.button?.window, win !== observedStatusWindow else { return }
        for o in windowObservers { NotificationCenter.default.removeObserver(o) }
        windowObservers.removeAll()
        observedStatusWindow = win
        let nc = NotificationCenter.default
        for name in [NSWindow.didChangeScreenNotification, NSWindow.didMoveNotification] {
            windowObservers.append(nc.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncReplicantViews() }
            })
        }
    }

    // MARK: Safe private AppKit accessors (never throw KVC exceptions)

    private static func ivarObject(_ obj: AnyObject, _ name: String) -> AnyObject? {
        guard let ivar = class_getInstanceVariable(object_getClass(obj), name) else { return nil }
        return object_getIvar(obj, ivar) as AnyObject?
    }

    private static func displayUUID(of statusItem: NSObject) -> String? {
        let sel = NSSelectorFromString("_displayIdentifier")
        guard statusItem.responds(to: sel) else { return nil }
        return statusItem.perform(sel)?.takeUnretainedValue() as? String
    }

    private static func replicants(of statusItem: NSObject) -> [NSObject] {
        guard let set = ivarObject(statusItem, "_replicants") as? Set<NSObject> else { return [] }
        return Array(set)
    }

    private static func replicantButton(of replicant: NSObject) -> NSStatusBarButton? {
        ivarObject(replicant, "_fView") as? NSStatusBarButton
    }

    private static func screenID(_ s: NSScreen) -> UInt32 {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    // MARK: Click handling

    @objc private func clicked() {
        guard let button = item.button else { return }
        // VoiceOver AXPress / non-mouse activations open the popup menu rather than hit-testing pixels.
        guard let e = NSApp.currentEvent, e.type == .leftMouseUp || e.type == .rightMouseUp else { return popMenu() }
        let wantsMenu = e.type == .rightMouseUp || e.modifierFlags.contains(.control) || !tiling
        guard !wantsMenu, let win = button.window else { return popMenu() }
        let mouse = NSEvent.mouseLocation
        let localX = button.convert(win.convertPoint(fromScreen: mouse), from: nil).x
        if last?.perDisplay == true {
            let clickDisplay = NSScreen.screens.first { $0.frame.contains(mouse) }.map(StatusBar.screenID)
                ?? (StatusBar.displayUUID(of: item).flatMap { renderedByUUID[$0]?.display })
            let group = clickDisplay.flatMap { renderedByDisplay[$0] } ?? fallbackRendered
            if let group, let ws = StatusBar.hitWorkspace(at: localX, width: button.bounds.width,
                                                          title: group.title, segments: segments(for: group.group)) {
                manager?.run(.switchWorkspaceOnDisplay(group.display, ws), from: "menu bar")
                syncReplicantViews()
                return
            }
            return popMenu()
        }
        guard let state = last, let g = state.groups.first,
              let ws = StatusBar.hitWorkspace(at: localX, width: button.bounds.width,
                                              title: button.attributedTitle, segments: segments(for: g)) else { return popMenu() }
        manager?.run(.switchWorkspace(ws), from: "menu bar")
    }

    /// The workspace whose number is at `x` in the button (nearest, within the gaps).
    private static func hitWorkspace(at x: CGFloat, width: CGFloat, title: NSAttributedString,
                                     segments: [(x0: CGFloat, x1: CGFloat, ws: Int)]) -> Int? {
        guard !segments.isEmpty else { return nil }
        let left = (width - title.size().width) / 2
        let t = x - left
        return segments.min { abs(($0.x0 + $0.x1) / 2 - t) < abs(($1.x0 + $1.x1) / 2 - t) }?.ws
    }

    private func popMenu() {
        let m = buildMenu()
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        @discardableResult func add(_ title: String, _ sel: Selector, _ key: String = "") -> NSMenuItem {
            let it = m.addItem(withTitle: title, action: sel, keyEquivalent: key)
            if !key.isEmpty { it.keyEquivalentModifierMask = [.command] }
            it.target = self
            return it
        }
        if !tiling {
            let msg = AXIsProcessTrusted()
                ? "Not tiling: allow All Applications for Miter in Accessibility Settings"
                : "Not tiling: Miter needs Accessibility permission"
            let why = m.addItem(withTitle: msg, action: nil, keyEquivalent: "")
            why.isEnabled = false
            add("Open Accessibility Settings…", #selector(openAccessibility))
            m.addItem(.separator())
            add("Settings…", #selector(settings), ",")
            add("About Miter", #selector(about))
            m.addItem(.separator())
            add("Quit Miter", #selector(quit))
            return m
        }

        if WindowEventMonitor.shared.secureInputActive {
            let sec = m.addItem(withTitle: "Secure Text Input is active — Miter hotkeys are paused", action: nil, keyEquivalent: "")
            sec.isEnabled = false
            m.addItem(.separator())
        }

        if let state = last ?? manager?.barState(), !state.groups.isEmpty {
            let wsRoot = NSMenuItem(title: "Workspaces", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Workspaces")
            for (gi, g) in state.groups.enumerated() {
                if state.groups.count > 1 {
                    if gi > 0 { sub.addItem(.separator()) }
                    let hdr = sub.addItem(withTitle: g.name, action: nil, keyEquivalent: "")
                    hdr.isEnabled = false
                }
                for ws in g.workspaces {
                    let it = NSMenuItem(title: "\(ws + 1)", action: #selector(switchWorkspaceFromMenu(_:)), keyEquivalent: "")
                    it.target = self
                    it.tag = ws
                    if state.perDisplay { it.representedObject = NSNumber(value: g.display) }
                    it.state = ws == g.active ? .on : .off
                    sub.addItem(it)
                }
            }
            wsRoot.submenu = sub
            m.addItem(wsRoot)
            m.addItem(.separator())
        }

        add("Settings…", #selector(settings), ",")
        add("About Miter", #selector(about))
        add("Check for Updates…", #selector(checkUpdates))
        m.addItem(.separator())
        add("Open Config File", #selector(openConfig))
        add("Reload Config", #selector(reload))
        add("Retile", #selector(retile))
        m.addItem(.separator())
        add("Quit Miter", #selector(quit))
        return m
    }

    /// Tiling: the workspace numbers and the full menu. Not tiling (waiting for or
    /// lost Accessibility permission): the glyph, and a menu that says why.
    func setTiling(_ on: Bool) {
        guard !tilingSet || on != tiling else { return }   // called again whenever an app's AX recovers
        tilingSet = true
        tiling = on
        if on {
            item.button?.image = nil
            item.button?.imagePosition = .noImage
            last = nil
            item.button?.toolTip = "Miter workspaces"
        } else {
            let tip = AXIsProcessTrusted()
                ? "Miter isn't tiling: allow All Applications in Accessibility Settings"
                : "Miter isn't tiling: it needs Accessibility permission"
            item.length = NSStatusItem.variableLength
            item.button?.image = StatusBar.glyph
            item.button?.imagePosition = .imageOnly
            item.button?.attributedTitle = NSAttributedString()
            item.button?.toolTip = tip
            renderedByDisplay.removeAll()
            renderedByUUID.removeAll()
            fallbackRendered = nil
            syncReplicantViews()
        }
        item.button?.setAccessibilityLabel("Miter")
        item.menu = nil
        if on, manager != nil { show(manager.barState()) }
    }

    private func effectiveToolTip(defaultTip: String) -> String {
        WindowEventMonitor.shared.secureInputActive
            ? "Secure Text Input is active — Miter hotkeys are paused"
            : defaultTip
    }

    func setSecureInputIndicator(_ on: Bool) {
        if !tiling {
            let tip = AXIsProcessTrusted()
                ? "Miter isn't tiling: allow All Applications in Accessibility Settings"
                : "Miter isn't tiling: it needs Accessibility permission"
            if item.button?.toolTip != tip { item.button?.toolTip = tip }
            syncReplicantViews()
            return
        }
        if last?.perDisplay == true && !renderedByDisplay.isEmpty {
            syncReplicantViews()
            return
        }
        let baseTip = last?.groups.first.map { g in g.name + ": " + g.workspaces.map { "\($0 + 1)" }.joined(separator: " ") } ?? "Miter workspaces"
        let tip = on ? "Secure Text Input is active — Miter hotkeys are paused" : baseTip
        if item.button?.toolTip != tip {
            item.button?.toolTip = tip
            item.button?.setAccessibilityValue(baseTip)
        }
        syncReplicantViews()
    }

    private static let regularFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    private static let boldFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
    private static let spaceAttr = NSAttributedString(string: " ", attributes: [.font: regularFont])

    private func buildGroupTitle(_ g: Group) -> NSAttributedString {
        let title = NSMutableAttributedString()
        for (n, i) in g.workspaces.enumerated() {
            if n > 0 { title.append(StatusBar.spaceAttr) }
            let showing = i == g.active
            let attrs: [NSAttributedString.Key: Any] = [
                .font: showing ? StatusBar.boldFont : StatusBar.regularFont,
                .foregroundColor: showing && g.focused ? NSColor.labelColor
                    : showing || g.occupied.contains(i) ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor,
            ]
            title.append(NSAttributedString(string: "\(i + 1)", attributes: attrs))
        }
        return title
    }

    /// Computes clickable segment x-ranges lazily (only on mouse click or `ctl dump`, never on hot switches).
    private func segments(for g: Group) -> [(x0: CGFloat, x1: CGFloat, ws: Int)] {
        let title = NSMutableAttributedString()
        var segs: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []
        for (n, i) in g.workspaces.enumerated() {
            if n > 0 { title.append(StatusBar.spaceAttr) }
            let showing = i == g.active
            let attrs: [NSAttributedString.Key: Any] = [.font: showing ? StatusBar.boldFont : StatusBar.regularFont]
            let start = title.size().width
            title.append(NSAttributedString(string: "\(i + 1)", attributes: attrs))
            segs.append((start, title.size().width, i))
        }
        return segs
    }

    func show(_ state: State) {
        guard item.button?.image == nil else { return }       // not tiling: the glyph stays
        if last == state { return }
        last = state
        observeStatusWindowIfNeeded()

        if state.perDisplay && state.groups.count > 1 {
            var byDisplay: [UInt32: RenderedGroup] = [:]
            var byUUID: [String: RenderedGroup] = [:]
            var maxW: CGFloat = 0
            var minW: CGFloat = .greatestFiniteMagnitude
            var focusedGroup: RenderedGroup?
            for g in state.groups {
                // Reuse unchanged display's rendered title without re-allocating attributed strings.
                let entry: RenderedGroup
                if let prev = renderedByDisplay[g.display], prev.group == g {
                    entry = prev
                } else {
                    let title = buildGroupTitle(g)
                    let uuid = WindowManager.displayUUID(g.display)
                    let tip = "\(g.name): " + g.workspaces.map { "\($0 + 1)" }.joined(separator: " ")
                    entry = RenderedGroup(display: g.display, uuid: uuid, group: g, title: title, width: title.size().width, toolTip: tip)
                }
                let w = entry.width
                maxW = max(maxW, w)
                minW = min(minW, w)
                byDisplay[g.display] = entry
                if let uuid = entry.uuid { byUUID[uuid] = entry }
                if g.focused { focusedGroup = entry }
            }
            renderedByDisplay = byDisplay
            renderedByUUID = byUUID
            fallbackRendered = focusedGroup ?? byDisplay.values.first
            // Use native `variableLength` when displays match width; only fix `item.length`
            // (matching `variableLength`'s text + 4 pt button width; WindowServer adds 16 pt outer
            // padding) when another display's string is wider so its replicant never truncates.
            if maxW - minW < 1 {
                if item.length != NSStatusItem.variableLength { item.length = NSStatusItem.variableLength }
            } else {
                let targetLen = ceil(maxW) + 4
                if abs(item.length - targetLen) > 0.5 { item.length = targetLen }
            }
            syncReplicantViews()
            return
        }

        renderedByDisplay.removeAll()
        renderedByUUID.removeAll()
        fallbackRendered = nil
        if item.length != NSStatusItem.variableLength { item.length = NSStatusItem.variableLength }

        let title = state.groups.first.map(buildGroupTitle) ?? NSAttributedString()
        if let btn = item.button { applyTitle(title, to: btn) }
        let tip = state.groups.first.map { g in g.name + ": " + g.workspaces.map { "\($0 + 1)" }.joined(separator: " ") } ?? "Miter workspaces"
        let fullTip = WindowEventMonitor.shared.secureInputActive
            ? "Secure Text Input is active — Miter hotkeys are paused" : tip
        if item.button?.toolTip != fullTip {
            item.button?.toolTip = fullTip
            item.button?.setAccessibilityValue(tip)
        }
        syncReplicantViews()
    }

    private func applyTitle(_ title: NSAttributedString, to button: NSStatusBarButton) {
        if button.image == nil, button.attributedTitle.isEqual(to: title) { return }
        button.image = nil
        button.imagePosition = .noImage
        button.attributedTitle = title
    }

    /// Updates `item.button` (for whichever display currently hosts the active status item)
    /// and every native AppKit replicant `NSStatusBarButton` (skipping unchanged displays).
    private func syncReplicantViews() {
        observeStatusWindowIfNeeded()
        if !tiling {
            let tip = AXIsProcessTrusted()
                ? "Miter isn't tiling: allow All Applications in Accessibility Settings"
                : "Miter isn't tiling: it needs Accessibility permission"
            for rep in StatusBar.replicants(of: item) {
                guard let btn = StatusBar.replicantButton(of: rep) else { continue }
                btn.image = StatusBar.glyph
                btn.imagePosition = .imageOnly
                btn.attributedTitle = NSAttributedString()
                if btn.toolTip != tip { btn.toolTip = tip }
            }
            return
        }
        if last?.perDisplay == true && !renderedByDisplay.isEmpty {
            let mainUUID = StatusBar.displayUUID(of: item)
                ?? item.button?.window?.screen.flatMap { WindowManager.displayUUID(StatusBar.screenID($0)) }
            let mainGroup = (mainUUID.flatMap { renderedByUUID[$0] }) ?? fallbackRendered
            if let g = mainGroup, let btn = item.button {
                applyTitle(g.title, to: btn)
                let tip = effectiveToolTip(defaultTip: g.toolTip)
                if btn.toolTip != tip { btn.toolTip = tip; btn.setAccessibilityValue(g.toolTip) }
            }
            for rep in StatusBar.replicants(of: item) {
                guard let btn = StatusBar.replicantButton(of: rep) else { continue }
                let uuid = StatusBar.displayUUID(of: rep)
                if let g = (uuid.flatMap { renderedByUUID[$0] }) ?? fallbackRendered {
                    applyTitle(g.title, to: btn)
                    let tip = effectiveToolTip(defaultTip: g.toolTip)
                    if btn.toolTip != tip { btn.toolTip = tip; btn.setAccessibilityValue(g.toolTip) }
                }
            }
            return
        }
        // Single/shared bar mode: mirror `item.button`'s attributedTitle to every replicant.
        let shared = item.button?.attributedTitle ?? NSAttributedString()
        for rep in StatusBar.replicants(of: item) {
            guard let btn = StatusBar.replicantButton(of: rep) else { continue }
            applyTitle(shared, to: btn)
            if btn.toolTip != item.button?.toolTip {
                btn.toolTip = item.button?.toolTip
                if let tip = item.button?.toolTip { btn.setAccessibilityValue(tip) }
            }
        }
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

    @objc private func reload() { manager?.run(.reload) }
    private func preManagerConfig() -> Config {
        SettingsWindow.shared.model.fallbackMod = preManagerFallbackMod
        return Config.load(path: preManagerConfigPath ?? Config.defaultPath, fallbackMod: preManagerFallbackMod)
    }
    @objc private func settings() {
        if let m = manager { m.run(.openSettings) }
        else { SettingsWindow.shared.show(config: preManagerConfig(), pane: .general) }
    }
    @objc private func about() {
        SettingsWindow.shared.show(config: manager?.config ?? preManagerConfig(), pane: .about)
    }
    @objc private func checkUpdates() {
        SettingsWindow.shared.show(config: manager?.config ?? preManagerConfig(), pane: .about)
        SettingsWindow.shared.model.checkForUpdates()
    }
    @objc private func openConfig() {
        SettingsWindow.openInEditor(manager?.config.file ?? preManagerConfigPath ?? Config.defaultPath)
    }
    @objc private func retile() { manager?.run(.retile) }

    @objc private func switchWorkspaceFromMenu(_ sender: NSMenuItem) {
        guard let m = manager else { return }
        if let d = sender.representedObject as? NSNumber {
            m.run(.switchWorkspaceOnDisplay(d.uint32Value, sender.tag), from: "menu bar")
        } else {
            m.run(.switchWorkspace(sender.tag), from: "menu bar")
        }
        syncReplicantViews()
    }

    /// For `dump`: what the menu bar shows (and clickable coordinates on the active display).
    var summary: String {
        guard item.button?.image == nil, let button = item.button, let win = button.window else { return "glyph (not tiling)" }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        if let state = last, state.perDisplay, !renderedByDisplay.isEmpty {
            let mainUUID = StatusBar.displayUUID(of: item)
                ?? win.screen.flatMap { WindowManager.displayUUID(StatusBar.screenID($0)) }
            let mainGroup = (mainUUID.flatMap { renderedByUUID[$0] }) ?? fallbackRendered
            var parts: [String] = []
            if let g = mainGroup {
                let left = (button.bounds.width - g.title.size().width) / 2
                let spots = segments(for: g.group).map { s -> String in
                    let p = win.convertPoint(toScreen: button.convert(NSPoint(x: left + (s.x0 + s.x1) / 2, y: button.bounds.midY), to: nil))
                    return "\(s.ws + 1)@\(Int(p.x)),\(Int(primary - p.y))"
                }
                parts.append("\"\(g.title.string)\" " + spots.joined(separator: " "))
            }
            for g in state.groups where g.display != mainGroup?.display {
                if let entry = renderedByDisplay[g.display] {
                    parts.append("d\(g.display) \"\(entry.title.string)\"")
                }
            }
            return parts.joined(separator: "  |  ")
        }
        // Each number's centre in screen coordinates (top-left origin), for tests that click it.
        let left = (button.bounds.width - button.attributedTitle.size().width) / 2
        let segs = last?.groups.first.map(segments(for:)) ?? []
        let spots = segs.map { s -> String in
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

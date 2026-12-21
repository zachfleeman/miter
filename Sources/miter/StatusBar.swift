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
        var style: Config.BarDisplays
        var main: UInt32                // the display with the menu bar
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
        let title: NSAttributedString
        let segments: [(x0: CGFloat, x1: CGFloat, ws: Int)]
        let toolTip: String
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var replicantDelegate: ReplicantDelegate?
    private var last: State?

    /// Right-click menu (left-click on a number switches to that workspace).
    private var menu = NSMenu()
    private var tiling = false
    private var tilingSet = false
    /// Active single-bar segments (when not in per-display mode).
    private var segments: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []
    /// Per-display rendered titles and click segments (keyed by display ID and display UUID).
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
        guard let button = item.button, let e = NSApp.currentEvent else { return }
        let wantsMenu = e.type == .rightMouseUp || e.modifierFlags.contains(.control) || !tiling
        guard !wantsMenu, let win = button.window else { return popMenu() }
        let mouse = NSEvent.mouseLocation
        let localX = button.convert(win.convertPoint(fromScreen: mouse), from: nil).x
        if last?.perDisplay == true {
            let clickDisplay = NSScreen.screens.first { $0.frame.contains(mouse) }.map(StatusBar.screenID)
                ?? (StatusBar.displayUUID(of: item).flatMap { renderedByUUID[$0]?.display })
            let group = clickDisplay.flatMap { renderedByDisplay[$0] } ?? fallbackRendered
            if let group, let ws = StatusBar.hitWorkspace(at: localX, width: button.bounds.width,
                                                          title: group.title, segments: group.segments) {
                manager.run(.switchWorkspaceOnDisplay(group.display, ws), from: "menu bar")
                syncReplicantViews()
                return
            }
            return popMenu()
        }
        guard let ws = StatusBar.hitWorkspace(at: localX, width: button.bounds.width,
                                              title: button.attributedTitle, segments: segments) else { return popMenu() }
        manager.run(.switchWorkspace(ws), from: "menu bar")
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
            item.button?.imagePosition = .noImage
            last = nil
            item.button?.toolTip = nil
        } else {
            let why = menu.addItem(withTitle: "Not tiling: Miter needs Accessibility permission", action: nil, keyEquivalent: "")
            why.isEnabled = false
            menu.addItem(withTitle: "Open Accessibility Settings…", action: #selector(openAccessibility), keyEquivalent: "").target = self
            item.length = NSStatusItem.variableLength
            item.button?.image = StatusBar.glyph
            item.button?.imagePosition = .imageOnly
            item.button?.attributedTitle = NSAttributedString()
            item.button?.toolTip = "Miter isn't tiling: it needs Accessibility permission"
            renderedByDisplay.removeAll()
            renderedByUUID.removeAll()
            fallbackRendered = nil
            syncReplicantViews()
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Miter", action: #selector(quit), keyEquivalent: "").target = self
        self.menu = menu
        item.menu = nil
        segments = []
        if on, manager != nil { show(manager.barState()) }
    }

    private func renderGroup(_ g: Group, underline: Bool = false) -> (NSAttributedString, [(x0: CGFloat, x1: CGFloat, ws: Int)]) {
        let title = NSMutableAttributedString()
        var segs: [(x0: CGFloat, x1: CGFloat, ws: Int)] = []
        let space = NSAttributedString(string: " ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)])
        for (n, i) in g.workspaces.enumerated() {
            if n > 0 { title.append(space) }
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
        return (title, segs)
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
                let (title, segs) = renderGroup(g)
                let w = title.size().width
                maxW = max(maxW, w)
                minW = min(minW, w)
                let uuid = WindowManager.displayUUID(g.display)
                let tip = "\(g.name): " + g.workspaces.map { "\($0 + 1)" }.joined(separator: " ")
                let entry = RenderedGroup(display: g.display, uuid: uuid, title: title, segments: segs, toolTip: tip)
                byDisplay[g.display] = entry
                if let uuid { byUUID[uuid] = entry }
                if g.focused { focusedGroup = entry }
            }
            renderedByDisplay = byDisplay
            renderedByUUID = byUUID
            fallbackRendered = focusedGroup ?? byDisplay.values.first
            segments = []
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
        syncReplicantViews()
    }

    /// Updates `item.button` (for whichever display currently hosts the active status item)
    /// and every native AppKit replicant `NSStatusBarButton` (each for its own `_displayIdentifier`).
    private func syncReplicantViews() {
        observeStatusWindowIfNeeded()
        if !tiling {
            for rep in StatusBar.replicants(of: item) {
                guard let btn = StatusBar.replicantButton(of: rep) else { continue }
                btn.image = StatusBar.glyph
                btn.imagePosition = .imageOnly
                btn.attributedTitle = NSAttributedString()
            }
            return
        }
        if last?.perDisplay == true && !renderedByDisplay.isEmpty {
            let mainUUID = StatusBar.displayUUID(of: item)
                ?? item.button?.window?.screen.flatMap { WindowManager.displayUUID(StatusBar.screenID($0)) }
            let mainGroup = (mainUUID.flatMap { renderedByUUID[$0] }) ?? fallbackRendered
            if let g = mainGroup {
                item.button?.image = nil
                item.button?.imagePosition = .noImage
                item.button?.attributedTitle = g.title
                item.button?.toolTip = g.toolTip
            }
            for rep in StatusBar.replicants(of: item) {
                guard let btn = StatusBar.replicantButton(of: rep) else { continue }
                let uuid = StatusBar.displayUUID(of: rep)
                let g = (uuid.flatMap { renderedByUUID[$0] }) ?? fallbackRendered
                btn.image = nil
                btn.imagePosition = .noImage
                if let g { btn.attributedTitle = g.title }
            }
            return
        }
        // Single/shared bar mode: mirror `item.button`'s attributedTitle to every replicant.
        let shared = item.button?.attributedTitle ?? NSAttributedString()
        for rep in StatusBar.replicants(of: item) {
            guard let btn = StatusBar.replicantButton(of: rep) else { continue }
            btn.image = nil
            btn.imagePosition = .noImage
            btn.attributedTitle = shared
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

    @objc private func reload() { manager.run(.reload) }
    @objc private func settings() { manager.run(.openSettings) }
    @objc private func openConfig() { SettingsWindow.openInEditor(manager.config.file) }
    @objc private func retile() { manager.run(.retile) }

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
                let spots = g.segments.map { s -> String in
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

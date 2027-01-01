import AppKit
import Carbon.HIToolbox
import ConfigText
import LayoutCore
import SwiftUI

/// The settings window: each control writes its line of the config file and reloads.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    let model = SettingsModel()

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appDidBecomeActive(_ note: Notification) {
        if window?.isVisible == true { model.refreshSystemStatus() }
    }

    func show(config: Config, pane: SettingsPane? = nil) {
        model.refresh(config)
        if let pane { model.pane = pane }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Miter Settings"
            w.toolbar = NSToolbar(identifier: "MiterSettings")
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 720, height: 480)
            w.contentViewController = NSHostingController(rootView: SettingsView(nav: model.nav, model: model))
            w.setContentSize(NSSize(width: 820, height: 600))
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("MiterSettings")
            window = w
        }
        window?.title = model.pane.title
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// The window title follows the pane.
    func paneChanged(_ pane: SettingsPane) { window?.title = pane.title }

    /// Called after every config reload.
    func refresh(_ config: Config) {
        guard window?.isVisible == true else { return }
        model.refresh(config)
    }

    var isOpen: Bool { window?.isVisible == true }
    var windowNumber: Int? { window?.windowNumber }

    /// Dismisses any active SwiftUI sheet (`editingKey`, `editingRule`, `pendingPreset`) cleanly
    /// without calling `performClose` on a non-closable modal sheet (which beeps).
    func dismissActiveSheet() -> Bool {
        if model.editingKey != nil { model.editingKey = nil; return true }
        if model.editingRule != nil { model.editingRule = nil; return true }
        if model.pendingPreset != nil { model.pendingPreset = nil; return true }
        return false
    }

    func close() { window?.performClose(nil) }

    /// `ctl settings snapshot`: renders only this window's content to an image.
    func snapshot(pane: SettingsPane, to path: String, config: Config, editRule: Int? = nil, editKey: Int? = nil) {
        show(config: config, pane: pane)
        if let editKey, config.rawKeys.indices.contains(editKey) {
            model.editingKey = KeyDraft(original: config.rawKeys[editKey].combo, value: config.rawKeys[editKey].value)
        }
        if let editRule {
            model.editingRule = config.rawAppRules.indices.contains(editRule)
                ? RuleDraft(index: editRule, config.rawAppRules[editRule].table ?? [:], names: config.workspaceNames)
                : RuleDraft(index: nil, [:], names: config.workspaceNames)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            let target = self?.window?.attachedSheet ?? self?.window
            guard let view = target?.contentView?.superview ?? target?.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            if editRule != nil { self?.model.editingRule = nil }
            if editKey != nil { self?.model.editingKey = nil }
        }
    }

    /// The app that opens .toml files, else TextEdit.
    static func openInEditor(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) { ConfigFile.set([], in: path) }
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else if let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        // An accessory app stays active with no window: hand focus back.
        DispatchQueue.main.async { NSApp.hide(nil) }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, appearance, layout, workspaces, keys, rules, file, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .layout: "Layout & Animation"
        case .workspaces: "Workspaces"
        case .keys: "Keyboard Shortcuts"
        case .rules: "App Rules"
        case .file: "Config File"
        case .about: "About"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .appearance: "paintbrush.fill"
        case .layout: "square.split.2x1.fill"
        case .workspaces: "square.grid.3x2.fill"
        case .keys: "command"
        case .rules: "list.bullet.rectangle.fill"
        case .file: "doc.text.fill"
        case .about: "info.circle.fill"
        }
    }
    var tint: Color {
        switch self {
        case .general: .gray
        case .appearance: .pink
        case .layout: .orange
        case .workspaces: .blue
        case .keys: .indigo
        case .rules: .green
        case .file: .brown
        case .about: .teal
        }
    }
}

struct ReleaseInfo: Sendable, Equatable {
    let version: String
    let tag: String
    let url: URL
    let notes: String?
    let publishedAt: String?
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(latest: String, checkedAt: Date)
    case updateAvailable(ReleaseInfo)
    case failed(String)
}

@MainActor
final class SettingsNavModel: ObservableObject {
    @Published var pane: SettingsPane = .general
    @Published var pendingPreset: KeyPreset?
    @Published var error: String?
}

struct KeyRowModel: Identifiable, Equatable {
    let id: String
    let combo: String
    let symbols: [String]
    let summary: String
    let searchBlob: String
    let group: KeyGroup
    let value: TOMLValue
}

struct KeyGroupSection: Identifiable {
    let group: KeyGroup
    let rows: [KeyRowModel]
    var id: KeyGroup { group }
}

@MainActor
final class SettingsModel: ObservableObject {
    let nav = SettingsNavModel()
    @Published private(set) var config = Config()
    @Published private(set) var activePreset: KeyPreset?
    @Published private(set) var cachedKeySections: [KeyGroupSection] = []
    @Published private(set) var cachedRules: [RuleDraft] = []
    @Published private(set) var startAtLogin = false
    @Published private(set) var accessibilityGranted = true
    @Published private(set) var partialAccessibility = false
    @Published private(set) var macOSEdgeTiling = false
    @Published private(set) var screenshotsRemapped = false
    @Published private(set) var hasScreenshotBackup = false
    @Published private(set) var compositorAvailable = false
    @Published private(set) var transformAvailable = false
    @Published private(set) var floatSpaceAvailable = false
    var fallbackMod: CGEventFlags = .maskAlternate
    var pendingPreset: KeyPreset? {
        get { nav.pendingPreset }
        set { nav.pendingPreset = newValue }
    }
    var error: String? {
        get { nav.error }
        set { nav.error = newValue }
    }
    var pane: SettingsPane {
        get { nav.pane }
        set { nav.pane = newValue }
    }
    /// The app rule open in the editor sheet.
    @Published var editingRule: RuleDraft?
    /// Colors picked but not yet written.
    @Published var draftColors: [HexColor]?
    /// Last non-zero glow radius and dim strength so toggling off/on restores the user's values.
    var lastBorderGlow: Double = 6
    var lastDimInactive: Double = 0.12
    @Published private(set) var updateState: UpdateState = .idle
    private var updateTask: Task<Void, Never>?
    private var pending: DispatchWorkItem?
    private let statusQueue = DispatchQueue(label: "miter.settings-status", qos: .userInitiated)
    private var statusRefreshInFlight = false
    private var statusRefreshAgain = false
    private var lastStatusRefreshNS: UInt64 = 0
    private var presetDetectGen: UInt64 = 0
    private var lastRawKeys: [(combo: String, value: TOMLValue)]?
    private var lastRawAppRules: [TOMLValue]?
    private var lastRuleWorkspaceNames: [String]?

    static let repoSlug = "zachfleeman/miter"
    static let repoURL = URL(string: "https://github.com/zachfleeman/miter")!
    static let releasesURL = URL(string: "https://github.com/zachfleeman/miter/releases")!
    static let homebrewUpgradeCommand = "brew upgrade --cask zachfleeman/miter/miter"

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }
    static var appBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }
    static var bundleID: String {
        Bundle.main.bundleIdentifier ?? "dev.miter"
    }
    static let isHomebrewInstall: Bool = {
        Bundle.main.bundlePath == "/Applications/Miter.app"
            && (FileManager.default.fileExists(atPath: "/opt/homebrew/Caskroom/miter")
                || FileManager.default.fileExists(atPath: "/usr/local/Caskroom/miter"))
    }()
    static var architecture: String {
        #if arch(arm64)
        return "Apple Silicon (arm64)"
        #elseif arch(x86_64)
        return "Intel (x86_64)"
        #else
        return "Unknown"
        #endif
    }

    private struct GitHubRelease: Decodable, Sendable {
        let tag_name: String
        let html_url: String
        let body: String?
        let published_at: String?
    }

    func checkForUpdates() {
        updateTask?.cancel()
        updateState = .checking
        let current = Self.appVersion
        updateTask = Task { [weak self] in
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repoSlug)/releases/latest")!)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 10
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("Miter/\(current)", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard !Task.isCancelled else { return }
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    let msg = http.statusCode == 403
                        ? "GitHub API rate limit reached. Try again in a few minutes."
                        : "Update server returned HTTP \(http.statusCode)."
                    self?.updateState = .failed(msg)
                    return
                }
                let rel = try JSONDecoder().decode(GitHubRelease.self, from: data)
                let latest = AppVersion.normalized(rel.tag_name)
                let url = URL(string: rel.html_url).flatMap {
                    $0.scheme == "https" && $0.host == "github.com" && $0.path.hasPrefix("/\(Self.repoSlug)/") ? $0 : nil
                } ?? Self.releasesURL
                let published: String? = rel.published_at.flatMap { iso in
                    let parser = ISO8601DateFormatter()
                    guard let date = parser.date(from: iso) else { return nil }
                    return date.formatted(date: .abbreviated, time: .omitted)
                }
                let trimmedNotes = rel.body?.trimmingCharacters(in: .whitespacesAndNewlines)
                let notes = trimmedNotes.flatMap { $0.isEmpty ? nil : $0 }
                if AppVersion.isNewer(latest, than: current) {
                    self?.updateState = .updateAvailable(ReleaseInfo(
                        version: latest, tag: rel.tag_name, url: url, notes: notes, publishedAt: published
                    ))
                } else {
                    self?.updateState = .upToDate(latest: latest, checkedAt: Date())
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.updateState = .failed("Couldn't reach GitHub Releases (\(error.localizedDescription)).")
            }
        }
    }

    func refresh(_ c: Config) {
        config = c
        if c.borderGlowRadius > 0.1 { lastBorderGlow = c.borderGlowRadius }
        if c.dimInactive > 0.005 { lastDimInactive = c.dimInactive }
        // Non-probing cached flags (never stalls `@MainActor` on `probePrivateSpaceBridge`).
        let spaceActive = manager?.hidesInSpace ?? SpaceHider.shared.cachedAvailable
        let comp = spaceActive && SpaceHider.shared.cachedCompositorAvailable
        let xform = spaceActive && SpaceHider.shared.cachedTransformAvailable
        let flt = spaceActive && SpaceHider.shared.cachedFloatSpaceAvailable
        if compositorAvailable != comp { compositorAvailable = comp }
        if transformAvailable != xform { transformAvailable = xform }
        if floatSpaceAvailable != flt { floatSpaceAvailable = flt }

        let keysChanged: Bool
        if let prev = lastRawKeys {
            keysChanged = prev.count != c.rawKeys.count
                || zip(prev, c.rawKeys).contains { $0.combo != $1.combo || $0.value != $1.value }
        } else {
            keysChanged = true
        }
        if keysChanged {
            lastRawKeys = c.rawKeys
            rebuildKeySections(c.rawKeys)
            detectPresetAsync(c.rawKeys)
        }

        if lastRawAppRules != c.rawAppRules || lastRuleWorkspaceNames != c.workspaceNames {
            lastRawAppRules = c.rawAppRules
            lastRuleWorkspaceNames = c.workspaceNames
            let built = c.rawAppRules.enumerated().map {
                RuleDraft(index: $0.offset, $0.element.table ?? [:], names: c.workspaceNames)
            }
            cachedRules = built
            AppMetaCache.shared.warm(built.compactMap { $0.appID.isEmpty ? nil : $0.appID })
        }

        refreshSystemStatus()
    }

    private func rebuildKeySections(_ rawKeys: [(combo: String, value: TOMLValue)]) {
        var byGroup: [KeyGroup: [KeyRowModel]] = [:]
        for (idx, row) in rawKeys.enumerated() {
            let group = KeyGroup(action: row.value)
            let summary = KeyActionValue(row.value)?.summary ?? describeAction(row.value)
            let item = KeyRowModel(
                id: "\(idx)|\(row.combo)",
                combo: row.combo,
                symbols: ShortcutLabel.parseSymbols(row.combo),
                summary: summary,
                searchBlob: "\(row.combo)\n\(summary)".lowercased(),
                group: group,
                value: row.value
            )
            byGroup[group, default: []].append(item)
        }
        cachedKeySections = KeyGroup.allCases.compactMap { g in
            guard let rows = byGroup[g], !rows.isEmpty else { return nil }
            return KeyGroupSection(group: g, rows: rows)
        }
    }

    private func detectPresetAsync(_ rawKeys: [(combo: String, value: TOMLValue)]) {
        presetDetectGen &+= 1
        let gen = presetDetectGen
        statusQueue.async { [weak self] in
            let detected = KeyPreset.detect(from: rawKeys)
            DispatchQueue.main.async {
                guard let self, self.presetDetectGen == gen else { return }
                if self.activePreset != detected { self.activePreset = detected }
            }
        }
    }

    /// Reads TCC / `cfprefsd` / launch-agent status off `@MainActor`, coalescing rapid calls
    /// (`show()` + `didBecomeActive` + `GeneralPane.onAppear`) and updating `@Published` properties only on change.
    func refreshSystemStatus(force: Bool = false) {
        let now = nowNS()
        if !force, lastStatusRefreshNS != 0, now &- lastStatusRefreshNS < 500_000_000 { return }
        if statusRefreshInFlight {
            if force { statusRefreshAgain = true }
            return
        }
        statusRefreshInFlight = true
        lastStatusRefreshNS = now
        statusQueue.async { [weak self] in
            let snap = SystemShortcuts.readStatusSnapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.statusRefreshInFlight = false
                if self.accessibilityGranted != snap.accessibilityGranted { self.accessibilityGranted = snap.accessibilityGranted }
                if self.partialAccessibility != snap.partialAccessibility { self.partialAccessibility = snap.partialAccessibility }
                if self.macOSEdgeTiling != snap.macOSEdgeTiling { self.macOSEdgeTiling = snap.macOSEdgeTiling }
                if self.screenshotsRemapped != snap.screenshotsRemapped { self.screenshotsRemapped = snap.screenshotsRemapped }
                if self.hasScreenshotBackup != snap.hasScreenshotBackup { self.hasScreenshotBackup = snap.hasScreenshotBackup }
                if self.startAtLogin != snap.startAtLogin { self.startAtLogin = snap.startAtLogin }
                if self.statusRefreshAgain {
                    self.statusRefreshAgain = false
                    self.refreshSystemStatus(force: true)
                }
            }
        }
    }

    func reloadAfterWrite() {
        if let m = manager {
            _ = m.run(.reload)
        } else {
            refresh(Config.load(path: config.file, fallbackMod: fallbackMod, createIfMissing: false))
        }
    }

    func disableMacOSEdgeTiling() {
        if !SystemShortcuts.disableMacOSEdgeTiling() {
            error = "Couldn't update macOS window tiling preferences"
        } else {
            error = nil
        }
        refreshSystemStatus(force: true)
    }

    func remapScreenshots() {
        if !SystemShortcuts.remapScreenshotsForCommandPreset() {
            error = "Couldn't update macOS screenshot shortcuts"
        } else {
            error = nil
        }
        refreshSystemStatus(force: true)
    }

    func restoreScreenshots() {
        if !SystemShortcuts.restoreScreenshots() {
            error = "Couldn't restore macOS screenshot shortcuts"
        } else {
            error = nil
        }
        refreshSystemStatus(force: true)
    }

    /// Writes to the file and reloads now (sooner than the watcher).
    @discardableResult
    func set(_ changes: [(section: String, key: String, value: TOMLEdit.Value)]) -> Bool {
        pending?.cancel(); pending = nil
        var all = changes
        if let dc = draftColors, !changes.contains(where: { $0.section == "settings.border" && $0.key == "active_colors" }) {
            all.append(("settings.border", "active_colors", .strings(dc.map(\.hex))))
        }
        if let di = draftInactive, !changes.contains(where: { $0.section == "settings.border" && $0.key == "inactive_colors" }) {
            all.append(("settings.border", "inactive_colors", .strings(di.map(\.hex))))
        }
        draftColors = nil; draftInactive = nil
        if ConfigFile.set(all, in: config.file) {
            error = nil
            reloadAfterWrite()
            return true
        } else {
            error = "Couldn't write \(config.file)"
            return false
        }
    }
    @discardableResult
    func set(_ section: String, _ key: String, _ value: TOMLEdit.Value) -> Bool { set([(section, key, value)]) }

    /// Writes `[settings] native_dim` and removes any legacy `[settings.border] native_dim` so it can't shadow the setting.
    func setNativeDim(_ on: Bool) {
        pending?.cancel(); pending = nil
        let dc = draftColors, di = draftInactive
        draftColors = nil; draftInactive = nil
        let ok = ConfigFile.edit(config.file) { text in
            if let dc { text = TOMLEdit.set(text, section: "settings.border", key: "active_colors", to: .strings(dc.map(\.hex))) }
            if let di { text = TOMLEdit.set(text, section: "settings.border", key: "inactive_colors", to: .strings(di.map(\.hex))) }
            text = TOMLEdit.remove(text, section: "settings.border", key: "native_dim")
            text = TOMLEdit.set(text, section: "settings", key: "native_dim", to: .bool(on))
        }
        if ok { error = nil; reloadAfterWrite() } else { error = "Couldn't write \(config.file)" }
    }

    /// Debounced write, for continuous controls like color wells.
    func setSoon(_ changes: [(section: String, key: String, value: TOMLEdit.Value)], after: Double = 0.35) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.set(changes); self?.draftColors = nil; self?.draftInactive = nil }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: work)
    }

    var colors: [HexColor] { draftColors ?? config.borderColors }
    @Published var draftInactive: [HexColor]?
    var inactiveColors: [HexColor] { draftInactive ?? config.inactiveColors }

    func setInactiveColors(_ colors: [HexColor]) {
        draftInactive = colors
        setSoon([("settings.border", "inactive_colors", .strings(colors.map(\.hex)))])
    }

    func setColors(_ colors: [HexColor], soon: Bool) {
        let change = [("settings.border", "active_colors", TOMLEdit.Value.strings(colors.map(\.hex)))]
        if soon { draftColors = colors; setSoon(change) } else { draftColors = nil; set(change) }
    }

    func setStartAtLogin(_ on: Bool) {
        if !Service.setStartAtLogin(on) { error = on ? "Couldn't add the login item" : "Couldn't remove the login item" }
        startAtLogin = Service.installed
        // Invalidate any in-flight status snapshot taken before this toggle write so it can't revert the toggle.
        if statusRefreshInFlight { statusRefreshAgain = true } else { refreshSystemStatus(force: true) }
    }

    /// Bindings that write their key when set.
    func bool(_ section: String, _ key: String, _ get: KeyPath<Config, Bool>, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { [unowned self] in self.config[keyPath: get] },
                set: { [unowned self] in self.set(section, key, .bool($0 != inverted)) })
    }

    /// The shortcut being edited (nil: none; a draft with no original: new).
    @Published var editingKey: KeyDraft?

    /// Saves a shortcut, replacing its old entry and any other for the same keys.
    @discardableResult
    func saveKey(original: String?, combo: String, value: TOMLEdit.Value) -> Bool {
        let others = config.rawKeys.map(\.combo).filter {
            $0 != original && (original != nil || $0 != combo) && KeyCombo.same($0, combo)
        }
        let ok = ConfigFile.edit(config.file) { text in
            for o in others { text = TOMLEdit.remove(text, section: "keys", key: o) }
            text = TOMLEdit.rename(text, section: "keys", key: original ?? combo, to: combo, value: value)
        }
        if ok { error = nil; reloadAfterWrite() } else { error = "Couldn't write \(config.file)" }
        return ok
    }

    @discardableResult
    func deleteKey(_ combo: String) -> Bool {
        let ok = ConfigFile.edit(config.file, { $0 = TOMLEdit.remove($0, section: "keys", key: combo) })
        if ok { error = nil; reloadAfterWrite() } else { error = "Couldn't write \(config.file)" }
        return ok
    }

    func applyKeyPreset(_ preset: KeyPreset, adjustSystemShortcuts: Bool = false) {
        if ConfigFile.edit(config.file, { $0 = TOMLEdit.replaceSection($0, section: "keys", body: preset.tomlBody) }) {
            error = nil
            if adjustSystemShortcuts {
                if preset == .command {
                    _ = SystemShortcuts.remapScreenshotsForCommandPreset()
                } else {
                    _ = SystemShortcuts.restoreScreenshots()
                }
            }
            reloadAfterWrite()
            refreshSystemStatus(force: true)
        } else {
            error = "Couldn't write \(config.file)"
        }
    }

    /// Rewrites app_rules, one rule per line, keeping unknown fields.
    @discardableResult
    private func writeRules(_ rules: [[String: TOMLValue]]) -> Bool {
        let order = ["app_id", "app_name", "title_regex", "ax_role", "ax_subrole", "workspace", "floating", "focus"]
        return set("virtual_workspaces", "app_rules", .list(rules.map { TOMLEdit.Value(.table($0), keyOrder: order) }, multiline: true))
    }

    @discardableResult
    func saveRule(_ d: RuleDraft) -> Bool {
        var rules = config.rawAppRules.compactMap(\.table)
        if let i = d.index, rules.indices.contains(i) { rules[i] = d.table } else { rules.append(d.table) }
        return writeRules(rules)
    }

    @discardableResult
    func deleteRule(_ i: Int) -> Bool {
        var rules = config.rawAppRules.compactMap(\.table)
        guard rules.indices.contains(i) else { return false }
        rules.remove(at: i)
        return writeRules(rules)
    }

    nonisolated static func resolveWorkspaceIndex(_ v: TOMLValue?, names: [String]) -> Int? {
        guard let v else { return nil }
        if let n = v.number { return Int(n) }
        if let s = v.string {
            if let i = names.firstIndex(of: s) { return i }
            if let n = Int(s), n >= 1 { return n - 1 }
        }
        return nil
    }

    /// Writes per-workspace layouts as workspace_rules, keeping other fields.
    func setLayout(_ mode: LayoutMode, workspace i: Int) {
        var rules = config.rawWorkspaceRules.compactMap(\.table)
        let index = rules.firstIndex { Self.resolveWorkspaceIndex($0["workspace"], names: config.workspaceNames) == i }
        let name = mode == .master ? "master_stack" : "bsp"
        if let index { rules[index]["layout"] = .string(name) }
        else { rules.append(["workspace": .number(Double(i)), "layout": .string(name)]) }
        // A dwindle-only rule is the default: drop it.
        rules.removeAll { $0.keys.sorted() == ["layout", "workspace"] && $0["layout"]?.string == "bsp" }
        set("virtual_workspaces", "workspace_rules",
            .list(rules.map { TOMLEdit.Value(.table($0), keyOrder: ["workspace", "layout"]) }, multiline: !rules.isEmpty))
    }
}

// MARK: - Window

private struct SettingsView: View {
    @ObservedObject var nav: SettingsNavModel
    let model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: Binding(get: { nav.pane }, set: { if let p = $0, nav.pane != p { nav.pane = p } })) { pane in
                Label {
                    Text(pane.title)
                } icon: {
                    Image(systemName: pane.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(pane.tint.gradient))
                }
                .tag(pane)
                .padding(.vertical, 2)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            VStack(spacing: 0) {
                pane
                if let e = nav.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).font(.callout).padding(10)
                }
            }
        }
        .onChange(of: nav.pane) { newPane in
            DispatchQueue.main.async { SettingsWindow.shared.paneChanged(newPane) }
        }
        .sheet(item: $nav.pendingPreset) { preset in
            PresetConfirmSheet(preset: preset, model: model)
        }
    }

    @ViewBuilder private var pane: some View {
        switch nav.pane {
        case .general: GeneralPane(model: model)
        case .appearance: AppearancePane(model: model)
        case .layout: LayoutPane(model: model)
        case .workspaces: WorkspacesPane(model: model)
        case .keys: KeysPane(model: model)
        case .rules: RulesPane(model: model)
        case .file: FilePane(model: model)
        case .about: AboutPane(model: model)
        }
    }
}

// MARK: - Panes

private struct GeneralPane: View {
    @ObservedObject var model: SettingsModel
    private var c: Config { model.config }

    var body: some View {
        Form {
            Section("Setup") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accessibility permission")
                        Text(model.accessibilityGranted
                             ? "Allowed for all applications."
                             : model.partialAccessibility
                                ? "Only allowed for some applications. Choose “All Applications” for Miter in System Settings."
                                : "Required for Miter to move, resize, and watch windows.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.accessibilityGranted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.callout)
                    } else {
                        Button("Open System Settings…") { SystemShortcuts.openAccessibilitySettings() }
                    }
                }
                Toggle(isOn: Binding(get: { model.startAtLogin }, set: { model.setStartAtLogin($0) })) {
                    Text("Start Miter at login")
                    Text("Runs as a login item and restarts automatically if it ever exits unexpectedly.")
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS built-in edge tiling")
                        Text(model.macOSEdgeTiling
                             ? "Turn off so dragging tiles near screen edges doesn't fight Miter."
                             : "Off (won't interfere with Miter).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.macOSEdgeTiling {
                        Button("Turn Off") { model.disableMacOSEdgeTiling() }
                    } else {
                        Label("Off", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.callout)
                    }
                }
            }
            Section("Shortcut Scheme") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.activePreset?.title ?? "Custom Shortcuts")
                        Text(model.activePreset?.subtitle ?? "\(c.rawKeys.count) custom bindings in config.toml.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu("Change Scheme") {
                        ForEach(KeyPreset.allCases) { preset in
                            Button {
                                model.pendingPreset = preset
                            } label: {
                                Text(preset.title)
                                Text(preset.subtitle)
                            }
                        }
                    }
                    .fixedSize()
                }
                if model.activePreset == .command || model.screenshotsRemapped || model.hasScreenshotBackup {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("macOS screenshot shortcuts")
                            Text(model.screenshotsRemapped
                                 ? "Remapped to ⌘⌥3–5 (file) and ⌘⌃⌥3–4 (clipboard) so ⌘⇧3–5 stay free for Miter."
                                 : "Using standard ⌘⇧3–5 / ⌘⌃⇧3–4 (conflicts with Command-scheme workspace moves).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.screenshotsRemapped {
                            Button("Restore Defaults") { model.restoreScreenshots() }
                        } else {
                            Button("Remap to ⌘⌥3–5") { model.remapScreenshots() }
                        }
                    }
                }
            }
            Section("Focus & Pointer") {
                Toggle(isOn: model.bool("settings", "focus_follows_mouse", \.focusFollowsMouse)) {
                    Text("Focus follows mouse")
                    Text("The window under the pointer receives keyboard focus.")
                }
                Picker(selection: Binding(get: { c.mouseFollowsFocus },
                                          set: { model.set("settings", "mouse_follows_focus", .string($0.rawValue)) })) {
                    Text("Off").tag(Config.MouseFollowsFocus.off)
                    Text("Between displays").tag(Config.MouseFollowsFocus.monitors)
                    Text("Every window").tag(Config.MouseFollowsFocus.always)
                } label: {
                    Text("Move pointer when focus changes")
                    Text("Keeps scrolling and context menus on the display you switch to.")
                }
                Toggle(isOn: model.bool("settings", "trackpad_gestures", \.trackpadGestures)) {
                    Text("Trackpad workspace swipes (opt-in)")
                    Text("Swipe horizontally on the trackpad to switch Miter workspaces.")
                }
                if c.trackpadGestures {
                    Picker("Swipe finger count", selection: Binding(
                        get: { c.trackpadGestureFingers },
                        set: { model.set("settings", "trackpad_gesture_fingers", .number(Double($0))) }
                    )) {
                        Text("3 fingers").tag(3)
                        Text("4 fingers").tag(4)
                        Text("5 fingers").tag(5)
                    }
                    Text("macOS Mission Control also uses 3- and 4-finger swipes. If they overlap, choose 5 fingers or adjust Mission Control in System Settings → Trackpad.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshSystemStatus() }
    }
}

private struct AppearancePane: View {
    @ObservedObject var model: SettingsModel
    private var c: Config { model.config }

    var body: some View {
        Form {
            Section {
                DesktopPreview(config: c, colors: model.colors, inactive: c.inactiveBorder ? model.inactiveColors : nil)
                    .frame(height: 210)
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            } footer: {
                Text("Live borders and dimming step aside while Settings is active.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Border") {
                Toggle("Border around the focused window", isOn: model.bool("settings.border", "enabled", \.border))
                Group {
                    NumberRow(label: "Width", value: c.borderWidth, range: 1...10, step: 1, unit: "px") {
                        model.set("settings.border", "width", .number($0))
                    }
                    Toggle("Match window corners", isOn: Binding(get: { c.borderRadius == nil },
                                                                  set: { model.set("settings.border", "radius", $0 ? .string("auto") : .number(16)) }))
                    if let radius = c.borderRadius {
                        NumberRow(label: "Corner radius", value: radius, range: 0...24, step: 1, unit: "px") {
                            model.set("settings.border", "radius", .number($0))
                        }
                    }
                    LabeledContent("Colors") {
                        HStack(spacing: 8) {
                            ForEach(Array(model.colors.enumerated()), id: \.offset) { i, color in
                                ColorPicker("", selection: Binding(
                                    get: { color.swiftUI },
                                    set: {
                                        var cs = model.colors
                                        guard cs.indices.contains(i) else { return }
                                        cs[i] = HexColor($0)
                                        model.setColors(cs, soon: true)
                                    }),
                                    supportsOpacity: true).labelsHidden()
                                .accessibilityLabel("Border color stop \(i + 1)")
                            }
                            Button { if let last = model.colors.last { model.setColors(model.colors + [last], soon: false) } } label: { Image(systemName: "plus") }
                                .disabled(model.colors.count >= 4).buttonStyle(.borderless).help("Add a color stop")
                                .accessibilityLabel("Add a color stop")
                            Button { model.setColors(Array(model.colors.dropLast()), soon: false) } label: { Image(systemName: "minus") }
                                .disabled(model.colors.count <= 1).buttonStyle(.borderless).help("Remove the last color stop")
                                .accessibilityLabel("Remove the last color stop")
                        }
                    }
                    NumberRow(label: "Gradient angle", value: c.borderAngle, range: 0...360, step: 15, unit: "°") {
                        model.set("settings.border", "angle", .number($0))
                    }
                    Toggle("Outer glow", isOn: Binding(
                        get: { c.borderGlowRadius > 0.1 },
                        set: { model.set("settings.border", "glow_radius", .number($0 ? max(1, model.lastBorderGlow) : 0)) }
                    ))
                    if c.borderGlowRadius > 0.1 {
                        NumberRow(label: "Glow radius", value: c.borderGlowRadius, range: 1...20, step: 1, unit: "px") {
                            model.lastBorderGlow = $0
                            model.set("settings.border", "glow_radius", .number($0))
                        }
                        NumberRow(label: "Glow opacity", value: (c.borderGlowOpacity * 100).rounded(), range: 5...100, step: 5, unit: "%") {
                            model.set("settings.border", "glow_opacity", .number(($0 / 100 * 100).rounded() / 100))
                        }
                    }
                    Toggle("Border around the other windows", isOn: model.bool("settings.border", "inactive_enabled", \.inactiveBorder))
                    LabeledContent("Other windows' color") {
                        ColorPicker("", selection: Binding(get: { model.inactiveColors[0].swiftUI },
                                                           set: { model.setInactiveColors([HexColor($0)]) }),
                                    supportsOpacity: true).labelsHidden()
                        .accessibilityLabel("Other windows' border color")
                    }
                    .disabled(!c.inactiveBorder)
                    LabeledContent("Presets") {
                        HStack(spacing: 10) {
                            ForEach(BorderPreset.all, id: \.name) { p in
                                Button { model.setColors(p.colors, soon: false) } label: {
                                    Capsule().fill(LinearGradient(colors: p.colors.map(\.swiftUI), startPoint: .leading, endPoint: .trailing))
                                        .frame(width: 36, height: 16)
                                        .overlay(Capsule().strokeBorder(.primary.opacity(model.colors == p.colors ? 0.8 : 0.15), lineWidth: 1.5))
                                }
                                .buttonStyle(.plain).help(p.name)
                                .accessibilityLabel("Color preset \(p.name)")
                                .accessibilityAddTraits(model.colors == p.colors ? [.isSelected] : [])
                            }
                        }
                    }
                }
                .disabled(!c.border)
            }
            Section("Inactive Window Dimming") {
                Toggle(isOn: Binding(
                    get: { c.dimInactive > 0.005 },
                    set: { model.set("settings", "dim_inactive", .number($0 ? max(0.01, model.lastDimInactive) : 0)) }
                )) {
                    Text("Dim unfocused windows")
                    Text("Subtly darkens other visible tiles so the focused window stands out.")
                }
                if c.dimInactive > 0.005 {
                    NumberRow(label: "Dimming strength", value: (c.dimInactive * 100).rounded(), range: 1...60, step: 1, unit: "%") {
                        let v = ($0 / 100 * 100).rounded() / 100
                        model.lastDimInactive = v
                        model.set("settings", "dim_inactive", .number(v))
                    }
                    Toggle(isOn: Binding(get: { c.nativeDim }, set: { model.setNativeDim($0) })) {
                        Text("Built-in window dimming")
                        Text("Dims unfocused windows directly instead of placing dark overlay windows over them.")
                    }
                }
            }
            Section("Gaps") {
                NumberRow(label: "Between windows", value: c.innerGap, range: 0...40, step: 1, unit: "px") { v in
                    model.set([("settings.layout.gaps.inner", "horizontal", .number(v)),
                               ("settings.layout.gaps.inner", "vertical", .number(v))])
                }
                NumberRow(label: "Screen edges", value: c.outerGap, range: 0...40, step: 1, unit: "px") { v in
                    model.set(["top", "left", "bottom", "right"].map { ("settings.layout.gaps.outer", $0, .number(v)) })
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct LayoutPane: View {
    @ObservedObject var model: SettingsModel
    @State private var playing = false
    private var c: Config { model.config }

    var body: some View {
        Form {
            Section("Animation") {
                Toggle("Animate windows", isOn: model.bool("settings", "animate", \.animate))
                Group {
                    Toggle(isOn: model.bool("settings", "animate_resizes", \.animateResizes)) {
                        Text("Animate window resizes")
                        Text("Off snaps resizes in one step while keeping smooth window moves.")
                    }
                    Picker(selection: Binding(
                        get: { c.workspaceTransition.rawValue },
                        set: { model.set("settings", "workspace_transition", .string($0)) }
                    )) {
                        Text("Off").tag("none")
                        Text("Slide & fade").tag("slidefade")
                        Text("Fade").tag("fade")
                        Text("Slide").tag("slide")
                    } label: {
                        Text("Workspace transition")
                        if model.transformAvailable {
                            Text("Also turns on a separate virtual space for each workspace.")
                        } else {
                            Text("Separate workspace spaces are unavailable on this Mac, so workspace transitions are inactive.")
                        }
                    }
                    NumberRow(label: "Duration", value: c.animationDuration, range: 0.05...1.0, step: 0.01, unit: "s", decimals: 2) {
                        model.set("settings", "animation_duration", .number($0))
                    }
                    .disabled(c.animationSpring != nil)
                    Picker("Curve", selection: Binding(get: { c.animationCurveName },
                                                       set: { model.set("settings", "animation_curve", .string($0)) })) {
                        ForEach(CubicBezier.presets, id: \.name) { Text($0.title).tag($0.name) }
                        Text("Apple Spring").tag("spring")
                        Text("Smooth Spring").tag("spring_smooth")
                        Text("Bouncy Spring").tag("spring_bouncy")
                        if c.animationCurveName == "custom" { Text("Custom (from the file)").tag("custom") }
                    }
                    HStack(alignment: .center, spacing: 16) {
                        CurveGraph(curve: c.animationCurve).frame(width: 120, height: 90)
                        VStack(alignment: .leading, spacing: 10) {
                            GeometryReader { g in
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(LinearGradient(colors: model.colors.map(\.swiftUI), startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 34, height: 24)
                                    .offset(x: playing ? g.size.width - 34 : 0)
                            }
                            .frame(height: 24)
                            Button("Play") {
                                playing = false
                                DispatchQueue.main.async {
                                    if let sp = c.animationSpring {
                                        withAnimation(.spring(response: sp.response, dampingFraction: sp.dampingRatio)) { playing = true }
                                    } else {
                                        let b = c.animationCurve
                                        let dur = max(0.05, c.animationDuration)
                                        withAnimation(.timingCurve(b.x1, b.y1, b.x2, b.y2, duration: dur)) { playing = true }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    Toggle(isOn: model.bool("settings", "gpu_translations", \.gpuTranslations)) {
                        Text("GPU swap translations")
                        Text("Hardware-composited equal-size swaps when virtual space support is available.")
                    }
                    Toggle(isOn: model.bool("settings", "scratchpad_animation", \.scratchpadAnimation)) {
                        Text("Scratchpad slide animation")
                        Text("Smooth GPU slide and fade for the scratchpad when virtual space support is available.")
                    }
                    Toggle(isOn: model.bool("settings", "close_animation", \.closeAnimation)) {
                        Text("Close pop-out animation")
                        Text("Brief shrink and fade before closing a window (requires virtual space support).")
                    }
                }
                .disabled(!c.animate)
            }
            Section("Master and stack") {
                NumberRow(label: "Master width", value: c.masterRatio * 100, range: 20...80, step: 1, unit: "%") {
                    model.set("settings.layout", "master_ratio", .number(($0 / 100 * 1000).rounded() / 1000))
                }
                NumberRow(label: "Stack offset", value: c.stackOffset, range: 0...80, step: 1, unit: "px") {
                    model.set("settings.layout.stack", "stack_offset", .number($0))
                }
            }
            Section {
                Toggle(isOn: model.bool("settings", "floating_on_top", \.floatingOnTop)) {
                    Text("Keep floating windows on top")
                    if !model.floatSpaceAvailable {
                        Text("Currently inactive on this Mac. Your setting is kept and applies where supported.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Keeps floating windows above tiled windows.")
                    }
                }
                .disabled(!model.floatSpaceAvailable)
                Toggle(isOn: model.bool("settings", "clip_self_resizing", \.clipSelfResizing)) {
                    Text("Clip self-resizing tiles")
                    Text("Hard-clips tiles that resize themselves to their exact tile bounds.")
                }
            } header: {
                Text("Compositor Effects")
            } footer: {
                if !model.compositorAvailable {
                    Text("Separate virtual spaces are unavailable on this Mac, so Space-based effects are saved to your config file and apply automatically on macOS versions that allow them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct WorkspacesPane: View {
    @ObservedObject var model: SettingsModel
    private var c: Config { model.config }

    var body: some View {
        Form {
            Section {
                Stepper(value: Binding(get: { c.workspaceCount },
                                       set: { model.set("virtual_workspaces", "default_workspace_count", .number(Double($0))) }), in: 1...20) {
                    Text("Workspaces: \(c.workspaceCount)")
                    Text(c.workspaceCount > 10
                         ? "Takes effect when Miter restarts. Workspaces 11–\(c.workspaceCount) have no default number shortcuts — bind them in Keyboard Shortcuts."
                         : "Takes effect when Miter restarts.")
                }
                Toggle(isOn: model.bool("virtual_workspaces", "workspace_auto_back_and_forth", \.backAndForth)) {
                    Text("Back and forth")
                    Text("Switching to the workspace that's showing goes back to the previous one.")
                }
                Toggle("Next and previous wrap around", isOn: model.bool("virtual_workspaces", "prevent_wrapping", \.wrapWorkspaces, inverted: true))
                Stepper(value: Binding(get: { min(c.menuBarPersistent, c.workspaceCount) },
                                       set: { model.set("settings.ui.menu_bar", "persistent_workspaces", .number(Double($0))) }), in: 0...c.workspaceCount) {
                    Text(c.menuBarPersistent == 0 ? "Menu bar: workspaces with windows" : "Menu bar: always show 1–\(min(c.menuBarPersistent, c.workspaceCount))")
                    Text("Plus any other workspace with windows. Empty ones are dimmed.")
                }
            }
            Section("Window Hiding") {
                Toggle(isOn: model.bool("settings", "hide_apps", \.hideApps)) {
                    Text("Hide off-workspace apps")
                    Text("Applies only when private Spaces are unavailable or disabled. Off keeps off-workspace windows available in Zoom and screen-share pickers (apps that refuse to park cleanly still hide automatically).")
                }
                Toggle(isOn: model.bool("settings", "hide_in_space", \.hideInSpace)) {
                    Text("Hide in a separate virtual space")
                    if model.compositorAvailable {
                        Text("Takes effect when Miter restarts. Falls back automatically when unavailable.")
                    } else {
                        Text("Virtual space support is inactive on this Mac. Your setting is kept. Takes effect when Miter restarts.")
                    }
                }
                Toggle(isOn: Binding(
                    get: { c.workspaceSpaces || c.workspaceTransition != .none },
                    set: { on in
                        if on {
                            model.set("settings", "workspace_spaces", .bool(true))
                        } else {
                            model.set([
                                ("settings", "workspace_spaces", .bool(false)),
                                ("settings", "workspace_transition", .string("none")),
                            ])
                        }
                    }
                )) {
                    Text("Dedicated virtual space per workspace")
                    Text("Opt-in: keeps each workspace in its own virtual space. Some apps (like Chromium) expect the main macOS Space for popups.")
                }
            }
            Section {
                Picker(selection: Binding(get: { c.menuBarDisplays },
                                          set: { model.set("settings.ui.menu_bar", "multi_display", .string($0.rawValue)) })) {
                    Text("Each display its own").tag(Config.BarDisplays.perDisplay)
                    Text("Display in use only").tag(Config.BarDisplays.focused)
                } label: {
                    Text("Menu bar with several displays")
                    Text("Each display has its own independent 1–\(c.workspaceCount) workspaces.")
                }
            } header: {
                Text("Displays")
            }
            Section {
                ForEach(0..<c.workspaceCount, id: \.self) { i in
                    HStack(spacing: 12) {
                        Text("\(i + 1)")
                            .font(.system(.callout, design: .rounded).weight(.semibold)).monospacedDigit()
                            .frame(width: 26, height: 22)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quaternary))
                        NameField(index: i, names: c.workspaceNames) { names in
                            model.set("virtual_workspaces", "workspace_names", .strings(names))
                        }
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity)
                        Picker("", selection: Binding(get: { c.workspaceLayouts[i] ?? .dwindle },
                                                      set: { model.setLayout($0, workspace: i) })) {
                            Image(systemName: "square.split.bottomrightquarter").help("Dwindle").tag(LayoutMode.dwindle)
                            Image(systemName: "sidebar.left").help("Master and stack").tag(LayoutMode.master)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 90)
                        .accessibilityLabel("Workspace \(i + 1) layout")
                    }
                }
            } header: {
                Text("Names and starting layouts")
            } footer: {
                Text("Names: app rules can refer to a workspace by its name (saves when you leave the field or press Return). Layout: dwindle or master and stack; cycle_layout switches it while you work.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct KeysPane: View {
    @ObservedObject var model: SettingsModel
    @State private var search = ""

    private var filteredSections: [KeyGroupSection] {
        guard !search.isEmpty else { return model.cachedKeySections }
        let needle = search.lowercased()
        return model.cachedKeySections.compactMap { section in
            let hits = section.rows.filter { $0.searchBlob.contains(needle) }
            return hits.isEmpty ? nil : KeyGroupSection(group: section.group, rows: hits)
        }
    }

    var body: some View {
        let sections = filteredSections
        List {
            if search.isEmpty {
                Section("Shortcut Scheme") {
                    ForEach(KeyPreset.allCases) { preset in
                        let current = model.activePreset == preset
                        Button {
                            model.pendingPreset = preset
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: current ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(current ? Color.accentColor : Color.secondary.opacity(0.45))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.title).foregroundStyle(.primary)
                                    Text(preset.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if current {
                                    Text("Active").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if model.activePreset == nil {
                        HStack(spacing: 10) {
                            Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(.secondary.opacity(0.45))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Custom").foregroundStyle(.primary)
                                Text("Shortcuts differ from the built-in schemes (for example, individual customizations).").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("Current").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } else if sections.isEmpty {
                Section {
                    Text("No shortcuts match “\(search)”.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(sections) { section in
                Section(section.group.title) {
                    ForEach(section.rows) { row in
                        Button { model.editingKey = KeyDraft(original: row.combo, value: row.value) } label: {
                            HStack {
                                ShortcutLabel(symbols: row.symbols)
                                Spacer()
                                Text(row.summary).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Edit…") { model.editingKey = KeyDraft(original: row.combo, value: row.value) }
                            Button("Delete", role: .destructive) { model.deleteKey(row.combo) }
                        }
                    }
                }
            }
            Section {
                Text("\(model.config.rawKeys.count) shortcuts in [keys]. Click any shortcut to edit, or pick a scheme above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .searchable(text: $search, placement: .toolbar, prompt: "Search shortcuts")
        .toolbar {
            Button { model.editingKey = KeyDraft(original: nil, value: nil) } label: { Label("Add Shortcut", systemImage: "plus") }
                .help("Add a shortcut")
        }
        .sheet(item: $model.editingKey) { draft in
            KeyEditor(draft: draft, model: model)
        }
    }
}

/// Confirmation sheet for applying a shortcut preset, with optional macOS screenshot remapping/restoration.
private struct PresetConfirmSheet: View {
    let preset: KeyPreset
    @ObservedObject var model: SettingsModel
    @State private var adjustSystem = true

    private var offersRemap: Bool { preset == .command && !model.screenshotsRemapped }
    private var offersRestore: Bool { preset != .command && (model.screenshotsRemapped || model.hasScreenshotBackup) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Apply \(preset.title)?").font(.headline)
            Text(preset.confirmMessage).font(.callout).foregroundStyle(.secondary)
            if offersRemap {
                Toggle(isOn: $adjustSystem) {
                    Text("Remap macOS screenshot shortcuts to ⌘⌥3–5 & ⌘⌃⌥3–4")
                    Text("Frees ⌘⇧3–5 and ⌘⌃⇧3–4 for Miter workspaces. Applies immediately and saves a backup so you can restore later.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } else if offersRestore {
                Toggle(isOn: $adjustSystem) {
                    Text("Restore macOS screenshot shortcuts (⌘⇧3–5 & ⌘⌃⇧3–4)")
                    Text("Reverts the remapped screenshot hotkeys back to your saved macOS settings immediately.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.pendingPreset = nil }.keyboardShortcut(.cancelAction)
                Button("Apply Scheme") {
                    model.applyKeyPreset(preset, adjustSystemShortcuts: (offersRemap || offersRestore) && adjustSystem)
                    model.pendingPreset = nil
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
        .padding(20)
        .frame(width: 470)
    }
}

/// A shortcut being edited; unknown actions keep their value.
struct KeyDraft: Identifiable {
    let id = UUID()
    var original: String?
    var combo: String
    var action: KeyActionValue
    var unknown: TOMLValue?

    init(original: String?, value: TOMLValue?) {
        self.original = original
        combo = original ?? ""
        if let value, let a = KeyActionValue(value) { action = a } else { action = KeyActionValue(); unknown = value }
    }
}

private struct KeyEditor: View {
    @State var draft: KeyDraft
    @ObservedObject var model: SettingsModel

    private var conflict: (combo: String, value: TOMLValue)? {
        model.config.rawKeys.first { $0.combo != draft.original && !draft.combo.isEmpty && KeyCombo.same($0.combo, draft.combo) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.original == nil ? "New Shortcut" : "Edit Shortcut").font(.headline)
                Spacer()
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    LabeledContent("Keys") { ShortcutRecorder(combo: $draft.combo) }
                    if let c = conflict {
                        Label("Replaces \(c.combo): \(KeyActionValue(c.value)?.summary ?? describeAction(c.value))", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(.callout)
                    }
                }
                Section("Action") {
                    if let u = draft.unknown {
                        Text("This shortcut's action isn't one Miter recognizes (\(describeAction(u))). It is kept as-is unless you pick another action below.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Picker("Do", selection: Binding(get: { draft.unknown != nil ? "" : draft.action.name }, set: { newName in
                        guard !newName.isEmpty else { return }
                        draft.action.name = newName
                        draft.action.wrapAround = nil
                        if newName != "focus_display", !["left", "right", "up", "down"].contains(draft.action.direction) {
                            draft.action.direction = "left"
                        }
                        draft.unknown = nil
                    })) {
                        if draft.unknown != nil {
                            Text("Keep current action").tag("")
                        }
                        ForEach(KeyGroup.allCases, id: \.self) { g in
                            let actions = KeyAction.all.filter { KeyGroup(action: .string($0.name)) == g }
                            if !actions.isEmpty {
                                Section(g.title) { ForEach(actions) { Text($0.title).tag($0.name) } }
                            }
                        }
                    }
                    ArgEditor(value: $draft.action, workspaceCount: model.config.workspaceCount)
                        .disabled(draft.unknown != nil)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let o = draft.original {
                    Button("Delete Shortcut", role: .destructive) {
                        if model.deleteKey(o) { model.editingKey = nil }
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.editingKey = nil }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    let value = draft.unknown.map { TOMLEdit.Value($0) } ?? draft.action.toml
                    if model.saveKey(original: draft.original, combo: draft.combo, value: value) {
                        model.editingKey = nil
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.combo.isEmpty
                          || (draft.unknown != nil && draft.original != nil && draft.combo == draft.original)
                          || (draft.unknown == nil && draft.action.action?.arg == .command && KeyActionValue.shellSplit(draft.action.command).isEmpty)
                          || (draft.unknown == nil && draft.action.action?.arg == .app && draft.action.app.trimmingCharacters(in: .whitespaces).isEmpty))
            }
            .padding(20)
        }
        .frame(width: 540, height: 500)
    }
}

/// The argument controls for the chosen action.
private struct ArgEditor: View {
    @Binding var value: KeyActionValue
    let workspaceCount: Int

    var body: some View {
        switch value.action?.arg ?? .none {
        case .none:
            EmptyView()
        case .direction:
            Picker("Direction", selection: $value.direction) {
                Image(systemName: "arrow.left").tag("left")
                Image(systemName: "arrow.down").tag("down")
                Image(systemName: "arrow.up").tag("up")
                Image(systemName: "arrow.right").tag("right")
                if value.name == "focus_display" || value.name == "swap_workspaces_with_display" {
                    Text("Next").tag("next")
                    Text("Previous").tag("prev")
                }
            }
            .pickerStyle(.segmented)
        case .workspace:
            workspacePicker
            displayTargetPicker
        case .moveToWorkspace:
            workspacePicker
            displayTargetPicker
            Toggle("Go there with it", isOn: $value.follow)
        case .skipEmpty:
            Toggle("Skip empty workspaces", isOn: $value.skipEmpty)
        case .axis:
            Picker("Direction", selection: $value.axis) {
                Text("Horizontally").tag("horizontal")
                Text("Vertically").tag("vertical")
            }
            .pickerStyle(.segmented)
        case .amount:
            Stepper(value: $value.amount, in: -400...400, step: 25) {
                Text("By \(Int(value.amount)) px")
            }
        case .command:
            TextField("Command", text: $value.command, prompt: Text("open -a \"Visual Studio Code\""))
                .font(.body.monospaced())
            Text("Runs as you'd type it in a shell, without the shell: a program and its arguments, quoted where they contain spaces.")
                .font(.caption).foregroundStyle(.secondary)
        case .app:
            TextField("App", text: $value.app, prompt: Text("default_browser, or a bundle ID"))
            Text("default_browser, or an app's bundle ID (e.g. com.mitchellh.ghostty). Miter presses its File › New Window.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var workspacePicker: some View {
        Picker("Workspace", selection: $value.workspace) {
            ForEach(0..<max(workspaceCount, value.workspace + 1), id: \.self) { Text("\($0 + 1)").tag($0) }
        }
    }

    private var displayTargetPicker: some View {
        let cur = value.display ?? ""
        let standard = ["", "next", "prev", "left", "right", "up", "down", "builtin"]
        return Picker("Display", selection: Binding(get: { cur }, set: { value.display = $0.isEmpty ? nil : $0 })) {
            Text("Current display").tag("")
            Text("Other / Next display").tag("next")
            Text("Previous display").tag("prev")
            Text("Left").tag("left")
            Text("Right").tag("right")
            Text("Up").tag("up")
            Text("Down").tag("down")
            Text("Built-in").tag("builtin")
            if !standard.contains(cur) { Text(cur).tag(cur) }
        }
    }
}

/// Records a key combination; Miter's shortcuts pause while it listens.
private struct ShortcutRecorder: View {
    @Binding var combo: String
    @State private var recording = false
    @State private var monitor: Any?
    @State private var hint: String?

    var body: some View {
        HStack(spacing: 8) {
            Button { recording ? stop() : start() } label: {
                Group {
                    if recording {
                        Text(hint ?? "Press keys…").foregroundStyle(.secondary)
                    } else if combo.isEmpty {
                        Text("Record Shortcut").foregroundStyle(.secondary)
                    } else {
                        ShortcutLabel(combo: combo)
                    }
                }
                .frame(minWidth: 160, minHeight: 22)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(recording ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: recording ? 2 : 1))
            }
            .buttonStyle(.plain)
            if recording { Text("Esc cancels").font(.caption).foregroundStyle(.secondary) }
        }
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    }

    private func start() {
        recording = true
        hint = nil
        Hotkeys.paused = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { e in
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if e.type == .flagsChanged {
                hint = mods.isEmpty ? nil : ShortcutLabel.symbols(mods) + "…"
                return e
            }
            if e.keyCode == UInt16(kVK_Escape) && mods.isEmpty { stop(); return nil }
            let isFunctionKey = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                                 kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12].contains(Int(e.keyCode))
            if mods.isEmpty && !isFunctionKey { hint = "Add a modifier (⌘ ⌥ ⌃ ⇧)"; return nil }
            if let text = KeyCombo.text(keyCode: Int(e.keyCode), flags: mods) {
                combo = text
                stop()
            } else {
                hint = "That key can't be used"
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        Hotkeys.paused = false
    }
}

private struct RulesPane: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var meta = AppMetaCache.shared
    @State private var search = ""
    private var editing: RuleDraft? {
        get { model.editingRule }
        nonmutating set { model.editingRule = newValue }
    }

    var body: some View {
        let _ = meta.version
        let rows = model.cachedRules.filter { d in
            search.isEmpty || d.displayName.localizedCaseInsensitiveContains(search)
                || d.appID.localizedCaseInsensitiveContains(search)
                || d.appName.localizedCaseInsensitiveContains(search)
                || d.title.localizedCaseInsensitiveContains(search)
        }
        List {
            Section {
                if rows.isEmpty {
                    Text(search.isEmpty ? "No app rules yet. Click + to add one." : "No rules match “\(search)”.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(rows, id: \.index) { d in
                    Button { editing = d } label: {
                        HStack(spacing: 12) {
                            AppIcon(bundleID: d.appID, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.displayName).foregroundStyle(.primary)
                                if !d.title.isEmpty { Text("Title matches \(d.title)").font(.caption).foregroundStyle(.secondary) }
                                if d.isDialogRule { Text("Dialogs are floated already").font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                if d.floating { Chip(text: "Floating", symbol: "macwindow.on.rectangle") }
                                if let ws = d.workspace { Chip(text: "Workspace \(ws + 1)" + (d.focus ? ", switch" : ""), symbol: "square.grid.3x2") }
                            }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Edit…") { editing = d }
                        if let i = d.index {
                            Button("Delete", role: .destructive) { model.deleteRule(i) }
                        }
                    }
                }
            } header: {
                let count = model.config.rawAppRules.count
                Text(count == 1 ? "1 rule" : "\(count) rules")
            } footer: {
                Text("A rule matches an app (and optionally a window title) and makes its windows float, or opens them on a workspace. Rules are written to app_rules in the config file.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .searchable(text: $search, placement: .toolbar, prompt: "Search rules")
        .toolbar {
            Button { editing = RuleDraft(index: nil, [:], names: model.config.workspaceNames) } label: {
                Label("Add Rule", systemImage: "plus")
            }
            .help("Add an app rule")
        }
        .sheet(item: $model.editingRule) { draft in
            RuleEditor(draft: draft, workspaceCount: model.config.workspaceCount, names: model.config.workspaceNames,
                       onSave: { if model.saveRule($0) { editing = nil } },
                       onDelete: { if let i = $0.index { if model.deleteRule(i) { editing = nil } } else { editing = nil } },
                       onCancel: { editing = nil })
        }
    }
}

/// An app rule being edited; unknown fields are kept in `extra`.
struct RuleDraft: Identifiable {
    let id = UUID()
    var index: Int?
    var appID = ""
    var appName = ""
    var title = ""
    var floating = false
    var workspace: Int?
    var focus = false
    var extra: [String: TOMLValue] = [:]

    init(index: Int?, _ t: [String: TOMLValue], names: [String] = []) {
        self.index = index
        appID = t["app_id"]?.string ?? ""
        appName = t["app_name"]?.string ?? ""
        title = t["title_regex"]?.string ?? ""
        floating = t["floating"]?.bool ?? false
        workspace = SettingsModel.resolveWorkspaceIndex(t["workspace"], names: names)
        focus = t["focus"]?.bool ?? false
        extra = t.filter { !["app_id", "app_name", "title_regex", "floating", "workspace", "focus"].contains($0.key) }
        if t["workspace"] != nil, workspace == nil { extra["workspace"] = t["workspace"] }   // unresolved named workspace
    }

    var isDialogRule: Bool { appID.isEmpty && appName.isEmpty && (extra["ax_role"] != nil || extra["ax_subrole"] != nil) }

    @MainActor var displayName: String {
        if !appID.isEmpty, let name = AppMetaCache.shared.displayName(for: appID) { return name }
        if !appName.isEmpty { return appName }
        if !appID.isEmpty { return appID }
        if let r = extra["ax_subrole"]?.string { return "Windows with subrole \(r)" }
        if let r = extra["ax_role"]?.string { return "Windows with role \(r)" }
        return "New rule"
    }

    var table: [String: TOMLValue] {
        var t = extra
        if !appID.isEmpty { t["app_id"] = .string(appID) }
        if !appName.isEmpty { t["app_name"] = .string(appName) }
        if !title.isEmpty { t["title_regex"] = .string(title) }
        if let workspace { t["workspace"] = .number(Double(workspace)) }
        if floating { t["floating"] = .bool(true) }
        if focus, workspace != nil { t["focus"] = .bool(true) }
        return t
    }

    var valid: Bool { (!appID.isEmpty || !appName.isEmpty || !title.isEmpty || isDialogRule) && (floating || workspace != nil || extra["workspace"] != nil) }
}

private struct RuleEditor: View {
    @State var draft: RuleDraft
    let workspaceCount: Int
    let names: [String]
    let onSave: (RuleDraft) -> Void
    let onDelete: (RuleDraft) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AppIcon(bundleID: draft.appID, size: 40)
                VStack(alignment: .leading) {
                    Text(draft.index == nil ? "New App Rule" : "Edit App Rule").font(.headline)
                    Text(draft.displayName).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section("Match") {
                    LabeledContent("App") {
                        AppMenu(selection: $draft)
                    }
                    TextField("Bundle ID", text: $draft.appID, prompt: Text("com.example.App"))
                    TextField("Window title", text: $draft.title, prompt: Text("Any title (a regular expression)"))
                    if !regexValid {
                        Label("That isn't a valid regular expression", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(.caption)
                    }
                }
                Section("Do") {
                    Toggle("Float its windows", isOn: $draft.floating)
                    Picker("Open on workspace", selection: $draft.workspace) {
                        Text("Wherever I am").tag(Int?.none)
                        ForEach(0..<workspaceCount, id: \.self) { i in
                            let n = i < names.count && names[i] != "\(i + 1)" ? " · \(names[i])" : ""
                            Text("Workspace \(i + 1)\(n)").tag(Int?.some(i))
                        }
                    }
                    Toggle("Switch to that workspace", isOn: $draft.focus).disabled(draft.workspace == nil)
                }
            }
            .formStyle(.grouped)
            HStack {
                if draft.index != nil {
                    Button("Delete Rule", role: .destructive) { onDelete(draft) }
                }
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }.keyboardShortcut(.cancelAction)
                Button("Save") { onSave(draft) }.keyboardShortcut(.defaultAction).disabled(!draft.valid || !regexValid)
            }
            .padding(20)
        }
        .frame(width: 520, height: 520)
    }

    private var regexValid: Bool { draft.title.isEmpty || (try? NSRegularExpression(pattern: draft.title)) != nil }
}

/// Picks a running app or any app on disk.
private struct AppMenu: View {
    @Binding var selection: RuleDraft
    var body: some View {
        Menu {
            let apps = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.processIdentifier != getpid() }
                .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
            Section("Running") {
                ForEach(apps, id: \.processIdentifier) { app in
                    Button {
                        selection.appID = app.bundleIdentifier ?? ""
                        selection.appName = ""
                    } label: {
                        if let icon = app.icon { Image(nsImage: Self.small(icon)) }
                        Text(app.localizedName ?? app.bundleIdentifier ?? "?")
                    }
                }
            }
            Divider()
            Button("Choose Application…") { choose() }
        } label: {
            Text(selection.appID.isEmpty && selection.appName.isEmpty ? "Choose…" : selection.displayName)
        }
        .fixedSize()
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier {
            selection.appID = id
            selection.appName = ""
        }
    }

    static func small(_ image: NSImage) -> NSImage {
        let copy = image.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}

/// Async off-main cache for LaunchServices app display names & icons (never stalls `@MainActor`).
@MainActor
private final class AppMetaCache: ObservableObject {
    static let shared = AppMetaCache()
    @Published private(set) var version = 0
    private var entries: [String: (name: String?, icon: NSImage?)] = [:]
    private var inFlight: Set<String> = []
    private let queue = DispatchQueue(label: "miter.app-meta-cache", qos: .userInitiated)

    func warm(_ bundleIDs: [String]) {
        let missing = Array(Set(bundleIDs).filter { !$0.isEmpty && entries[$0] == nil && !inFlight.contains($0) })
        guard !missing.isEmpty else { return }
        for id in missing { inFlight.insert(id) }
        queue.async {
            var loaded: [String: (name: String?, icon: NSImage?)] = [:]
            let ws = NSWorkspace.shared
            let fm = FileManager.default
            for id in missing {
                if let url = ws.urlForApplication(withBundleIdentifier: id) {
                    let name = fm.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                    let icon = ws.icon(forFile: url.path)
                    loaded[id] = (name, icon)
                } else {
                    loaded[id] = (nil, nil)
                }
            }
            let batch = loaded
            DispatchQueue.main.async {
                let cache = AppMetaCache.shared
                for (id, value) in batch {
                    cache.inFlight.remove(id)
                    cache.entries[id] = value
                }
                cache.version &+= 1
            }
        }
    }

    func displayName(for bundleID: String) -> String? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = entries[bundleID] { return cached.name }
        warm([bundleID])
        return nil
    }

    func icon(for bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = entries[bundleID] { return cached.icon }
        warm([bundleID])
        return nil
    }
}

private struct AppIcon: View {
    let bundleID: String
    let size: Double
    @ObservedObject private var meta = AppMetaCache.shared
    var body: some View {
        let _ = meta.version
        Group {
            if !bundleID.isEmpty, let img = meta.icon(for: bundleID) {
                Image(nsImage: img).resizable()
            } else {
                Image(systemName: "macwindow").resizable().scaledToFit().padding(size * 0.18).foregroundStyle(.secondary)
                    .background(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(.quaternary))
            }
        }
        .frame(width: size, height: size)
    }
}

private struct Chip: View {
    let text: String
    let symbol: String
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(.quaternary))
    }
}

private struct FilePane: View {
    @ObservedObject var model: SettingsModel
    private var c: Config { model.config }

    var body: some View {
        Form {
            Section {
                LabeledContent("File") {
                    Text((c.file as NSString).abbreviatingWithTildeInPath).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    Button("Open in Editor") { SettingsWindow.openInEditor(c.file) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.file)]) }
                    Spacer()
                    Button("Reload") { model.reloadAfterWrite() }
                }
                Toggle(isOn: model.bool("settings", "hot_reload", \.hotReload)) {
                    Text("Apply changes as soon as the file is saved")
                    Text("Everything here is written to this file, one line per change, keeping your comments.")
                }
            }
            Section("Contents") {
                LabeledContent("Keyboard shortcuts", value: "\(c.bindings.count)")
                LabeledContent("App rules", value: "\(c.appRules.count)")
            }
            if !c.unsupported.isEmpty {
                Section("Not supported (left unbound)") {
                    ForEach(c.unsupported, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AboutPane: View {
    @ObservedObject var model: SettingsModel
    @State private var copiedBrew = false
    @State private var copiedDiag = false

    private var versionLabel: String {
        let v = SettingsModel.appVersion
        if let b = SettingsModel.appBuild, !b.isEmpty { return "Version \(v) (build \(b))" }
        return "Version \(v)"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Miter").font(.title2.weight(.semibold))
                            if SettingsModel.bundleID.hasSuffix(".dev") {
                                Text("Dev")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(.orange.opacity(0.2)))
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text(versionLabel).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        Text("Fast native tiling window manager for macOS").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }

            Section("Updates") {
                switch model.updateState {
                case .idle:
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Check GitHub Releases for a newer version.")
                            Text("Miter only checks when you click the button; no background network requests.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Check for Updates") { model.checkForUpdates() }
                    }
                case .checking:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Checking GitHub Releases…").foregroundStyle(.secondary)
                        Spacer()
                    }
                case .upToDate(let latest, let checkedAt):
                    HStack {
                        if AppVersion(SettingsModel.appVersion) == nil {
                            Label("Development build (latest release: v\(latest))", systemImage: "info.circle.fill")
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Miter \(SettingsModel.appVersion) is up to date", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("Checked \(checkedAt.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Check Again") { model.checkForUpdates() }
                    }
                case .updateAvailable(let rel):
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Miter \(rel.version) is available", systemImage: "arrow.down.circle.fill")
                                    .foregroundStyle(.tint).font(.headline)
                                if let pub = rel.publishedAt {
                                    Text("Released \(pub) · currently running \(SettingsModel.appVersion)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Download Release…") { NSWorkspace.shared.open(rel.url) }
                                .buttonStyle(.borderedProminent)
                        }
                        if let notes = rel.notes {
                            ScrollView {
                                Text(notes)
                                    .font(.caption.monospaced())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .padding(8)
                            }
                            .frame(maxHeight: 130)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5)))
                        }
                        HStack {
                            Button(copiedBrew ? "Copied!" : "Copy Homebrew Upgrade") {
                                copy(SettingsModel.homebrewUpgradeCommand)
                                copiedBrew = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedBrew = false }
                            }
                            Spacer()
                            Button("Check Again") { model.checkForUpdates() }
                        }
                    }
                    .padding(.vertical, 2)
                case .failed(let message):
                    HStack {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(.callout)
                        Spacer()
                        Button("Try Again") { model.checkForUpdates() }
                    }
                }

                LabeledContent(SettingsModel.isHomebrewInstall ? "Homebrew upgrade" : "Homebrew") {
                    HStack(spacing: 8) {
                        Text(SettingsModel.homebrewUpgradeCommand)
                            .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        Button(copiedBrew ? "Copied" : "Copy") {
                            copy(SettingsModel.homebrewUpgradeCommand)
                            copiedBrew = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedBrew = false }
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("Installation & Diagnostics") {
                LabeledContent("Application") {
                    HStack(spacing: 8) {
                        Text((Bundle.main.bundlePath as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                        .controlSize(.small)
                    }
                }
                LabeledContent("System") {
                    Text("macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(SettingsModel.architecture)")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                LabeledContent("Log file") {
                    HStack(spacing: 8) {
                        Text((Service.logPath as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Button("Open") {
                            let url = URL(fileURLWithPath: Service.logPath)
                            if FileManager.default.fileExists(atPath: Service.logPath) {
                                NSWorkspace.shared.open(url)
                            } else {
                                NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
                            }
                        }
                        .controlSize(.small)
                    }
                }
                HStack {
                    Button(copiedDiag ? "Diagnostics Copied" : "Copy Diagnostics") {
                        copy(manager?.doctor() ?? "Miter is waiting for Accessibility permission.")
                        copiedDiag = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedDiag = false }
                    }
                    Spacer()
                    Button("Release Notes…") { NSWorkspace.shared.open(SettingsModel.releasesURL) }
                    Button("GitHub…") { NSWorkspace.shared.open(SettingsModel.repoURL) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

// MARK: - Pieces

/// Miniature desktop previewing gaps and border (drawn at 2x scale to read).
private struct DesktopPreview: View {
    let config: Config
    let colors: [HexColor]
    var inactive: [HexColor]?

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let screen = NSScreen.main?.frame.size ?? CGSize(width: 1728, height: 1117)
            let k = min(size.width / screen.width, size.height / screen.height) * 2
            let outer = config.outerGap * k, inner = config.innerGap * k
            let area = CGRect(origin: .zero, size: size).insetBy(dx: outer, dy: outer)
            let left = CGRect(x: area.minX, y: area.minY, width: (area.width - inner) * 0.55, height: area.height)
            let rightX = left.maxX + inner, rightW = area.maxX - rightX
            let top = CGRect(x: rightX, y: area.minY, width: rightW, height: (area.height - inner) / 2)
            let bottom = CGRect(x: rightX, y: top.maxY + inner, width: rightW, height: area.maxY - top.maxY - inner)
            let corner = 10 * k
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(white: 0.13), Color(red: 0.12, green: 0.14, blue: 0.22)], startPoint: .top, endPoint: .bottom)
                ForEach(Array([left, top, bottom].enumerated()), id: \.offset) { i, r in
                    tile(i == 0 ? "Focused" : "", corner: corner, dim: i == 0 ? 0 : config.dimInactive)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
                if config.border, let inactive {
                    let w = max(1, config.borderWidth * k)
                    ForEach(Array([top, bottom].enumerated()), id: \.offset) { _, r in
                        RoundedRectangle(cornerRadius: (config.borderRadius ?? 16) * k + w, style: .continuous)
                            .strokeBorder(LinearGradient(colors: inactive.count == 1 ? [inactive[0].swiftUI, inactive[0].swiftUI] : inactive.map(\.swiftUI),
                                                         startPoint: .bottomLeading, endPoint: .topTrailing), lineWidth: w)
                            .frame(width: r.width + 2 * w, height: r.height + 2 * w)
                            .offset(x: r.minX - w, y: r.minY - w)
                    }
                }
                if config.border {
                    let w = max(1, config.borderWidth * k)
                    let (s, e) = Border.gradientPoints(angle: config.borderAngle)
                    let glowColor = (colors.first?.swiftUI ?? .clear).opacity(config.borderGlowRadius > 0.1 ? config.borderGlowOpacity : 0)
                    RoundedRectangle(cornerRadius: (config.borderRadius ?? 16) * k + w, style: .continuous)
                        .strokeBorder(LinearGradient(colors: colors.map(\.swiftUI),
                                                     startPoint: UnitPoint(x: s.x, y: 1 - s.y), endPoint: UnitPoint(x: e.x, y: 1 - e.y)),
                                      lineWidth: w)
                        .shadow(color: glowColor, radius: config.borderGlowRadius * k)
                        .frame(width: left.width + 2 * w, height: left.height + 2 * w)
                        .offset(x: left.minX - w, y: left.minY - w)
                }
            }
        }
        .drawingGroup()
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.1)))
    }

    private func tile(_ label: String, corner: Double, dim: Double = 0) -> some View {
        RoundedRectangle(cornerRadius: corner, style: .continuous)
            .fill(Color(white: 0.22))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.8)).frame(width: 6, height: 6) }
                }
                .padding(7)
            }
            .overlay { Text(label).font(.caption2).foregroundStyle(.white.opacity(0.5)) }
            .overlay {
                if dim > 0.005 {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(Color.black.opacity(dim))
                }
            }
    }
}

/// The easing curve, time across and progress up.
private struct CurveGraph: View {
    let curve: CubicBezier
    var body: some View {
        Canvas { ctx, size in
            let lo = min(0, curve.y1, curve.y2), hi = max(1, curve.y1, curve.y2)
            func pt(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(x: 6 + x * (size.width - 12), y: size.height - 6 - (y - lo) / (hi - lo) * (size.height - 12))
            }
            var grid = Path()
            grid.move(to: pt(0, 0)); grid.addLine(to: pt(1, 0))
            grid.move(to: pt(0, 1)); grid.addLine(to: pt(1, 1))
            ctx.stroke(grid, with: .color(.secondary.opacity(0.3)), lineWidth: 1)
            var p = Path()
            p.move(to: pt(0, 0))
            for i in 1...60 { let x = Double(i) / 60; p.addLine(to: pt(x, curve(x))) }
            ctx.stroke(p, with: .color(.accentColor), lineWidth: 2)
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5)))
    }
}

/// "Meta + Shift + H" as keycaps: ⌘ ⇧ H.
private struct ShortcutLabel: View {
    let symbols: [String]
    init(symbols: [String]) { self.symbols = symbols }
    init(combo: String) { self.symbols = Self.parseSymbols(combo) }
    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(symbols.enumerated()), id: \.offset) { _, sym in
                Text(sym)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
            }
        }
    }
    static func parseSymbols(_ combo: String) -> [String] {
        combo.split(separator: "+").map { Self.symbol($0.trimmingCharacters(in: .whitespaces)) }
    }
    static func symbols(_ f: NSEvent.ModifierFlags) -> String {
        (f.contains(.command) ? "⌘" : "") + (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "")
    }
    static func symbol(_ part: String) -> String {
        switch part.lowercased() {
        case "meta", "cmd", "command", "super": "⌘"
        case "alt", "option", "opt": "⌥"
        case "ctrl", "control": "⌃"
        case "shift": "⇧"
        case "left": "←"
        case "right": "→"
        case "up": "↑"
        case "down": "↓"
        case "space": "Space"
        case "return", "enter": "↩"
        case "escape": "⎋"
        case "tab": "⇥"
        case "minus": "-"
        case "equal": "="
        case "comma": ","
        case "period": "."
        case "slash": "/"
        case "semicolon": ";"
        case "quote": "'"
        case "backslash": "\\"
        case "grave": "`"
        case "backspace": "⌫"
        case "delete": "⌦"
        case "bracketleft": "["
        case "bracketright": "]"
        default: part.count == 1 ? part.uppercased() : part
        }
    }
}

/// What a [keys] value does, in words.
private func describeAction(_ v: TOMLValue) -> String {
    func words(_ s: String) -> String { let w = s.replacingOccurrences(of: "_", with: " "); return w.prefix(1).uppercased() + w.dropFirst() }
    switch v {
    case .string(let s): return words(s)
    case .table(let t):
        return t.keys.sorted().map { k in
            let a: String
            switch t[k]! {
            case .string(let s): a = s
            case .number(let n): a = k.contains("workspace") ? String(Int(n) + 1) : String(Int(n))
            case .bool(let b): a = b ? "" : "(off)"
            default: a = ""
            }
            return a.isEmpty ? words(k) : "\(words(k)) \(a)"
        }.joined(separator: ", ")
    default: return "?"
    }
}

/// Shortcuts sorted by what they do.
enum KeyGroup: CaseIterable {
    case focus, move, workspaces, layout, apps, other
    var title: String {
        switch self {
        case .focus: "Focus"
        case .move: "Move and resize"
        case .workspaces: "Workspaces"
        case .layout: "Layout"
        case .apps: "Apps and commands"
        case .other: "Other"
        }
    }
    init(action v: TOMLValue) {
        let name = v.string ?? v.table?.keys.sorted().first ?? ""
        switch name {
        case "move_focus", "next_window", "prev_window", "focus_display", "toggle_focus_floating": self = .focus
        case "move_node", "resize_window_by", "resize_window_grow", "resize_window_shrink", "join_window", "unjoin_windows",
             "move_window_to_workspace", "move_to_scratchpad", "move_window_to_display": self = .move
        case "switch_to_workspace", "next_workspace", "prev_workspace", "next_workspace_on_display",
             "prev_workspace_on_display", "switch_to_last_workspace", "toggle_scratchpad",
             "move_workspace_to_display", "swap_workspaces_with_display": self = .workspaces
        case "toggle_orientation", "toggle_window_floating", "toggle_fullscreen_within_gaps", "toggle_fullscreen",
             "toggle_stack", "cycle_layout", "close_window", "swallow": self = .layout
        case "exec", "new_window", "reload_config": self = .apps
        default: self = .other
        }
    }
}

private struct BorderPreset {
    let name: String
    let colors: [HexColor]
    init(_ name: String, _ hex: [String]) { self.name = name; colors = hex.compactMap(HexColor.init) }
    static let all: [BorderPreset] = [
        .init("Cyan → green", ["#33ccffee", "#00ff99ee"]),
        .init("Tokyo Night", ["#7aa2f7ee", "#bb9af7ee"]),
        .init("Catppuccin", ["#cba6f7ee", "#89b4faee"]),
        .init("Gruvbox", ["#fabd2fee", "#fe8019ee"]),
        .init("Rosé Pine", ["#ebbcbaee", "#c4a7e7ee"]),
        .init("White", ["#ffffffcc"]),
    ]
}

extension HexColor {
    var swiftUI: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: ns.redComponent, g: ns.greenComponent, b: ns.blueComponent, a: ns.alphaComponent)
    }
}

/// Slider with a stepper; writes when the drag ends, not during it.
private struct NumberRow: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    var decimals = 0
    let commit: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        let shown = draft ?? value
        LabeledContent(label) {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { shown }, set: { draft = ($0 / step).rounded() * step }),
                       in: range) { editing in
                    if !editing, let d = draft { draft = nil; if d != value { commit(d) } }
                }
                .frame(minWidth: 160, maxWidth: 240)
                .accessibilityLabel(label)
                Text(String(format: "%.\(decimals)f", shown) + (unit == "%" || unit == "°" ? unit : " " + unit))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
                Stepper("", value: Binding(get: { value }, set: { commit(min(max($0, range.lowerBound), range.upperBound)) }),
                        in: range, step: step).labelsHidden()
                .accessibilityLabel(label)
            }
        }
    }
}

private struct NameField: View {
    let index: Int
    let names: [String]
    let commit: ([String]) -> Void
    @State private var text = ""
    @State private var lastCommitted = ""
    @FocusState private var focused: Bool

    private var current: String { index < names.count ? names[index] : "" }

    private func commitIfNeeded() {
        guard text != lastCommitted else { return }
        lastCommitted = text
        var all = names
        while all.count <= index { all.append("\(all.count + 1)") }
        all[index] = text.isEmpty ? "\(index + 1)" : text
        commit(all)
    }

    var body: some View {
        TextField("", text: $text, prompt: Text("Workspace \(index + 1)"))
            .focused($focused)
            .onAppear { text = current; lastCommitted = current }
            .onChange(of: current) { text = $0; lastCommitted = $0 }
            .onChange(of: focused) { isFocused in if !isFocused { commitIfNeeded() } }
            .onSubmit { commitIfNeeded() }
            .onDisappear { commitIfNeeded() }
            .accessibilityLabel("Workspace \(index + 1) name")
    }
}

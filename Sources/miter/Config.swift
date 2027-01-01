import Carbon.HIToolbox
import CoreGraphics
import Foundation
import LayoutCore
import ConfigText

// The config file (TOML). Unsupported key actions are reported and left unbound.

/// app_rules: matching windows float and/or open on a workspace.
struct AppRule: @unchecked Sendable {
    var appID: String?
    var appName: String?
    var titleRegex: NSRegularExpression?
    var floating = false
    var workspace: Int?          // 0-based
    var focus = false

    func matches(bundleID: String?, appName name: String, title: String) -> Bool {
        if let appID, appID != bundleID { return false }
        if let appName, appName != name { return false }
        if let titleRegex,
           titleRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) == nil { return false }
        return appID != nil || appName != nil || titleRegex != nil
    }
}

struct KeyBinding: Sendable {
    let key: Int64
    let mods: CGEventFlags
    let command: Command
    let repeats: Bool
    let label: String
}

struct Config {
    var innerGap = 10.0
    var outerGap = 10.0
    enum MouseFollowsFocus: String, Equatable, Sendable { case off, monitors, always }
    var focusFollowsMouse = false
    var mouseFollowsFocus: MouseFollowsFocus = .monitors
    var workspaceCount = 10
    var backAndForth = false      // re-selecting the showing workspace goes back
    var wrapWorkspaces = true
    var stackOffset = 30.0
    var border = false              // active-window border
    var borderWidth = 2.0
    var borderRadius: Double? = nil   // nil: match each window's corners
    /// Active border gradient and its angle in degrees (0 = left to right).
    var borderColors = [HexColor(r: 0x33 / 255.0, g: 0xcc / 255.0, b: 1, a: 0xee / 255.0),
                        HexColor(r: 0, g: 1, b: 0x99 / 255.0, a: 0xee / 255.0)]
    var borderAngle = 45.0
    /// Optional pure-GPU outer glow on the active border (`CALayer` shadow, zero extra windows).
    var borderGlowRadius = 0.0
    var borderGlowOpacity = 0.45
    /// Border on the other windows.
    var inactiveBorder = false
    var inactiveColors = [HexColor(r: 0x59 / 255.0, g: 0x59 / 255.0, b: 0x59 / 255.0, a: 0xaa / 255.0)]
    /// Subtle dark squircle overlay dimming unfocused visible tiles (0.0 = off, e.g. 0.12).
    var dimInactive = 0.0
    /// Opt-in: use native WindowServer per-window brightness (`SLSSetWindowListBrightness`)
    /// with crash-recovery journaling instead of GPU overlay windows for `dim_inactive`.
    var nativeDim = false
    /// Opt-in: raw multi-finger horizontal trackpad workspace swipes via `MultitouchSupport`.
    var trackpadGestures = false
    /// Finger count for `trackpad_gestures` (3–5, default 3).
    var trackpadGestureFingers = 3
    /// The window animation's curve: a preset name, `"spring"`, `"spring_smooth"`, `"spring_bouncy"`,
    /// or `[x1, y1, x2, y2]`.
    var animationCurveName = "ease_out_quint"
    var animationCurve = CubicBezier.easeOutQuint
    var animationSpring: Spring? = nil
    /// Initial master width for master-stack.
    var masterRatio = 0.55
    /// Menu bar: workspaces 1…N always shown (0: only those with windows).
    var menuBarPersistent = 0
    /// Menu bar with several displays: each display shows its own workspaces in its own menu bar
    /// (`per_display`, default), or only the display in use (`focused`).
    enum BarDisplays: String, CaseIterable {
        case perDisplay = "per_display"
        case focused
    }
    var menuBarDisplays = BarDisplays.perDisplay
    /// [keys] and rules as written, so editors keep fields Miter doesn't use.
    var rawKeys: [(combo: String, value: TOMLValue)] = []
    var rawAppRules: [TOMLValue] = []
    var rawWorkspaceRules: [TOMLValue] = []
    var animate = true
    /// When false (default), resizes snap in 1 AX write (1 SIGWINCH for terminals, zero multi-step
    /// TUI/browser reflow storms) while equal-size moves/swaps and GPU borders still glide smoothly.
    var animateResizes = false
    var animationDuration = 0.303
    var bindings: [KeyBinding] = []
    var appRules: [AppRule] = []
    var floatRuleCount: Int { appRules.filter(\.floating).count }
    var workspaceNames: [String] = []
    /// From workspace_rules: each workspace's starting layout.
    var workspaceLayouts: [Int: LayoutMode] = [:]
    var unsupported: [String] = []
    var path: String?
    /// The file this config is read from and written to.
    var file = Config.defaultPath
    /// True only when `Config.load` freshly created the default config file on first launch.
    var createdOnFirstRun = false
    var hotReload = true          // reload when the file changes
    /// Hidden workspaces' windows go to a Space of Miter's own instead of a display corner
    /// (SpaceHider; macOS 26–27.2). Read at start.
    var hideInSpace = true
    /// Opt-in: when private-Space hiding is unavailable (macOS 27.3+, macOS < 26, or `hide_in_space = false`),
    /// hide off-workspace apps via `NSRunningApplication.hide()` instead of corner parking.
    /// Off by default so off-workspace windows stay available in screen-share pickers (Zoom, etc.)
    /// and avoid AppKit `hide()`/`unhide()` flashes; apps that refuse to corner-park cleanly still
    /// fall back to app hiding automatically.
    var hideApps = false
    /// Pin showing floating windows above all tiles (and strictly below the menu bar) using a
    /// level-1 private Space (macOS 26+). Zero focus-hopping.
    var floatingOnTop = true
    /// Opt-in: hard-clip self-resizing tiles (e.g. Zoom) to their exact tile rect in the WindowServer
    /// compositor (`SLSTransactionSetSpaceShape`) so they never overflow onto neighboring tiles.
    /// Off by default so active tiles stay natively on Desktop Space 1 (`isOnActiveSpace` / app menus).
    var clipSelfResizing = false
    /// Opt-in: give every workspace its own compositor Space switched atomically in ~0.33 ms via
    /// `SLSTransactionHideSpace` + `ShowSpace` (auto-enabled when `workspace_transition != "none"`).
    /// Off by default so active tiles stay on Desktop Space 1 (`isOnActiveSpace` / Chromium menus).
    var workspaceSpaces = false
    /// GPU workspace transition style (`none`, `fade`, `slide`, `slidefade`).
    enum WorkspaceTransition: String, CaseIterable { case none, fade, slide, slidefade }
    var workspaceTransition: WorkspaceTransition = .none
    /// Translation-only GPU moves (`sx = sy = 1`, zero text stretch) for swaps and equal-size moves,
    /// with the focused border in the same Space (0.000 ms hardware lockstep).
    var gpuTranslations = true
    /// 120 Hz GPU slide+fade for the scratchpad on a dedicated level-2 private Space.
    var scratchpadAnimation = true
    /// Opt-in: 115 ms uniform GPU pop-out (`scale 1.0 → 0.94`, `alpha 1 → 0`) on `Meta+W` close.
    /// Off by default so closes are instant and confirmation modals (e.g. Zoom End Meeting) never
    /// cause the window to vanish and snap back (enabled by `--compositor-effects`).
    var closeAnimation = false

    /// ~/.config/miter/config.toml, or the legacy ~/.config/macwm one if only it exists.
    static let defaultPath: String = {
        let new = NSString(string: "~/.config/miter/config.toml").expandingTildeInPath
        let old = NSString(string: "~/.config/macwm/config.toml").expandingTildeInPath
        return !FileManager.default.fileExists(atPath: new) && FileManager.default.fileExists(atPath: old) ? old : new
    }()

    /// The default config shipped in Miter.app (Resources/default-config.toml).
    static var bundledDefault: String? {
        Bundle.main.url(forResource: "default-config", withExtension: "toml").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    static func load(path: String = defaultPath, fallbackMod: CGEventFlags, createIfMissing: Bool = true) -> Config {
        // First run: start from the shipped defaults, as a file, so Settings and edits see them.
        var created = false
        if createIfMissing, !FileManager.default.fileExists(atPath: path), let text = bundledDefault {
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if (try? text.write(toFile: path, atomically: true, encoding: .utf8)) != nil {
                created = true
                print("wrote the default config to \(path)")
            }
        }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            var c = Config()
            c.file = path
            c.bindings = builtInDefaults(mod: fallbackMod)
            return c
        }
        var parser = TOMLParser(text)
        let entries: [(section: String, key: String, value: TOMLValue)]
        do { entries = try parser.parse() } catch {
            print("⚠️  \(error) — using the built-in keys")
            var c = Config()
            c.file = path
            c.unsupported.append("\(error) (the whole file was ignored)")
            c.bindings = builtInDefaults(mod: fallbackMod)
            return c
        }

        var c = Config()
        c.path = path
        c.file = path
        c.createdOnFirstRun = created
        var rawAppRules: [TOMLValue] = [], rawWorkspaceRules: [TOMLValue] = []
        for (section, key, value) in entries {
            switch (section, key) {
            case ("settings", "focus_follows_mouse"):
                c.focusFollowsMouse = value.bool ?? c.focusFollowsMouse
            case ("settings", "mouse_follows_focus"):
                if let b = value.bool {
                    c.mouseFollowsFocus = b ? .always : .off
                } else if let s = value.string?.lowercased() {
                    switch s {
                    case "off", "false", "none": c.mouseFollowsFocus = .off
                    case "monitors", "displays", "monitor", "display": c.mouseFollowsFocus = .monitors
                    case "always", "true", "windows", "window": c.mouseFollowsFocus = .always
                    default: break
                    }
                }
            case ("settings", "hide_in_space"):
                c.hideInSpace = value.bool ?? c.hideInSpace
            case ("settings", "hide_apps"):
                c.hideApps = value.bool ?? c.hideApps
            case ("settings", "floating_on_top"):
                c.floatingOnTop = value.bool ?? c.floatingOnTop
            case ("settings", "clip_self_resizing"):
                c.clipSelfResizing = value.bool ?? c.clipSelfResizing
            case ("settings", "workspace_spaces"):
                c.workspaceSpaces = value.bool ?? c.workspaceSpaces
            case ("settings", "workspace_transition"):
                if let t = value.string.flatMap(WorkspaceTransition.init) { c.workspaceTransition = t }
                else { c.unsupported.append("workspace_transition = \(describe(value))") }
            case ("settings", "gpu_translations"):
                c.gpuTranslations = value.bool ?? c.gpuTranslations
            case ("settings", "scratchpad_animation"):
                c.scratchpadAnimation = value.bool ?? c.scratchpadAnimation
            case ("settings", "close_animation"):
                c.closeAnimation = value.bool ?? c.closeAnimation
            case ("settings", "dim_inactive"):
                if let n = value.number { c.dimInactive = min(0.6, max(0.0, n)) }
            case ("settings", "native_dim"), ("settings.border", "native_dim"):
                c.nativeDim = value.bool ?? c.nativeDim
            case ("settings", "trackpad_gestures"):
                c.trackpadGestures = value.bool ?? c.trackpadGestures
            case ("settings", "trackpad_gesture_fingers"):
                c.trackpadGestureFingers = clamp(value.number, 3...5) ?? c.trackpadGestureFingers
            case ("settings", "hot_reload"):
                c.hotReload = value.bool ?? c.hotReload
            case ("virtual_workspaces", "default_workspace_count"):
                c.workspaceCount = clamp(value.number, 1...20) ?? c.workspaceCount
            case ("virtual_workspaces", "workspace_auto_back_and_forth"):
                c.backAndForth = value.bool ?? c.backAndForth
            case ("virtual_workspaces", "prevent_wrapping"):
                c.wrapWorkspaces = !(value.bool ?? false)
            case ("virtual_workspaces", "mode"):
                // Every display has its own independent workspaces; keep accepting legacy values silently.
                if value.string != "per_display" && value.string != "global" {
                    c.unsupported.append("virtual_workspaces mode = \(describe(value))")
                }
            case ("settings.ui.menu_bar", "multi_display"):
                switch value.string {
                case "per_display", "group", "underline": c.menuBarDisplays = .perDisplay
                case "focused": c.menuBarDisplays = .focused
                default: c.unsupported.append("menu_bar multi_display = \(describe(value))")
                }
            case ("settings.border", "enabled"):
                c.border = value.bool ?? c.border
            case ("settings.border", "width"):
                c.borderWidth = value.number ?? c.borderWidth
            case ("settings.border", "radius"):
                c.borderRadius = value.number   // "auto": match the windows
            case ("settings.border", "active_colors"):
                let colors = (value.array ?? [value]).compactMap { $0.string.flatMap(HexColor.init) }
                if !colors.isEmpty { c.borderColors = colors } else { c.unsupported.append("border active_colors: \(describe(value))") }
            case ("settings.border", "inactive_enabled"):
                c.inactiveBorder = value.bool ?? c.inactiveBorder
            case ("settings.border", "inactive_colors"):
                let colors = (value.array ?? [value]).compactMap { $0.string.flatMap(HexColor.init) }
                if !colors.isEmpty { c.inactiveColors = colors } else { c.unsupported.append("border inactive_colors: \(describe(value))") }
            case ("settings.border", "angle"):
                c.borderAngle = value.number ?? c.borderAngle
            case ("settings.border", "glow_radius"):
                if let n = value.number { c.borderGlowRadius = min(20.0, max(0.0, n)) }
            case ("settings.border", "glow_opacity"):
                if let n = value.number { c.borderGlowOpacity = min(1.0, max(0.0, n)) }
            case ("settings", "animation_curve"):
                if let name = value.string, name == "spring" || name == "spring_smooth" || name == "spring_bouncy" {
                    c.animationCurveName = name
                    c.animationSpring = name == "spring_bouncy" ? .bouncy : (name == "spring_smooth" ? .smooth : .snappy)
                    c.animationCurve = name == "spring_bouncy" ? CubicBezier(0.34, 1.56, 0.64, 1) : .easeOutQuint
                } else if let name = value.string, let p = CubicBezier.presets.first(where: { $0.name == name }) {
                    c.animationCurveName = name; c.animationCurve = p.curve; c.animationSpring = nil
                } else if let a = value.array?.compactMap(\.number), a.count == 4 {
                    c.animationCurveName = "custom"; c.animationCurve = CubicBezier(a[0], a[1], a[2], a[3]); c.animationSpring = nil
                } else {
                    c.unsupported.append("animation_curve = \(describe(value))")
                }
            case ("settings.ui.menu_bar", "persistent_workspaces"):
                c.menuBarPersistent = clamp(value.number, 0...20) ?? c.menuBarPersistent
            case ("settings.layout", "master_ratio"):
                c.masterRatio = min(0.9, max(0.1, value.number ?? c.masterRatio))
            case ("settings.layout.stack", "stack_offset"):
                c.stackOffset = max(0, value.number ?? c.stackOffset)
            case ("settings", "animate"):
                c.animate = value.bool ?? c.animate
            case ("settings", "animate_resizes"):
                c.animateResizes = value.bool ?? c.animateResizes
            case ("settings", "animation_duration"):
                c.animationDuration = max(0, value.number ?? c.animationDuration)
            case ("settings.layout.gaps.outer", "top"):
                c.outerGap = value.number ?? c.outerGap
            case ("settings.layout.gaps.inner", "horizontal"):
                c.innerGap = value.number ?? c.innerGap
            case ("virtual_workspaces", "workspace_names"):
                c.workspaceNames = (value.array ?? []).compactMap(\.string)
            case ("virtual_workspaces", "app_rules"):
                rawAppRules = value.array ?? []
            case ("virtual_workspaces", "workspace_rules"):
                rawWorkspaceRules = value.array ?? []
            case ("keys", _):
                c.rawKeys.append((key, value))
                guard let (keyCode, mods) = parseCombo(key) else {
                    c.unsupported.append("\(key) (unknown key)"); continue
                }
                if let cmd = command(from: value) {
                    let repeats: Bool
                    if case .resize = cmd { repeats = true } else { repeats = false }
                    c.bindings.append(KeyBinding(key: keyCode, mods: mods, command: cmd, repeats: repeats, label: key))
                } else {
                    c.unsupported.append("\(key) = \(describe(value))")
                }
            default:
                break
            }
        }
        // Rules may name workspaces, so they're read last.
        func workspaceIndex(_ v: TOMLValue?) -> Int?? {
            guard let v else { return .some(nil) }
            if let n = v.number { return .some(clamp(n, 0...99) ?? 0) }
            if let name = v.string {
                if let i = c.workspaceNames.firstIndex(of: name) { return .some(i) }
                if let n = Int(name), n >= 1 { return .some(n - 1) }
            }
            return nil                                   // given but unknown
        }
        c.rawAppRules = rawAppRules
        c.rawWorkspaceRules = rawWorkspaceRules
        for rule in rawAppRules {
            guard let t = rule.table else { continue }
            var r = AppRule()
            r.appID = t["app_id"]?.string
            r.appName = t["app_name"]?.string
            if let re = t["title_regex"]?.string {
                do {
                    r.titleRegex = try NSRegularExpression(pattern: re)
                } catch {
                    c.unsupported.append("app rule for \(r.appID ?? r.appName ?? "?"): invalid title_regex \"\(re)\"")
                    continue
                }
            }
            r.floating = t["floating"]?.bool == true
            r.focus = t["focus"]?.bool == true
            guard let ws = workspaceIndex(t["workspace"]) else {
                c.unsupported.append("app rule for \(r.appID ?? r.appName ?? "?"): unknown workspace \(describe(t["workspace"]!))")
                continue
            }
            r.workspace = ws
            // ax_role/ax_subrole rules are unneeded: only standard windows tile.
            guard r.appID != nil || r.appName != nil || r.titleRegex != nil, r.floating || r.workspace != nil else { continue }
            c.appRules.append(r)
        }
        for rule in rawWorkspaceRules {
            guard let t = rule.table, let ws = workspaceIndex(t["workspace"]) ?? nil else { continue }
            switch t["layout"]?.string {
            case "bsp", "traditional", "dwindle": c.workspaceLayouts[ws] = .dwindle
            case "master_stack", "master": c.workspaceLayouts[ws] = .master
            case nil: break
            case let other?: c.unsupported.append("workspace rule for workspace \(ws + 1): layout \"\(other)\"")
            }
        }
        return c
    }

    // MARK: Actions (config names → miter commands)

    private static func direction(_ s: String?) -> Direction? {
        switch s { case "left": .left; case "right": .right; case "up": .up; case "down": .down; default: nil }
    }

    static func command(from value: TOMLValue) -> Command? {
        if let s = value.string {
            switch s {
            case "close_window": return .close
            case "toggle_orientation": return .toggleSplit
            case "toggle_window_floating": return .toggleFloat
            case "toggle_focus_floating": return .focusFloating
            case "toggle_fullscreen_within_gaps": return .zoom
            case "toggle_fullscreen": return .fullscreen
            case "next_window": return .cycle(forward: true)
            case "prev_window": return .cycle(forward: false)
            case "reload_config": return .reload
            case "next_workspace": return .stepWorkspace(forward: true, skipEmpty: false, onDisplay: false)
            case "prev_workspace": return .stepWorkspace(forward: false, skipEmpty: false, onDisplay: false)
            case "next_workspace_on_display": return .stepWorkspace(forward: true, skipEmpty: false, onDisplay: true)
            case "prev_workspace_on_display": return .stepWorkspace(forward: false, skipEmpty: false, onDisplay: true)
            case "swap_workspaces_with_display": return .swapWorkspacesWithDisplay(nil, forward: true, wrap: true)
            case "switch_to_last_workspace": return .lastWorkspace
            case "swallow": return .swallow
            case "toggle_stack": return .toggleStack
            case "cycle_layout": return .cycleLayout
            case "toggle_scratchpad": return .toggleScratchpad
            case "move_to_scratchpad": return .moveToScratchpad
            case "unjoin_windows": return .unjoin
            default: return nil
            }
        }
        guard let t = value.table, t.count == 1, let (name, arg) = t.first else { return nil }
        switch name {
        case "move_focus": return direction(arg.string).map(Command.focus)
        case "join_window": return direction(arg.string).map(Command.join)
        case "focus_display":
            switch arg.string {
            case "next": return .cycleDisplay(forward: true)
            case "prev", "previous": return .cycleDisplay(forward: false)
            default:
                if let n = arg.number { return .focusDisplayIndex(Int(n)) }
                return direction(arg.string).map(Command.focusDisplay)
            }
        case "move_window_to_display":     // "right" or { selector = "right" }
            return direction(arg.string ?? arg.table?["selector"]?.string).map(Command.moveToDisplay)
        case "move_workspace_to_display":  // "right" or { selector = "right", wrap_around = true }
            return direction(arg.string ?? arg.table?["selector"]?.string)
                .map { .moveWorkspaceToDisplay($0, wrap: arg.table?["wrap_around"]?.bool ?? false) }
        case "swap_workspaces_with_display": // "right" | "next" | "prev" or { selector = "right", wrap_around = true }
            let sel = arg.string ?? arg.table?["selector"]?.string
            switch sel {
            case "next": return .swapWorkspacesWithDisplay(nil, forward: true, wrap: true)
            case "prev", "previous": return .swapWorkspacesWithDisplay(nil, forward: false, wrap: true)
            default:
                return direction(sel).map { .swapWorkspacesWithDisplay($0, forward: true, wrap: arg.table?["wrap_around"]?.bool ?? false) }
            }
        case "move_node": return direction(arg.string).map(Command.swap)
        case "resize_window_by":
            return arg.table?["amount"]?.number.map { Command.resize(pixels: $0, axis: nil, window: nil) }
        case "resize_window_grow": return .resize(pixels: 50, axis: arg.string == "vertical" ? .vertical : .horizontal, window: nil)
        case "resize_window_shrink": return .resize(pixels: -50, axis: arg.string == "vertical" ? .vertical : .horizontal, window: nil)
        case "switch_to_workspace":
            if let n = clamp(arg.number, 0...99) { return .switchWorkspace(n) }
            guard let t = arg.table, let n = clamp(t["workspace"]?.number, 0...99) else { return nil }
            return .switchWorkspace(n, display: t["display"]?.string)
        case "move_window_to_workspace":
            if let n = clamp(arg.number, 0...99) { return .moveToWorkspace(n, follow: true) }
            guard let t = arg.table, let n = t["workspace"]?.number else { return nil }
            return .moveToWorkspace(clamp(n, 0...99) ?? 0, follow: t["follow"]?.bool ?? true, display: t["display"]?.string)
        case "next_workspace":   // { next_workspace = true } skips empty workspaces
            return .stepWorkspace(forward: true,
                                  skipEmpty: arg.bool ?? arg.table?["skip_empty"]?.bool ?? false,
                                  onDisplay: arg.table?["on_display"]?.bool ?? false)
        case "prev_workspace":
            return .stepWorkspace(forward: false,
                                  skipEmpty: arg.bool ?? arg.table?["skip_empty"]?.bool ?? false,
                                  onDisplay: arg.table?["on_display"]?.bool ?? false)
        case "next_workspace_on_display":
            return .stepWorkspace(forward: true, skipEmpty: arg.bool ?? false, onDisplay: true)
        case "prev_workspace_on_display":
            return .stepWorkspace(forward: false, skipEmpty: arg.bool ?? false, onDisplay: true)
        case "new_window":
            // "default_browser" or { app = "…", menu = "File", item = "New Window" }
            if let app = arg.string { return .newWindow(app: app, menu: "File", item: "New Window") }
            guard let t = arg.table, let app = t["app"]?.string else { return nil }
            return .newWindow(app: app, menu: t["menu"]?.string ?? "File", item: t["item"]?.string ?? "New Window")
        case "exec":
            let argv = (arg.array ?? []).compactMap(\.string)
            // The idiom for swallowing a key.
            if argv == ["/usr/bin/true"] { return .swallow }
            return argv.isEmpty ? nil : .exec(argv)
        default: return nil
        }
    }

    private static func describe(_ v: TOMLValue) -> String {
        if let s = v.string { return s }
        if let t = v.table { return t.keys.sorted().joined(separator: ",") }
        return "…"
    }

    // MARK: Key combos

    static func parseCombo(_ combo: String) -> (Int64, CGEventFlags)? {
        var mods: CGEventFlags = []
        var key: Int64?
        for raw in combo.split(separator: "+") {
            let part = raw.trimmingCharacters(in: .whitespaces).lowercased()
            switch part {
            case "meta", "cmd", "command", "super": mods.insert(.maskCommand)
            case "alt", "option", "opt": mods.insert(.maskAlternate)
            case "ctrl", "control": mods.insert(.maskControl)
            case "shift": mods.insert(.maskShift)
            default:
                guard let k = keyCodes[part] else { return nil }
                key = Int64(k)
            }
        }
        guard let key else { return nil }
        return (key, mods)
    }

    /// The config's name for a key code (first spelling, e.g. "return").
    static func keyName(_ code: Int) -> String? {
        let preferred = ["return", "escape", "backspace", "delete"]
        let names = keyCodes.filter { $0.value == code }.map(\.key)
        return names.first { preferred.contains($0) } ?? names.sorted().first
    }

    static let keyCodes: [String: Int] = {
        var m: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "tab": kVK_Tab,
            "enter": kVK_Return, "return": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape,
            "space": kVK_Space, "bracketleft": kVK_ANSI_LeftBracket, "bracketright": kVK_ANSI_RightBracket,
            "comma": kVK_ANSI_Comma, "period": kVK_ANSI_Period, "slash": kVK_ANSI_Slash,
            "semicolon": kVK_ANSI_Semicolon, "quote": kVK_ANSI_Quote, "backslash": kVK_ANSI_Backslash,
            "grave": kVK_ANSI_Grave, "backspace": kVK_Delete, "delete": kVK_ForwardDelete,
            "home": kVK_Home, "end": kVK_End,
        ]
        for n in 1...12 {
            let codes = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
            m["f\(n)"] = codes[n - 1]
        }
        return m
    }()

    // MARK: Built-in keymap when there's no config file

    static func builtInDefaults(mod: CGEventFlags) -> [KeyBinding] {
        let shift = mod.union(.maskShift)
        var b: [KeyBinding] = []
        let hjkl: [(Int, Direction)] = [(kVK_ANSI_H, .left), (kVK_ANSI_J, .down),
                                        (kVK_ANSI_K, .up), (kVK_ANSI_L, .right)]
        for (k, d) in hjkl {
            b.append(KeyBinding(key: Int64(k), mods: mod, command: .focus(d), repeats: false, label: "Mod+\(d)"))
            b.append(KeyBinding(key: Int64(k), mods: shift, command: .swap(d), repeats: false, label: "Mod+Shift+\(d)"))
        }
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5]
        for (idx, k) in digits.enumerated() {
            b.append(KeyBinding(key: Int64(k), mods: mod, command: .switchWorkspace(idx), repeats: false, label: "Mod+\(idx + 1)"))
            b.append(KeyBinding(key: Int64(k), mods: shift, command: .moveToWorkspace(idx, follow: true), repeats: false, label: "Mod+Shift+\(idx + 1)"))
        }
        b += [
            KeyBinding(key: Int64(kVK_ANSI_Slash), mods: mod, command: .toggleSplit, repeats: false, label: "Mod+/"),
            KeyBinding(key: Int64(kVK_ANSI_T), mods: mod, command: .toggleFloat, repeats: false, label: "Mod+T"),
            KeyBinding(key: Int64(kVK_ANSI_Q), mods: shift, command: .close, repeats: false, label: "Mod+Shift+Q"),
            KeyBinding(key: Int64(kVK_ANSI_Minus), mods: mod, command: .resize(pixels: -50, axis: nil, window: nil), repeats: true, label: "Mod+-"),
            KeyBinding(key: Int64(kVK_ANSI_Equal), mods: mod, command: .resize(pixels: 50, axis: nil, window: nil), repeats: true, label: "Mod+="),
            KeyBinding(key: Int64(kVK_ANSI_R), mods: shift, command: .retile, repeats: false, label: "Mod+Shift+R"),
        ]
        return b
    }
}

extension Config {
    /// Modification time and size (through symlinks) for the watcher; nil if missing.
    struct Stamp: Equatable { let modified: Date; let size: Int }

    static func stamp(_ path: String) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath),
              let m = a[.modificationDate] as? Date, let s = a[.size] as? Int else { return nil }
        return Stamp(modified: m, size: s)
    }
}

/// Writes settings into the config file, changing only their lines, in place
/// (symlinks survive).
enum ConfigFile {
    @discardableResult
    static func set(_ changes: [(section: String, key: String, value: TOMLEdit.Value)], in path: String) -> Bool {
        edit(path) { text in
            for c in changes { text = TOMLEdit.set(text, section: c.section, key: c.key, to: c.value) }
        }
    }

    /// Applies `change` to the file's text and writes it in place.
    @discardableResult
    static func edit(_ path: String, _ change: (inout String) -> Void) -> Bool {
        // A missing file starts empty; any other read failure aborts (never blank the config).
        let target = (path as NSString).resolvingSymlinksInPath
        var text = ""
        if FileManager.default.fileExists(atPath: target) {
            guard let t = try? String(contentsOfFile: target, encoding: .utf8) else {
                print("couldn't read \(target); not changing it"); return false
            }
            text = t
        }
        change(&text)
        do {
            // Temp file beside the real one, then rename: atomic, and a symlink stays a symlink.
            try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let tmp = target + ".miter-tmp"
            try text.write(toFile: tmp, atomically: false, encoding: .utf8)
            guard rename(tmp, target) == 0 else { unlink(tmp); throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            print("couldn't write \(path): \(error.localizedDescription)")
            return false
        }
    }
}

/// A whole number from the config, within `range` (nil if absent or not finite).
func clamp(_ v: Double?, _ range: ClosedRange<Int>) -> Int? {
    guard let v, v.isFinite else { return nil }
    return min(max(Int(max(min(v, 1e6), -1e6)), range.lowerBound), range.upperBound)
}

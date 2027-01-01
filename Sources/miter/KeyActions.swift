import AppKit
import Carbon.HIToolbox
import ConfigText

/// The [keys] actions the shortcut editor offers, with their argument kinds.
struct KeyAction: Identifiable, Hashable {
    enum Arg: Hashable {
        case none
        case direction              // { move_focus = "left" }
        case workspace              // { switch_to_workspace = 0 }   (0-based)
        case moveToWorkspace        // { move_window_to_workspace = 0 }, optionally with follow
        case skipEmpty              // "next_workspace" or { next_workspace = true }
        case axis                   // { resize_window_grow = "horizontal" }
        case amount                 // { resize_window_by = { amount = 50.0 } }
        case command                // { exec = ["open", "-a", "Safari"] }
        case app                    // { new_window = "default_browser" }
    }

    let name: String
    let title: String
    let arg: Arg
    var id: String { name }

    static let all: [KeyAction] = [
        .init(name: "move_focus", title: "Focus window in direction", arg: .direction),
        .init(name: "next_window", title: "Focus next window", arg: .none),
        .init(name: "prev_window", title: "Focus previous window", arg: .none),
        .init(name: "focus_display", title: "Focus display in direction", arg: .direction),
        .init(name: "toggle_focus_floating", title: "Toggle focus between tiles and floating", arg: .none),
        .init(name: "move_node", title: "Move window in direction", arg: .direction),
        .init(name: "move_window_to_display", title: "Move window to display in direction", arg: .direction),
        .init(name: "move_workspace_to_display", title: "Move workspace to display in direction", arg: .direction),
        .init(name: "swap_workspaces_with_display", title: "Swap workspaces with display", arg: .direction),
        .init(name: "join_window", title: "Join window in direction (stack)", arg: .direction),
        .init(name: "unjoin_windows", title: "Unjoin windows", arg: .none),
        .init(name: "resize_window_by", title: "Resize by pixels", arg: .amount),
        .init(name: "resize_window_grow", title: "Grow window", arg: .axis),
        .init(name: "resize_window_shrink", title: "Shrink window", arg: .axis),
        .init(name: "switch_to_workspace", title: "Switch to workspace", arg: .workspace),
        .init(name: "move_window_to_workspace", title: "Move window to workspace", arg: .moveToWorkspace),
        .init(name: "next_workspace", title: "Next workspace", arg: .skipEmpty),
        .init(name: "prev_workspace", title: "Previous workspace", arg: .skipEmpty),
        .init(name: "next_workspace_on_display", title: "Next workspace on this display", arg: .skipEmpty),
        .init(name: "prev_workspace_on_display", title: "Previous workspace on this display", arg: .skipEmpty),
        .init(name: "switch_to_last_workspace", title: "Last workspace", arg: .none),
        .init(name: "toggle_scratchpad", title: "Show or hide the scratchpad", arg: .none),
        .init(name: "move_to_scratchpad", title: "Move window to the scratchpad", arg: .none),
        .init(name: "close_window", title: "Close window", arg: .none),
        .init(name: "toggle_window_floating", title: "Float or tile window", arg: .none),
        .init(name: "toggle_fullscreen_within_gaps", title: "Fullscreen within gaps", arg: .none),
        .init(name: "toggle_fullscreen", title: "Native fullscreen", arg: .none),
        .init(name: "toggle_orientation", title: "Toggle split orientation", arg: .none),
        .init(name: "toggle_stack", title: "Toggle stack", arg: .none),
        .init(name: "cycle_layout", title: "Cycle layout (dwindle, master)", arg: .none),
        .init(name: "new_window", title: "New window of an app", arg: .app),
        .init(name: "exec", title: "Run a command", arg: .command),
        .init(name: "reload_config", title: "Reload config", arg: .none),
        .init(name: "swallow", title: "Do nothing (swallow the key)", arg: .none),
    ]

    static func named(_ name: String) -> KeyAction? { all.first { $0.name == name } }
}

/// A shortcut's action and argument, as the editor holds it.
struct KeyActionValue: Hashable {
    var name = "close_window"
    var direction = "left"
    var workspace = 0
    var follow = true
    var skipEmpty = false
    /// `{ skip_empty = …, on_display = … }` on `next_workspace` / `prev_workspace`, preserved on edit.
    var onDisplay: Bool?
    var axis = "horizontal"
    var amount = 50.0
    var command = ""
    var app = "default_browser"
    /// Custom menu/item for `new_window` (e.g. Finder's `"New Finder Window"`), preserved on edit.
    var menu: String?
    var item: String?
    /// `{ selector = …, wrap_around = … }` (move_workspace_to_display), kept as written.
    var wrapAround: Bool?
    /// Optional target display on `switch_to_workspace` / `move_window_to_workspace`, preserved on edit.
    var display: String?

    var action: KeyAction? { KeyAction.named(name) }

    init() {}

    /// From the file's value; nil for unknown actions (left untouched).
    init?(_ v: TOMLValue) {
        if let s = v.string {
            guard KeyAction.named(s) != nil else { return nil }
            name = s
            if s == "swap_workspaces_with_display" { direction = "next" }
            return
        }
        guard let t = v.table, t.count == 1, let (n, arg) = t.first, let a = KeyAction.named(n) else { return nil }
        name = n
        switch a.arg {
        case .none: break
        case .direction:   // "left", "next", 0, or { selector = "right", wrap_around = true }
            direction = arg.string ?? arg.table?["selector"]?.string ?? arg.number.map { String(Int($0)) } ?? "left"
            wrapAround = arg.table?["wrap_around"]?.bool
        case .workspace:
            if let n = arg.number { workspace = Int(n) }
            else { workspace = Int(arg.table?["workspace"]?.number ?? 0); display = arg.table?["display"]?.string }
        case .moveToWorkspace:
            if let n = arg.number { workspace = Int(n) }
            else {
                workspace = Int(arg.table?["workspace"]?.number ?? 0)
                follow = arg.table?["follow"]?.bool ?? true
                display = arg.table?["display"]?.string
            }
        case .skipEmpty:
            skipEmpty = arg.bool ?? arg.table?["skip_empty"]?.bool ?? false
            onDisplay = arg.table?["on_display"]?.bool
        case .axis: axis = arg.string ?? "horizontal"
        case .amount: amount = arg.table?["amount"]?.number ?? 50
        case .command:
            let argv = (arg.array ?? []).compactMap(\.string)
            if argv == ["/usr/bin/true"] { name = "swallow" }
            command = argv.map(Self.shellQuote).joined(separator: " ")
        case .app:
            app = arg.string ?? arg.table?["app"]?.string ?? "default_browser"
            menu = arg.table?["menu"]?.string
            item = arg.table?["item"]?.string
        }
    }

    /// The value written to the file.
    var toml: TOMLEdit.Value {
        guard let a = action else { return .string(name) }
        func one(_ v: TOMLEdit.Value) -> TOMLEdit.Value { .table([.init(name, v)]) }
        switch a.arg {
        case .none: return .string(name)
        case .direction:
            let v: TOMLEdit.Value = Int(direction).map { .number(Double($0)) } ?? .string(direction)
            return wrapAround.map { one(.table([.init("selector", v), .init("wrap_around", .bool($0))])) } ?? one(v)
        case .workspace:
            if let display {
                return one(.table([.init("workspace", .number(Double(workspace))), .init("display", .string(display))]))
            }
            return one(.number(Double(workspace)))
        case .moveToWorkspace:
            if let display {
                var fields: [TOMLEdit.Value.Field] = [.init("workspace", .number(Double(workspace))), .init("display", .string(display))]
                if !follow { fields.append(.init("follow", .bool(false))) }
                return one(.table(fields))
            }
            return follow ? one(.number(Double(workspace)))
                          : one(.table([.init("workspace", .number(Double(workspace))), .init("follow", .bool(false))]))
        case .skipEmpty:
            if let onDisplay {
                var fields: [TOMLEdit.Value.Field] = [.init("on_display", .bool(onDisplay))]
                if skipEmpty { fields.insert(.init("skip_empty", .bool(true)), at: 0) }
                return one(.table(fields))
            }
            return skipEmpty ? one(.bool(true)) : .string(name)
        case .axis: return one(.string(axis))
        case .amount: return one(.table([.init("amount", .number(amount))]))
        case .command: return one(.list(Self.shellSplit(command).map { .string($0) }, multiline: false))
        case .app:
            if menu != nil || item != nil {
                var fields: [TOMLEdit.Value.Field] = [.init("app", .string(app))]
                if let menu { fields.append(.init("menu", .string(menu))) }
                if let item { fields.append(.init("item", .string(item))) }
                return one(.table(fields))
            }
            return one(.string(app))
        }
    }

    /// In words, for the list.
    var summary: String {
        guard let a = action else { return name }
        switch a.arg {
        case .none: return a.title
        case .direction: return "\(a.title.replacingOccurrences(of: " in direction", with: "")) \(direction)"
        case .workspace: return "\(a.title) \(workspace + 1)" + (display.map { " (\($0) display)" } ?? "")
        case .moveToWorkspace: return "\(a.title) \(workspace + 1)" + (display.map { " (\($0) display)" } ?? "") + (follow ? "" : " (stay)")
        case .skipEmpty: return a.title + (skipEmpty ? " (skip empty)" : "")
        case .axis: return "\(a.title) \(axis)ly"
        case .amount: return "Resize by \(Int(amount)) px"
        case .command: return "Run \(command)"
        case .app: return "New \(app == "default_browser" ? "browser" : app) window"
        }
    }

    static func shellQuote(_ s: String) -> String {
        s.isEmpty || s.contains(where: { " \"'\\".contains($0) })
            ? "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            : s
    }

    /// "open -a \"Visual Studio Code\"" → ["open", "-a", "Visual Studio Code"].
    static func shellSplit(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?, escaped = false, any = false
        for ch in s {
            if escaped { cur.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if let q = quote { if ch == q { quote = nil } else { cur.append(ch) }; continue }
            if ch == "\"" || ch == "'" { quote = ch; any = true; continue }
            if ch == " " { if !cur.isEmpty || any { out.append(cur) }; cur = ""; any = false; continue }
            cur.append(ch)
        }
        if !cur.isEmpty || any { out.append(cur) }
        return out
    }
}

/// Shortcut text as the config file writes it: "Meta + Shift + H".
enum KeyCombo {
    /// From a recorded key press.
    static func text(keyCode: Int, flags: NSEvent.ModifierFlags) -> String? {
        guard let key = Config.keyName(keyCode) else { return nil }
        var parts: [String] = []
        if flags.contains(.command) { parts.append("Meta") }
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.option) { parts.append("Alt") }
        if flags.contains(.shift) { parts.append("Shift") }
        return (parts + [display(key)]).joined(separator: " + ")
    }

    /// Same key and modifiers, ignoring spelling ("cmd+h" = "Meta + H").
    static func same(_ a: String, _ b: String) -> Bool {
        guard let x = Config.parseCombo(a), let y = Config.parseCombo(b) else { return a == b }
        return x.0 == y.0 && x.1 == y.1
    }

    /// From `ctl key`: "Meta+Shift+K" → "Meta + Shift + K".
    static func normalize(_ s: String) -> String? {
        guard let (code, mods) = Config.parseCombo(s) else { return nil }
        var flags: NSEvent.ModifierFlags = []
        if mods.contains(.maskCommand) { flags.insert(.command) }
        if mods.contains(.maskControl) { flags.insert(.control) }
        if mods.contains(.maskAlternate) { flags.insert(.option) }
        if mods.contains(.maskShift) { flags.insert(.shift) }
        return text(keyCode: Int(code), flags: flags)
    }

    private static let spelled = ["bracketleft": "BracketLeft", "bracketright": "BracketRight"]
    static func display(_ key: String) -> String {
        spelled[key] ?? (key.count == 1 ? key.uppercased() : key.prefix(1).uppercased() + key.dropFirst())
    }
}

/// Built-in [keys] presets offered in Settings › Keyboard Shortcuts.
enum KeyPreset: String, CaseIterable, Identifiable {
    case option
    case ctrlOption = "ctrl_option"
    case command

    var id: String { rawValue }

    var title: String {
        switch self {
        case .option: "Option (⌥) — Default"
        case .ctrlOption: "Control + Option (⌃⌥) — Strict macOS"
        case .command: "Command (⌘) — Super Style"
        }
    }

    var subtitle: String {
        switch self {
        case .option: "Leaves Cmd shortcuts and Option+Arrow word jump untouched"
        case .ctrlOption: "Two-modifier layout for international keyboards (zero Option conflicts)"
        case .command: "Dedicated Cmd bindings (optionally remaps macOS screenshots to ⌘⌥3–5)"
        }
    }

    /// Normalized `[keys]` tables of the built-in presets, parsed once for exact preset detection.
    nonisolated private static let presetKeyMaps: [KeyPreset: [String: TOMLValue]] = {
        var out: [KeyPreset: [String: TOMLValue]] = [:]
        for preset in KeyPreset.allCases {
            var p = TOMLParser("[keys]\n" + preset.tomlBody)
            let entries = (try? p.parse()) ?? []
            var map: [String: TOMLValue] = [:]
            for e in entries where e.section == "keys" {
                map[KeyCombo.normalize(e.key) ?? e.key] = e.value
            }
            out[preset] = map
        }
        return out
    }()

    /// Exact detection: `[keys]` matches a built-in preset only when its full binding table matches.
    nonisolated static func detect(from rawKeys: [(combo: String, value: TOMLValue)]) -> KeyPreset? {
        var map: [String: TOMLValue] = [:]
        map.reserveCapacity(rawKeys.count)
        for row in rawKeys {
            map[KeyCombo.normalize(row.combo) ?? row.combo] = row.value
        }
        // Reject duplicate normalized combos and extra/missing keys.
        guard map.count == rawKeys.count else { return nil }
        for preset in KeyPreset.allCases {
            if presetKeyMaps[preset] == map { return preset }
        }
        return nil
    }

    var confirmMessage: String {
        switch self {
        case .option:
            "Replaces the [keys] section in your config with Miter's Option-based default shortcuts. Your other settings, rules, and comments are kept."
        case .ctrlOption:
            "Replaces the [keys] section in your config with Control+Option shortcuts (leaves Option+number free for international keyboards). Your other settings and rules are kept."
        case .command:
            "Replaces the [keys] section in your config with Command-based shortcuts. Note: this overrides macOS shortcuts like Cmd+Tab, Cmd+W, Cmd+1..0, and Cmd+Arrows."
        }
    }

    var tomlBody: String {
        switch self {
        case .option:
            return """
            # Focus windows (Option + H/J/K/L, or Ctrl + Option + Arrows).
            # Leaves Cmd+Arrows (line jump) and Option+Arrows (word jump) untouched.
            "Alt + H" = { move_focus = "left" }
            "Alt + J" = { move_focus = "down" }
            "Alt + K" = { move_focus = "up" }
            "Alt + L" = { move_focus = "right" }
            "Ctrl + Alt + Left" = { move_focus = "left" }
            "Ctrl + Alt + Down" = { move_focus = "down" }
            "Ctrl + Alt + Up" = { move_focus = "up" }
            "Ctrl + Alt + Right" = { move_focus = "right" }
            "Alt + Period" = "next_window"
            "Alt + Comma" = "prev_window"
            "Alt + Shift + Space" = "toggle_focus_floating"

            # Move / swap windows.
            "Alt + Shift + H" = { move_node = "left" }
            "Alt + Shift + J" = { move_node = "down" }
            "Alt + Shift + K" = { move_node = "up" }
            "Alt + Shift + L" = { move_node = "right" }

            # Layout, stacks, floating, and closing.
            "Alt + Slash" = "toggle_orientation"
            "Alt + F" = "toggle_fullscreen_within_gaps"
            "Ctrl + Alt + F" = "toggle_fullscreen"
            "Alt + T" = "toggle_window_floating"
            "Alt + G" = "toggle_stack"
            "Ctrl + Alt + H" = { join_window = "left" }
            "Ctrl + Alt + J" = { join_window = "down" }
            "Ctrl + Alt + K" = { join_window = "up" }
            "Ctrl + Alt + L" = { join_window = "right" }
            "Ctrl + Alt + G" = "unjoin_windows"
            "Alt + Shift + Q" = "close_window"
            "Alt + S" = "toggle_scratchpad"
            "Alt + Shift + S" = "move_to_scratchpad"
            "Ctrl + Alt + Space" = "cycle_layout"

            # Resize.
            "Alt + Minus" = { resize_window_shrink = "horizontal" }
            "Alt + Equal" = { resize_window_grow = "horizontal" }
            "Alt + Shift + Minus" = { resize_window_shrink = "vertical" }
            "Alt + Shift + Equal" = { resize_window_grow = "vertical" }

            # Switch workspaces (1-10 on the focused display).
            "Alt + 1" = { switch_to_workspace = 0 }
            "Alt + 2" = { switch_to_workspace = 1 }
            "Alt + 3" = { switch_to_workspace = 2 }
            "Alt + 4" = { switch_to_workspace = 3 }
            "Alt + 5" = { switch_to_workspace = 4 }
            "Alt + 6" = { switch_to_workspace = 5 }
            "Alt + 7" = { switch_to_workspace = 6 }
            "Alt + 8" = { switch_to_workspace = 7 }
            "Alt + 9" = { switch_to_workspace = 8 }
            "Alt + 0" = { switch_to_workspace = 9 }

            # Move focused window to a workspace and follow it.
            "Alt + Shift + 1" = { move_window_to_workspace = { workspace = 0, follow = true } }
            "Alt + Shift + 2" = { move_window_to_workspace = { workspace = 1, follow = true } }
            "Alt + Shift + 3" = { move_window_to_workspace = { workspace = 2, follow = true } }
            "Alt + Shift + 4" = { move_window_to_workspace = { workspace = 3, follow = true } }
            "Alt + Shift + 5" = { move_window_to_workspace = { workspace = 4, follow = true } }
            "Alt + Shift + 6" = { move_window_to_workspace = { workspace = 5, follow = true } }
            "Alt + Shift + 7" = { move_window_to_workspace = { workspace = 6, follow = true } }
            "Alt + Shift + 8" = { move_window_to_workspace = { workspace = 7, follow = true } }
            "Alt + Shift + 9" = { move_window_to_workspace = { workspace = 8, follow = true } }
            "Alt + Shift + 0" = { move_window_to_workspace = { workspace = 9, follow = true } }

            # Move focused window to a workspace without following it.
            "Ctrl + Alt + 1" = { move_window_to_workspace = { workspace = 0, follow = false } }
            "Ctrl + Alt + 2" = { move_window_to_workspace = { workspace = 1, follow = false } }
            "Ctrl + Alt + 3" = { move_window_to_workspace = { workspace = 2, follow = false } }
            "Ctrl + Alt + 4" = { move_window_to_workspace = { workspace = 3, follow = false } }
            "Ctrl + Alt + 5" = { move_window_to_workspace = { workspace = 4, follow = false } }
            "Ctrl + Alt + 6" = { move_window_to_workspace = { workspace = 5, follow = false } }
            "Ctrl + Alt + 7" = { move_window_to_workspace = { workspace = 6, follow = false } }
            "Ctrl + Alt + 8" = { move_window_to_workspace = { workspace = 7, follow = false } }
            "Ctrl + Alt + 9" = { move_window_to_workspace = { workspace = 8, follow = false } }
            "Ctrl + Alt + 0" = { move_window_to_workspace = { workspace = 9, follow = false } }

            # Workspace navigation.
            "Alt + Tab" = { next_workspace = true }
            "Alt + Shift + Tab" = { prev_workspace = true }
            "Alt + Backslash" = "switch_to_last_workspace"
            "Alt + BracketLeft" = "prev_workspace"
            "Alt + BracketRight" = "next_workspace"

            # Multi-display (Ctrl + Option + Shift).
            "Ctrl + Alt + Tab" = { focus_display = "next" }
            "Ctrl + Alt + Shift + Tab" = { swap_workspaces_with_display = "next" }
            "Ctrl + Alt + Shift + Left" = { move_window_to_display = "left" }
            "Ctrl + Alt + Shift + Right" = { move_window_to_display = "right" }
            "Ctrl + Alt + Shift + Up" = { move_window_to_display = "up" }
            "Ctrl + Alt + Shift + Down" = { move_window_to_display = "down" }
            "Ctrl + Alt + Shift + H" = { move_workspace_to_display = "left" }
            "Ctrl + Alt + Shift + J" = { move_workspace_to_display = "down" }
            "Ctrl + Alt + Shift + K" = { move_workspace_to_display = "up" }
            "Ctrl + Alt + Shift + L" = { move_workspace_to_display = "right" }
            "Ctrl + Alt + Shift + 1" = { move_window_to_workspace = { workspace = 0, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 2" = { move_window_to_workspace = { workspace = 1, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 3" = { move_window_to_workspace = { workspace = 2, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 4" = { move_window_to_workspace = { workspace = 3, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 5" = { move_window_to_workspace = { workspace = 4, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 6" = { move_window_to_workspace = { workspace = 5, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 7" = { move_window_to_workspace = { workspace = 6, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 8" = { move_window_to_workspace = { workspace = 7, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 9" = { move_window_to_workspace = { workspace = 8, display = "next", follow = true } }
            "Ctrl + Alt + Shift + 0" = { move_window_to_workspace = { workspace = 9, display = "next", follow = true } }

            # Launchers and config reload.
            "Alt + Return" = { new_window = { app = "com.apple.Terminal" } }
            "Alt + Shift + B" = { new_window = "default_browser" }
            "Alt + Shift + F" = { new_window = { app = "com.apple.finder", item = "New Finder Window" } }
            "Ctrl + Alt + Escape" = "reload_config"
            """

        case .ctrlOption:
            return """
            # Control + Option preset: leaves both Cmd and Option+key free
            # (safe on international keyboards where Option+digit types symbols).

            # Focus windows.
            "Ctrl + Alt + H" = { move_focus = "left" }
            "Ctrl + Alt + J" = { move_focus = "down" }
            "Ctrl + Alt + K" = { move_focus = "up" }
            "Ctrl + Alt + L" = { move_focus = "right" }
            "Ctrl + Alt + Left" = { move_focus = "left" }
            "Ctrl + Alt + Down" = { move_focus = "down" }
            "Ctrl + Alt + Up" = { move_focus = "up" }
            "Ctrl + Alt + Right" = { move_focus = "right" }
            "Ctrl + Alt + Period" = "next_window"
            "Ctrl + Alt + Comma" = "prev_window"
            "Ctrl + Alt + Shift + Space" = "toggle_focus_floating"

            # Move / swap windows.
            "Ctrl + Alt + Shift + H" = { move_node = "left" }
            "Ctrl + Alt + Shift + J" = { move_node = "down" }
            "Ctrl + Alt + Shift + K" = { move_node = "up" }
            "Ctrl + Alt + Shift + L" = { move_node = "right" }
            "Ctrl + Alt + Shift + Left" = { move_node = "left" }
            "Ctrl + Alt + Shift + Down" = { move_node = "down" }
            "Ctrl + Alt + Shift + Up" = { move_node = "up" }
            "Ctrl + Alt + Shift + Right" = { move_node = "right" }

            # Layout, stacks, floating, and closing.
            "Ctrl + Alt + Slash" = "toggle_orientation"
            "Ctrl + Alt + F" = "toggle_fullscreen_within_gaps"
            "Ctrl + Alt + Shift + F" = "toggle_fullscreen"
            "Ctrl + Alt + T" = "toggle_window_floating"
            "Ctrl + Alt + G" = "toggle_stack"
            "Ctrl + Alt + Shift + G" = "unjoin_windows"
            "Meta + Ctrl + Alt + H" = { join_window = "left" }
            "Meta + Ctrl + Alt + J" = { join_window = "down" }
            "Meta + Ctrl + Alt + K" = { join_window = "up" }
            "Meta + Ctrl + Alt + L" = { join_window = "right" }
            "Ctrl + Alt + Q" = "close_window"
            "Ctrl + Alt + S" = "toggle_scratchpad"
            "Ctrl + Alt + Shift + S" = "move_to_scratchpad"
            "Ctrl + Alt + Space" = "cycle_layout"

            # Resize.
            "Ctrl + Alt + Minus" = { resize_window_shrink = "horizontal" }
            "Ctrl + Alt + Equal" = { resize_window_grow = "horizontal" }
            "Ctrl + Alt + Shift + Minus" = { resize_window_shrink = "vertical" }
            "Ctrl + Alt + Shift + Equal" = { resize_window_grow = "vertical" }

            # Switch workspaces (1-10 on the focused display).
            "Ctrl + Alt + 1" = { switch_to_workspace = 0 }
            "Ctrl + Alt + 2" = { switch_to_workspace = 1 }
            "Ctrl + Alt + 3" = { switch_to_workspace = 2 }
            "Ctrl + Alt + 4" = { switch_to_workspace = 3 }
            "Ctrl + Alt + 5" = { switch_to_workspace = 4 }
            "Ctrl + Alt + 6" = { switch_to_workspace = 5 }
            "Ctrl + Alt + 7" = { switch_to_workspace = 6 }
            "Ctrl + Alt + 8" = { switch_to_workspace = 7 }
            "Ctrl + Alt + 9" = { switch_to_workspace = 8 }
            "Ctrl + Alt + 0" = { switch_to_workspace = 9 }

            # Move focused window to a workspace and follow it.
            "Ctrl + Alt + Shift + 1" = { move_window_to_workspace = { workspace = 0, follow = true } }
            "Ctrl + Alt + Shift + 2" = { move_window_to_workspace = { workspace = 1, follow = true } }
            "Ctrl + Alt + Shift + 3" = { move_window_to_workspace = { workspace = 2, follow = true } }
            "Ctrl + Alt + Shift + 4" = { move_window_to_workspace = { workspace = 3, follow = true } }
            "Ctrl + Alt + Shift + 5" = { move_window_to_workspace = { workspace = 4, follow = true } }
            "Ctrl + Alt + Shift + 6" = { move_window_to_workspace = { workspace = 5, follow = true } }
            "Ctrl + Alt + Shift + 7" = { move_window_to_workspace = { workspace = 6, follow = true } }
            "Ctrl + Alt + Shift + 8" = { move_window_to_workspace = { workspace = 7, follow = true } }
            "Ctrl + Alt + Shift + 9" = { move_window_to_workspace = { workspace = 8, follow = true } }
            "Ctrl + Alt + Shift + 0" = { move_window_to_workspace = { workspace = 9, follow = true } }

            # Workspace navigation.
            "Ctrl + Alt + Tab" = { next_workspace = true }
            "Ctrl + Alt + Shift + Tab" = { prev_workspace = true }
            "Ctrl + Alt + Backslash" = "switch_to_last_workspace"
            "Ctrl + Alt + BracketLeft" = "prev_workspace"
            "Ctrl + Alt + BracketRight" = "next_workspace"

            # Multi-display (Cmd + Ctrl + Option).
            "Meta + Ctrl + Alt + Space" = { focus_display = "next" }
            "Meta + Ctrl + Alt + Tab" = { swap_workspaces_with_display = "next" }
            "Meta + Ctrl + Alt + Left" = { move_window_to_display = "left" }
            "Meta + Ctrl + Alt + Right" = { move_window_to_display = "right" }
            "Meta + Ctrl + Alt + Up" = { move_window_to_display = "up" }
            "Meta + Ctrl + Alt + Down" = { move_window_to_display = "down" }
            "Meta + Ctrl + Alt + 1" = { move_window_to_workspace = { workspace = 0, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 2" = { move_window_to_workspace = { workspace = 1, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 3" = { move_window_to_workspace = { workspace = 2, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 4" = { move_window_to_workspace = { workspace = 3, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 5" = { move_window_to_workspace = { workspace = 4, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 6" = { move_window_to_workspace = { workspace = 5, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 7" = { move_window_to_workspace = { workspace = 6, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 8" = { move_window_to_workspace = { workspace = 7, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 9" = { move_window_to_workspace = { workspace = 8, display = "next", follow = true } }
            "Meta + Ctrl + Alt + 0" = { move_window_to_workspace = { workspace = 9, display = "next", follow = true } }

            # Launchers and config reload.
            "Ctrl + Alt + Return" = { new_window = { app = "com.apple.Terminal" } }
            "Ctrl + Alt + Shift + B" = { new_window = "default_browser" }
            "Ctrl + Alt + Escape" = "reload_config"
            """

        case .command:
            return """
            # Command (Super) preset: dedicated Cmd bindings for window management.
            # Pairs with macOS screenshots remapped to Cmd+Opt+3/4/5 & Cmd+Ctrl+Opt+3/4.

            # Focus windows.
            "Meta + Left" = { move_focus = "left" }
            "Meta + Down" = { move_focus = "down" }
            "Meta + Up" = { move_focus = "up" }
            "Meta + Right" = { move_focus = "right" }
            "Alt + H" = { move_focus = "left" }
            "Alt + J" = { move_focus = "down" }
            "Alt + K" = { move_focus = "up" }
            "Alt + L" = { move_focus = "right" }
            "Alt + Tab" = "next_window"
            "Alt + Shift + Tab" = "prev_window"
            "Meta + Alt + Tab" = "next_window"
            "Meta + Alt + Shift + Tab" = "prev_window"
            "Meta + Ctrl + Left" = "prev_window"
            "Meta + Ctrl + Right" = "next_window"
            "Meta + Shift + Space" = "toggle_focus_floating"

            # Move / swap windows.
            "Meta + Shift + Left" = { move_node = "left" }
            "Meta + Shift + Down" = { move_node = "down" }
            "Meta + Shift + Up" = { move_node = "up" }
            "Meta + Shift + Right" = { move_node = "right" }
            "Alt + Shift + H" = { move_node = "left" }
            "Alt + Shift + J" = { move_node = "down" }
            "Alt + Shift + K" = { move_node = "up" }
            "Alt + Shift + L" = { move_node = "right" }
            "Alt + Shift + Left" = { move_node = "left" }
            "Alt + Shift + Down" = { move_node = "down" }
            "Alt + Shift + Up" = { move_node = "up" }
            "Alt + Shift + Right" = { move_node = "right" }

            # Layout, stacks, floating, and closing.
            "Meta + W" = "close_window"
            "Meta + J" = "toggle_orientation"
            "Meta + Ctrl + F" = "toggle_fullscreen_within_gaps"
            "Meta + Alt + Shift + F" = "toggle_fullscreen"
            "Alt + Ctrl + F" = "toggle_fullscreen"
            "Alt + Ctrl + T" = "toggle_window_floating"
            "Meta + G" = "toggle_stack"
            "Meta + Alt + L" = "toggle_stack"
            "Meta + Alt + Left" = { join_window = "left" }
            "Meta + Alt + Down" = { join_window = "down" }
            "Meta + Alt + Up" = { join_window = "up" }
            "Meta + Alt + Right" = { join_window = "right" }
            "Alt + Ctrl + Shift + H" = { join_window = "left" }
            "Alt + Ctrl + Shift + J" = { join_window = "down" }
            "Alt + Ctrl + Shift + K" = { join_window = "up" }
            "Alt + Ctrl + Shift + L" = { join_window = "right" }
            "Meta + Alt + G" = "unjoin_windows"
            "Alt + Ctrl + R" = "unjoin_windows"
            "Meta + S" = "toggle_scratchpad"
            "Meta + Shift + S" = "move_to_scratchpad"
            "Meta + Alt + Space" = "cycle_layout"

            # Resize.
            "Alt + Minus" = { resize_window_by = { amount = -50.0 } }
            "Alt + Equal" = { resize_window_by = { amount = 50.0 } }
            "Meta + Minus" = { resize_window_shrink = "horizontal" }
            "Meta + Equal" = { resize_window_grow = "horizontal" }
            "Meta + Shift + Minus" = { resize_window_shrink = "vertical" }
            "Meta + Shift + Equal" = { resize_window_grow = "vertical" }
            "Meta + Alt + Minus" = { resize_window_by = { amount = -25.0 } }
            "Meta + Alt + Equal" = { resize_window_by = { amount = 25.0 } }
            "Meta + Ctrl + Minus" = { resize_window_by = { amount = -100.0 } }
            "Meta + Ctrl + Equal" = { resize_window_by = { amount = 100.0 } }

            # Switch workspaces.
            "Meta + 1" = { switch_to_workspace = 0 }
            "Meta + 2" = { switch_to_workspace = 1 }
            "Meta + 3" = { switch_to_workspace = 2 }
            "Meta + 4" = { switch_to_workspace = 3 }
            "Meta + 5" = { switch_to_workspace = 4 }
            "Meta + 6" = { switch_to_workspace = 5 }
            "Meta + 7" = { switch_to_workspace = 6 }
            "Meta + 8" = { switch_to_workspace = 7 }
            "Meta + 9" = { switch_to_workspace = 8 }
            "Meta + 0" = { switch_to_workspace = 9 }

            # Move focused window to a workspace and follow it.
            "Meta + Shift + 1" = { move_window_to_workspace = { workspace = 0, follow = true } }
            "Meta + Shift + 2" = { move_window_to_workspace = { workspace = 1, follow = true } }
            "Meta + Shift + 3" = { move_window_to_workspace = { workspace = 2, follow = true } }
            "Meta + Shift + 4" = { move_window_to_workspace = { workspace = 3, follow = true } }
            "Meta + Shift + 5" = { move_window_to_workspace = { workspace = 4, follow = true } }
            "Meta + Shift + 6" = { move_window_to_workspace = { workspace = 5, follow = true } }
            "Meta + Shift + 7" = { move_window_to_workspace = { workspace = 6, follow = true } }
            "Meta + Shift + 8" = { move_window_to_workspace = { workspace = 7, follow = true } }
            "Meta + Shift + 9" = { move_window_to_workspace = { workspace = 8, follow = true } }
            "Meta + Shift + 0" = { move_window_to_workspace = { workspace = 9, follow = true } }

            # Move to a workspace without following it.
            "Meta + Shift + Alt + 1" = { move_window_to_workspace = { workspace = 0, follow = false } }
            "Meta + Shift + Alt + 2" = { move_window_to_workspace = { workspace = 1, follow = false } }
            "Meta + Shift + Alt + 3" = { move_window_to_workspace = { workspace = 2, follow = false } }
            "Meta + Shift + Alt + 4" = { move_window_to_workspace = { workspace = 3, follow = false } }
            "Meta + Shift + Alt + 5" = { move_window_to_workspace = { workspace = 4, follow = false } }
            "Meta + Shift + Alt + 6" = { move_window_to_workspace = { workspace = 5, follow = false } }
            "Meta + Shift + Alt + 7" = { move_window_to_workspace = { workspace = 6, follow = false } }
            "Meta + Shift + Alt + 8" = { move_window_to_workspace = { workspace = 7, follow = false } }
            "Meta + Shift + Alt + 9" = { move_window_to_workspace = { workspace = 8, follow = false } }
            "Meta + Shift + Alt + 0" = { move_window_to_workspace = { workspace = 9, follow = false } }

            # Workspace navigation.
            "Meta + Tab" = { next_workspace = true }
            "Meta + Shift + Tab" = { prev_workspace = true }
            "Meta + Ctrl + Tab" = "switch_to_last_workspace"
            "Meta + BracketLeft" = "prev_workspace"
            "Meta + BracketRight" = "next_workspace"

            # Multi-display (Cmd + Ctrl + Shift).
            "Ctrl + Alt + Tab" = { focus_display = "next" }
            "Ctrl + Alt + Shift + Tab" = { focus_display = "prev" }
            "Meta + Ctrl + Shift + Tab" = { swap_workspaces_with_display = "next" }
            "Meta + Ctrl + Shift + Left" = { move_window_to_display = "left" }
            "Meta + Ctrl + Shift + Right" = { move_window_to_display = "right" }
            "Meta + Shift + Alt + Left" = { move_workspace_to_display = "left" }
            "Meta + Shift + Alt + Right" = { move_workspace_to_display = "right" }
            "Meta + Shift + Alt + Up" = { move_workspace_to_display = "up" }
            "Meta + Shift + Alt + Down" = { move_workspace_to_display = "down" }
            "Meta + Ctrl + Shift + 1" = { move_window_to_workspace = { workspace = 0, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 2" = { move_window_to_workspace = { workspace = 1, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 3" = { move_window_to_workspace = { workspace = 2, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 4" = { move_window_to_workspace = { workspace = 3, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 5" = { move_window_to_workspace = { workspace = 4, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 6" = { move_window_to_workspace = { workspace = 5, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 7" = { move_window_to_workspace = { workspace = 6, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 8" = { move_window_to_workspace = { workspace = 7, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 9" = { move_window_to_workspace = { workspace = 8, display = "next", follow = true } }
            "Meta + Ctrl + Shift + 0" = { move_window_to_workspace = { workspace = 9, display = "next", follow = true } }

            # Launchers (Ghostty falls back to Terminal automatically if not installed).
            "Meta + Enter" = { new_window = { app = "com.mitchellh.ghostty" } }
            "Meta + Shift + B" = { new_window = "default_browser" }
            "Meta + Shift + F" = { new_window = { app = "com.apple.finder", item = "New Finder Window" } }
            "Meta + Shift + M" = { new_window = { app = "com.apple.Music" } }
            "Alt + Ctrl + Escape" = "reload_config"

            # Swallow Cmd+H so apps don't disappear from tiling while using Cmd bindings.
            "Meta + H" = "swallow"
            "Meta + Alt + H" = "swallow"
            """
        }
    }
}

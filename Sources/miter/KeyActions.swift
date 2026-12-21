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
        case .skipEmpty: skipEmpty = arg.bool ?? false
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
        case .skipEmpty: return skipEmpty ? one(.bool(true)) : .string(name)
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

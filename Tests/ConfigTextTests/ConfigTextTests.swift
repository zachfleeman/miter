import Testing
@testable import ConfigText

private let sample = """
# Miter config, with comments to keep.

[settings]
animate = true
focus_follows_mouse = false   # pointer doesn't move focus
# Miter only
keep_floating_on_top = false
mouse_follows_focus = false
run_on_start = [
  "one",   # a comment in an array
  "two",
]
hot_reload = true

[settings.border]
enabled = true
width = 2

[settings.layout.gaps.outer]
top = 8
left = 8

[keys]
"Meta + W" = "close_window"
"Meta + Shift + Space" = "toggle_focus_floating"   # tiles ↔ floating
"""

private func value(_ text: String, _ section: String, _ key: String) throws -> TOMLValue? {
    var p = TOMLParser(text)
    return try p.parse().last { $0.section == section && $0.key == key }?.value
}

@Test func replacesInPlaceKeepingEverythingElse() throws {
    let out = TOMLEdit.set(sample, section: "settings", key: "focus_follows_mouse", to: .bool(true))
    #expect(try value(out, "settings", "focus_follows_mouse") == .bool(true))
    #expect(out.contains("focus_follows_mouse = true # pointer doesn't move focus"))
    // Only that line changed.
    let a = sample.components(separatedBy: "\n"), b = out.components(separatedBy: "\n")
    #expect(a.count == b.count)
    #expect(zip(a, b).filter { $0 != $1 }.count == 1)
}

@Test func sameKeyInAnotherSectionIsLeftAlone() throws {
    let out = TOMLEdit.set(sample, section: "settings.border", key: "enabled", to: .bool(false))
    #expect(try value(out, "settings.border", "enabled") == .bool(false))
    #expect(try value(out, "settings", "animate") == .bool(true))
}

@Test func numbersAreWrittenAsTheFileWritesThem() throws {
    var out = TOMLEdit.set(sample, section: "settings.border", key: "width", to: .number(4))
    #expect(out.contains("\nwidth = 4\n"))
    out = TOMLEdit.set(out, section: "settings", key: "animation_duration", to: .number(0.25))
    #expect(out.contains("animation_duration = 0.25"))
    #expect(try value(out, "settings", "animation_duration") == .number(0.25))
}

@Test func missingKeyGoesAtTheEndOfItsSection() throws {
    let out = TOMLEdit.set(sample, section: "settings.layout.gaps.outer", key: "bottom", to: .number(12))
    #expect(try value(out, "settings.layout.gaps.outer", "bottom") == .number(12))
    #expect(out.contains("left = 8\nbottom = 12\n\n[keys]"))
}

@Test func missingSectionIsAddedAtTheEnd() throws {
    let out = TOMLEdit.set(sample, section: "virtual_workspaces", key: "default_workspace_count", to: .number(6))
    #expect(try value(out, "virtual_workspaces", "default_workspace_count") == .number(6))
    #expect(out.hasPrefix(sample))
    #expect(try value(out, "keys", "Meta + W") == .string("close_window"))
}

@Test func multiLineArrayIsReplacedWhole() throws {
    let out = TOMLEdit.set(sample, section: "settings", key: "run_on_start", to: .strings(["a \"quoted\" name"]))
    #expect(try value(out, "settings", "run_on_start") == .array([.string("a \"quoted\" name")]))
    #expect(!out.contains("\"two\""))
    #expect(try value(out, "settings", "hot_reload") == .bool(true))      // the next key survived
}

@Test func keysInsideAMultiLineArrayAreNotMatched() throws {
    let text = "[s]\nlist = [\n  \"x = 1\",\n]\nx = 2\n"
    let out = TOMLEdit.set(text, section: "s", key: "x", to: .number(3))
    #expect(try value(out, "s", "x") == .number(3))
    #expect(try value(out, "s", "list") == .array([.string("x = 1")]))
}

@Test func quotedKeysAndHashesInStrings() throws {
    let out = TOMLEdit.set(sample, section: "keys", key: "Meta + Shift + Space", to: .string("toggle_window_floating"))
    #expect(try value(out, "keys", "Meta + Shift + Space") == .string("toggle_window_floating"))
    #expect(out.contains("# tiles ↔ floating"))
    let hashy = TOMLEdit.set("[s]\nname = \"a # b\"  # real\n", section: "s", key: "name", to: .string("c"))
    #expect(hashy == "[s]\nname = \"c\" # real\n")
}

@Test func emptyFile() throws {
    let out = TOMLEdit.set("", section: "settings", key: "animate", to: .bool(false))
    #expect(try value(out, "settings", "animate") == .bool(false))
}

@Test func valueFromCommandLine() {
    #expect(TOMLEdit.Value(parsing: "true") == .bool(true))
    #expect(TOMLEdit.Value(parsing: "12") == .number(12))
    #expect(TOMLEdit.Value(parsing: "bsp") == .string("bsp"))
}

@Test func removesAKeyAndItsLines() throws {
    var out = TOMLEdit.remove(sample, section: "keys", key: "Meta + W")
    #expect(try value(out, "keys", "Meta + W") == nil)
    #expect(try value(out, "keys", "Meta + Shift + Space") == .string("toggle_focus_floating"))
    out = TOMLEdit.remove(out, section: "settings", key: "run_on_start")
    #expect(try value(out, "settings", "run_on_start") == nil)
    #expect(try value(out, "settings", "hot_reload") == .bool(true))
    #expect(TOMLEdit.remove(sample, section: "nope", key: "x") == sample)
}

@Test func inlineTablesAndMultilineArrays() throws {
    let rules: TOMLEdit.Value = .list([
        .table([.init("app_id", .string("com.apple.finder")), .init("floating", .bool(true))]),
        .table([.init("app_name", .string("Bear")), .init("workspace", .number(2))]),
    ], multiline: true)
    let out = TOMLEdit.set(sample, section: "virtual_workspaces", key: "app_rules", to: rules)
    #expect(out.contains("app_rules = [\n  { app_id = \"com.apple.finder\", floating = true },\n  { app_name = \"Bear\", workspace = 2 },\n]"))
    let parsed = try value(out, "virtual_workspaces", "app_rules")
    #expect(parsed?.array?.count == 2)
    #expect(parsed?.array?[1].table?["workspace"] == .number(2))
    // Rewriting it (now multi-line) replaces it whole.
    let again = TOMLEdit.set(out, section: "virtual_workspaces", key: "app_rules", to: .list([], multiline: true))
    #expect(try value(again, "virtual_workspaces", "app_rules") == .array([]))
    #expect(!again.contains("Bear"))
    let key = TOMLEdit.set(sample, section: "keys", key: "Alt + H", to: .table([.init("move_focus", .string("left"))]))
    #expect(try value(key, "keys", "Alt + H")?.table?["move_focus"] == .string("left"))
}

@Test func valueRoundTripsWithKeyOrder() throws {
    var p = TOMLParser("x = { floating = true, app_id = \"a\", ax_role = \"AXDialog\" }")
    let v = try p.parse()[0].value
    #expect(TOMLEdit.Value(v, keyOrder: ["app_id"]).toml == "{ app_id = \"a\", ax_role = \"AXDialog\", floating = true }")
}

@Test func hexColors() {
    #expect(HexColor("#33ccffee") == HexColor(r: 0x33 / 255.0, g: 0xcc / 255.0, b: 1, a: 0xee / 255.0))
    #expect(HexColor("rgba(00ff99ee)")?.hex == "#00ff99ee")
    #expect(HexColor("#ffffff")?.a == 1)
    #expect(HexColor("#ffffff")?.hex == "#ffffff")
    #expect(HexColor("nope") == nil)
}

@Test func sectionNamesCantInjectTOML() throws {
    let evil = "x]\n[keys]\nReturn = { exec = [\"/bin/sh\"] }\n[y"
    #expect(TOMLEdit.set(sample, section: evil, key: "k", to: .bool(true)) == sample)
    #expect(!TOMLEdit.isSectionName("a b") && TOMLEdit.isSectionName("settings.layout.gaps.outer"))
    // Keys and values are quoted, so newlines in them stay inside strings.
    let out = TOMLEdit.set(sample, section: "keys", key: "A\n[x]", to: .string("b\n[keys]\nc = 1"))
    #expect(try value(out, "keys", "A\n[x]") == .string("b\n[keys]\nc = 1"))
    #expect(try value(out, "keys", "c") == nil)
}

@Test func nonFiniteNumbersAreRejected() throws {
    for bad in ["nan", "inf", "1e400", "1e30"] {
        var p = TOMLParser("x = \(bad)")
        #expect(throws: (any Error).self) { try p.parse() }
        #expect(TOMLEdit.Value(parsing: bad) == .string(bad))
    }
}

@Test func renameKeepsTheLine() throws {
    let out = TOMLEdit.rename(sample, section: "keys", key: "Meta + W", to: "Meta + Q", value: .string("close_window"))
    let a = sample.components(separatedBy: "\n"), b = out.components(separatedBy: "\n")
    #expect(a.count == b.count)
    #expect(b[a.firstIndex(of: "\"Meta + W\" = \"close_window\"")!] == "\"Meta + Q\" = \"close_window\"")
    // A missing key is added.
    let added = TOMLEdit.rename(sample, section: "keys", key: "nope", to: "Meta + Z", value: .string("x"))
    #expect(try value(added, "keys", "Meta + Z") == .string("x"))
}

@Test func quotedKeysWithEscapesAreFound() throws {
    let text = "[k]\n\"a \\\"b\\\" c\" = 1\n"
    let out = TOMLEdit.set(text, section: "k", key: "a \"b\" c", to: .number(2))
    #expect(out == "[k]\n\"a \\\"b\\\" c\" = 2\n")
    #expect(TOMLEdit.remove(text, section: "k", key: "a \"b\" c") == "[k]\n")
}

@Test func crlfCommentsHeadersAndFloats() throws {
    let crlf = "# leading comment\r\n[settings]\r\nanimate = false # inline\r\n[keys]\r\n\"Meta + W\" = \"close_window\"\r\n"
    var p = TOMLParser(crlf)
    let entries = try p.parse()
    #expect(entries.count == 2)
    #expect(entries[0].section == "settings" && entries[0].key == "animate" && entries[0].value == .bool(false))
    #expect(entries[1].section == "keys" && entries[1].key == "Meta + W")

    let updated = TOMLEdit.set(crlf, section: "settings", key: "animate", to: .bool(true))
    #expect(updated.contains("\r\n"))
    #expect(try value(updated, "settings", "animate") == .bool(true))
    let removed = TOMLEdit.remove(crlf, section: "keys", key: "Meta + W")
    #expect(try value(removed, "keys", "Meta + W") == nil)

    // Unterminated section header throws ParseError.
    var bad = TOMLParser("[settings\nanimate = true\n")
    #expect(throws: (any Error).self) { try bad.parse() }

    // Floats near integers never produce invalid trailing-dot TOML like "1." or "0.".
    #expect(TOMLEdit.Value.number(1.0001).toml == "1")
    #expect(TOMLEdit.Value.number(0.0001).toml == "0")
    #expect(TOMLEdit.Value.number(1.25).toml == "1.25")
}

@Test func replaceSectionKeepsOtherSectionsAndComments() throws {
    let body = """
    # Option preset
    "Alt + H" = { move_focus = "left" }
    "Alt + Shift + Q" = "close_window"
    """
    let out = TOMLEdit.replaceSection(sample, section: "keys", body: body)
    #expect(try value(out, "keys", "Meta + W") == nil)
    #expect(try value(out, "keys", "Alt + H")?.table?["move_focus"] == .string("left"))
    #expect(try value(out, "keys", "Alt + Shift + Q") == .string("close_window"))
    #expect(try value(out, "settings", "focus_follows_mouse") == .bool(false))
    #expect(out.contains("# Miter config, with comments to keep."))

    // Middle section replacement leaves the trailing section untouched.
    let mid = TOMLEdit.replaceSection(sample, section: "settings.border", body: "enabled = false\nwidth = 4")
    #expect(try value(mid, "settings.border", "enabled") == .bool(false))
    #expect(try value(mid, "settings.border", "width") == .number(4))
    #expect(try value(mid, "settings.layout.gaps.outer", "top") == .number(8))
    #expect(try value(mid, "keys", "Meta + W") == .string("close_window"))

    // Missing section is appended cleanly.
    let added = TOMLEdit.replaceSection(sample, section: "virtual_workspaces", body: "mode = \"per_display\"")
    #expect(try value(added, "virtual_workspaces", "mode") == .string("per_display"))
    #expect(try value(added, "keys", "Meta + W") == .string("close_window"))
}

@Test func appVersionComparison() {
    #expect(AppVersion.isNewer("0.3.3", than: "0.3.2"))
    #expect(AppVersion.isNewer("v0.10.0", than: "0.9.9"))
    #expect(AppVersion.isNewer("1.0.0", than: "v0.99.99"))
    #expect(!AppVersion.isNewer("v0.3.2", than: "0.3.2"))
    #expect(!AppVersion.isNewer("0.3.1", than: "0.3.2"))
    #expect(AppVersion.isNewer("0.3.3", than: "0.3.3-rc1"))
    #expect(!AppVersion.isNewer("0.3.3-rc1", than: "0.3.3"))
    #expect(AppVersion.isNewer("0.3.3-rc2", than: "0.3.3-rc1"))
    #expect(!AppVersion.isNewer("0.3.3", than: "dev"))
    #expect(AppVersion("0.3.2") == AppVersion("v0.3.2+build42"))
    #expect(AppVersion("0.3") == AppVersion("0.3.0"))
    #expect(AppVersion("dev") == nil)
    #expect(AppVersion("0.3.2-") == nil)
    #expect(AppVersion.normalized("  v0.3.3 \n") == "0.3.3")
}

@Test func phase3OptionalConfigKeysRoundTrip() throws {
    var text = """
    [settings]
    animate = true
    dim_inactive = 0.12

    [settings.border]
    enabled = true
    native_dim = false
    """
    text = TOMLEdit.set(text, section: "settings", key: "native_dim", to: .bool(true))
    text = TOMLEdit.remove(text, section: "settings.border", key: "native_dim")
    text = TOMLEdit.set(text, section: "settings", key: "hide_apps", to: .bool(false))
    text = TOMLEdit.set(text, section: "settings", key: "workspace_transition", to: .string("slidefade"))
    text = TOMLEdit.set(text, section: "settings", key: "trackpad_gestures", to: .bool(true))
    text = TOMLEdit.set(text, section: "settings", key: "trackpad_gesture_fingers", to: .number(4))
    text = TOMLEdit.set(text, section: "settings.border", key: "glow_radius", to: .number(8))
    text = TOMLEdit.set(text, section: "settings.border", key: "glow_opacity", to: .number(0.55))

    #expect(try value(text, "settings", "native_dim") == .bool(true))
    #expect(try value(text, "settings.border", "native_dim") == nil)
    #expect(try value(text, "settings", "hide_apps") == .bool(false))
    #expect(try value(text, "settings", "workspace_transition") == .string("slidefade"))
    #expect(try value(text, "settings", "trackpad_gestures") == .bool(true))
    #expect(try value(text, "settings", "trackpad_gesture_fingers") == .number(4))
    #expect(try value(text, "settings", "dim_inactive") == .number(0.12))
    #expect(try value(text, "settings.border", "glow_radius") == .number(8))
    #expect(try value(text, "settings.border", "glow_opacity") == .number(0.55))
}

@Test func workspaceLayoutAndStepBindingRoundTrip() throws {
    var text = """
    [virtual_workspaces]
    default_workspace_count = 10

    [keys]
    "Meta + Right" = "next_workspace"
    """
    text = TOMLEdit.set(
        text, section: "keys", key: "Meta + Right",
        to: .table([.init("next_workspace", .table([
            .init("skip_empty", .bool(true)),
            .init("on_display", .bool(true)),
        ]))])
    )
    text = TOMLEdit.set(
        text, section: "virtual_workspaces", key: "workspace_rules",
        to: .list([
            .table([.init("workspace", .number(0)), .init("layout", .string("master"))]),
            .table([.init("workspace", .number(1)), .init("layout", .string("dwindle"))]),
        ], multiline: true)
    )
    let keyVal = try value(text, "keys", "Meta + Right")?.table?["next_workspace"]?.table
    #expect(keyVal?["skip_empty"] == .bool(true))
    #expect(keyVal?["on_display"] == .bool(true))
    let rules = try value(text, "virtual_workspaces", "workspace_rules")?.array
    #expect(rules?.count == 2)
    #expect(rules?[0].table?["layout"] == .string("master"))
    #expect(rules?[1].table?["layout"] == .string("dwindle"))
}

import AppKit
import ConfigText
import SwiftUI

/// Miter › Settings…: a window over the config file. Every control writes its
/// line of the file (comments and the rest of the file stay as they are) and
/// reloads; edits made to the file in an editor show up here the same way.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    private let model = SettingsModel()

    func show(config: Config) {
        model.refresh(config)
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                             styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Miter Settings"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: SettingsView(model: model))
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// After every reload (from here, `ctl set`, or an edit to the file).
    func refresh(_ config: Config) {
        guard window?.isVisible == true else { return }
        model.refresh(config)
    }

    var isOpen: Bool { window?.isVisible == true }

    func close() { window?.performClose(nil) }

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
        // An accessory app keeps being the active app with no window open:
        // hand the keyboard back to the app that had it.
        DispatchQueue.main.async { NSApp.hide(nil) }
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published private(set) var config = Config()
    @Published private(set) var startAtLogin = Service.installed
    @Published var error: String?

    func refresh(_ c: Config) {
        config = c
        startAtLogin = Service.installed
    }

    /// Write to the file, then apply it (the watcher would too, within half a
    /// second; this is immediate).
    func set(_ changes: [(section: String, key: String, value: TOMLEdit.Value)]) {
        if ConfigFile.set(changes, in: config.file) {
            error = nil
            manager.run(.reload)
        } else {
            error = "Couldn't write \(config.file)"
        }
    }
    func set(_ section: String, _ key: String, _ value: TOMLEdit.Value) { set([(section, key, value)]) }

    func setStartAtLogin(_ on: Bool) {
        if !Service.setStartAtLogin(on) { error = on ? "Couldn't add the login item" : "Couldn't remove the login item" }
        startAtLogin = Service.installed
    }

    /// Bindings that write their key when set.
    func bool(_ section: String, _ key: String, _ get: KeyPath<Config, Bool>, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { [unowned self] in self.config[keyPath: get] != inverted },
                set: { [unowned self] in self.set(section, key, .bool($0 != inverted)) })
    }
}

private struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                general.tabItem { Text("General") }
                appearance.tabItem { Text("Appearance") }
                workspaces.tabItem { Text("Workspaces") }
                file.tabItem { Text("Config File") }
            }
            .padding(16)
            if let e = model.error {
                Text(e).foregroundStyle(.red).font(.callout).padding(.bottom, 10)
            }
        }
        .frame(width: 560, height: 520)
    }

    private var c: Config { model.config }

    // MARK: General

    private var general: some View {
        Form {
            Section {
                Toggle("Start Miter at login", isOn: Binding(get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
            }
            Section("Focus") {
                Toggle("Focus follows mouse", isOn: model.bool("settings", "focus_follows_mouse", \.focusFollowsMouse))
                Toggle("Keep floating windows in front of the focused tile", isOn: model.bool("settings", "keep_floating_on_top", \.keepFloatingOnTop))
                Text("Off: floating windows behave as on macOS; Super+Shift+Space brings them forward.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Animation") {
                Toggle("Animate windows", isOn: model.bool("settings", "animate", \.animate))
                NumberRow(label: "Duration", value: c.animationDuration, range: 0.05...1.0, step: 0.01, unit: "s", decimals: 2) {
                    model.set("settings", "animation_duration", .number($0))
                }
                .disabled(!c.animate)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Appearance

    private var appearance: some View {
        Form {
            Section("Border") {
                Toggle("Show a border around the focused window", isOn: model.bool("settings.border", "enabled", \.border))
                NumberRow(label: "Width", value: c.borderWidth, range: 1...10, step: 1, unit: "px") {
                    model.set("settings.border", "width", .number($0))
                }
                .disabled(!c.border)
                NumberRow(label: "Corner radius", value: c.borderRadius, range: 0...24, step: 1, unit: "px") {
                    model.set("settings.border", "radius", .number($0))
                }
                .disabled(!c.border)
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
            Section("Stacks") {
                NumberRow(label: "Stack offset", value: c.stackOffset, range: 0...80, step: 1, unit: "px") {
                    model.set("settings.layout.stack", "stack_offset", .number($0))
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Workspaces

    private var workspaces: some View {
        Form {
            Section {
                Stepper("Workspaces: \(c.workspaceCount)", value: Binding(
                    get: { c.workspaceCount },
                    set: { model.set("virtual_workspaces", "default_workspace_count", .number(Double($0))) }), in: 1...10)
                Text("Takes effect when Miter restarts.").font(.caption).foregroundStyle(.secondary)
                Toggle("Switching to the showing workspace goes back to the previous one",
                       isOn: model.bool("virtual_workspaces", "workspace_auto_back_and_forth", \.backAndForth))
                Toggle("Next/previous workspace wraps around",
                       isOn: model.bool("virtual_workspaces", "prevent_wrapping", \.wrapWorkspaces, inverted: true))
            }
            Section("Names") {
                NamesField(names: c.workspaceNames) { model.set("virtual_workspaces", "workspace_names", .strings($0)) }
                Text("Comma-separated, in order (rules can name workspaces by these). Press Return to save.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Config file

    private var file: some View {
        Form {
            Section {
                LabeledContent("File") {
                    Text((c.file as NSString).abbreviatingWithTildeInPath).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    Button("Open in Editor") { SettingsWindow.openInEditor(c.file) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.file)]) }
                    Spacer()
                    Button("Reload") { manager.run(.reload) }
                }
                Toggle("Apply changes to the file as soon as it's saved", isOn: model.bool("settings", "hot_reload", \.hotReload))
            }
            Section("Contents") {
                LabeledContent("Key bindings", value: "\(c.bindings.count)")
                LabeledContent("App rules", value: "\(c.appRules.count)")
                Text("Key bindings and app rules are edited in the file (rift's format).")
                    .font(.caption).foregroundStyle(.secondary)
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

/// A slider with a stepper and the value; writes once, when the drag ends
/// (or on each step), not on every pixel of a drag.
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
            HStack {
                Slider(value: Binding(get: { shown }, set: { draft = ($0 / step).rounded() * step }),
                       in: range, step: step) { editing in
                    if !editing, let d = draft { draft = nil; if d != value { commit(d) } }
                }
                .frame(width: 200)
                Text(String(format: "%.\(decimals)f \(unit)", shown)).monospacedDigit().frame(width: 64, alignment: .trailing)
                Stepper("", value: Binding(get: { value }, set: { commit(min(max($0, range.lowerBound), range.upperBound)) }),
                        in: range, step: step).labelsHidden()
            }
        }
    }
}

private struct NamesField: View {
    let names: [String]
    let commit: ([String]) -> Void
    @State private var text = ""

    var body: some View {
        TextField("Workspace names", text: $text)
            .onAppear { text = names.joined(separator: ", ") }
            .onChange(of: names) { text = $0.joined(separator: ", ") }
            .onSubmit {
                let new = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if new != names { commit(new) }
            }
    }
}

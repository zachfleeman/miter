import Foundation
import LayoutCore

/// Which workspace each window was on, and which workspace each display was
/// showing, so restarting macwm doesn't pile every window onto workspace 1.
/// Window ids restart from low numbers at every boot, so an entry only counts
/// if the boot and the owning process are the same as when it was saved.
struct SavedState: Codable, Sendable {
    struct Place: Codable, Sendable { var display: UInt32; var workspace: Int; var pid: Int32 }
    var boot: Int = SavedState.currentBoot
    var windows: [String: Place] = [:]
    var active: [String: Int] = [:]          // display id → active workspace
    /// Each display's workspaces: split shapes, stacks, layout mode.
    var layouts: [String: [SavedWorkspace]]? = nil
    /// Learned minimum sizes (see WindowManager.learnMinSize).
    var minSizes: [String: MinSize]? = nil

    struct SavedWorkspace: Codable, Sendable {
        var tree: Dwindle.Node?
        var mode: LayoutMode
        var masterRatio: Double
    }

    static let currentBoot: Int = {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        return tv.tv_sec
    }()

    static var path: String {
        NSString(string: "~/Library/Application Support/macwm/state.json").expandingTildeInPath
    }

    /// The saved state, or an empty one if it's from another boot or unreadable.
    static func load() -> SavedState {
        guard let data = FileManager.default.contents(atPath: path),
              let s = try? JSONDecoder().decode(SavedState.self, from: data),
              s.boot == currentBoot else { return SavedState() }
        return s
    }

    func save() {
        let dir = (SavedState.path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: URL(fileURLWithPath: SavedState.path), options: .atomic)
        }
    }

    func place(of wid: WindowID, pid: pid_t) -> Place? {
        guard let p = windows[String(wid)], p.pid == pid else { return nil }
        return p
    }
}

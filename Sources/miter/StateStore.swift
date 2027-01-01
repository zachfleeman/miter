import Foundation
import LayoutCore

/// Each window's and display's workspace, kept across restarts. Entries count only for
/// the same boot and owning process (window ids restart at boot).
struct SavedState: Codable, Sendable {
    struct Place: Codable, Sendable { var display: UInt32; var workspace: Int; var pid: Int32; var floating: Bool? = nil }
    var boot: Int = SavedState.currentBoot
    var bootUUID: String? = SavedState.currentBootUUID
    var windows: [String: Place] = [:]
    var active: [String: Int] = [:]          // display id → active workspace
    /// Display id → persistent display UUID at save time (remaps across port swaps / re-enumeration).
    var displayUUIDs: [String: String]? = nil
    /// Each display's workspaces: split shapes, stacks, layout mode.
    var layouts: [String: [SavedWorkspace]]? = nil
    /// Learned minimum sizes (see WindowManager.learnMinSize).
    var minSizes: [String: MinSize]? = nil
    /// The last minimum learned for each app (bundle id): its next window starts from it.
    /// Kept across boots, unlike the rest.
    var appMinSizes: [String: MinSize]? = nil
    /// Floating windows parked off-screen: where they come back to (survives a crash).
    var parked: [String: ParkedFrame]? = nil
    /// PIDs of apps hidden by Miter (`hide_apps`) so a restart after crash unhides them cleanly.
    var hiddenApps: [Int32]? = nil

    struct ParkedFrame: Codable, Sendable { var x, y, width, height: Double; var pid: Int32 }
    /// Windows in native fullscreen: the tile each comes back to.
    var fullscreen: [String: FullscreenHome]? = nil
    struct FullscreenHome: Codable, Sendable { var display: UInt32; var workspace: Int; var pid: Int32; var spot: Dwindle.Spot? }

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

    /// Stable across NTP wall-clock adjustments (`kern.boottime` shifts when wall clock steps).
    static let currentBootUUID: String? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return nil }
        let bytes = buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:))
        let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }()

    nonisolated(unsafe) static var lastDecodeError: String?

    static var path: String {
        NSString(string: "~/Library/Application Support/miter/state.json").expandingTildeInPath
    }

    /// The saved state; only the apps' minimums if it's from another boot, empty if unreadable.
    static func load() -> SavedState {
        guard let data = FileManager.default.contents(atPath: path) else {
            lastDecodeError = nil
            return SavedState()
        }
        do {
            let s = try JSONDecoder().decode(SavedState.self, from: data)
            lastDecodeError = nil
            let sameBoot: Bool
            if let savedUUID = s.bootUUID, let curUUID = currentBootUUID {
                sameBoot = savedUUID == curUUID
            } else {
                sameBoot = s.boot == currentBoot
            }
            if sameBoot { return s }
            var fresh = SavedState()
            fresh.appMinSizes = s.appMinSizes
            return fresh
        } catch {
            lastDecodeError = error.localizedDescription
            return SavedState()
        }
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

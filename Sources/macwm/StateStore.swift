import Foundation
import LayoutCore

/// Which workspace each window was on, and which workspace each display was
/// showing, so restarting macwm doesn't pile every window onto workspace 1.
/// Window ids stay valid while their apps keep running.
struct SavedState: Codable {
    struct Place: Codable { var display: UInt32; var workspace: Int }
    var windows: [String: Place] = [:]
    var active: [String: Int] = [:]          // display id → active workspace

    static var path: String {
        NSString(string: "~/Library/Application Support/macwm/state.json").expandingTildeInPath
    }

    static func load() -> SavedState {
        guard let data = FileManager.default.contents(atPath: path),
              let s = try? JSONDecoder().decode(SavedState.self, from: data) else { return SavedState() }
        return s
    }

    func save() {
        let dir = (SavedState.path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) {
            try? data.write(to: URL(fileURLWithPath: SavedState.path), options: .atomic)
        }
    }

    func place(of wid: WindowID) -> Place? { windows[String(wid)] }
}

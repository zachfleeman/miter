import CoreGraphics
import Foundation
import os

/// Crash-safe manager for native WindowServer per-window dimming (`SLSSetWindowListBrightness`).
///
/// Because WindowServer preserves per-window brightness even if the caller terminates abnormally
/// (`SIGKILL`), this manager journals dimmed window IDs atomically to
/// `~/Library/Application Support/miter/dimmed.json` BEFORE darkening them and always restores
/// any previously journaled windows on startup (`recoverFromPreviousRun()`).
final class NativeDimmer: @unchecked Sendable {
    static let shared = NativeDimmer()

    private let queue = DispatchQueue(label: "miter.nativedim", qos: .userInteractive)
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var dimmed: Set<CGWindowID> = []
        var intended: Set<CGWindowID> = []
        var strength: Float = 0
    }

    private static let journalPath: String = {
        NSString(string: "~/Library/Application Support/miter/dimmed.json").expandingTildeInPath
    }()

    /// Restores any windows left dimmed by a prior crashed Miter process. Always call at startup
    /// regardless of whether `native_dim` is currently enabled.
    func recoverFromPreviousRun() {
        queue.async {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: Self.journalPath)),
                  let wids = try? JSONDecoder().decode([UInt32].self, from: data),
                  !wids.isEmpty else {
                try? FileManager.default.removeItem(atPath: Self.journalPath)
                return
            }
            _ = SkyLight.setWindowListBrightness(wids.map { ($0, 0.0) })
            try? FileManager.default.removeItem(atPath: Self.journalPath)
        }
    }

    /// True if any windows are currently dimmed or queued to be dimmed natively.
    var hasDimmedWindows: Bool {
        state.withLock { !$0.dimmed.isEmpty || !$0.intended.isEmpty }
    }

    /// Updates native WindowServer brightness to match `targets` at `strength` (`0.0 ... 0.6`).
    func sync(targets: Set<CGWindowID>, strength: Double) {
        let clamped = Float(min(0.6, max(0.0, strength)))
        guard clamped > 0.005, !targets.isEmpty else {
            restoreAll()
            return
        }
        state.withLock { $0.intended = targets }
        queue.async { [self] in
            let (prev, prevStrength, stillIntended) = state.withLock { ($0.dimmed, $0.strength, $0.intended) }
            // Skip if a newer `restoreAll()` already cleared intended targets while this block waited.
            guard stillIntended == targets else { return }
            let strengthChanged = abs(clamped - prevStrength) > 0.005
            let toRestore = prev.subtracting(targets)
            let toDim = strengthChanged ? targets : targets.subtracting(prev)
            guard !toRestore.isEmpty || !toDim.isEmpty else { return }

            // Fail-closed: persist the union BEFORE applying darkness; if the journal write fails,
            // restore anything leaving but NEVER darken unjournaled windows.
            let journalSet = prev.union(targets)
            let journalOK = Self.writeJournal(journalSet)
            if !journalOK {
                if !toRestore.isEmpty {
                    _ = SkyLight.setWindowListBrightness(toRestore.map { ($0, 0.0) })
                    let remaining = prev.subtracting(toRestore)
                    state.withLock { $0.dimmed = remaining; $0.intended = remaining }
                    _ = Self.writeJournal(remaining)
                }
                return
            }

            var batch: [(CGWindowID, Float)] = []
            batch.reserveCapacity(toRestore.count + toDim.count)
            for wid in toRestore { batch.append((wid, 0.0)) }
            for wid in toDim { batch.append((wid, -clamped)) }
            _ = SkyLight.setWindowListBrightness(batch)

            state.withLock {
                $0.dimmed = targets
                $0.strength = clamped
            }
            _ = Self.writeJournal(targets)
        }
    }

    /// Restores specific closed/hidden windows without touching others.
    func clear(windowIDs: [CGWindowID]) {
        guard !windowIDs.isEmpty else { return }
        state.withLock { s in
            for wid in windowIDs { s.intended.remove(wid) }
        }
        queue.async { [self] in
            let toRestore = state.withLock { s -> [CGWindowID] in
                var out: [CGWindowID] = []
                for wid in windowIDs where s.dimmed.remove(wid) != nil {
                    out.append(wid)
                }
                return out
            }
            guard !toRestore.isEmpty else { return }
            _ = SkyLight.setWindowListBrightness(toRestore.map { ($0, 0.0) })
            let remaining = state.withLock { $0.dimmed }
            _ = Self.writeJournal(remaining)
        }
    }

    /// Restores every natively dimmed window to neutral brightness (`0.0`) and removes the journal.
    func restoreAll(sync: Bool = false) {
        state.withLock { $0.intended.removeAll() }
        let work: @Sendable () -> Void = { [self] in
            let prev = state.withLock { s -> Set<CGWindowID> in
                let old = s.dimmed
                s.dimmed.removeAll()
                s.intended.removeAll()
                s.strength = 0
                return old
            }
            if !prev.isEmpty {
                _ = SkyLight.setWindowListBrightness(prev.map { ($0, 0.0) })
            }
            try? FileManager.default.removeItem(atPath: Self.journalPath)
        }
        if sync {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    @discardableResult
    private static func writeJournal(_ wids: Set<CGWindowID>) -> Bool {
        if wids.isEmpty {
            try? FileManager.default.removeItem(atPath: journalPath)
            return true
        }
        let dir = (journalPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(wids.sorted())
            try data.write(to: URL(fileURLWithPath: journalPath), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

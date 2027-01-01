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
        var dimmed: Set<CGWindowID> = []        // physically dimmed by last applied reconcile on queue
        var intended: Set<CGWindowID> = []      // desired state written ONLY by sync/clear/restoreAll
        var strength: Float = 0                 // last applied strength
        var intendedStrength: Float = 0         // desired strength
        var pids: [CGWindowID: pid_t] = [:]
        var journaled: Set<CGWindowID>? = nil   // nil: journal absent on disk (or cleared)
        var reconcileGen: UInt64 = 0
    }

    private struct DimJournalEntry: Codable, Sendable {
        let wid: UInt32
        let pid: Int32
    }

    private static let journalPath: String = {
        NSString(string: "~/Library/Application Support/miter/dimmed.json").expandingTildeInPath
    }()

    /// Restores any windows left dimmed by a prior crashed Miter process. Always call at startup
    /// regardless of whether `native_dim` is currently enabled. Skips `wid`s now owned by a
    /// different process PID than the one journaled when darkened.
    func recoverFromPreviousRun() {
        queue.async {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: Self.journalPath)) else { return }
            if let entries = try? JSONDecoder().decode([DimJournalEntry].self, from: data) {
                let safe = entries.filter { e in
                    e.pid <= 0 || SkyLight.ownerPID(CGWindowID(e.wid)) == pid_t(e.pid)
                }.map { CGWindowID($0.wid) }
                if !safe.isEmpty { _ = SkyLight.setWindowListBrightness(safe.map { ($0, 0.0) }) }
            } else if let wids = try? JSONDecoder().decode([UInt32].self, from: data), !wids.isEmpty {
                _ = SkyLight.setWindowListBrightness(wids.map { (CGWindowID($0), 0.0) })
            }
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
        let changed = state.withLock { s -> Bool in
            if s.intended == targets && abs(s.intendedStrength - clamped) <= 0.005 { return false }
            s.intended = targets
            s.intendedStrength = clamped
            return true
        }
        if changed { enqueueReconcile() }
    }

    /// Restores specific closed/hidden windows without touching others (removes them from `intended`).
    func clear(windowIDs: [CGWindowID]) {
        guard !windowIDs.isEmpty else { return }
        let affected = state.withLock { s -> Bool in
            var any = false
            for wid in windowIDs {
                if s.intended.remove(wid) != nil || s.dimmed.contains(wid) { any = true }
            }
            return any
        }
        if affected { enqueueReconcile() }
    }

    /// Restores every natively dimmed window to neutral brightness (`0.0`) and removes the journal.
    func restoreAll(sync: Bool = false) {
        let gen = state.withLock { s -> UInt64? in
            if !sync && s.dimmed.isEmpty && s.intended.isEmpty && s.journaled == nil { return nil }
            s.intended.removeAll()
            s.intendedStrength = 0
            s.reconcileGen &+= 1
            return s.reconcileGen
        }
        if sync {
            queue.sync { [self] in reconcile() }
        } else if let gen {
            queue.async { [self] in reconcile(expectedGen: gen) }
        }
    }

    private func enqueueReconcile() {
        let gen = state.withLock { s -> UInt64 in
            s.reconcileGen &+= 1
            return s.reconcileGen
        }
        queue.async { [self] in reconcile(expectedGen: gen) }
    }

    /// Serial `queue` only. Reconciles `dimmed` → latest `intended` read atomically under lock.
    /// Never writes `intended`/`intendedStrength` from queue blocks so intervening `sync`/`clear`
    /// calls can never be clobbered by a stale queued `restoreAll` or partial `clear`.
    private func reconcile(expectedGen: UInt64? = nil) {
        for _ in 0..<4 {
            let snap = state.withLock { s -> (prev: Set<CGWindowID>, prevStrength: Float, target: Set<CGWindowID>, strength: Float)? in
                if let expectedGen, s.reconcileGen != expectedGen { return nil }
                return (s.dimmed, s.strength, s.intended, s.intendedStrength)
            }
            guard let (prev, prevStrength, target, strength) = snap else { return }
            let strengthChanged = abs(strength - prevStrength) > 0.005
            let toRestore = prev.subtracting(target)
            let toDim = strengthChanged ? target : target.subtracting(prev)

            if toRestore.isEmpty && toDim.isEmpty {
                let (rem, pids, needsJournalSync, cleanDone) = state.withLock { s -> (Set<CGWindowID>, [CGWindowID: pid_t], Bool, Bool) in
                    if let expectedGen, s.reconcileGen != expectedGen { return (s.dimmed, s.pids, false, false) }
                    s.pids = s.pids.filter { s.dimmed.contains($0.key) }
                    let desiredJournal: Set<CGWindowID>? = s.dimmed.isEmpty ? nil : s.dimmed
                    let dirty = s.journaled != desiredJournal
                    return (s.dimmed, s.pids, dirty, true)
                }
                if cleanDone {
                    if needsJournalSync {
                        if rem.isEmpty {
                            try? FileManager.default.removeItem(atPath: Self.journalPath)
                            state.withLock { $0.journaled = nil }
                        } else if Self.writeJournal(rem, pids: pids) {
                            state.withLock { $0.journaled = rem }
                        }
                    }
                    return
                }
                continue
            }

            // Fail-closed: persist the union BEFORE darkening any new window; pure restores skip
            // the pre-apply write so focus/close/restore only touches disk once.
            let journalSet = prev.union(target)
            var pids: [CGWindowID: pid_t] = [:]
            let cachedPids = state.withLock { $0.pids }
            for w in journalSet {
                if let p = cachedPids[w] ?? SkyLight.ownerPID(w) { pids[w] = p }
            }
            let targetPids = pids.filter { target.contains($0.key) }
            if !toDim.isEmpty {
                if !Self.writeJournal(journalSet, pids: pids) {
                    if !toRestore.isEmpty {
                        _ = SkyLight.setWindowListBrightness(toRestore.map { ($0, 0.0) })
                        let rem = prev.subtracting(toRestore)
                        let remPids = pids.filter { rem.contains($0.key) }
                        state.withLock { s in s.dimmed = rem; s.pids = remPids }   // never touch s.intended
                        if Self.writeJournal(rem, pids: remPids) {
                            state.withLock { $0.journaled = rem.isEmpty ? nil : rem }
                        }
                    }
                    return
                }
                state.withLock { $0.journaled = journalSet }
            }

            var batch: [(CGWindowID, Float)] = []
            batch.reserveCapacity(toRestore.count + toDim.count)
            for wid in toRestore { batch.append((wid, 0.0)) }
            for wid in toDim { batch.append((wid, -strength)) }
            _ = SkyLight.setWindowListBrightness(batch)

            state.withLock {
                $0.dimmed = target
                $0.strength = strength
                $0.pids = targetPids
            }
            if !toRestore.isEmpty {
                if Self.writeJournal(target, pids: targetPids) {
                    state.withLock { $0.journaled = target.isEmpty ? nil : target }
                }
            }

            // Loop again only if desired state changed while we applied this batch (bounded by loop count).
            let latest = state.withLock { ($0.intended, $0.intendedStrength, $0.reconcileGen) }
            if latest.0 == target && abs(latest.1 - strength) <= 0.005 { return }
            if let expectedGen, latest.2 != expectedGen { return }   // a newer reconcile is queued behind us
        }
        // Still churning after bounded passes: schedule one trailing reconcile so latest state lands.
        let tailGen = state.withLock { s -> UInt64 in s.reconcileGen &+= 1; return s.reconcileGen }
        queue.async { [self] in reconcile(expectedGen: tailGen) }
    }

    @discardableResult
    private static func writeJournal(_ wids: Set<CGWindowID>, pids: [CGWindowID: pid_t] = [:]) -> Bool {
        if wids.isEmpty {
            try? FileManager.default.removeItem(atPath: journalPath)
            return true
        }
        let dir = (journalPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let entries = wids.sorted().map { DimJournalEntry(wid: $0, pid: Int32(pids[$0] ?? -1)) }
            let data = try JSONEncoder().encode(entries)
            try data.write(to: URL(fileURLWithPath: journalPath), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

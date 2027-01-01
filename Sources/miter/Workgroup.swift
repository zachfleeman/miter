import CMiterRuntime
import Darwin
import Dispatch
import Foundation

/// Shared XNU `os_workgroup` (`AudioWorkInterval`) + `dispatch_workloop_set_os_workgroup`
/// coordinator for Miter's latency-critical switch & tiling pipeline.
///
/// Under launchd (`ProcessType = Interactive`), macOS caps Miter's threads to pri-31/37 and parks
/// short bursts on E-cores (producing 8–27 ms starvation stalls). Associating `miter.hotkeys`,
/// `@MainActor`, `AppSwitchMailbox`, and `AppWorker` workloops with one shared workgroup interval
/// — started from `miter.hotkeys` *before* dispatching to main — pre-promotes the entire burst
/// onto P-cores (Session A: 27/40 → 0/40 stalls, 11.2 → 1.0 ms median; workloop pre-wakeup: 92% P-core)
/// while always finishing within a few ms so idle battery draw stays unaffected.
final class Workgroup: @unchecked Sendable {
    static let shared = Workgroup()

    private let wg: miter_wg_t?
    private let finishWorkloop: DispatchQueue?
    private var lock = os_unfair_lock()
    private var sdkLock = os_unfair_lock()
    private var active = false
    private var seq: UInt64 = 0
    private var pendingFinish: DispatchWorkItem?
    private var mainToken = miter_wg_token_t()
    private var mainJoined = false
    private var sdkCache: [pid_t: UInt32] = [:]

    private init() {
        let created = miter_wg_create("dev.miter.engine")
        self.wg = created
        miter_space_bridge_set_workgroup(created)
        if let created {
            self.finishWorkloop = miter_wg_make_workloop("miter.wg.finish", created)
        } else {
            self.finishWorkloop = nil
        }
    }

    /// Joins the main thread permanently to the shared workgroup (call once at daemon startup).
    func joinMainThread() {
        guard let wg else { return }
        os_unfair_lock_lock(&lock)
        let already = mainJoined
        os_unfair_lock_unlock(&lock)
        guard !already else { return }
        var tok = miter_wg_token_t()
        if miter_wg_join_current(wg, &tok) == 0 {
            os_unfair_lock_lock(&lock)
            mainToken = tok
            mainJoined = true
            os_unfair_lock_unlock(&lock)
        }
    }

    /// Joins a dedicated long-lived thread (e.g. `miter.hotkeys`) to the shared workgroup.
    /// Callers MUST pass the returned token to `leaveCurrentThread(_:)` before the thread exits.
    @discardableResult
    func joinCurrentThread() -> miter_wg_token_t? {
        guard let wg else { return nil }
        var tok = miter_wg_token_t()
        return miter_wg_join_current(wg, &tok) == 0 ? tok : nil
    }

    /// Leaves the shared workgroup on the calling thread before thread exit (required to avoid SIGTRAP).
    func leaveCurrentThread(_ token: miter_wg_token_t) {
        guard let wg else { return }
        var tok = token
        miter_wg_leave_current(wg, &tok)
    }

    /// Creates an activated `dispatch_workloop_t` attached to the shared workgroup via
    /// `dispatch_workloop_set_os_workgroup`, so worker threads execute already inside the workgroup.
    func makeWorkloop(label: String) -> DispatchQueue {
        if let wl = label.withCString({ miter_wg_make_workloop($0, wg) }) {
            return wl
        }
        return DispatchQueue(label: label, qos: .userInteractive)
    }

    /// Runs `body` synchronously on a workloop-backed `DispatchQueue` via `dispatch_async_and_wait_f`.
    static func syncWorkloop(_ queue: DispatchQueue, _ body: () -> Void) {
        withoutActuallyEscaping(body) { fn in
            var box = fn
            withUnsafeMutablePointer(to: &box) { ptr in
                miter_workloop_sync(queue, { raw in
                    guard let raw else { return }
                    raw.assumingMemoryBound(to: (() -> Void).self).pointee()
                }, ptr)
            }
        }
    }

    /// Starts or extends a P-core workgroup interval safely from ANY thread.
    /// Member threads (`miter.hotkeys`, `main`) start the interval synchronously for zero-hop
    /// pre-wakeup; non-member threads hop onto `finishWorkloop` (auto-joined by libdispatch) so
    /// `os_workgroup_interval_*` can never SIGTRAP.
    func beginBurst(deadlineMs: Double = 4.0, tailMs: Double = 18.0) {
        guard wg != nil else { return }
        if miter_wg_is_current_thread_joined() {
            beginBurstOnJoinedThread(deadlineMs: deadlineMs, tailMs: tailMs)
        } else if let finishWorkloop {
            finishWorkloop.async { [self] in
                self.beginBurstOnJoinedThread(deadlineMs: deadlineMs, tailMs: tailMs)
            }
        }
    }

    /// Synchronous variant for non-member threads (e.g. `CtlSocket`) that immediately dispatch
    /// onto `@MainActor`: guarantees the P-core interval is active BEFORE main wakes.
    func beginBurstSync(deadlineMs: Double = 4.0, tailMs: Double = 18.0) {
        guard wg != nil else { return }
        if miter_wg_is_current_thread_joined() {
            beginBurstOnJoinedThread(deadlineMs: deadlineMs, tailMs: tailMs)
        } else if let finishWorkloop {
            Workgroup.syncWorkloop(finishWorkloop) {
                self.beginBurstOnJoinedThread(deadlineMs: deadlineMs, tailMs: tailMs)
            }
        }
    }

    private func beginBurstOnJoinedThread(deadlineMs: Double, tailMs: Double) {
        guard let wg else { return }
        let deadlineNS = UInt64(max(1.0, deadlineMs) * 1e6)
        os_unfair_lock_lock(&lock)
        seq &+= 1
        let mySeq = seq
        let wasActive = active
        let err: Int32
        if !wasActive {
            err = miter_wg_interval_start(wg, deadlineNS)
            if err == 0 { active = true }
        } else {
            err = miter_wg_interval_update(wg, deadlineNS)
            if err != 0 {
                // Recover if the interval had already ended.
                if miter_wg_interval_start(wg, deadlineNS) == 0 { active = true }
            }
        }
        pendingFinish?.cancel()
        let item = DispatchWorkItem { [self] in
            self.finishIfMatches(mySeq)
        }
        pendingFinish = item
        os_unfair_lock_unlock(&lock)

        if let finishWorkloop {
            finishWorkloop.asyncAfter(deadline: .now() + .milliseconds(Int(max(2.0, tailMs))), execute: item)
        }
    }

    /// Finishes the active interval early if no newer burst superseded it.
    func finishIfIdle() {
        guard wg != nil else { return }
        guard miter_wg_is_current_thread_joined() else {
            finishWorkloop?.async { [self] in self.finishIfIdleOnJoinedThread() }
            return
        }
        finishIfIdleOnJoinedThread()
    }

    private func finishIfIdleOnJoinedThread() {
        guard let wg else { return }
        os_unfair_lock_lock(&lock)
        guard active else { os_unfair_lock_unlock(&lock); return }
        pendingFinish?.cancel()
        pendingFinish = nil
        _ = miter_wg_interval_finish(wg)
        active = false
        os_unfair_lock_unlock(&lock)
    }

    private func finishIfMatches(_ expectedSeq: UInt64) {
        guard let wg else { return }
        os_unfair_lock_lock(&lock)
        guard active, seq == expectedSeq else { os_unfair_lock_unlock(&lock); return }
        pendingFinish = nil
        _ = miter_wg_interval_finish(wg)
        active = false
        os_unfair_lock_unlock(&lock)
    }

    /// Cached linked macOS SDK major version for `pid` (e.g. 26 or 27 -> AppKit `UpdateCycle` active).
    func sdkMajorVersion(for pid: pid_t) -> UInt32 {
        os_unfair_lock_lock(&sdkLock)
        if let cached = sdkCache[pid] {
            os_unfair_lock_unlock(&sdkLock)
            return cached
        }
        os_unfair_lock_unlock(&sdkLock)
        let ver = miter_sdk_major_for_pid(pid)
        os_unfair_lock_lock(&sdkLock)
        sdkCache[pid] = ver
        os_unfair_lock_unlock(&sdkLock)
        return ver
    }

    func forgetSDK(for pid: pid_t) {
        os_unfair_lock_lock(&sdkLock)
        sdkCache.removeValue(forKey: pid)
        os_unfair_lock_unlock(&sdkLock)
    }
}

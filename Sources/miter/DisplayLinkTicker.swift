import AppKit
import QuartzCore
import LayoutCore

/// Immutable per-window snapshot stepped directly on the Real-Time (`THREAD_TIME_CONSTRAINT_POLICY`)
/// pacing thread for pure `moveOnly` animations — zero `@MainActor` wakeup on intermediate frames!
struct FastMoveTrack: @unchecked Sendable {
    let wid: WindowID
    let pid: pid_t
    let worker: AppWorker
    let from: Rect
    let to: Rect
    let startNS: UInt64
    var lastStepNS: UInt64
    var shown: Rect
    var spring: SpringRect?
}

struct FastMoveConfig: Sendable {
    let spring: Spring?
    let curve: CubicBezier
    let durationNS: Double
    let overshooting: Bool
}

struct FastMoveSyncState: Sendable {
    let wid: WindowID
    let shown: Rect
    let spring: SpringRect?
    let lastStepNS: UInt64
    var landed: Bool = false
}

/// Real-Time (`THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until`) display-synced animation clock.
///
/// - Anchors every tick to `SLSDisplayGetRefreshTiming` and sleeps via `mach_wait_until` on a
///   dedicated RT thread (`4–6 µs` median wakeup jitter, zero GCD leeway, zero `@MainActor` stalls).
/// - For pure `moveOnly` AX animations (`equal_swap`, etc.), evaluates `SpringRect` + `quantizeMoveOnly`
///   and submits `worker.submit(..., final: false, moveOnly: true)` directly from the RT thread without
///   touching `@MainActor` until a track lands or `@MainActor` syncs/cancels it.
/// - Pairs with `CADisplayLink` to lock ProMotion VRR rates and fall back cleanly if `refreshTiming`
///   is transiently unavailable.
@MainActor
final class DisplayLinkTicker: NSObject {
    typealias Callback = @MainActor (_ presentNS: UInt64, _ dt: Double) -> Void

    @MainActor
    private final class Proxy: NSObject {
        weak var owner: DisplayLinkTicker?
        init(_ owner: DisplayLinkTicker) { self.owner = owner }
        @available(macOS 14.0, *)
        @objc func tick(_ dl: CADisplayLink) {
            guard let owner else { dl.invalidate(); return }
            owner.onDisplayLink(dl)
        }
    }

    /// Persistent off-main Real-Time pacing engine shared by `DisplayLinkTicker`.
    private final class RTPacer: @unchecked Sendable {
        private let cond = NSCondition()
        private var started = false
        private var running = false
        private var gen: UInt64 = 0
        private var fastGen: UInt64 = 0
        private var awaitingFastLand = false
        private var pendingFastSnap: [FastMoveSyncState] = []
        private var displayID: CGDirectDisplayID = 0
        private var lastPresentNS: UInt64 = 0
        private var fastTracks: [FastMoveTrack] = []
        private var fastConfig: FastMoveConfig?
        private var onMainTick: (@Sendable (_ presentNS: UInt64, _ dt: Double, _ gen: UInt64, _ fastGen: UInt64) -> Void)?
        private var onFastLanded: (@Sendable (_ presentNS: UInt64, _ synced: [FastMoveSyncState], _ gen: UInt64, _ fastGen: UInt64) -> Void)?
        private var onTimingUnavailable: (@Sendable (_ synced: [FastMoveSyncState], _ gen: UInt64, _ fastGen: UInt64) -> Void)?

        private func ensureThreadLocked() {
            guard !started else { return }
            started = true
            let t = Thread { [weak self] in
                let wgToken = Workgroup.shared.joinCurrentThread()
                defer { if let wgToken { Workgroup.shared.leaveCurrentThread(wgToken) } }
                _ = SkyLight.promoteCurrentThreadRT(periodNS: 8_333_333, computationNS: 1_000_000, constraintNS: 2_500_000)
                self?.loop()
            }
            t.name = "miter.rt.pacer"
            t.qualityOfService = .userInteractive
            t.start()
        }

        func start(displayID: CGDirectDisplayID, initialPresentNS: UInt64,
                   onMainTick: @escaping @Sendable (UInt64, Double, UInt64, UInt64) -> Void,
                   onFastLanded: @escaping @Sendable (UInt64, [FastMoveSyncState], UInt64, UInt64) -> Void,
                   onTimingUnavailable: @escaping @Sendable ([FastMoveSyncState], UInt64, UInt64) -> Void) -> (UInt64, UInt64) {
            cond.lock()
            ensureThreadLocked()
            gen &+= 1
            fastGen &+= 1
            let myGen = gen
            let myFG = fastGen
            self.displayID = displayID
            self.lastPresentNS = initialPresentNS
            self.running = true
            self.awaitingFastLand = false
            self.pendingFastSnap = []
            self.fastTracks = []
            self.fastConfig = nil
            self.onMainTick = onMainTick
            self.onFastLanded = onFastLanded
            self.onTimingUnavailable = onTimingUnavailable
            cond.signal()
            cond.unlock()
            return (myGen, myFG)
        }

        func advanceLastPresent(_ presentNS: UInt64) {
            cond.lock()
            if presentNS > lastPresentNS { lastPresentNS = presentNS }
            cond.unlock()
        }

        func setFastTracks(_ tracks: [FastMoveTrack], config: FastMoveConfig) -> UInt64 {
            cond.lock()
            fastGen &+= 1
            let fg = fastGen
            self.fastTracks = tracks
            self.fastConfig = config
            self.awaitingFastLand = false
            self.pendingFastSnap = []
            cond.signal()
            cond.unlock()
            return fg
        }

        func takeFastTracks() -> (synced: [FastMoveSyncState], fastGen: UInt64) {
            cond.lock()
            fastGen &+= 1
            let fg = fastGen
            let snap: [FastMoveSyncState] = !fastTracks.isEmpty
                ? fastTracks.map { FastMoveSyncState(wid: $0.wid, shown: $0.shown, spring: $0.spring, lastStepNS: $0.lastStepNS) }
                : pendingFastSnap
            fastTracks = []
            fastConfig = nil
            awaitingFastLand = false
            pendingFastSnap = []
            cond.signal()
            cond.unlock()
            return (snap, fg)
        }

        func ackFastLanded(_ fg: UInt64) {
            cond.lock()
            if fastGen == fg && awaitingFastLand {
                awaitingFastLand = false
                pendingFastSnap = []
                cond.signal()
            }
            cond.unlock()
        }

        func stop() {
            cond.lock()
            running = false
            gen &+= 1
            fastGen &+= 1
            awaitingFastLand = false
            pendingFastSnap = []
            fastTracks = []
            fastConfig = nil
            cond.signal()
            cond.unlock()
        }

        private func loop() {
            while true {
                cond.lock()
                while !running || awaitingFastLand { cond.wait() }
                let myGen = gen
                let did = displayID
                let prevPresent = lastPresentNS
                cond.unlock()

                guard let timing = SkyLight.refreshTiming(did) else {
                    cond.lock()
                    let ok = running && gen == myGen
                    let cb = ok ? onTimingUnavailable : nil
                    let snap: [FastMoveSyncState] = !fastTracks.isEmpty
                        ? fastTracks.map { FastMoveSyncState(wid: $0.wid, shown: $0.shown, spring: $0.spring, lastStepNS: $0.lastStepNS) }
                        : pendingFastSnap
                    let fg = fastGen
                    if ok {
                        running = false
                        fastTracks = []
                        fastConfig = nil
                        awaitingFastLand = false
                        pendingFastSnap = snap   // keep snapshot available if `takeFastTracks()` races
                    }
                    cond.unlock()
                    cb?(snap, myGen, fg)
                    continue
                }

                let interval = timing.intervalNS
                let phase = SkyLight.optimalSendPhaseNS(for: interval)
                let now = nowNS()
                let anchor = timing.priorVBLNS
                let elapsed = now >= anchor ? (now - anchor) : 0
                let k = elapsed / interval
                var sendAt = anchor &+ k &* interval &+ phase
                var presentAt = anchor &+ (k &+ 1) &* interval
                var guardCnt = 0
                while (sendAt <= now &+ 250_000 || (prevPresent > 0 && presentAt <= prevPresent &+ 1_000_000)) && guardCnt < 20 {
                    sendAt &+= interval
                    presentAt &+= interval
                    guardCnt += 1
                }

                SkyLight.sleepUntilUptimeNS(sendAt)

                cond.lock()
                guard running && gen == myGen && !awaitingFastLand else { cond.unlock(); continue }
                let wakeNow = nowNS()
                var present = presentAt
                var effInterval = interval
                if present <= wakeNow &+ 1_000_000,
                   let next = SkyLight.nextPresentNS(displayID: did, leadNS: 1_500_000) {
                    present = next.presentNS
                    effInterval = next.intervalNS
                }
                let dt: Double
                if lastPresentNS > 0 && present > lastPresentNS {
                    dt = min(0.05, max(0.001, Double(present &- lastPresentNS) / 1e9))
                } else {
                    dt = min(0.05, max(0.001, Double(effInterval) / 1e9))
                }
                let intervalMs = Double(effInterval) / 1e6
                Workgroup.shared.beginBurst(deadlineMs: max(2.0, intervalMs * 0.5), tailMs: intervalMs + 5.0)

                if !fastTracks.isEmpty, let cfg = fastConfig {
                    // Step EVERY track to completion on this tick (never break on first landing:
                    // later tracks would skip their final RT step and main would rewind to `preSnap`).
                    var stepped = fastTracks
                    var anyLanded = false
                    var landedIDs = Set<WindowID>()
                    var byWorker: [pid_t: (AppWorker, [(WindowID, Rect)])] = [:]

                    for i in stepped.indices {
                        var tr = stepped[i]
                        guard present > tr.lastStepNS &+ 1_000_000 else { continue }
                        let stepDt = min(0.05, Double(present &- tr.lastStepNS) / 1e9)
                        tr.lastStepNS = present
                        let done: Bool
                        let cur: Rect
                        if var sp = tr.spring, let spring = cfg.spring {
                            done = sp.step(dt: stepDt, spring: spring)
                            tr.spring = sp
                            cur = done ? tr.to : sp.current
                        } else {
                            let el = present > tr.startNS ? Double(present &- tr.startNS) : 0
                            let p = min(1.0, el / cfg.durationNS)
                            let eased = p >= 1.0 ? tr.to : tr.from.lerp(to: tr.to, cfg.curve(p))
                            let near = abs(eased.x - tr.to.x) < 0.5 && abs(eased.y - tr.to.y) < 0.5
                                && abs(eased.width - tr.to.width) < 0.5 && abs(eased.height - tr.to.height) < 0.5
                            done = p >= 1.0 || near
                            cur = done ? tr.to : eased
                        }
                        let toSubmit: Rect?
                        if done {
                            anyLanded = true
                            landedIDs.insert(tr.wid)
                            tr.shown = tr.to
                            toSubmit = tr.to
                        } else if !cfg.overshooting {
                            let q = Rect.quantizeMoveOnly(raw: cur, shown: tr.shown, target: tr.to)
                            if q.done {
                                anyLanded = true
                                landedIDs.insert(tr.wid)
                                tr.shown = tr.to
                                toSubmit = tr.to
                            } else if q.rect != tr.shown {
                                tr.shown = q.rect
                                toSubmit = q.rect
                            } else {
                                toSubmit = nil
                            }
                        } else {
                            let r = cur.rounded
                            if r != tr.shown {
                                tr.shown = r
                                toSubmit = r
                            } else {
                                toSubmit = nil
                            }
                        }
                        // Landed tracks are submitted once as `final: true` by `onFastLandedSync` on main.
                        if let r = toSubmit, !landedIDs.contains(tr.wid) {
                            var entry = byWorker[tr.pid] ?? (tr.worker, [])
                            entry.1.append((tr.wid, r))
                            byWorker[tr.pid] = entry
                        }
                        stepped[i] = tr
                    }

                    let postSnap = stepped.map {
                        FastMoveSyncState(wid: $0.wid, shown: $0.shown, spring: $0.spring, lastStepNS: $0.lastStepNS,
                                          landed: landedIDs.contains($0.wid))
                    }
                    // Submit while still holding `cond` so a racing `takeFastTracks()` + park
                    // on `@MainActor` can never be overwritten by this step.
                    for (_, (worker, batch)) in byWorker {
                        worker.submit(batch, final: false, moveOnly: true)
                    }
                    if anyLanded {
                        fastTracks = []
                        fastConfig = nil
                        awaitingFastLand = true
                        pendingFastSnap = postSnap
                        let fg = fastGen
                        lastPresentNS = present
                        let landCB = onFastLanded
                        cond.unlock()
                        landCB?(present, postSnap, myGen, fg)
                    } else {
                        fastTracks = stepped
                        lastPresentNS = present
                        cond.unlock()
                    }
                    continue
                }

                lastPresentNS = present
                let fg = fastGen
                let mainCB = onMainTick
                cond.unlock()
                mainCB?(present, dt, myGen, fg)
            }
        }
    }

    private let rtPacer = RTPacer()
    private var rtGen: UInt64 = 0
    private var fastGen: UInt64 = 0
    private var hasFastTracks = false
    private var linkObj: AnyObject?
    private var proxy: Proxy?
    private var fallbackTimer: DispatchSourceTimer?
    private var lastPresentNS: UInt64 = 0
    private var boundDisplayID: CGDirectDisplayID?
    private var boundMaxFPS: Double = 120.0
    private var usesRTTiming = false
    private var callback: Callback?
    var onFastLandedSync: (@MainActor (_ presentNS: UInt64, _ synced: [FastMoveSyncState]) -> Void)?
    var onTimingFallbackSync: (@MainActor (_ synced: [FastMoveSyncState]) -> Void)?

    private static var fpsCache: [CGDirectDisplayID: Float] = [:]

    var isRunning: Bool { linkObj != nil || usesRTTiming || fallbackTimer != nil }

    static func invalidateScreenCache() {
        fpsCache.removeAll()
    }

    /// Native maximum refresh rate (Hz) of `displayID` (or highest connected screen), cached per display.
    static func maxFramesPerSecond(for displayID: CGDirectDisplayID?) -> Float {
        if let displayID, let cached = fpsCache[displayID] { return cached }
        if let scr = screen(for: displayID) {
            let fps = Float(max(60, scr.maximumFramesPerSecond))
            if let displayID { fpsCache[displayID] = fps }
            return fps
        }
        return 60
    }

    /// Live refresh interval (ns) of `displayID` from `SLSDisplayGetRefreshTiming` (fallback: `maxFramesPerSecond`).
    static func refreshIntervalNS(for displayID: CGDirectDisplayID?) -> UInt64 {
        if let displayID, let timing = SkyLight.refreshTiming(displayID) {
            return timing.intervalNS
        }
        let fps = Double(maxFramesPerSecond(for: displayID))
        return UInt64((1e9 / max(60.0, fps)).rounded())
    }

    /// Optimal `CAFrameRateRange` for `displayID` (60 Hz → 60; 120 Hz ProMotion → 80..120; 240 Hz → 120..240).
    static func frameRateRange(for displayID: CGDirectDisplayID?) -> CAFrameRateRange {
        let maxFPS = maxFramesPerSecond(for: displayID)
        let minFPS = maxFPS > 120 ? min(120, maxFPS) : min(80, maxFPS)
        return CAFrameRateRange(minimum: minFPS, maximum: maxFPS, preferred: maxFPS)
    }

    private static func screen(for displayID: CGDirectDisplayID?) -> NSScreen? {
        if let displayID,
           let match = NSScreen.screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
           }) {
            return match
        }
        return NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    func installFastMoveTracks(_ tracks: [FastMoveTrack], config: FastMoveConfig) {
        guard usesRTTiming, !tracks.isEmpty else { return }
        fastGen = rtPacer.setFastTracks(tracks, config: config)
        hasFastTracks = true
    }

    func syncFastMoveTracks() -> [FastMoveSyncState] {
        guard usesRTTiming else { return [] }
        let res = rtPacer.takeFastTracks()
        fastGen = res.fastGen
        hasFastTracks = false
        return res.synced
    }

    func start(for displayID: CGDirectDisplayID? = nil, initialPresentNS: UInt64? = nil, _ callback: @escaping Callback) {
        self.callback = callback
        let resolvedID = displayID ?? (DisplayLinkTicker.screen(for: nil)?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        if isRunning {
            if let resolvedID, boundDisplayID != resolvedID {
                stop()
                self.callback = callback
            } else {
                if let initialPresentNS, initialPresentNS > lastPresentNS {
                    lastPresentNS = initialPresentNS
                    if usesRTTiming { rtPacer.advanceLastPresent(initialPresentNS) }
                }
                return
            }
        }
        lastPresentNS = initialPresentNS ?? 0
        let targetScreen = DisplayLinkTicker.screen(for: resolvedID)
        // Bind to the live screen actually resolved (an unplugged `resolvedID` must not stick).
        boundDisplayID = (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? resolvedID

        // Attach `CADisplayLink` so ProMotion promotes cleanly to native Hz while animating.
        if #available(macOS 14.0, *), let screen = targetScreen {
            let p = Proxy(self)
            let dl = screen.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
            dl.preferredFrameRateRange = DisplayLinkTicker.frameRateRange(for: boundDisplayID)
            dl.add(to: .main, forMode: .common)
            proxy = p
            linkObj = dl
            boundMaxFPS = Double(max(60, screen.maximumFramesPerSecond))
        }

        // Prefer our dedicated Real-Time (`THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until`) pacer
        // anchored to `SLSDisplayGetRefreshTiming`: 4–6 µs wakeup jitter, zero GCD leeway, zero
        // `@MainActor` hop on intermediate `moveOnly` animation frames.
        if let did = boundDisplayID, SkyLight.refreshTiming(did) != nil {
            usesRTTiming = true
            hasFastTracks = false
            let (g0, fg0) = rtPacer.start(
                displayID: did,
                initialPresentNS: lastPresentNS,
                onMainTick: { [weak self] presentNS, dt, g, fg in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRunning, self.usesRTTiming,
                                  self.rtGen == g, self.fastGen == fg, !self.hasFastTracks else { return }
                            self.lastPresentNS = presentNS
                            self.callback?(presentNS, dt)
                        }
                    }
                },
                onFastLanded: { [weak self] presentNS, synced, g, fg in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRunning, self.usesRTTiming,
                                  self.rtGen == g, self.fastGen == fg else { return }
                            self.hasFastTracks = false
                            self.lastPresentNS = presentNS
                            self.onFastLandedSync?(presentNS, synced)
                            // If `@MainActor` kept running without installing new fast tracks, unblock RT loop.
                            if self.isRunning, self.usesRTTiming, self.rtGen == g, self.fastGen == fg {
                                self.rtPacer.ackFastLanded(fg)
                            }
                        }
                    }
                },
                onTimingUnavailable: { [weak self] synced, g, fg in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.usesRTTiming, self.rtGen == g else { return }
                            let wasRunning = self.isRunning
                            self.usesRTTiming = false
                            self.hasFastTracks = false
                            if !synced.isEmpty, self.fastGen == fg { self.onTimingFallbackSync?(synced) }
                            if self.linkObj == nil, wasRunning {
                                self.startFallbackTimer()
                            }
                        }
                    }
                }
            )
            rtGen = g0
            fastGen = fg0
        } else if linkObj == nil {
            usesRTTiming = false
            startFallbackTimer()
        } else {
            usesRTTiming = false
        }
    }

    private func startFallbackTimer() {
        fallbackTimer?.cancel()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .nanoseconds(0))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.onFallbackTick() }
        }
        fallbackTimer = t
        boundMaxFPS = 120.0
        t.resume()
    }

    /// Rebinds the ticker to a live screen if displays changed mid-animation.
    func rebindIfRunning() {
        guard isRunning, let cb = callback else { return }
        let target = boundDisplayID
        let prev = lastPresentNS
        stop()
        start(for: target, initialPresentNS: prev > 0 ? prev : nil, cb)
    }

    func stop() {
        if usesRTTiming {
            rtPacer.stop()
            usesRTTiming = false
        }
        rtGen &+= 1
        fastGen &+= 1
        hasFastTracks = false
        if #available(macOS 14.0, *), let dl = linkObj as? CADisplayLink {
            dl.invalidate()
        }
        linkObj = nil
        proxy = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
        boundDisplayID = nil
        callback = nil
        lastPresentNS = 0
    }

    @available(macOS 14.0, *)
    private func onDisplayLink(_ dl: CADisplayLink) {
        // When the RT pacer drives vsync ticks, `CADisplayLink` only locks ProMotion Hz.
        if usesRTTiming { return }
        let fallbackInterval = 1.0 / max(60.0, boundMaxFPS)
        let intervalSec = dl.targetTimestamp > dl.timestamp ? max(0.002, min(0.05, dl.targetTimestamp - dl.timestamp)) : fallbackInterval
        let intervalNS = UInt64((intervalSec * 1e9).rounded())
        let now = nowNS()
        let untilTarget = min(0.1, max(0.0, dl.targetTimestamp - CACurrentMediaTime()))
        var present = now &+ UInt64((untilTarget * 1e9).rounded())
        if present <= now &+ 1_000_000 { present = now &+ intervalNS }
        let intervalMs = intervalSec * 1e3
        Workgroup.shared.beginBurst(deadlineMs: max(2.0, intervalMs * 0.5), tailMs: intervalMs + 5.0)
        let dt: Double
        if lastPresentNS > 0 && present > lastPresentNS {
            dt = min(0.05, max(0.001, Double(present &- lastPresentNS) / 1e9))
        } else {
            dt = min(0.05, max(0.001, intervalSec))
        }
        lastPresentNS = present
        callback?(present, dt)
    }

    private func onFallbackTick() {
        let intervalNS: UInt64 = 8_333_333
        let present = nowNS() &+ intervalNS
        Workgroup.shared.beginBurst(deadlineMs: 4.0, tailMs: 14.0)
        let dt = lastPresentNS > 0 && present > lastPresentNS ? min(0.05, Double(present &- lastPresentNS) / 1e9) : (1.0 / 120.0)
        lastPresentNS = present
        callback?(present, dt)
    }
}

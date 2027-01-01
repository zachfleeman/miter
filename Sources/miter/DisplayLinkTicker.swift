import AppKit
import QuartzCore
import LayoutCore

enum FastTrackMode: Sendable {
    case ax
    case gpuTranslate(sid: UInt64, orig: Rect, epoch: UInt64)
}

/// Immutable per-window snapshot stepped directly on the Real-Time (`THREAD_TIME_CONSTRAINT_POLICY`)
/// pacing thread for pure `moveOnly` AX and `.gpuTranslate` animations — zero `@MainActor` wakeup
/// on intermediate frames!
struct FastMoveTrack: @unchecked Sendable {
    let wid: WindowID
    let pid: pid_t
    let worker: AppWorker
    let mode: FastTrackMode
    let from: Rect
    let to: Rect
    let startNS: UInt64
    var lastStepNS: UInt64
    var shown: Rect
    var spring: SpringRect?
    var axSteps: Int = 0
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
    var alreadySubmitted: Bool = false
    var axSteps: Int = 0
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

    /// Background-thread `CADisplayLink` keepalive for `> 60 Hz` displays when `RTPacer` drives
    /// ticks, eliminating 120–240 Hz idle `.main` wakeups while keeping VRR refresh rate promoted.
    private final class VRRKeepalive: NSObject, @unchecked Sendable {
        static let shared = VRRKeepalive()
        private let lock = NSLock()
        private var runLoop: CFRunLoop?
        private var activeLink: AnyObject?

        private func ensureRunLoop() -> CFRunLoop? {
            lock.lock()
            if let rl = runLoop { lock.unlock(); return rl }
            lock.unlock()
            let ready = DispatchSemaphore(value: 0)
            let t = Thread { [self] in
                let rl = CFRunLoopGetCurrent()
                lock.lock()
                runLoop = rl
                lock.unlock()
                // Keep the runloop alive with an empty source until stopped.
                var ctx = CFRunLoopSourceContext()
                if let src = CFRunLoopSourceCreate(nil, 0, &ctx) {
                    CFRunLoopAddSource(rl, src, .defaultMode)
                }
                ready.signal()
                CFRunLoopRun()
            }
            t.name = "miter.vrr-keepalive"
            t.qualityOfService = .utility
            t.start()
            _ = ready.wait(timeout: .now() + 0.5)
            lock.lock(); defer { lock.unlock() }
            return runLoop
        }

        @available(macOS 14.0, *)
        @objc private func noop(_ dl: CADisplayLink) {}

        @available(macOS 14.0, *)
        func attach(screen: NSScreen, range: CAFrameRateRange) {
            guard let rl = ensureRunLoop() else { return }
            let dl = screen.displayLink(target: self, selector: #selector(noop(_:)))
            dl.preferredFrameRateRange = range
            nonisolated(unsafe) let link = dl
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
                if let old = activeLink as? CADisplayLink { old.invalidate() }
                activeLink = link
                link.add(to: .current, forMode: .common)
            }
            CFRunLoopWakeUp(rl)
        }

        func detach() {
            lock.lock()
            let rl = runLoop
            lock.unlock()
            guard let rl else { return }
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
                if #available(macOS 14.0, *), let old = activeLink as? CADisplayLink {
                    old.invalidate()
                }
                activeLink = nil
            }
            CFRunLoopWakeUp(rl)
        }
    }

    /// Persistent off-main Real-Time pacing engine shared by `DisplayLinkTicker`.
    private final class RTPacer: @unchecked Sendable {
        private let cond = NSCondition()
        private var started = false
        private var running = false
        private var gen: UInt64 = 0
        private var fastGen: UInt64 = 0
        private var landSeq: UInt64 = 0
        private var awaitingFastLand = false
        private var pendingLanded: [(seq: UInt64, items: [FastMoveSyncState])] = []
        private var displayID: CGDirectDisplayID = 0
        private var lastPresentNS: UInt64 = 0
        private var fastTracks: [FastMoveTrack] = []
        private var fastConfig: FastMoveConfig?
        private var onMainTick: (@Sendable (_ presentNS: UInt64, _ dt: Double, _ gen: UInt64, _ fastGen: UInt64) -> Void)?
        private var onFastLanded: (@Sendable (_ presentNS: UInt64, _ synced: [FastMoveSyncState], _ gen: UInt64, _ fastGen: UInt64, _ seq: UInt64, _ allDone: Bool) -> Void)?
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
                   onFastLanded: @escaping @Sendable (UInt64, [FastMoveSyncState], UInt64, UInt64, UInt64, Bool) -> Void,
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
            self.pendingLanded = []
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
            self.pendingLanded = []
            cond.signal()
            cond.unlock()
            return fg
        }

        private func drainSnapshotLocked() -> [FastMoveSyncState] {
            var out: [FastMoveSyncState] = []
            for batch in pendingLanded { out.append(contentsOf: batch.items) }
            for tr in fastTracks {
                out.append(FastMoveSyncState(wid: tr.wid, shown: tr.shown, spring: tr.spring, lastStepNS: tr.lastStepNS))
            }
            return out
        }

        func takeFastTracks() -> (synced: [FastMoveSyncState], fastGen: UInt64) {
            cond.lock()
            fastGen &+= 1
            let fg = fastGen
            let snap = drainSnapshotLocked()
            fastTracks = []
            fastConfig = nil
            awaitingFastLand = false
            pendingLanded = []
            cond.signal()
            cond.unlock()
            return (snap, fg)
        }

        func ackFastLanded(_ fg: UInt64, seq: UInt64) {
            cond.lock()
            if fastGen == fg {
                pendingLanded.removeAll { $0.seq <= seq }
                if awaitingFastLand && fastTracks.isEmpty && pendingLanded.isEmpty {
                    awaitingFastLand = false
                    cond.signal()
                }
            }
            cond.unlock()
        }

        func stop() {
            cond.lock()
            running = false
            gen &+= 1
            fastGen &+= 1
            awaitingFastLand = false
            pendingLanded = []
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
                    let snap = drainSnapshotLocked()
                    let fg = fastGen
                    if ok {
                        running = false
                        fastTracks = []
                        fastConfig = nil
                        awaitingFastLand = false
                        if !snap.isEmpty {
                            landSeq &+= 1
                            pendingLanded = [(landSeq, snap)]   // keep snapshot available if `takeFastTracks()` races
                        }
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
                    var remaining: [FastMoveTrack] = []
                    remaining.reserveCapacity(fastTracks.count)
                    var landedSync: [FastMoveSyncState] = []
                    var movingAX: [pid_t: (AppWorker, [(WindowID, Rect)])] = [:]
                    var landedAX: [pid_t: (AppWorker, [(WindowID, Rect)])] = [:]
                    var gpuSteps: [(wid: UInt32, sid: UInt64, epoch: UInt64, dx: CGFloat, dy: CGFloat)] = []

                    for var tr in fastTracks {
                        guard present > tr.lastStepNS &+ 1_000_000 else {
                            remaining.append(tr)
                            continue
                        }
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

                        switch tr.mode {
                        case .gpuTranslate(let sid, let orig, let epoch):
                            if done {
                                tr.shown = tr.to
                                gpuSteps.append((CGWindowID(tr.wid), sid, epoch,
                                                 CGFloat(tr.to.x - orig.x), CGFloat(tr.to.y - orig.y)))
                                SpaceHider.armTransformLandingDirect(CGWindowID(tr.wid), sid: sid, epoch: epoch,
                                                                     from: orig.cg, target: tr.to.cg)
                                var entry = landedAX[tr.pid] ?? (tr.worker, [])
                                entry.1.append((tr.wid, tr.to))
                                landedAX[tr.pid] = entry
                                tr.axSteps += 1
                                landedSync.append(FastMoveSyncState(wid: tr.wid, shown: tr.to, spring: tr.spring,
                                                                    lastStepNS: tr.lastStepNS, landed: true,
                                                                    alreadySubmitted: true, axSteps: tr.axSteps))
                            } else {
                                tr.shown = cur
                                gpuSteps.append((CGWindowID(tr.wid), sid, epoch,
                                                 CGFloat(cur.x - orig.x), CGFloat(cur.y - orig.y)))
                                remaining.append(tr)
                            }
                        case .ax:
                            var didLand = done
                            var toSubmit: Rect? = nil
                            if didLand {
                                tr.shown = tr.to
                                toSubmit = tr.to
                            } else if !cfg.overshooting {
                                let q = Rect.quantizeMoveOnly(raw: cur, shown: tr.shown, target: tr.to)
                                if q.done {
                                    didLand = true
                                    tr.shown = tr.to
                                    toSubmit = tr.to
                                } else if q.rect != tr.shown {
                                    tr.shown = q.rect
                                    toSubmit = q.rect
                                }
                            } else {
                                let r = cur.rounded
                                if r != tr.shown {
                                    tr.shown = r
                                    toSubmit = r
                                }
                            }
                            if didLand {
                                var entry = landedAX[tr.pid] ?? (tr.worker, [])
                                entry.1.append((tr.wid, tr.to))
                                landedAX[tr.pid] = entry
                                tr.axSteps += 1
                                landedSync.append(FastMoveSyncState(wid: tr.wid, shown: tr.to, spring: tr.spring,
                                                                    lastStepNS: tr.lastStepNS, landed: true,
                                                                    alreadySubmitted: true, axSteps: tr.axSteps))
                            } else {
                                if let r = toSubmit {
                                    var entry = movingAX[tr.pid] ?? (tr.worker, [])
                                    entry.1.append((tr.wid, r))
                                    movingAX[tr.pid] = entry
                                    tr.axSteps += 1
                                }
                                remaining.append(tr)
                            }
                        }
                    }

                    // Commit all GPU Space translations in ONE SLSTransaction, and submit AX frames
                    // (including direct `final: true` landings!) while holding `cond` so a racing
                    // `takeFastTracks()` + park on `@MainActor` can never be overwritten.
                    if !gpuSteps.isEmpty {
                        SpaceHider.stepTranslationsDirect(gpuSteps)
                    }
                    for (_, (worker, batch)) in movingAX {
                        worker.submit(batch, final: false, moveOnly: true)
                    }
                    for (_, (worker, batch)) in landedAX {
                        worker.submit(batch, final: true, moveOnly: true)
                    }

                    lastPresentNS = present
                    if !landedSync.isEmpty {
                        fastTracks = remaining
                        let allDone = remaining.isEmpty
                        if allDone {
                            fastConfig = nil
                            awaitingFastLand = true
                        }
                        landSeq &+= 1
                        let seq = landSeq
                        pendingLanded.append((seq, landedSync))
                        let fg = fastGen
                        let landCB = onFastLanded
                        cond.unlock()
                        landCB?(present, landedSync, myGen, fg, seq, allDone)
                    } else {
                        fastTracks = remaining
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
    var hasActiveFastTracks: Bool { hasFastTracks }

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

        // Prefer our dedicated Real-Time (`THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until`) pacer
        // anchored to `SLSDisplayGetRefreshTiming`: 4–6 µs wakeup jitter, zero GCD leeway, zero
        // `@MainActor` hop on intermediate `moveOnly`/GPU animation frames.
        if let did = boundDisplayID, SkyLight.refreshTiming(did) != nil {
            usesRTTiming = true
            hasFastTracks = false
            boundMaxFPS = Double(max(60, targetScreen?.maximumFramesPerSecond ?? 60))
            // On variable-refresh displays (> 60 Hz), attach a lightweight off-main `CADisplayLink`
            // solely to keep native refresh rate promoted without 120–240 Hz `.main` wakeups.
            if #available(macOS 14.0, *), let screen = targetScreen, screen.maximumFramesPerSecond > 60 {
                VRRKeepalive.shared.attach(screen: screen, range: DisplayLinkTicker.frameRateRange(for: boundDisplayID))
            }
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
                onFastLanded: { [weak self] presentNS, synced, g, fg, seq, allDone in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRunning, self.usesRTTiming,
                                  self.rtGen == g, self.fastGen == fg else { return }
                            if allDone { self.hasFastTracks = false }
                            self.lastPresentNS = presentNS
                            self.onFastLandedSync?(presentNS, synced)
                            if self.isRunning, self.usesRTTiming, self.rtGen == g, self.fastGen == fg {
                                self.rtPacer.ackFastLanded(fg, seq: seq)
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
                            VRRKeepalive.shared.detach()
                            if !synced.isEmpty, self.fastGen == fg { self.onTimingFallbackSync?(synced) }
                            if self.linkObj == nil, wasRunning, self.callback != nil {
                                if #available(macOS 14.0, *), let scr = DisplayLinkTicker.screen(for: self.boundDisplayID) {
                                    let p = Proxy(self)
                                    let dl = scr.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
                                    dl.preferredFrameRateRange = DisplayLinkTicker.frameRateRange(for: self.boundDisplayID)
                                    dl.add(to: .main, forMode: .common)
                                    self.proxy = p
                                    self.linkObj = dl
                                } else {
                                    self.startFallbackTimer()
                                }
                            }
                        }
                    }
                }
            )
            rtGen = g0
            fastGen = fg0
        } else if #available(macOS 14.0, *), let screen = targetScreen {
            usesRTTiming = false
            let p = Proxy(self)
            let dl = screen.displayLink(target: p, selector: #selector(Proxy.tick(_:)))
            dl.preferredFrameRateRange = DisplayLinkTicker.frameRateRange(for: boundDisplayID)
            dl.add(to: .main, forMode: .common)
            proxy = p
            linkObj = dl
            boundMaxFPS = Double(max(60, screen.maximumFramesPerSecond))
        } else {
            usesRTTiming = false
            startFallbackTimer()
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
        VRRKeepalive.shared.detach()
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

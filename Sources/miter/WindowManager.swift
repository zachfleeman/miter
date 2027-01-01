import AppKit
import ApplicationServices
import LayoutCore
import ConfigText

struct Display {
    let id: CGDirectDisplayID
    let visible: Rect   // AX global coordinates, menu bar and Dock excluded
    let frame: Rect     // whole display, AX global coordinates
}

struct Managed {
    let pid: pid_t
    var display: CGDirectDisplayID
    var floating: Bool
    var workspace: Int = 0
}

/// Owns the window model. Main thread only; all AX I/O goes through each
/// app's `AppWorker`.
@MainActor
final class WindowManager {
    var config: Config
    var workers: [pid_t: AppWorker] = [:]
    var windows: [WindowID: Managed] = [:]
    var spaces: [CGDirectDisplayID: WorkspaceSet] = [:]
    /// `trees[d]` is display d's *active* workspace tree.
    @MainActor struct ActiveTrees {
        unowned let wm: WindowManager
        subscript(d: CGDirectDisplayID) -> Dwindle? { wm.spaces[d]?.activeTree }
    }
    var trees: ActiveTrees { ActiveTrees(wm: self) }
    var suppressFollowUntil: UInt64 = 0   // ignore focus-driven switches until then
    /// Per-PID follow suppression while spawning a new window (`handleNewWindow`) and briefly
    /// after slot consumption, so activating an existing parked sibling never yanks the workspace.
    var appSuppressFollowUntil: [pid_t: UInt64] = [:]

    func shouldSuppressFollow(for pid: pid_t, now: UInt64 = nowNS()) -> Bool {
        if now <= suppressFollowUntil { return true }
        if let until = appSuppressFollowUntil[pid], now <= until { return true }
        if let bid = workers[pid]?.bundleID, slots[bid]?.isEmpty == false { return true }
        return false
    }
    /// When a window last closed: the app's next window activating then isn't a workspace switch.
    var lastCloseAt: UInt64 = 0
    /// Windows a close command (or AX destroy) is closing, for a second or until gone.
    /// Borders hide at once (some apps take half a second) and they aren't focused again
    /// (an app that only hides it would show it again). Per-window map so rapid multi-close works.
    var closing: [WindowID: UInt64] = [:]
    var closeHandoffPending = false
    func isClosing(_ wid: WindowID) -> Bool {
        closing[wid].map { nowNS() &- $0 < 1_000_000_000 } ?? false
    }
    func askToClose(_ wid: WindowID, _ m: Managed) {
        guard !isClosing(wid), closePopouts[wid] == nil else { return }
        let at = nowNS()
        lastCloseAt = at
        closing[wid] = at
        updateBorder()
        if anims[wid] != nil || SpaceHider.shared.isTransforming(CGWindowID(wid)) {
            syncFastMoveTracks()
            anims[wid] = nil
            finishCompositorTransform(wid)
            if !usesCloseAnimation { stopTickerIfIdle() }
        }
        if isShowing(m), usesCloseAnimation, config.animate,
           let b = restingFrame(wid)?.cg ?? shown[wid]?.cg ?? SkyLight.bounds(wid),
           b.width > 1, b.height > 1, SpaceHider.shared.beginTransform(CGWindowID(wid), level: 1, onStartFailed: { [weak self] _ in
               guard let self, self.closePopouts.removeValue(forKey: wid) != nil else { return }
               self.workers[m.pid]?.close(wid)
               self.stopTickerIfIdle()
           }) != 0 {
            syncFastMoveTracks()
            let center = CGPoint(x: b.midX, y: b.midY)
            closePopouts[wid] = ClosePopoutAnim(wid: wid, pid: m.pid, center: center, start: nowNS(), duration: 0.115)
            ensureTickerRunning()
        } else {
            workers[m.pid]?.close(wid)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) { [weak self] in
            // Still open (the app asked something first): restore from pop-out Space and bring its border back.
            guard let self, self.closing[wid] == at else { return }
            self.restoreClosePopout(wid)
        }
    }

    func restoreClosePopout(_ wid: WindowID) {
        closePopouts[wid] = nil
        if SpaceHider.shared.isTransforming(CGWindowID(wid)) {
            finishCompositorTransform(wid)
        }
        closing[wid] = nil
        if let m = windows[wid] {
            if usesScratchpadAnimation, m.workspace == WindowManager.scratchpad {
                SpaceHider.shared.assignToScratchSpace([CGWindowID(wid)], shown: scratchVisible, borderSurface: border?.surface)
            }
            syncCompositorSpaces()
        }
        updateBorder()
    }

    /// Aborts any active close pop-out for `pid` when the app opens a confirmation sheet/modal
    /// instead of closing, restoring the window immediately rather than waiting for the 1.05 s timer.
    func abortClosePopouts(for pid: pid_t) {
        let pending = closing.keys.filter { wid in
            windows[wid]?.pid == pid && (closePopouts[wid] != nil || SpaceHider.shared.isTransforming(CGWindowID(wid)))
        }
        for wid in pending { restoreClosePopout(wid) }
    }
    var zoomed: [CGDirectDisplayID: WindowID] = [:]
    var displays: [Display] = []
    var lastFrames: [WindowID: Rect] = [:]
    var focused: WindowID? {
        didSet {
            // The border follows focus (updateBorder coalesces repeat calls).
            if focused != oldValue { updateBorder() }
            // Commands on an empty workspace act on the display focus was last on.
            guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad else { return }
            focusedDisplay = m.display
            if let set = spaces[m.display], m.workspace == set.active {
                set.lastFocused[m.workspace] = f
                let key = "\(m.display):\(m.workspace)"
                var hist = focusHistory[key] ?? []
                hist.removeAll { $0 == f }
                hist.append(f)
                focusHistory[key] = hist
            }
            if m.floating { lastFloating = f } else { lastTile = f }
        }
    }
    /// Per-workspace MRU focus order (`"\(display):\(workspace)"`, most recent last) for close handoff.
    var focusHistory: [String: [WindowID]] = [:]
    var lastFloating: WindowID?
    var lastTile: WindowID?
    var focusedDisplay: CGDirectDisplayID? {
        didSet { if focusedDisplay != oldValue { refreshBar() } }
    }
    /// Tests: displays taken as unplugged.
    nonisolated(unsafe) static var simulatedOff = Set<CGDirectDisplayID>()
    var pendingRescan = Set<pid_t>()
    /// Asleep, locked or displays changing: the on-screen list can't be trusted.
    var screenAsleep = false
    var settleUntil: UInt64 = 0
    var screenUnreliable: Bool { screenAsleep || locked || nowNS() < settleUntil }
    /// The lock screen is up (AX lists nothing then; windows haven't closed).
    var locked = false
    /// Apps whose unlisted windows were kept while asleep or locked (logged once per sleep).
    var keptAsleep = Set<pid_t>()
    nonisolated(unsafe) static var simulatedLocked = false
    /// When the screen could first be trusted in this run; nil until then (started at the lock
    /// screen or with the display asleep). The start-up grace periods count from here, and
    /// nothing is saved before: the saved state is all that's known of the layout.
    var trustedAt: UInt64?
    var sinceTrusted: UInt64? { trustedAt.map { nowNS() > $0 ? nowNS() - $0 : 0 } }
    static var displayAsleep: Bool { simulatedDark || CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    var sessionLocked: Bool {
        WindowManager.simulatedLocked
            || CGSessionCopyCurrentDictionary().map { ($0 as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool ?? false } == true
    }
    /// loginwindow's own state (darwin notify keys any process can read, 14-22 µs): the shield
    /// window is up 64 ms after a lock, `screenIsLocked` 129 ms after, per its log (second research
    /// pass). Logged at every screen change, not used yet: never seen set on a real lock, and the
    /// shield goes up at display sleep too (counted as locked, it could outlast a wake).
    static let lockShield = ["com.apple.sessionagent.shieldWindowIsShowing", "com.apple.sessionagent.screenIsLocked"].map(NotifyState.init)
    var mouseRejected: (wid: WindowID, at: UInt64)?
    static let screenWideOverlayOwners: Set<String> = ["Notification Center", "Siri"]
    let covers = ParkingCovers()
    var dragging = Set<WindowID>()
    lazy var border: Border? = makeBorder()
    func makeBorder() -> Border? {
        config.border ? Border(width: config.borderWidth, radius: config.borderRadius, colors: config.borderColors,
                               angle: config.borderAngle, glowRadius: effectiveBorderGlowRadius,
                               glowOpacity: config.borderGlowOpacity) : nil
    }
    static let scratchpad = -1              // Managed.workspace of scratchpad windows
    /// Minimum sizes learned from windows that refused to shrink.
    var minSizes: [WindowID: MinSize] = [:]
    /// The last minimum learned per app (bundle id): a new window starts from it, unchecked.
    var appMinSizes: [String: MinSize] = [:]
    /// Windows whose minimum is only supposed (their app's, or one a resize ran into):
    /// checked the first time it shapes the layout (`checkMinimums`).
    var unchecked: Set<WindowID> = []
    /// A resize held by minimum sizes, repeated if a check finds one of them gone.
    var heldResize: (wid: WindowID, px: Double, axis: Orientation?, at: UInt64)?
    /// Where tiles rest when that isn't their tile (a size the app wouldn't take).
    var actualFrames: [WindowID: Rect] = [:]
    /// The last frame each such tile was asked for and where it rested: asked for that size
    /// again, it is expected to rest the same way (until the worker says).
    var restedAs: [WindowID: (asked: Rect, actual: Rect)] = [:]
    var askedAt: [WindowID: UInt64] = [:]     // when each window was last asked for less
    var framedAt: [WindowID: UInt64] = [:]    // when each tile's frame last changed (or was put back)
    /// Parked floating windows' frames to come back to, saved at once (a crash mustn't strand them).
    var parkedFrames: [WindowID: SavedState.ParkedFrame] = [:]
    var corners: [WindowID: CGFloat] = [:]
    var fullscreenHome: [WindowID: (display: CGDirectDisplayID, workspace: Int, spot: Dwindle.Spot?, pid: pid_t)] = [:]
    var scratchVisible = false   // scratchpad windows are showing
    var lastBlocker = ""
    var lastBlockerLogged: UInt64 = 0

    // Animation. `shown` is the frame last sent to each window, so a new
    // animation starts where the window visibly is.
    enum AnimMode { case ax, gpuTranslate }
    struct Anim {
        var from: Rect; var to: Rect; var start: UInt64; var lastStepNS: UInt64; let pid: pid_t
        var mode: AnimMode = .ax
        var realFrom: Rect? = nil
        var spring: SpringRect? = nil
        var borderInSpace: Bool = false
        var moveOnly: Bool = false
        var isCompositor: Bool { mode != .ax }
    }
    struct BorderGlideAnim {
        let display: CGDirectDisplayID
        let target: WindowID
        let corner: CGFloat
        let space: UInt64
        var rect: SpringRect
        var startNS: UInt64
        let gen: UInt64
        var settleWork: DispatchWorkItem?
    }
    struct WorkspaceTransitionAnim {
        let display: CGDirectDisplayID
        let outSid: UInt64
        let inSid: UInt64
        let direction: Double
        let style: Config.WorkspaceTransition
        let clipRect: CGRect
        var progress: SpringValue
    }
    struct ScratchpadAnim {
        let showing: Bool
        let center: CGPoint
        var progress: SpringValue
    }
    struct ClosePopoutAnim {
        let wid: WindowID
        let pid: pid_t
        let center: CGPoint
        let start: UInt64
        let duration: Double
    }
    var anims: [WindowID: Anim] = [:]
    var borderGlide: BorderGlideAnim?
    var borderGlideGen: UInt64 = 0
    var wsTransitions: [CGDirectDisplayID: WorkspaceTransitionAnim] = [:]
    var scratchAnim: ScratchpadAnim?
    var closePopouts: [WindowID: ClosePopoutAnim] = [:]
    var shown: [WindowID: Rect] = [:]
    var openedAt: [WindowID: Rect] = [:]   // first frame of a new window
    let displayLink = DisplayLinkTicker()
    var hasActiveAnimations: Bool {
        !anims.isEmpty || !wsTransitions.isEmpty || scratchAnim != nil || !closePopouts.isEmpty
    }
    var curve: CubicBezier { config.animationCurve }

    /// Apps slower than one 120 Hz frame (8 ms per resize) snap size once and animate position only.
    static let slowResizeMs = 8.0

    // Intent metadata for windows the daemon asked apps to open, by bundle id (zero premature splits).
    struct Slot {
        let id: WindowID
        let display: CGDirectDisplayID
        let workspace: Int
        let splitTarget: WindowID?
        let createdAt: UInt64
    }
    var slots: [String: [Slot]] = [:]
    var nextPlaceholder: WindowID = 0xFFFF_0000
    var onConfigReload: ((Config) -> Void)?
    var onFocusFollowsMouseChanged: ((Bool) -> Void)?
    /// Tiling stopped (Accessibility permission off) or resumed.
    var onTilingChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onCloseSettings: (() -> Void)?
    var onRule: (([String]) -> String)?
    var onKey: (([String]) -> String)?
    var onCheckMouseTap: (() -> Bool)?
    var onSnapshotSettings: ((String, String) -> Void)?
    /// Modification time and size of the config file as last loaded.
    var configStamp: Config.Stamp?
    var configWatch: FileWatcher?

    /// Reloads when the config file changes (file-system events, no polling).
    func watchConfig() {
        configStamp = Config.stamp(config.file)
        configWatch = FileWatcher(path: config.file) { [weak self] in
            guard let self, self.config.hotReload else { return }
            // Ignore transient missing-file states during atomic editor saves or dangling symlinks.
            guard let now = Config.stamp(self.config.file), now != self.configStamp else { return }
            self.configStamp = now
            self.log("config file changed: reloading")
            self.run(.reload)
        }
    }
    /// Called off the hot path with the active workspace and the non-empty ones.
    var onBarChanged: ((StatusBar.State) -> Void)?
    /// The previous run's saved state (read-only).
    let restored = SavedState.load()
    var savePending = false
    let verbose: Bool
    var fallbackMod: CGEventFlags

    init(config: Config, verbose: Bool, fallbackMod: CGEventFlags = .maskCommand) {
        self.config = config
        self.verbose = verbose
        self.fallbackMod = fallbackMod
    }

    static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    func log(_ s: @autoclosure () -> String) {
        guard verbose else { return }
        print(String(format: "[%.1f] ", Double(nowNS()) / 1e6) + WindowManager.clock.string(from: Date()) + " " + s())
        fflush(stdout)
    }


    // MARK: Extension state (stored properties used across WindowManager+*)
    var rechecked: Set<WindowID> = []
    var overlapCache: [CGDirectDisplayID: Bool] = [:]
    /// Live `CGDirectDisplayID` → persistent physical display UUID (fallback `String(id)`).
    var displayKeys: [CGDirectDisplayID: String] = [:]
    /// Workspaces of displays that went away, keyed by persistent display UUID, restored if the display returns.
    var departed: [String: (set: WorkspaceSet, active: Int)] = [:]
    /// Where each window lived before its display went away (keyed by original display UUID + current host).
    var exiled: [WindowID: (displayKey: String, workspace: Int, host: CGDirectDisplayID, hostWorkspace: Int)] = [:]

    /// When the last command started (for timing the work it causes).
    var commandAt: UInt64 = 0
    var resolvedApps: [String: (url: URL, bundleID: String)] = [:]
    /// Bundle IDs explicitly targeted by a `new_window` hotkey (menu + item), populated by `warmResolvedApps()`.
    var newWindowMenus: [String: (menu: String, item: String)] = [:]
    var hasUnresolvedNewWindowSpec = false

    /// Per-display 2-stage corner-park workspace-switch barrier: holds outgoing parks (and focus
    /// handoff) until every incoming app replies from its unpark write (or timeout), eliminating
    /// bare-wallpaper flashes and partial reveals on macOS 27.3+.
    final class SwitchStage: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting = 1   // 1: main is still adding incoming work
        private var over = false
        private var releasing = false
        private var wakeTimer: DispatchSourceTimer?
        private var unparks: [@Sendable () -> Void] = []
        private var parks: [(wid: WindowID, send: @Sendable () -> Void)] = []
        private var onReleased: [@Sendable (String, Int, Double) -> Void] = []
        private let startedAt: UInt64
        let displayID: CGDirectDisplayID
        let isWave: Bool

        init(startedAt: UInt64, displayID: CGDirectDisplayID, isWave: Bool = false) {
            self.startedAt = startedAt
            self.displayID = displayID
            self.isWave = isWave
        }

        var isOver: Bool { lock.lock(); defer { lock.unlock() }; return over }

        func expect() { lock.lock(); waiting += 1; lock.unlock() }

        func addUnpark(_ send: @escaping @Sendable () -> Void) {
            lock.lock()
            if over {
                lock.unlock()
                return
            }
            unparks.append(send)
            lock.unlock()
        }

        func addPark(_ wid: WindowID, _ send: @escaping @Sendable () -> Void) {
            lock.lock()
            if over {
                lock.unlock()
                send()
                return
            }
            parks.append((wid, send))
            lock.unlock()
        }

        func afterRelease(_ body: @escaping @Sendable (_ why: String, _ parkCount: Int, _ ms: Double) -> Void) {
            lock.lock()
            if over {
                let ms = Double(nowNS() &- startedAt) / 1e6
                lock.unlock()
                body("already-open", 0, ms)
                return
            }
            onReleased.append(body)
            lock.unlock()
        }

        private func scheduleRelease(afterNS delayNS: UInt64, why: String) {
            let clamped = min(delayNS, 25_000_000)
            lock.lock()
            guard !over else { lock.unlock(); return }
            wakeTimer?.cancel()
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: WindowManager.stagePollQueue)
            t.schedule(deadline: .now() + .nanoseconds(Int(clamped)), repeating: .never, leeway: .nanoseconds(0))
            t.setEventHandler { [self] in
                release(why)
            }
            wakeTimer = t
            t.resume()
            lock.unlock()
        }

        /// Single-wave warm `moveOnly` switch: fires all incoming unparks AND outgoing parks
        /// simultaneously inside the post-vblank golden runway (`[vbl+2.4ms .. vbl+5.5ms]`) so
        /// every window latches onto the exact same single compositor refresh.
        func armWave() {
            if let vbl = SkyLight.remainingToVBLNS(displayID: displayID), vbl.intervalNS > 4_000_000 {
                let posInFrame = vbl.intervalNS &- vbl.remainingNS
                // Clear WindowServer's post-vblank composite pass (`>= 2.08 ms` @ 120 Hz, `>= 2.4 ms`
                // @ 100 Hz) while preserving `>= 4.0–4.5 ms` runway so outgoing parks never beat
                // incoming unparks across a composite boundary (`0/75` wallpaper flashes).
                let minPos = min(2_400_000, UInt64(Double(vbl.intervalNS) * 0.25))
                let minRem = max(4_000_000, UInt64(Double(vbl.intervalNS) * 0.45))
                if posInFrame < minPos {
                    // Inside WindowServer's post-vblank composite lock: wait via cancellable strict timer.
                    scheduleRelease(afterNS: minPos &- posInFrame, why: "wave")
                    return
                } else if vbl.remainingNS < minRem {
                    // Too close to upcoming vblank: wait until `nextVBL + minPos`.
                    scheduleRelease(afterNS: vbl.remainingNS &+ minPos, why: "wave")
                    return
                }
            }
            release("wave")
        }

        func arrived() {
            lock.lock()
            waiting -= 1
            let go = waiting == 0 && !over && !releasing
            if go { releasing = true }
            lock.unlock()
            guard go else { return }
            // Align Stage-2 outgoing park release away from the final 2.5 ms vblank edge so
            // multi-app outgoing windows park together in one single refresh (cancellable on supersede).
            if let vbl = SkyLight.remainingToVBLNS(displayID: displayID),
               vbl.intervalNS > 4_000_000, vbl.remainingNS < 2_500_000 {
                scheduleRelease(afterNS: vbl.remainingNS &+ 2_200_000, why: "all in")
                return
            }
            release("all in")
        }

        func release(_ why: String, dropping: Set<WindowID> = []) {
            lock.lock()
            guard !over else { lock.unlock(); return }
            over = true
            wakeTimer?.cancel()
            wakeTimer = nil
            // Fire queued wave unparks on EVERY release except `"superseded"` / `"exit"` (which
            // abandon the incoming workspace), so `"timeout"`/`"layout"`/`"scratchpad"` never blank the screen.
            let toUnpark = (why != "superseded" && why != "exit") ? unparks : []
            let toSend = parks.filter { !dropping.contains($0.wid) }
            let callbacks = onReleased
            unparks = []
            parks = []
            onReleased = []
            // Submit under lock so a superseded switch's park can never overtake a newer switch's
            // incoming unpark on the same `AppWorker` queue.
            for u in toUnpark { u() }
            for p in toSend { p.send() }
            let ms = Double(nowNS() &- startedAt) / 1e6
            lock.unlock()
            for cb in callbacks { cb(why, toSend.count, ms) }
        }
    }

    var borderPending = false
    var barPending = false
    var switchStages: [CGDirectDisplayID: SwitchStage] = [:]
    /// Cached max observed corner-parked strip height per display (updated off-main; avoids `@MainActor` `bounds()` storm).
    var parkedStripHeight: [CGDirectDisplayID: Double] = [:]
    /// Focused window whose border reveal is briefly deferred while `NSRunningApplication.unhide()`
    /// orders it onto screen (<= 25 ms failsafe; prevents bright border flashing on empty wallpaper).
    var borderPendingUnhide: WindowID?
    var borderPendingUnhideGen: UInt64 = 0
    /// Generation of an active `appSwitch` app-hide cover hold (`!= 0` while outgoing covers stay up).
    var coverClearGen: UInt64 = 0
    /// Brand-new tiled window whose focus border reveal waits until its initial placement AX write
    /// finishes (<= 220 ms failsafe; prevents an empty border box over wallpaper while slow apps like
    /// Music/Electron resize into their new tile).
    var borderPendingLanding: WindowID?
    var borderPendingLandingGen: UInt64 = 0
    /// Last time `refreshBorderOrder()` scheduled a check (coalesces 5–6× bursts within 15 ms).
    var lastBorderOrderAt: UInt64 = 0
    /// Cached primary display height and max backing scale (updated only in `start()` / `displaysChanged()`).
    var cachedPrimaryHeight: CGFloat = 0
    var cachedMaxScale: Double = 2.0
    /// Cached Finder PID (0 µs desktop focus without LaunchServices lookup on main).
    var cachedFinderPID: pid_t = 0
    /// Frontmost application PID tracked from `didActivateApplicationNotification` (0 ns on main;
    /// avoids `_SLPSGetFrontProcess` 10–16 ms stalls right after focus changes / window creation).
    var activeAppPID: pid_t = 0
    /// Short focus-intent lease set by `focus()` so cross-app border glides start immediately on
    /// frame 0 instead of waiting 10–35 ms for `didActivateApplicationNotification` to arrive.
    var expectedFront: (pid: pid_t, until: UInt64, gen: UInt64)?
    var expectedFrontGen: UInt64 = 0
    /// Empty display focused by `focus_follows_mouse` (suppresses Finder focus-back bounce).
    var desktopFocusedDisplay: CGDirectDisplayID?
    var desktopFocusAt: UInt64 = 0

    func setExpectedFront(_ pid: pid_t, leaseNS: UInt64 = 250_000_000) {
        expectedFrontGen &+= 1
        let gen = expectedFrontGen
        expectedFront = (pid, nowNS() &+ leaseNS, gen)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(leaseNS) / 1e9) { [weak self] in
            guard let self, self.expectedFront?.gen == gen else { return }
            self.expectedFront = nil
            self.updateBorder()
        }
    }

    func clearExpectedFront() {
        expectedFront = nil
    }

    func expectedFrontMatches(_ pid: pid_t) -> Bool {
        guard let e = expectedFront else { return false }
        if nowNS() > e.until { expectedFront = nil; return false }
        return e.pid == pid
    }
    /// The window being moved or resized with the mouse.
    var borderDragHold: WindowID?
    /// The frame the border was last drawn around (for spotting a drag early).
    var borderDrawnAt: CGRect?
    var lastOrder: [WindowID] = []
    var orderReading = false, orderStale = false
    var orderSettle: [DispatchWorkItem] = []
    var borderReorders = 0, borderOrderRun = 0, borderOrderWaitRun = 0
    var orderWatchTicks = 0
    /// Per window: what was between it and its border when the border was last ordered.
    var orderedOver: [WindowID: [WindowID]] = [:]
    /// A drag the border follows live (both move and resize).
    var dragFollowed = false
    var selfChangeGen: [WindowID: Int] = [:]
    /// Windows a frame of ours is landing on (sent, its landing check not over): a change then is
    /// ours, and is looked at again once it's over (`pendingSelfCheck`). A second at most.
    var landingSince: [WindowID: UInt64] = [:]
    var pendingSelfCheck: Set<WindowID> = []
    var mouseDeferredSelfCheck: Set<WindowID> = []
    /// Borders around the other showing windows (settings.border.inactive_enabled).
    var inactiveBorders: [WindowID: Border] = [:]
    var inactiveBorderPool: [Border] = []
    /// Pure-GPU dark squircle overlays over unfocused visible tiles (`settings.dim_inactive`).
    var dimOverlays: [WindowID: GPUDimSurface] = [:]
    var dimPool: [GPUDimSurface] = []
    var overlayPoolGen: UInt64 = 0
    var levels: [WindowID: Int] = [:]
    var pendingMetaFetch: Set<WindowID> = []
    /// Windows recently destroyed via `804` (`kCGSWindowIsTerminated`), filtered out of in-flight `discover()`.
    var terminatedAt: [WindowID: UInt64] = [:]
    /// PIDs observed using native AppKit tabs (routes `804` closes through full `sync()` tab promotion).
    var tabbedPIDs: Set<pid_t> = []
    var orderWatch: Timer?
    /// For focus follows mouse; cleared when miter acts or a window moves.
    var floatingCache: (at: UInt64, frames: [WindowID: Rect])?

    // MARK: Startup

    func start() {
        // Always recover any windows left natively dimmed by a prior crashed process.
        NativeDimmer.shared.recoverFromPreviousRun()
        // Always start the hang watchdog (10 s; tests scale with grace periods). It only fires
        // when Space-hidden windows, private Spaces, or app-hidden PIDs are active (including
        // dynamic unparkable-app fallbacks or live `hide_apps` toggles).
        let counter = hiddenCount
        let activeSpaces = SpaceHider.shared.activeSpaceCount
        let hiddenApps = hiddenAppPIDs
        SpaceHider.shared.startWatchdog(seconds: 10 * WindowManager.graceScale, armed: {
            counter.load() > 0 || activeSpaces.load() > 0 || !hiddenApps.isEmpty
        }, onHang: {
            for pid in hiddenApps.snapshot() { NSRunningApplication(processIdentifier: pid)?.unhide() }
        })
        if let prevHidden = restored.hiddenApps, !prevHidden.isEmpty {
            // Unhide any apps a previous Miter hid before crashing so discovery sees all their windows.
            for pid in prevHidden {
                if let a = NSRunningApplication(processIdentifier: pid), a.isHidden { _ = a.unhide() }
            }
        }
        BorderFollower.shared.onFrameChanged = { [weak self] wid in MainActor.assumeIsolated { self?.noteSelfChange(wid) } }
        BorderFollower.shared.onReordered = { [weak self] wid in
            MainActor.assumeIsolated {
                guard let self else { return }
                let relevant = wid == self.focused || (self.windows[wid].map { self.isShowing($0) } ?? false)
                guard relevant else { return }
                self.orderWatchTicks = 0
                // `808` already reordered the focused border on `cid2` (~20 µs); only read the full window
                // list when another showing window reordered, or floating/overlapping/inactive borders exist.
                if wid != self.focused
                    || self.floatingShowing(with: wid)
                    || (self.config.border && self.config.inactiveBorder)
                    || (self.windows[wid].map { self.tilesCanCover($0.display) } ?? false) {
                    self.recheckBorderOrder()
                }
            }
        }
        BorderFollower.shared.onFocusedMoved = { [weak self] wid, rect in
            MainActor.assumeIsolated { self?.focusedMovedLive(wid, rect: rect) }
        }
        BorderFollower.shared.start()
        WindowEventMonitor.shared.onWindowMappedOffMain = { wid, sid in
            WindowManager.appSwitch.signalWindowMapped(wid)
            SpaceHider.signalWindowMapped(wid: wid, sid: sid)
            BorderFollower.shared.reorderIfFollowing(wid)
        }
        WindowEventMonitor.shared.onWindowTerminated = { [weak self] wid in
            MainActor.assumeIsolated { self?.handleWindowTerminated(wid) }
        }
        WindowEventMonitor.shared.onSpaceWindowAdded = { [weak self] pid, wid, _, lvl in
            MainActor.assumeIsolated { self?.handleSpaceWindowAdded(pid: pid, wid: wid, level: lvl) }
        }
        WindowEventMonitor.shared.onSpaceWindowRemoved = { [weak self] wid in
            MainActor.assumeIsolated { self?.handleSpaceWindowRemoved(wid) }
        }
        WindowEventMonitor.shared.start()
        if usesGPUTranslations || usesCloseAnimation {
            SpaceHider.shared.warmPool(4)
        }
        displays = WindowManager.readDisplays()
        refreshDisplayKeys(for: displays)
        syncDisplayCaches()
        activeAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        for d in displays { spaces[d.id] = newWorkspaceSet() }
        for (key, active) in restored.active {
            if let savedID = CGDirectDisplayID(key), let liveID = resolveRestoredDisplay(savedID) {
                spaces[liveID]?.activate(active)
            }
        }
        restoreLayouts()
        // Covers are created lazily when a split-workspace app actually parks (zero startup WallpaperAgent XPC).
        log("displays: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        for d in displays { adoptHome(d.id) }
        syncTrackpadGestures()
        warmResolvedApps()

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.noteLaunching(p)
                if let a = NSRunningApplication(processIdentifier: p) { self.addApp(a, launching: true) }
            }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated { self?.removeApp(p) }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let p = app?.processIdentifier else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeAppPID = p
                // Keep borderUntrackedFocus until refreshFocus confirms a tracked focused window: resetting it
                // here flashes the old tracked tile's border when app actually focused a dialog/Quick Look.
                if let exp = self.expectedFront, exp.pid == p || self.workers[p] == nil {
                    self.expectedFront = nil
                }
                if let worker = self.workers[p], !worker.isRegular, app?.activationPolicy == .regular {
                    worker.isRegular = true
                }
                // An app missed at launch (not a regular app yet then, or an LSUIElement/accessory
                // app like LocalSend opening its standard window) is adopted when it activates.
                if self.workers[p] == nil, let a = app {
                    let allowAcc = a.bundleIdentifier.map { !$0.hasPrefix("com.apple.") } ?? false
                    self.addApp(a, allowAccessory: allowAcc)
                }
                if self.axRetry[p] != nil || self.launchedAt[p].map({ nowNS() &- $0 < 10_000_000_000 }) == true {
                    self.rescanNow(p)
                }
                // Immediately sync focus border visibility (e.g., dismiss when activating Spotlight/Raycast,
                // or reveal immediately without waiting for async `refreshFocus` AX round trip).
                self.updateBorder()
                self.refreshFocus(pid: p); self.checkOnScreen(); self.refreshBorderOrder()
            }
        }
        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated { self?.appHid(p) }
        }
        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated { self?.appUnhid(p) }
        }
        // Space switches (native fullscreen) change which windows AX lists.
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                SkyLight.invalidateSpacesCache()
                self.desktopMayBeBack()
                for pid in self.workers.keys { self.scheduleRescan(pid) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysChanged() }
        }
        // Sleep and lock: windows leave the screen without closing. Wait until back.
        let asleep: [(NotificationCenter, Notification.Name, Bool)] = [
            (nc, NSWorkspace.willSleepNotification, true), (nc, NSWorkspace.screensDidSleepNotification, true),
            (nc, NSWorkspace.didWakeNotification, false), (nc, NSWorkspace.screensDidWakeNotification, false),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"), true),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"), false)]
        for (center, name, sleeping) in asleep {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenChanged(name.rawValue, asleep: sleeping) }
            }
        }

        // Started at the lock screen or asleep (a restart, a crash, an update): apps list no
        // windows now. That isn't the windows being gone.
        if sessionLocked || WindowManager.displayAsleep {
            locked = sessionLocked
            screenAsleep = true
            log("screen: \(locked ? "locked" : "asleep") at start; the saved layout is kept until it's back")
        } else if noDesktop {
            log("a fullscreen app's Space is showing at start; the saved layout is kept until the desktop is back")
        } else {
            trustedAt = nowNS()
        }
        for a in NSWorkspace.shared.runningApplications { addApp(a) }
        watchConfig()
        refreshBar()
        // The border hides while Miter (Settings) is active.
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateBorder() }
            }
        }
    }

    nonisolated static func pid(_ n: Notification) -> pid_t? {
        (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
    }

    // MARK: Apps & windows

    func addApp(_ app: NSRunningApplication, launching: Bool = false, allowAccessory: Bool = false) {
        let pid = app.processIdentifier
        guard pid != getpid(), workers[pid] == nil, !app.isTerminated else { return }
        let accepted = app.activationPolicy == .regular || (allowAccessory && app.activationPolicy == .accessory)
        guard accepted else {
            // Some apps (Shapr3D) become regular a moment after launch: check early, keeping a 3.5 s tail.
            if launching {
                for delay in [0.04, 0.10, 0.25, 0.6, 1.5, 3.5] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.addApp(app) }
                }
            }
            return
        }
        let launchedSince = nowNS() - startedAt > 2_000_000_000   // launched while miter runs
        if launchedSince {
            launchedAt[pid] = nowNS()
            noteLaunching(pid)
            log("+ app \(app.localizedName ?? "?") (\(pid))")
        }
        let worker = AppWorker(app: app)
        // Launching apps can make windows ordinary late, with no event: rescan (never stack while in flight).
        if launchedSince {
            for delay in [0.4, 1.2, 2.5, 4.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.workers[pid] != nil, !self.rescanInFlight.contains(pid) else { return }
                    self.rescan(pid)
                }
            }
        }
        worker.onMinSize = { [weak self] wid, w, h in
            DispatchQueue.main.async { self?.learnMinSize(wid, width: w, height: h) }
        }
        worker.onSettled = { [weak self] wid, verifiedAt in
            DispatchQueue.main.async { self?.settled(wid, verifiedAt: verifiedAt) }
        }
        worker.onLanded = { [weak self] wid, asked, actual in
            DispatchQueue.main.async { self?.landed(wid, asked: asked, actual: actual) }
        }
        worker.onCloseOrderedOut = { [weak self] wid in
            DispatchQueue.main.async {
                guard let self, let m = self.windows[wid],
                      self.isShowing(m), self.isClosing(wid),
                      !self.appHidden.contains(m.pid), !self.away, !self.screenUnreliable else { return }
                self.scheduleRescan(m.pid, delay: 0.008)
            }
        }
        worker.onCloseGone = { [weak self] wid in
            DispatchQueue.main.async {
                guard let self, let m = self.windows[wid],
                      self.isShowing(m), self.isClosing(wid),
                      !self.appHidden.contains(m.pid), !self.away, !self.screenUnreliable else { return }
                if self.tabbedPIDs.contains(m.pid) { self.rescanNow(m.pid); return }
                self.removeWindows([wid], why: "closed (ordered out)")
            }
        }
        if verbose {
            let appName = worker.name
            worker.onCloseInfo = { [weak self] wid, detail in
                DispatchQueue.main.async { self?.log("  close \(wid) \(appName): \(detail)") }
            }
            worker.onDiag = { [weak self] wid, detail in
                DispatchQueue.main.async { self?.log("  diag \(wid) \(appName): \(detail)") }
            }
        }
        workers[pid] = worker
        installObserver(worker)
        rescan(pid)
    }

    /// Cancels polling border z-order timers while the screen is locked or asleep (re-armed on wake).
    func cancelBorderOrderTimers() {
        orderWatch?.invalidate()
        orderWatch = nil
        for w in orderSettle { w.cancel() }
        orderSettle = []
    }

    func screenChanged(_ what: String, asleep: Bool) {
        SkyLight.invalidateSpacesCache()
        // Which lock signals say what, at each change: loginwindow's keys haven't been seen set yet.
        let session = CGSessionCopyCurrentDictionary().map { ($0 as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool ?? false } == true
        log("screen: \(what) (session locked \(session ? 1 : 0), " + WindowManager.lockShield.map {
            "\($0.name.replacingOccurrences(of: "com.apple.sessionagent.", with: "")) \($0.isSet ? 1 : 0)" }.joined(separator: ", ") + ")")
        if what.hasSuffix("screenIsLocked") || what == "simulated lock" { locked = true; cancelBorderOrderTimers() }
        if what.hasSuffix("screenIsUnlocked") || what == "simulated unlock" { locked = false }
        if asleep {
            cancelBorderOrderTimers()
            screenAsleep = true
            SpaceHider.setWatchdogAsleep(true)
            WindowEventMonitor.shared.setScreenUnreliable(true)
            TrackpadGestures.shared.stop()
            NativeDimmer.shared.restoreAll()
            return
        }
        // Any wake while the lock screen is up (DidWake and ScreensDidWake both come then):
        // stay asleep until it's unlocked.
        if sessionLocked {
            locked = true; cancelBorderOrderTimers(); screenAsleep = true
            SpaceHider.setWatchdogAsleep(true)
            WindowEventMonitor.shared.setScreenUnreliable(true)
            TrackpadGestures.shared.stop()
            NativeDimmer.shared.restoreAll()
            return
        }
        let wasLocked = locked
        locked = false
        guard screenAsleep else {
            SpaceHider.setWatchdogAsleep(false)
            WindowEventMonitor.shared.setScreenUnreliable(screenUnreliable)
            if wasLocked { refreshBorderOrder() }
            return
        }
        screenAsleep = false
        SpaceHider.setWatchdogAsleep(false)
        keptAsleep = []
        settleUntil = nowNS() + 3_000_000_000
        WindowEventMonitor.shared.setScreenUnreliable(true)
        syncTrackpadGestures()
        for d in displays where homeless.contains(d.id) { adoptHome(d.id) }
        if trustedAt == nil, !noDesktop { trustedAt = settleUntil }      // (else: when a desktop shows)
        parkCheckGen &+= 1
        // Immediately retile showing windows on unlock (don't wait 3.2 s for display settle if
        // clamshell/unplug churn ran while locked and left windows scaled to the old display).
        retileShowingIfOffTarget(forceAll: true)
        // Rescan and re-park any exposed corner-parked windows once displays finish settling.
        scheduleDisplaySettle(logRescan: true)
        refreshBorderOrder()
    }

    func syncTrackpadGestures() {
        guard config.trackpadGestures, !screenAsleep, !locked else {
            TrackpadGestures.shared.stop()
            return
        }
        _ = TrackpadGestures.shared.start(fingers: config.trackpadGestureFingers) { [weak self] forward in
            DispatchQueue.main.async {
                guard let self, self.config.trackpadGestures, !self.screenAsleep, !self.locked else { return }
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                self.run(.stepWorkspace(forward: forward, skipEmpty: false, onDisplay: true), from: "trackpad")
            }
        }
    }

    func removeApp(_ pid: pid_t) {
        Workgroup.shared.forgetSDK(for: pid)
        SkyLight.forgetOwnerConnection(for: pid)
        tabbedPIDs.remove(pid)
        putBackBurst[pid] = nil
        putBackCooldownPID[pid] = nil
        if expectedFront?.pid == pid { expectedFront = nil }
        fullscreenHome = fullscreenHome.filter { $0.value.pid != pid }
        if cachedFinderPID == pid { cachedFinderPID = 0 }
        appHidden.remove(pid)
        hiddenAppPIDs.set(appHidden)
        unparkablePIDs.remove(pid)
        appHideExpected[pid] = nil
        appHideLate.remove(pid)
        hideGen[pid] = nil
        unhideGen[pid] = nil
        appSuppressFollowUntil[pid] = nil
        launchedAt[pid] = nil
        launchingPIDs.remove(pid)
        launchingOnScreen.remove(pid)
        axNeedsObserver.remove(pid)
        axRetry.removeValue(forKey: pid)
        retryWork.removeValue(forKey: pid)?.item.cancel()
        rescanInFlight.remove(pid)
        rescanAgain.removeValue(forKey: pid)
        syncFastEventPIDs()
        guard let worker = workers.removeValue(forKey: pid) else { return }
        worker.releaseQuietLeaseSync(timeout: 0.02)
        if let obs = worker.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        let mine = windows.filter { $0.value.pid == pid }
        if mine.values.contains(where: isShowing) { lastCloseAt = nowNS() }
        removeWindows(Array(mine.keys), why: "app quit")
    }

    func scheduleRescan(_ pid: pid_t, delay: Double = 0.03) {
        // Coalesce bursts of notifications into one rescan.
        guard pendingRescan.insert(pid).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.pendingRescan.remove(pid)
            self?.rescan(pid)
        }
    }

    /// Rescans immediately if no scan is already in flight for `pid`; if a scan is in flight,
    /// records a zero-delay follow-up (`rescanAgain`) instead of waiting 30 ms in `scheduleRescan`.
    func rescanNow(_ pid: pid_t, for wid: WindowID? = nil) {
        guard !rescanInFlight.contains(pid) else {
            rescanAgain[pid, default: []].insert(wid ?? 0)
            return
        }
        pendingRescan.remove(pid)
        rescan(pid)
    }

    func rescan(_ pid: pid_t) {
        guard let worker = workers[pid] else { return }
        if inspectInFlight.contains(pid) {
            scheduleRescan(pid, delay: 0.04)
            return
        }
        guard !rescanInFlight.contains(pid) else {
            rescanAgain[pid, default: []].insert(0)
            return
        }
        rescanInFlight.insert(pid)
        let now0 = nowNS()
        // Before a launching app maps any window, use a short 40 ms AX timeout so `worker.queue`
        // stays idle for instant `1325` wakeup. Once `1325` sees a window on screen, switch back
        // to the full 250 ms Mach IPC wait so the request sits on the app's runloop port and
        // completes the microsecond its main thread finishes window creation (zero polling gap).
        let isLaunching = (launchedAt[pid].map { now0 &- $0 < 10_000_000_000 } == true || launchingPIDs.contains(pid))
            && !windows.values.contains(where: { $0.pid == pid })
            && !launchingOnScreen.contains(pid)
        let preserveHidden = screenAsleep || locked || appHidden.contains(pid) || appHideLate.contains(pid)
            || appHideExpected[pid].map { now0 < $0 } == true
        worker.discover(launching: isLaunching, preserveHidden: preserveHidden) { [weak self] found, appFocused, isFront, isHiddenApp, skipped, stuck, onScreenMap, existingIDs in
            guard let self else { return }
            self.rescanInFlight.remove(pid)
            let followUpWids = self.rescanAgain.removeValue(forKey: pid)
            guard self.workers[pid] != nil else { return }
            let scannedAt = nowNS(), shownAt = self.spaceShownAt
            let launchingNow = self.launchedAt[pid].map { scannedAt &- $0 < 10_000_000_000 } == true || self.launchingPIDs.contains(pid)
            let hasOnScreen = onScreenMap.values.contains(pid)
            if launchingNow, hasOnScreen { self.launchingOnScreen.insert(pid) }
            let hidden = isHiddenApp
            let miterHidden = self.appHidden.contains(pid) || self.appHideLate.contains(pid) || self.appHideExpected[pid].map { scannedAt < $0 } == true
            let onScreen = Set(onScreenMap.keys)
            let arriving = { (w: WindowID) -> Bool in if let t = shownAt[w] { return scannedAt &- t < 800_000_000 }; return false }
            // Dialogs count only while on screen unless already managed and off-workspace/arriving/asleep.
            var skipped = skipped
            let found = found?.filter { w in
                if w.dialog, !onScreen.contains(w.wid) {
                    let keepDialog = self.windows[w.wid].map { self.screenUnreliable || self.away || !self.isShowing($0) || arriving(w.wid) } == true
                    if !keepDialog { skipped[w.wid] = "hidden dialog (off screen)"; return false }
                }
                return true
            }
            let mine = self.windows.filter { $0.value.pid == pid }
            // Should be showing but isn't on screen: closed or hidden, whatever AX says.
            let vanished = self.away || self.screenUnreliable || miterHidden ? [] : Set(mine.filter { !onScreen.contains($0.key) && self.isShowing($0.value) && !arriving($0.key) }.map(\.key))
            guard let found else {
                // App didn't answer: keep its windows (except ones off screen) and retry.
                self.axNeedsObserver.insert(pid)
                if !vanished.isEmpty { self.removeWindows(Array(vanished), why: "left the screen; app not answering") }
                // If a real window mapped (`1325`) while this short launch probe was in flight, retry once immediately.
                if let wids = followUpWids, wids.contains(where: { $0 != 0 && self.windows[$0] == nil }) {
                    self.rescan(pid)
                    return
                }
                // Before a launching app maps any window, poll gently (0.35 s) so `worker.queue` stays idle
                // for instant `1325` wakeup; once a window is on screen, immediately re-arm the 250 ms Mach IPC wait.
                let maxDelay: Double = launchingNow ? (hasOnScreen ? 0.015 : 0.35) : 16
                self.retry(pid, "\(worker.name) not responding; keeping its windows", maxDelay: maxDelay)
                return
            }
            let listed = Set(found.map(\.wid))
            let unlisted = (hidden && !miterHidden) ? [] : mine.keys.filter { !listed.contains($0) && skipped[$0] == nil && !stuck.contains($0) }
            // A window of this app on screen that its AX list doesn't have yet (an Electron app
            // still building its AX tree): lazily enable `AXManualAccessibility` and look again.
            // Ignore windows we just closed/removed (macOS fade-out keeps them in CGWindowList ~150 ms).
            let now = nowNS()
            self.recentlyRemovedAt = self.recentlyRemovedAt.filter { now &- $0.value < 1_500_000_000 }
            let unseen = onScreenMap.filter { wid, p in
                let knownSkip = self.loggedSkips[wid].map { $0.hasPrefix("AXHelpTag/") || $0.hasSuffix("/AXUnknown") } == true
                return p == pid && !listed.contains(wid) && skipped[wid] == nil && !knownSkip
                    && self.windows[wid] == nil && !self.isClosing(wid) && self.recentlyRemovedAt[wid] == nil
            }.map(\.key)
            if !unseen.isEmpty && found.isEmpty {
                worker.enableManualAccessibility()
            }
            self.unlistedSince = self.unlistedSince.filter { now - $0.value < 60_000_000_000 }
            for wid in unseen where self.unlistedSince[wid] == nil { self.unlistedSince[wid] = now }
            let waiting = unseen.filter { now - (self.unlistedSince[$0] ?? now) < 10_000_000_000 }
            // Native fullscreen by the green button (or the app): remember the tile so
            // the window comes back to it, as the fullscreen command does.
            // It usually leaves the AX list first (and is removed), so use the tile it just left.
            for (wid, why) in skipped where why.hasSuffix(" fullscreen") && self.fullscreenHome[wid] == nil {
                if let m = self.windows[wid], let set = self.spaces[m.display],
                   m.workspace >= 0, m.workspace < set.count {
                    self.fullscreenHome[wid] = (m.display, m.workspace, set.trees[m.workspace].spot(of: wid), pid)
                } else if let left = self.leftTiles[wid], nowNS() - left.at < 30_000_000_000 {
                    self.fullscreenHome[wid] = (left.home.display, left.home.workspace, left.home.spot, pid)
                } else { continue }
                self.log("  window \(wid) went fullscreen; its tile is kept for its return")
                self.stateChanged()
            }
            for (wid, why) in skipped where self.loggedSkips[wid] != why && why != "closed" {
                if self.loggedSkips.count > 512 { self.loggedSkips.removeAll(keepingCapacity: true) }
                self.loggedSkips[wid] = why
                self.log("  \(worker.name): not tiling window \(wid) (\(why))")
            }
            let existing = existingIDs ?? (unlisted.isEmpty && !(miterHidden && !skipped.isEmpty) ? [] : WindowManager.existingWindowIDs())
            if !self.screenAsleep && !self.locked, !unlisted.isEmpty, self.away {
                // Another Space is showing: the desktop's windows are just out of sight.
                self.sync(worker: worker, found: found, keep: Set(unlisted).intersection(existing).union(stuck), isFront: isFront, appFocused: appFocused)
                return
            }
            // Still on screen (or existing off-workspace/arriving) but missing from AX: an AX glitch,
            // not a close. Keep them and timed-out windows, unless they've left the screen.
            // Asleep or at the lock screen, AX and the WindowServer can report apps as hidden,
            // skipped, or empty: never drop any managed window (nor clear `appHidden`) until back.
            let glitched: Set<WindowID>
            let keptHidden: Set<WindowID>
            if self.screenAsleep || self.locked {
                let missing = mine.keys.filter { !listed.contains($0) || (hidden && !miterHidden) }
                if !missing.isEmpty, self.keptAsleep.insert(pid).inserted {
                    self.log("  \(worker.name): \(missing.count) window(s) not listed while \(self.locked ? "locked" : "asleep"): kept (session locked \(self.sessionLocked))")
                }
                glitched = Set(missing)
                keptHidden = Set(mine.keys)
            } else if miterHidden {
                glitched = []
                // Keep unlisted windows AND already-managed windows whose hidden-state AX subrole
                // transiently became non-standard/dialog (e.g. wxWidgets/Bambu Studio while hidden)
                // as long as the WindowServer still owns the window (also during 3 s wake/display settle).
                let skippedKept = mine.keys.filter { wid in
                    guard let why = skipped[wid], why != "closed", !why.hasSuffix(" fullscreen") else { return false }
                    return existing.contains(wid)
                }
                keptHidden = Set(unlisted).intersection(existing).union(skippedKept)
            } else if self.screenUnreliable {
                glitched = Set(unlisted).intersection(existing)
                keptHidden = []
            } else {
                glitched = Set(unlisted.filter { wid in
                    if let m = self.windows[wid], !self.isShowing(m) || arriving(wid) { return existing.contains(wid) }
                    return onScreen.contains(wid)
                })
                keptHidden = []
            }
            let keep = glitched.union(keptHidden).union(stuck.subtracting(vanished))
            self.sync(worker: worker, found: (hidden && !miterHidden) ? [] : found, keep: keep, isFront: isFront, appFocused: appFocused)
            if !self.screenUnreliable,
               self.appHidden.contains(pid), !self.windows.values.contains(where: { $0.pid == pid }) {
                self.appHidden.remove(pid)
                self.hiddenAppPIDs.set(self.appHidden)
                // Never strand a live process permanently invisible if Miter hid it and stopped tracking it.
                if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, app.isHidden {
                    WindowManager.appSwitch.unhide(pid)
                }
            }
            // At the lock screen, or with another Space showing, it lists nothing: that doesn't count.
            if !self.screenUnreliable, !self.away { self.scannedSinceStart.insert(pid) }
            // Reinstall AXObserver as soon as AX answers cleanly (even if an attached sheet/child
            // window is in `waiting` — e.g. Notes/Maps What's New sheets must not block observer recovery).
            if glitched.isEmpty && stuck.isEmpty, self.axNeedsObserver.remove(pid) != nil {
                self.log("  \(worker.name): AX is back; listening again")
                if AXTrust.isTrustedForAllApps() { self.onTilingChanged?(true) }
                if let obs = worker.observer {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                }
                self.installObserver(worker)
                if let f = self.focused, self.windows[f]?.pid == pid { self.refreshBorderOrder() }
            }
            if !glitched.isEmpty {
                self.axNeedsObserver.insert(pid)
                if !AXTrust.isTrustedForAllApps() { self.onTilingChanged?(false) }
                self.retry(pid, "\(worker.name): AX didn't list \(glitched.count) window(s) that are still on screen; keeping them"
                    + (AXTrust.isTrustedForAllApps() ? "" : " (Accessibility permission is off)"), maxDelay: launchingNow ? 0.04 : 16)
            } else if !stuck.isEmpty {
                self.axNeedsObserver.insert(pid)
                self.retry(pid, "\(worker.name): \(stuck.count) window(s) didn't answer in time; leaving them as they are", maxDelay: launchingNow ? 0.04 : 16)
            } else if !waiting.isEmpty {
                self.retry(pid, "\(worker.name): \(waiting.count) window(s) on screen aren't in its AX list yet",
                           maxDelay: (launchingNow && found.isEmpty) ? 0.03 : 1.0)
            } else if self.axRetry.removeValue(forKey: pid) != nil {
                self.retryWork.removeValue(forKey: pid)?.item.cancel()
                if self.windows.values.contains(where: { $0.pid == pid }) {
                    self.launchingPIDs.remove(pid)
                    self.launchingOnScreen.remove(pid)
                }
                self.syncFastEventPIDs()
            } else if self.windows.values.contains(where: { $0.pid == pid }), self.launchingPIDs.remove(pid) != nil {
                self.launchingOnScreen.remove(pid)
                self.syncFastEventPIDs()
            }
            if isFront, let appFocused,
               let fm = self.windows[appFocused], self.isShowing(fm), !self.isClosing(appFocused),
               !self.closeHandoffPending, nowNS() &- self.lastCloseAt >= 300_000_000 {
                self.borderUntrackedFocus = false
                self.focused = appFocused
                self.updateBorder()
            }
            if let wids = followUpWids,
               wids.contains(0) || wids.contains(where: { self.windows[$0] == nil && skipped[$0] == nil }) {
                self.rescan(pid)
            }
        }
    }

    var loggedSkips: [WindowID: String] = [:]
    /// Windows that left during this run. If they reappear they're new windows,
    /// not put back in their saved place.
    var leftThisRun = Set<WindowID>()
    /// Tests (`--test --grace-scale 0.25`) run the start-up waits shorter: the same logic, less waiting.
    static let graceScale: Double = {
        let a = CommandLine.arguments
        guard a.contains("--test"), let i = a.firstIndex(of: "--grace-scale"), i + 1 < a.count,
              let v = Double(a[i + 1]), v > 0, v <= 1 else { return 1 }
        return v
    }()
    static let startupGrace = UInt64(15e9 * graceScale)
    var starting: Bool { sinceTrusted.map { $0 < WindowManager.startupGrace } ?? true }
    /// Apps whose windows have been listed since start. One that's busy at start (Xcode
    /// opening a project) keeps its saved places until it answers, up to a minute.
    var scannedSinceStart = Set<pid_t>()
    static let restoreGrace = UInt64(60e9 * graceScale)
    func stillRestoring(_ pid: pid_t) -> Bool {
        starting || (!scannedSinceStart.contains(pid) && (sinceTrusted ?? 0) < WindowManager.restoreGrace)
    }

    func savedPlace(_ wid: WindowID, pid: pid_t) -> SavedState.Place? {
        guard stillRestoring(pid), !leftThisRun.contains(wid),
              var place = restored.place(of: wid, pid: pid) else { return nil }
        if let liveID = resolveRestoredDisplay(place.display) { place.display = liveID }
        return place
    }
    let startedAt = nowNS()

    func isShowing(_ m: Managed) -> Bool {
        m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
    }

    /// Schedules one rescan per app, backing off 0.25 → `maxDelay` s; logs once per episode.
    /// A shorter `maxDelay` (e.g. 30 ms once a launching window maps on screen) preempts a slower pending timer.
    func retry(_ pid: pid_t, _ reason: String, maxDelay: Double = 16) {
        if axRetry[pid] == nil { log("  \(reason), retrying") }
        let delay = min(maxDelay, axRetry[pid].map { $0 * 2 } ?? min(0.25, maxDelay))   // a briefly busy app is back soon
        let deadline = nowNS() &+ UInt64(delay * 1e9)
        if let existing = retryWork[pid] {
            if existing.deadline <= deadline { return }
            existing.item.cancel()
        }
        axRetry[pid] = delay
        syncFastEventPIDs()
        let item = DispatchWorkItem { [weak self] in
            self?.retryWork.removeValue(forKey: pid)
            self?.rescan(pid)
        }
        retryWork[pid] = (deadline, item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func noteLaunching(_ pid: pid_t) {
        guard pid != getpid() else { return }
        if launchingPIDs.insert(pid).inserted {
            syncFastEventPIDs()
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.launchingPIDs.remove(pid) != nil else { return }
                self.launchingOnScreen.remove(pid)
                self.syncFastEventPIDs()
            }
        }
    }

    func syncFastEventPIDs() {
        WindowEventMonitor.shared.setFastPIDs(launchingPIDs.union(axRetry.keys))
    }

    func deferBorderLanding(for wid: WindowID) {
        borderPendingLanding = wid
        borderPendingLandingGen &+= 1
        let gen = borderPendingLandingGen
        border?.show(around: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self, self.borderPendingLanding == wid, self.borderPendingLandingGen == gen else { return }
            self.borderPendingLanding = nil
            self.updateBorder()
        }
    }

    var retryWork: [pid_t: (deadline: UInt64, item: DispatchWorkItem)] = [:]
    var launchingPIDs = Set<pid_t>()
    var launchingOnScreen = Set<pid_t>()
    var axNeedsObserver = Set<pid_t>()
    var recentlyRemovedAt: [WindowID: UInt64] = [:]
    var launchedAt: [pid_t: UInt64] = [:]
    var rescanInFlight = Set<pid_t>()
    var rescanAgain: [pid_t: Set<WindowID>] = [:]
    /// Counted per-PID in-flight set: overlapping `inspectCreated` runs for one app must all finish
    /// before rescans treat `inspectInFlight` as clear.
    struct CountedPIDSet {
        private var counts: [pid_t: Int] = [:]
        mutating func insert(_ pid: pid_t) { counts[pid, default: 0] += 1 }
        mutating func remove(_ pid: pid_t) {
            if let n = counts[pid], n > 1 { counts[pid] = n - 1 } else { counts.removeValue(forKey: pid) }
        }
        func contains(_ pid: pid_t) -> Bool { counts[pid] != nil }
    }
    var inspectInFlight = CountedPIDSet()
    /// When an on-screen window was first missing from its app's AX list.
    var unlistedSince: [WindowID: UInt64] = [:]

    /// Current retry delay (s) per app.
    var axRetry: [pid_t: Double] = [:]

    /// The desktop Spaces miter manages. Another Space showing (a fullscreen app)
    /// means `away`: AX then leaves out the desktop's windows.
    var homeSpaces = Set<UInt64>()
    /// Each display's desktop Space (where windows hidden in a Space of ours come back to).
    var homeSpaceOf: [CGDirectDisplayID: UInt64] = [:]

    // MARK: Hiding in a Space of our own (SpaceHider)

    /// Workspaces that aren't showing put their windows in a Space of ours (`hide_in_space`, or
    /// --hide-in-space), not at a display corner; corner parking is the fallback for any window
    /// the operation doesn't take.
    /// Curated compositor visual preset CLI flag: enables per-workspace Spaces + slidefade
    /// transitions, pure-GPU translations, spring physics, scratchpad slide/fade, close pop-out,
    /// subtle inactive dimming, and subtle border glow without editing the user's config file.
    static let compositorEffects = CommandLine.arguments.contains("--compositor-effects")

    static func cliArg(_ flag: String) -> String? {
        guard let i = CommandLine.arguments.firstIndex(of: flag), i + 1 < CommandLine.arguments.count else { return nil }
        return CommandLine.arguments[i + 1]
    }

    /// Runtime Space-hide failure fallback (set only by `verifyHidden`): Space hiding stays off for the
    /// rest of this run AND never falls back to `NSRunningApplication.hide()`.
    var spaceHideFallback = false

    /// Holds borders and dim overlays hidden across a Space-hide reveal until incoming windows have
    /// actually arrived on `target` (`SpaceHider.showAndHide` `1325`/gSBCid callback or 80 ms failsafe).
    var pendingReveal: Set<WindowID> = []
    var pendingRevealGen: UInt64 = 0

    func armSpaceRevealHold(for wids: [WindowID]) {
        guard !wids.isEmpty, border != nil || effectiveDimInactive > 0.005 else { return }
        pendingReveal.formUnion(wids)
        pendingRevealGen &+= 1
        let gen = pendingRevealGen
        let added = Set(wids)
        border?.show(around: nil)
        followBorder(nil, around: nil)
        borderDrawnAt = nil
        updateInactiveBorders()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, !self.pendingReveal.isEmpty else { return }
            if self.pendingRevealGen == gen {
                self.pendingReveal.removeAll()
            } else {
                self.pendingReveal.subtract(added)
            }
            self.updateBorder()
            self.applyBorder()
        }
    }

    func clearSpaceRevealHold() {
        pendingReveal.removeAll()
    }

    private func spaceArrivedForHold(_ gen: UInt64, arrived: Set<CGWindowID>) {
        guard !pendingReveal.isEmpty else { return }
        // Only reveal physically confirmed arrivals; unarrived wids stay held until arrival or 80 ms failsafe.
        for w in arrived { pendingReveal.remove(WindowID(w)) }
        updateBorder()
        applyBorder()
    }

    /// Sub-phase timestamps for workspace-switch hot-path diagnostics (main only, reset per command).
    /// Cost is ~20 `nowNS()` reads (~0.5 µs) per switch; logged only when a key switch exceeds 1.5 ms.
    private var hotMarkNames: [String] = []
    private var hotMarkTimes: [UInt64] = []

    func resetHotMarks(at t0: UInt64) {
        hotMarkNames.removeAll(keepingCapacity: true)
        hotMarkTimes.removeAll(keepingCapacity: true)
        hotMarkNames.append("start")
        hotMarkTimes.append(t0)
    }

    @inline(__always)
    func hotMark(_ name: String) {
        guard hotMarkTimes.count < 32 else { return }
        hotMarkNames.append(name)
        hotMarkTimes.append(nowNS())
    }

    func hotBreakdownText(totalNS: UInt64) -> String {
        guard hotMarkTimes.count >= 2 else { return "" }
        var parts: [String] = []
        parts.reserveCapacity(hotMarkTimes.count)
        for i in 1..<hotMarkTimes.count {
            let ms = Double(hotMarkTimes[i] &- hotMarkTimes[i - 1]) / 1e6
            parts.append(String(format: "%@=%.2f", hotMarkNames[i], ms))
        }
        let sum = hotMarkTimes[hotMarkTimes.count - 1] &- hotMarkTimes[0]
        if totalNS > sum { parts.append(String(format: "unmarked=%.2f", Double(totalNS &- sum) / 1e6)) }
        return parts.joined(separator: " ")
    }

    private lazy var spaceHidesAtLaunch: Bool =
        (config.hideInSpace || CommandLine.arguments.contains("--hide-in-space")) && SpaceHider.shared.available
    private var workspaceSpacesWant: Bool?

    /// Restart-scoped (`hide_in_space` + bridge availability cached once): must never flip false→true
    /// mid-run (moving corner-parked windows into Spaces mid-session stalls main and mixes hide modes).
    var hidesInSpace: Bool { !spaceHideFallback && spaceHidesAtLaunch }
    var floatingOnTop: Bool { config.floatingOnTop && hidesInSpace && SpaceHider.shared.floatSpaceAvailable }
    var clipsSelfResizing: Bool { (config.clipSelfResizing || WindowManager.compositorEffects) && hidesInSpace && SpaceHider.shared.compositorAvailable }
    var usesWorkspaceSpaces: Bool {
        get {
            if workspaceSpacesWant == nil {
                workspaceSpacesWant = (config.workspaceSpaces
                    || config.workspaceTransition != .none
                    || WindowManager.cliArg("--workspace-transition").flatMap(Config.WorkspaceTransition.init) != nil
                    || CommandLine.arguments.contains("--workspace-spaces")
                    || WindowManager.compositorEffects)
            }
            return !spaceHideFallback && workspaceSpacesWant == true && hidesInSpace && SpaceHider.shared.compositorAvailable
        }
        set { workspaceSpacesWant = newValue }
    }
    var workspaceTransition: Config.WorkspaceTransition {
        guard usesWorkspaceSpaces, SpaceHider.shared.transformAvailable else { return .none }
        if let raw = WindowManager.cliArg("--workspace-transition"), let t = Config.WorkspaceTransition(rawValue: raw) { return t }
        if config.workspaceTransition != .none { return config.workspaceTransition }
        return WindowManager.compositorEffects ? .slidefade : .none
    }
    var usesGPUTranslations: Bool {
        (config.gpuTranslations || CommandLine.arguments.contains("--gpu-translations") || WindowManager.compositorEffects)
            && hidesInSpace && SpaceHider.shared.transformAvailable
    }
    var usesScratchpadAnimation: Bool {
        (config.scratchpadAnimation || CommandLine.arguments.contains("--scratchpad-animation") || WindowManager.compositorEffects)
            && hidesInSpace && SpaceHider.shared.transformAvailable
    }
    var usesCloseAnimation: Bool {
        (config.closeAnimation || CommandLine.arguments.contains("--close-animation") || WindowManager.compositorEffects)
            && hidesInSpace && SpaceHider.shared.transformAvailable
    }
    var effectiveSpring: Spring? {
        if let s = config.animationSpring { return s }
        if CommandLine.arguments.contains("--spring") || WindowManager.compositorEffects { return .snappy }
        return nil
    }
    var effectiveDimInactive: Double {
        if let raw = WindowManager.cliArg("--dim-inactive"), let v = Double(raw) { return min(0.6, max(0, v)) }
        if config.dimInactive > 0 { return config.dimInactive }
        return WindowManager.compositorEffects ? 0.12 : 0.0
    }
    var effectiveBorderGlowRadius: Double {
        if let raw = WindowManager.cliArg("--border-glow"), let v = Double(raw) { return min(20, max(0, v)) }
        if config.borderGlowRadius > 0 { return config.borderGlowRadius }
        return WindowManager.compositorEffects ? 6.0 : 0.0
    }
    /// Thread-safe mirror of `appHidden` PIDs so the hang watchdog can unhide apps off-main.
    final class LockedPIDSet: @unchecked Sendable {
        private var lock = os_unfair_lock()
        private var pids: [pid_t] = []
        var isEmpty: Bool {
            os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
            return pids.isEmpty
        }
        func set(_ s: Set<pid_t>) {
            os_unfair_lock_lock(&lock); pids = Array(s); os_unfair_lock_unlock(&lock)
        }
        func snapshot() -> [pid_t] {
            os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
            return pids
        }
    }

    /// Coalescing off-main mailbox for app visibility & activation (`unhide → activate → hide`).
    /// Main thread never calls `.sync`; rapid `Alt+Tab` workspace cycling executes atomically in
    /// strict causal order, waiting off-main (<= 20 ms, woken immediately by `1325` or `SLSWindowIsOrderedIn`)
    /// until incoming windows map onto screen before hiding outgoing apps (zero wallpaper flash),
    /// while preserving un-overwritten hides on mid-wait abort so rapid mashing never strands apps.
    final class AppSwitchMailbox: @unchecked Sendable {
        private let cond = NSCondition()
        private let queue = Workgroup.shared.makeWorkloop(label: "miter.app-switch")
        private var batchDepth = 0
        private var desired: [pid_t: Bool] = [:]        // true = unhide, false = hide
        private var front: (pid: pid_t, wid: CGWindowID)? = nil
        private var waitWids: [pid_t: [CGWindowID]] = [:]
        private var pendingFocus: (epoch: UInt64, worker: AppWorker, wid: WindowID, raise: Bool, afterFrames: Bool)? = nil
        private var after: [@Sendable () -> Void] = []
        private var scheduled = false
        private var switchEpoch: UInt64 = 0
        private var focusEpoch: UInt64 = 0
        private var activeWaitSet: Set<CGWindowID> = []

        func nextFocusEpoch() -> UInt64 {
            cond.lock(); defer { cond.unlock() }
            focusEpoch &+= 1
            return focusEpoch
        }

        func isCurrentFocusEpoch(_ epoch: UInt64) -> Bool {
            cond.lock(); defer { cond.unlock() }
            return focusEpoch == epoch
        }

        /// Begins an atomic workspace-switch batch so `unhide`, `activate`, `wait`, `focus`, and
        /// `hide` always enter the mailbox together instead of draining piecemeal.
        func beginBatch() {
            cond.lock()
            batchDepth += 1
            switchEpoch &+= 1
            cond.broadcast()
            cond.unlock()
        }

        func commitBatch() {
            cond.lock()
            batchDepth = max(0, batchDepth - 1)
            let kick = batchDepth == 0 && !scheduled && (!desired.isEmpty || front != nil || pendingFocus != nil || !after.isEmpty)
            if kick { scheduled = true }
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        private func kickIfNeededLocked() -> Bool {
            guard batchDepth == 0, !scheduled else { return false }
            scheduled = true
            return true
        }

        func unhide(_ pid: pid_t, waitWids wids: [CGWindowID] = [], then: (@Sendable () -> Void)? = nil) {
            cond.lock()
            desired[pid] = true
            if !wids.isEmpty { waitWids[pid] = wids } else { waitWids.removeValue(forKey: pid) }
            if let then { after.append(then) }
            switchEpoch &+= 1
            let kick = kickIfNeededLocked()
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        func hide(_ pid: pid_t) {
            cond.lock()
            desired[pid] = false
            waitWids.removeValue(forKey: pid)
            if front?.pid == pid { front = nil }
            let kick = kickIfNeededLocked()
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        func activate(pid: pid_t, wid: CGWindowID = 0) {
            cond.lock()
            front = (pid, wid)
            let kick = kickIfNeededLocked()
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        func scheduleFocus(epoch: UInt64, worker: AppWorker, wid: WindowID, raise: Bool, afterFrames: Bool) {
            cond.lock()
            pendingFocus = (epoch, worker, wid, raise, afterFrames)
            let kick = kickIfNeededLocked()
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        func afterSwitch(_ work: @escaping @Sendable () -> Void) {
            cond.lock()
            after.append(work)
            let kick = kickIfNeededLocked()
            cond.broadcast()
            cond.unlock()
            if kick { queue.async { self.drain() } }
        }

        /// Called directly on `cid3` when WindowServer maps `wid` (`1325`): wakes readiness wait immediately.
        func signalWindowMapped(_ wid: CGWindowID) {
            cond.lock()
            if activeWaitSet.contains(wid) { cond.broadcast() }
            cond.unlock()
        }

        func flushSync() { Workgroup.syncWorkloop(queue) {} }

        private func drain() {
            while true {
                cond.lock()
                if batchDepth > 0 {
                    scheduled = false
                    cond.unlock()
                    return
                }
                let ops = desired; desired.removeAll()
                let act = front; front = nil
                let poppedWaitWids = waitWids; waitWids.removeAll()
                let foc = pendingFocus; pendingFocus = nil
                let callbacks = after; after.removeAll()
                let epoch = switchEpoch
                if ops.isEmpty && act == nil && foc == nil && callbacks.isEmpty {
                    scheduled = false
                    cond.unlock()
                    return
                }
                cond.unlock()

                let toUnhide = ops.filter { $0.value }.map(\.key)
                let toHide = ops.filter { !$0.value }.map(\.key)
                for pid in toUnhide {
                    if !SkyLight.showProcess(pid: pid) {
                        _ = NSRunningApplication(processIdentifier: pid)?.unhide()
                    }
                }
                if let act {
                    // Use `dontUnhide` (0x800) only if this PID wasn't requested to unhide and is currently hidden,
                    // preventing stale activations from accidentally flashing an outgoing hidden app.
                    let keepHidden = ops[act.pid] == false
                    if !SkyLight.activateProcess(pid: act.pid, wid: act.wid, dontUnhide: keepHidden) {
                        let p = act.pid
                        DispatchQueue.main.async { _ = NSRunningApplication(processIdentifier: p)?.activate() }
                    }
                }
                // Direct off-main focus handoff (no `@MainActor` round trip), guarded by `focusEpoch`.
                if let foc {
                    cond.lock()
                    let stillCurrent = (foc.epoch == focusEpoch)
                    cond.unlock()
                    if stillCurrent {
                        let alreadyActivated = act?.pid == foc.worker.pid
                        foc.worker.focus(foc.wid, raise: foc.raise, afterFrames: foc.afterFrames,
                                         skipSetFront: alreadyActivated, epoch: foc.epoch)
                    }
                }
                // Show-before-hide / border-reveal readiness wait: wait up to 20 ms for unhidden
                // incoming windows to order into WindowServer before hiding outgoing apps or running
                // `afterSwitch` callbacks (eliminates wallpaper flash AND empty-wallpaper border flash).
                let toWait = toUnhide.flatMap { poppedWaitWids[$0] ?? [] }
                var abortedForNewerSwitch = false
                if !toWait.isEmpty && (!toHide.isEmpty || !callbacks.isEmpty) {
                    let allReady: () -> Bool = { toWait.allSatisfy { SkyLight.isOrderedIn($0) != false } }
                    if !allReady() {
                        let deadline = Date(timeIntervalSinceNow: 0.020)
                        cond.lock()
                        activeWaitSet = Set(toWait)
                        while Date() < deadline {
                            if switchEpoch != epoch { abortedForNewerSwitch = true; break }
                            cond.unlock()
                            if allReady() { cond.lock(); break }
                            cond.lock()
                            if switchEpoch != epoch { abortedForNewerSwitch = true; break }
                            _ = cond.wait(until: min(deadline, Date(timeIntervalSinceNow: 0.002)))
                        }
                        activeWaitSet.removeAll()
                        if abortedForNewerSwitch {
                            // Preserve any outgoing hide not superseded by the newer switch so rapid
                            // workspace mashing never strands an outgoing app on screen!
                            for pid in toHide where desired[pid] == nil {
                                desired[pid] = false
                            }
                        }
                        cond.unlock()
                    }
                }
                if !abortedForNewerSwitch {
                    for pid in toHide {
                        cond.lock()
                        let cancelled = desired[pid] == true
                        cond.unlock()
                        if !cancelled { _ = NSRunningApplication(processIdentifier: pid)?.hide() }
                    }
                }
                for cb in callbacks { cb() }
            }
        }
    }

    nonisolated static let appSwitch = AppSwitchMailbox()

    var usesAppHiding: Bool { !spaceHideFallback && !hidesInSpace && config.hideApps }
    /// True when Miter may app-hide either because `hide_apps = true` or because at least one
    /// running app refused to corner-park cleanly and fell back to app hiding.
    var mayHideApps: Bool { !spaceHideFallback && !hidesInSpace && (config.hideApps || !unparkablePIDs.isEmpty) }
    /// Apps currently hidden via `NSRunningApplication.hide()` because all their windows are off-workspace.
    var appHidden = Set<pid_t>()
    let hiddenAppPIDs = LockedPIDSet()
    /// Apps that clamped past `ParkingCovers.stripWidth` on two verified corner-park attempts while
    /// responsive (e.g. Bambu Studio leaving 40 px): automatically fall back to app hiding.
    var unparkablePIDs = Set<pid_t>()
    /// Pre-park on-screen origin per window, used by `checkParkedExposure` to prove a window actually
    /// moved and clamped rather than sitting motionless at its tile while busy/frozen.
    var preParkOrigin: [WindowID: CGPoint] = [:]
    /// Monotonic generation bumped on workspace switches, wakes, and display changes so stale
    /// `checkParkedExposure` timers never mark an app unparkable across a switch or wake.
    var parkCheckGen: UInt64 = 0
    /// Monotonic generation for coalescing post-wake / post-display-change settle routines.
    var displaySettleGen: UInt64 = 0
    /// Suppresses treating Miter's own `hide()`/`unhide()` notifications as external user actions.
    var appHideExpected: [pid_t: UInt64] = [:]
    /// Apps we asked to hide that didn't respond within 300 ms (frozen): if they hide late on thaw,
    /// either adopt them into `appHidden` or immediately unhide if their workspace is now showing.
    var appHideLate = Set<pid_t>()

    func canAppHide(_ pid: pid_t) -> Bool {
        let isUnparkableFallback = unparkablePIDs.contains(pid)
        guard !spaceHideFallback, !hidesInSpace, (config.hideApps || isUnparkableFallback) else { return false }
        guard let worker = workers[pid], worker.bundleID != "com.apple.finder", worker.isRegular else { return false }
        let mine = windows.filter { $0.value.pid == pid }
        guard !mine.isEmpty, mine.values.allSatisfy({ !isShowing($0) }) else { return false }
        // Only app-hide when ALL of this app's windows live on the SAME `(display, workspace)`:
        // AppKit's `unhide()` runs `constrainFrameRect:` on overhanging (corner-parked) siblings,
        // ripping them back full-screen onto other displays/workspaces whenever the app unhides!
        // Keeping split-workspace apps corner-parked eliminates cross-display unhide flashes completely.
        if let first = mine.values.first,
           mine.values.contains(where: { $0.display != first.display || $0.workspace != first.workspace }) {
            return false
        }
        guard !fullscreenHome.values.contains(where: { $0.pid == pid }) else { return false }
        if let bid = workers[pid]?.bundleID, let s = slots[bid], !s.isEmpty { return false }
        guard !mine.keys.contains(where: { dragging.contains($0) }) else { return false }
        // Keep multi-window `new_window` launcher apps (e.g. default browser, terminal) corner-parked
        // even on single-display setups when `hide_apps = true`: `NSRunningApplication.hide()` is
        // process-wide, so opening a new window on another workspace would otherwise unhide and
        // flash the old window full-screen before `File › New Window` runs.
        if !isUnparkableFallback {
            if hasUnresolvedNewWindowSpec { return false }
            if let bid = worker.bundleID, let menu = newWindowMenus[bid],
               !worker.hasKnownMissingMenuItem(menu: menu.menu, item: menu.item) {
                return false
            }
        }
        // Never app-hide while any window of this app is already corner-parked (e.g. after closing
        // a sibling on another display): hiding an overhanging corner window traps it at the corner
        // so AppKit's `constrainFrameRect:` snaps it back onto screen on the next `unhide()`.
        // Once the user visits that workspace and it unparks to its tile, app-hiding resumes cleanly.
        let allDisplays = displays
        for (wid, m) in mine {
            if let d = allDisplays.first(where: { $0.id == m.display }) {
                if let b = BorderFollower.shared.bounds(wid),
                   WindowManager.isCornerParked(b, on: d, all: allDisplays) {
                    return false
                }
                if let rest = restedAs[wid]?.actual,
                   rest.maxY > d.frame.maxY + 1 || rest.maxX > d.frame.maxX + 1 {
                    return false
                }
            }
        }
        return true
    }

    @discardableResult
    func hideAppIfEligible(_ pid: pid_t) -> Bool {
        if appHidden.contains(pid) { return true }
        guard canAppHide(pid) else { return false }
        let gen = (hideGen[pid] ?? 0) &+ 1
        hideGen[pid] = gen
        let until = nowNS() + 500_000_000
        appHideExpected[pid] = until
        WindowEventMonitor.shared.markExpectedHideUnhide(pid, until: until)
        WindowManager.appSwitch.hide(pid)
        appHidden.insert(pid)
        hiddenAppPIDs.set(appHidden)
        syncFastMoveTracks()
        for (wid, m) in windows where m.pid == pid {
            anims[wid] = nil
            lastFrames[wid] = nil
            actualFrames[wid] = nil
            overlapCache[m.display] = nil
        }
        stopTickerIfIdle()
        stateChanged()
        // Verify off-main (generation-guarded so rapid workspace switching can never let a stale
        // timer from an earlier switch corner-park a fresh hide): retry once at +150 ms and fall
        // back to corner parking at +380 ms if truly stuck.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.hideGen[pid] == gen, self.appHidden.contains(pid) else { return }
            WindowManager.listQueue.async { [weak self] in
                let onScreen = WindowManager.onScreenWindows(fresh: true)
                DispatchQueue.main.async {
                    guard let self, self.hideGen[pid] == gen, self.appHidden.contains(pid) else { return }
                    let stuck = self.windows.contains { $0.value.pid == pid && !self.isShowing($0.value) && onScreen[$0.key] != nil }
                    if stuck {
                        WindowManager.appSwitch.beginBatch()
                        if self.focused == nil { self.focusDesktop() }
                        WindowManager.appSwitch.hide(pid)
                        WindowManager.appSwitch.commitBatch()
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
            guard let self, self.hideGen[pid] == gen, self.appHidden.contains(pid) else { return }
            WindowManager.listQueue.async { [weak self] in
                let onScreen = WindowManager.onScreenWindows(fresh: true)
                DispatchQueue.main.async {
                    guard let self, self.hideGen[pid] == gen, self.appHidden.contains(pid) else { return }
                    let stuck = self.windows.filter { $0.value.pid == pid && !self.isShowing($0.value) && onScreen[$0.key] != nil }
                    guard !stuck.isEmpty else { return }
                    self.log("  app-hide didn't take for \(self.workers[pid]?.name ?? "\(pid)"): parking at a corner instead")
                    self.appHidden.remove(pid)
                    self.hiddenAppPIDs.set(self.appHidden)
                    self.appHideLate.insert(pid)
                    for (ow, om) in self.windows where om.pid == pid && !self.isShowing(om) { self.park(ow) }
                    self.updateCovers()
                }
            }
        }
        return true
    }

    /// Unhides a Miter-hidden app. Split-workspace apps are already pre-parked before hiding
    /// (while visible, avoiding macOS 27.3's hidden-app `AXPosition` clamp), so unhiding is
    /// instant with zero flash on other displays; `reparkStragglers` handles any externally hidden
    /// app whose siblings weren't pre-parked.
    @discardableResult
    func unhideApp(_ pid: pid_t, parkHidden: Bool = true, onReady: (@MainActor () -> Void)? = nil) -> Bool {
        hideGen[pid] = (hideGen[pid] ?? 0) &+ 1
        let wasHidden = appHidden.remove(pid) != nil
        let wasLate = appHideLate.contains(pid)
        guard wasHidden || wasLate else {
            onReady?()
            return false
        }
        if wasLate, wasHidden || NSRunningApplication(processIdentifier: pid)?.isHidden == true {
            appHideLate.remove(pid)
        }
        if wasHidden { hiddenAppPIDs.set(appHidden) }
        let now = nowNS()
        let until = now + 500_000_000
        appHideExpected[pid] = until
        WindowEventMonitor.shared.markExpectedHideUnhide(pid, until: until)
        var rawShowingWids: [CGWindowID] = []
        for (wid, m) in windows where m.pid == pid && isShowing(m) {
            spaceShownAt[wid] = now
            rawShowingWids.append(CGWindowID(wid))
        }
        let showingWids = rawShowingWids
        let hiddenWids = parkHidden ? windows.filter { $0.value.pid == pid && !isShowing($0.value) }.map(\.key) : []
        let currentDisplays = displays
        let needPostPark: [WindowID] = hiddenWids.filter { wid in
            guard let m = windows[wid], let d = currentDisplays.first(where: { $0.id == m.display }),
                  let b = BorderFollower.shared.bounds(wid) else { return true }
            if m.floating && parkedFrames[wid] == nil { return true }
            if WindowManager.isCornerParked(b, on: d, all: currentDisplays) {
                shown[wid] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                return false
            }
            return true
        }
        let reparkStragglers: @MainActor () -> Void = { [weak self] in
            guard let self, !self.appHidden.contains(pid) else { return }
            let allDisplays = self.displays
            let checks: [(WindowID, Display)] = hiddenWids.compactMap { wid in
                guard let m = self.windows[wid], !self.isShowing(m),
                      let d = allDisplays.first(where: { $0.id == m.display }) else { return nil }
                return (wid, d)
            }
            guard !checks.isEmpty else { return }
            WindowManager.listQueue.async { [weak self] in
                var exposed: [WindowID] = []
                for (wid, d) in checks {
                    guard let b = SkyLight.bounds(wid) else { continue }
                    if !WindowManager.isCornerParked(b, on: d, all: allDisplays) { exposed.append(wid) }
                }
                DispatchQueue.main.async {
                    guard let self, !self.appHidden.contains(pid) else { return }
                    var reparked = false
                    for wid in exposed {
                        guard let m = self.windows[wid], !self.isShowing(m) else { continue }
                        self.park(wid)
                        reparked = true
                    }
                    if reparked || !checks.isEmpty { self.updateCovers() }
                }
            }
        }
        if !hiddenWids.isEmpty { self.applyCovers(hideRemoved: false) }
        // When unhiding solely to open a new window (`showingWids` empty), wait for `hiddenWids`
        // to order in (`1325`) so we immediately park them at 0 ms (`urgentFront`) before `onReady`
        // triggers `File › New Window`, preventing hidden siblings from sitting on screen.
        let waitWids: [CGWindowID] = showingWids.isEmpty ? hiddenWids.map { CGWindowID($0) } : showingWids
        WindowManager.appSwitch.unhide(pid, waitWids: waitWids) { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                guard !hiddenWids.isEmpty else {
                    onReady?()
                    return
                }
                if !needPostPark.isEmpty && showingWids.isEmpty {
                    let group = DispatchGroup()
                    for wid in needPostPark {
                        group.enter()
                        self.park(wid, urgentFirst: true) { group.leave() }
                    }
                    group.notify(queue: .main) { onReady?() }
                    self.updateCovers()
                    for delay in [0.04, 0.15] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { reparkStragglers() }
                    }
                } else {
                    onReady?()
                    if !needPostPark.isEmpty {
                        for delay in [0.015, 0.08, 0.25] {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { reparkStragglers() }
                        }
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { reparkStragglers() }
                    }
                }
            }
        }
        if !needPostPark.isEmpty { checkParkedExposure(needPostPark) }
        // Re-order the focused border once WindowServer has ordered the unhidden windows back in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            guard let self, let f = self.focused, self.windows[f]?.pid == pid else { return }
            self.refreshBorderOrder()
        }
        stateChanged()
        return !needPostPark.isEmpty
    }
    var hideGen: [pid_t: UInt64] = [:]
    var unhideGen: [pid_t: UInt64] = [:]

    func appHid(_ pid: pid_t) {
        if appHideLate.remove(pid) != nil {
            if canAppHide(pid) {
                appHidden.insert(pid)
                hiddenAppPIDs.set(appHidden)
                updateCovers()
                stateChanged()
            } else {
                appHideExpected[pid] = nowNS() + 500_000_000
                WindowManager.appSwitch.unhide(pid)
            }
            return
        }
        if appHidden.contains(pid) || appHideExpected[pid].map({ nowNS() < $0 }) == true { return }
        scheduleRescan(pid)
    }

    func appUnhid(_ pid: pid_t) {
        if appHideExpected[pid].map({ nowNS() < $0 }) == true {
            // Miter's own workspace-switch unhide: skip redundant `scheduleRescan` storm!
            // Only clear `borderPendingUnhide` if the window is actually ordered onto screen
            // (prevents a delayed notification from an earlier switch breaking a newer `preBarrier`).
            if let f = focused, windows[f]?.pid == pid {
                if borderPendingUnhide == f, SkyLight.isOrderedIn(CGWindowID(f)) == true {
                    borderPendingUnhide = nil; updateBorder(); applyBorder()
                }
                refreshBorderOrder()
            }
            return
        }
        guard appHidden.contains(pid) else {
            if let f = focused, windows[f]?.pid == pid {
                if borderPendingUnhide == f, SkyLight.isOrderedIn(CGWindowID(f)) == true {
                    borderPendingUnhide = nil; updateBorder(); applyBorder()
                }
                refreshBorderOrder()
            }
            scheduleRescan(pid)
            return
        }
        let finishUnhide: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.appHidden.remove(pid) != nil else { return }
            self.hiddenAppPIDs.set(self.appHidden)
            let now = nowNS()
            if now &- self.lastCloseAt < 1_000_000_000 {
                // macOS auto-unhid a hidden-workspace app right after closing a window: stay put and re-hide it.
                if let d = self.focusedDisplay ?? self.displays.first?.id, let set = self.spaces[d] {
                    if let stay = self.nextFocusAfterClose(on: d, workspace: set.active) {
                        self.focus(stay)
                    } else {
                        self.focused = nil; self.updateBorder(); self.focusDesktop()
                    }
                }
                _ = self.hideAppIfEligible(pid)
                return
            }
            if SkyLight.isFrontProcess(pid), !self.shouldSuppressFollow(for: pid, now: now),
               let (wid, m) = self.windows.first(where: { $0.value.pid == pid && $0.value.workspace != WindowManager.scratchpad && !self.isShowing($0.value) }) {
                self.log("app \(self.workers[pid]?.name ?? "\(pid)") unhid in front: following to workspace \(m.workspace + 1)")
                _ = self.switchWorkspace(m.display, to: m.workspace, focus: wid)
                return
            }
            for (wid, m) in self.windows where m.pid == pid && !self.isShowing(m) { self.park(wid) }
            self.updateCovers()
            self.scheduleRescan(pid)
        }
        if nowNS() &- lastCloseAt < 1_000_000_000
            || (SkyLight.isFrontProcess(pid) && !shouldSuppressFollow(for: pid)) {
            finishUnhide()
        } else {
            // Dock click / Cmd+Tab often posts didUnhide a few ms before didActivate: give activation
            // a brief window to follow to the app's workspace before falling back to corner parking.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: finishUnhide)
        }
    }

    /// Tiled windows latched into a per-window compositor-clipped Space (`SLSTransactionSetSpaceShape`)
    /// after leaving their tile by themselves (e.g. Zoom opening/closing chat).
    var clippedTiles = Set<WindowID>()
    var spaceHidden = Set<WindowID>() { didSet { hiddenCount.set(spaceHidden.count) } }
    /// `spaceHidden.count`, readable off main (the watchdog).
    let hiddenCount = AtomicCount()
    /// When a window was put back on screen: scans don't take it for closed while it arrives.
    var spaceShownAt: [WindowID: UInt64] = [:]
    var pendingHide = Set<WindowID>()
    var pendingShow: [UInt64: Set<WindowID>] = [:]
    var spaceFlushQueued = false

    /// The Space a display's windows come back to: its home desktop.
    func homeSpace(_ d: CGDirectDisplayID) -> UInt64 {
        if let h = homeSpaceOf[d] { return h }       // not another macOS desktop the user switched to
        if let s = SkyLight.currentSpaces([d]).first, SkyLight.isDesktop(s) { return s }
        return SkyLight.currentSpaces([d]).first ?? 0
    }

    func forgetSpaceState(_ wid: WindowID, display: CGDirectDisplayID? = nil) {
        let wasTransforming = SpaceHider.shared.isTransforming(CGWindowID(wid))
        lastPutBack[wid] = nil; lastSelfSize[wid] = nil; quickReturns[wid] = nil; putBackPaused[wid] = nil; selfChangeGen[wid] = nil
        preParkOrigin[wid] = nil
        landingSince[wid] = nil; pendingSelfCheck.remove(wid); mouseDeferredSelfCheck.remove(wid)
        clippedTiles.remove(wid)
        closePopouts[wid] = nil
        if let dim = dimOverlays.removeValue(forKey: wid) { WindowManager.dimQueue.async { dim.close() } }
        BorderFollower.shared.forgetWindow(wid)
        let home = (display ?? windows[wid]?.display).map { homeSpace($0) } ?? 0
        if fullscreenHome[wid] != nil {
            // Native fullscreen: remove ONLY from our private Space without mask-7 desktop move
            // (mask 7 would strip macOS fullscreen Space type=4 and yank the window back to Space 1).
            SpaceHider.shared.removeFromPrivateSpaceOnly(CGWindowID(wid), borderReturn: home, borderSurface: border?.surface)
        } else {
            SpaceHider.shared.forget(CGWindowID(wid), returningTo: home, borderSurface: border?.surface)
        }
        if anims[wid]?.isCompositor == true || wasTransforming {
            anims[wid] = nil
            if !SpaceHider.shared.hasAnyAnimBorder && !anims.values.contains(where: \.borderInSpace) {
                BorderFollower.shared.setPaused(false)
            }
        }
    }

    /// Space ID Miter's border must occupy to order directly above `wid` (level-1 floating Space
    /// for pinned floating windows; desktop home Space for level-0 tiles & workspace Spaces).
    func borderSpace(for wid: WindowID) -> UInt64 {
        guard let m = windows[wid] else { return displays.first.map { homeSpace($0.id) } ?? 0 }
        return SpaceHider.shared.borderSpace(for: CGWindowID(wid), home: homeSpace(m.display))
    }

    /// Keeps showing floating windows in the level-1 always-on-top Space (strictly below the menu bar),
    /// and updates compositor clip shapes for self-resizing tiles (`SLSTransactionSetSpaceShape`).
    func syncCompositorSpaces() {
        let prevFocusedSpace = focused.map { borderSpace(for: $0) } ?? 0
        if !usesScratchpadAnimation, !SpaceHider.shared.scratchWindowIDs.isEmpty {
            for wid in SpaceHider.shared.scratchWindowIDs {
                let h = windows[wid].map { homeSpace($0.display) } ?? (displays.first.map { homeSpace($0.id) } ?? 0)
                SpaceHider.shared.removeFromScratchSpace(wid, to: h)
            }
        }
        if floatingOnTop {
            var wantPinned = Set<CGWindowID>()
            for (wid, m) in windows where m.floating && isShowing(m) && !spaceHidden.contains(wid)
                && !(usesScratchpadAnimation && m.workspace == WindowManager.scratchpad)
                && !SpaceHider.shared.isTransforming(CGWindowID(wid)) {
                wantPinned.insert(CGWindowID(wid))
                SpaceHider.shared.pinFloating(CGWindowID(wid), borderSurface: border?.surface)
            }
            for wid in SpaceHider.shared.pinnedFloatingIDs where !wantPinned.contains(wid) {
                if let m = windows[wid], !spaceHidden.contains(wid) {
                    SpaceHider.shared.unpinFloating(wid, to: homeSpace(m.display))
                } else if windows[wid] == nil {
                    SpaceHider.shared.forget(wid)
                }
            }
        } else if !SpaceHider.shared.pinnedFloatingIDs.isEmpty {
            for wid in SpaceHider.shared.pinnedFloatingIDs {
                let h = windows[wid].map { homeSpace($0.display) } ?? (displays.first.map { homeSpace($0.id) } ?? 0)
                SpaceHider.shared.unpinFloating(wid, to: h)
            }
        }

        if clipsSelfResizing {
            for wid in Array(clippedTiles) {
                guard let m = windows[wid] else {
                    clippedTiles.remove(wid); SpaceHider.shared.forget(CGWindowID(wid)); continue
                }
                if m.floating || !isShowing(m) || spaceHidden.contains(wid) {
                    if !spaceHidden.contains(wid) { SpaceHider.shared.unclip(CGWindowID(wid), to: homeSpace(m.display)) }
                    if m.floating { clippedTiles.remove(wid) }
                    continue
                }
                if let until = putBackPaused[wid], nowNS() < until {
                    SpaceHider.shared.unclip(CGWindowID(wid), to: homeSpace(m.display))
                    continue
                }
                if anims[wid] == nil, !SpaceHider.shared.isTransforming(CGWindowID(wid)), !dragging.contains(wid), let rest = restingFrame(wid)?.cg {
                    let pad: CGFloat = (config.border && (wid == focused || config.inactiveBorder)) ? CGFloat(config.borderWidth) : 0
                    SpaceHider.shared.clip(CGWindowID(wid), to: rest.insetBy(dx: -pad, dy: -pad), borderSurface: border?.surface)
                }
            }
        } else if !clippedTiles.isEmpty {
            for wid in Array(clippedTiles) {
                let h = windows[wid].map { homeSpace($0.display) } ?? (displays.first.map { homeSpace($0.id) } ?? 0)
                SpaceHider.shared.unclip(CGWindowID(wid), to: h)
            }
            clippedTiles.removeAll()
        }

        if usesWorkspaceSpaces {
            for d in displays {
                guard let set = spaces[d.id] else { continue }
                var byWs: [Int: [CGWindowID]] = [:]
                for (wid, m) in windows where m.display == d.id && m.workspace != WindowManager.scratchpad
                    && !(floatingOnTop && m.floating) && !clippedTiles.contains(wid)
                    && !SpaceHider.shared.isTransforming(CGWindowID(wid)) {
                    byWs[m.workspace, default: []].append(CGWindowID(wid))
                }
                for (ws, wids) in byWs {
                    let moved = SpaceHider.shared.assignToWorkspace(wids, display: d.id, workspace: ws, shown: ws == set.active, borderSurface: border?.surface)
                    if ws == set.active, let f = focused, moved.contains(CGWindowID(f)) {
                        // Re-order the border right after the ~3.6 ms bridged XPC lands.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                            guard let self, self.focused == f else { return }
                            self.border?.order(above: f, level: self.level(of: f), space: self.borderSpace(for: f))
                        }
                    }
                }
                if wsTransitions[d.id] == nil {
                    SpaceHider.shared.syncActiveWorkspace(display: d.id, active: set.active)
                }
            }
        }

        if let f = focused, BorderFollower.shared.isFollowing(f) {
            let newSp = borderSpace(for: f)
            if newSp != 0, newSp != prevFocusedSpace {
                BorderFollower.shared.updateSpace(newSp)
            }
        }
    }

    func hideInSpace(_ wid: WindowID) {
        spaceHidden.insert(wid)
        pendingHide.insert(wid)
        for k in pendingShow.keys { pendingShow[k]?.remove(wid) }
        queueSpaceFlush()
    }

    /// Back on screen, if it was hidden in our Space; true if it was.
    @discardableResult
    func revealFromSpace(_ wid: WindowID) -> Bool {
        guard let m = windows[wid], spaceHidden.remove(wid) != nil else { return false }
        pendingHide.remove(wid)
        pendingShow[homeSpace(m.display), default: []].insert(wid)
        spaceShownAt[wid] = nowNS()
        queueSpaceFlush()
        return true
    }

    /// When a tile that left its place by itself was put back, its off-tile size, consecutive
    /// unprompted returns, and until when put-backs are paused.
    var lastPutBack: [WindowID: UInt64] = [:]
    var lastSelfSize: [WindowID: (width: Double, height: Double)] = [:]
    var quickReturns: [WindowID: Int] = [:]
    var putBackPaused: [WindowID: UInt64] = [:]
    var putBackBurst: [pid_t: (n: Int, at: UInt64)] = [:]
    var putBackCooldownPID: [pid_t: UInt64] = [:]
    /// Set when frontmost app focuses something Miter doesn't manage (Quick Look, dialog, nil focused
    /// window): suppresses bright border without disturbing `focused` logical fallback for hotkeys.
    var borderUntrackedFocus = false
    /// Last non-hotkey user keyDown or mouseUp (nanoseconds; no key data stored), so user-triggered
    /// app resizes (e.g. clicking between Zoom chats) aren't mistaken for an automated fight loop.
    var lastUserInputAt: UInt64 = 0

    func queueSpaceFlush() {
        guard !spaceFlushQueued else { return }
        spaceFlushQueued = true
        DispatchQueue.main.async { [weak self] in self?.flushSpaces() }
    }

    /// One batched heterogeneous `WMXPCWindowTransaction` for all shows (first) and hides (second).
    func flushSpaces() {
        spaceFlushQueued = false
        guard !pendingShow.isEmpty || !pendingHide.isEmpty else { return }
        let shows: [(target: UInt64, wids: [CGWindowID])] = pendingShow.compactMap { sid, wids in
            wids.isEmpty ? nil : (sid, wids.map { CGWindowID($0) })
        }
        pendingShow = [:]
        let hideWids = Array(pendingHide)
        pendingHide = []
        let fallback = displays.first.map { homeSpace($0.id) } ?? 0

        var watchWids: [CGWindowID] = []
        var watchTarget: UInt64 = 0
        if !pendingReveal.isEmpty {
            for (sid, wids) in shows {
                let matching = wids.filter { pendingReveal.contains(WindowID($0)) }
                if !matching.isEmpty {
                    watchWids = matching
                    watchTarget = sid
                    break
                }
            }
        }
        let gen = pendingRevealGen
        var onArrived: (@MainActor @Sendable (Set<CGWindowID>) -> Void)? = nil
        if !watchWids.isEmpty {
            onArrived = { @MainActor [weak self] arrived in
                self?.spaceArrivedForHold(gen, arrived: arrived)
            }
        }

        SpaceHider.shared.showAndHide(
            shows: shows,
            hides: hideWids.map { CGWindowID($0) },
            borderReturn: fallback,
            borderSurface: border?.surface,
            watchWids: watchWids,
            watchTarget: watchTarget,
            onArrived: onArrived
        )
        if !hideWids.isEmpty { verifyHidden(hideWids) }
    }

    var spaceHideEverSucceeded = false

    /// Confirms Space-hidden windows left screen; parks stragglers and falls back cleanly only
    /// when a fresh +400 ms recheck confirms every still-hidden window genuinely missed the hidden Space.
    func verifyHidden(_ wids: [WindowID]) {
        guard !wids.isEmpty else { return }
        let hiddenSid = SpaceHider.shared.hiddenSpaceID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            WindowManager.listQueue.async {
                let on = Set(WindowManager.onScreenWindows(fresh: true).keys)
                DispatchQueue.main.async {
                    guard let self, !self.spaceHideFallback else { return }
                    let missed = wids.filter { wid in
                        on.contains(wid) && (self.spaceHidden.contains(wid)
                            || (self.usesWorkspaceSpaces && self.windows[wid].map { !self.isShowing($0) } == true))
                    }
                    if missed.count < wids.count { self.spaceHideEverSucceeded = true }
                    guard !missed.isEmpty else { return }

                    var stillMissed: [WindowID] = []
                    if self.usesWorkspaceSpaces, SpaceHider.failHides.load() == 0 {
                        for wid in missed {
                            if let m = self.windows[wid], !self.isShowing(m),
                               m.workspace != WindowManager.scratchpad,
                               !(self.floatingOnTop && m.floating),
                               !self.clippedTiles.contains(wid),
                               !SpaceHider.shared.spaces(of: CGWindowID(wid)).isEmpty {
                                SpaceHider.shared.reassignToWorkspace(CGWindowID(wid), display: m.display, workspace: m.workspace, shown: false)
                            } else {
                                stillMissed.append(wid)
                            }
                        }
                    } else {
                        stillMissed = missed
                    }
                    guard !stillMissed.isEmpty else { return }

                    let wholeBatchMiss = stillMissed.count == wids.count && (wids.count > 1 || !self.spaceHideEverSucceeded)
                    if wholeBatchMiss {
                        // Defer `spaceHidden.remove` and `park` until the +400 ms fresh confirmation so
                        // a slow post-wake XPC hide completing at 150–400 ms never gets stranded invisible
                        // and corner-parked windows never falsely trigger `spaceHideFallback`.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                            guard let self, !self.spaceHideFallback else { return }
                            let checkList = stillMissed
                            WindowManager.listQueue.async { [weak self] in
                                let stillOn = Set(WindowManager.onScreenWindows(fresh: true).keys)
                                var inHidden = Set<WindowID>()
                                if hiddenSid != 0 {
                                    for wid in checkList where SpaceHider.windowInSpace(CGWindowID(wid), hiddenSid) {
                                        inHidden.insert(wid)
                                    }
                                }
                                DispatchQueue.main.async {
                                    guard let self, !self.spaceHideFallback else { return }
                                    let activeHiddenBatch = checkList.filter { wid in
                                        self.windows[wid].map { !self.isShowing($0) } == true && self.spaceHidden.contains(wid)
                                    }
                                    guard !activeHiddenBatch.isEmpty else { return }
                                    let confirmedMissed = activeHiddenBatch.filter { stillOn.contains($0) && !inHidden.contains($0) }
                                    if confirmedMissed.isEmpty {
                                        self.spaceHideEverSucceeded = true
                                        return
                                    }
                                    if confirmedMissed.count < activeHiddenBatch.count {
                                        self.spaceHideEverSucceeded = true
                                        self.log("  \(confirmedMissed.count) window(s) didn't go into the hidden Space: parked at a corner instead")
                                        for wid in confirmedMissed { self.spaceHidden.remove(wid); self.park(wid) }
                                        self.updateCovers()
                                        return
                                    }
                                    // Every still-hidden window genuinely missed the hidden Space: fall back for this run.
                                    self.log("  hiding in a Space of ours isn't working: parking at corners for the rest of this run")
                                    self.spaceHideFallback = true   // corner parking for the run, never NSRunningApplication.hide()
                                    self.clippedTiles.removeAll()
                                    let stillHidden = Array(self.spaceHidden)
                                    for (wid, m) in self.windows where !self.isShowing(m) { self.park(wid) }   // lands while hidden
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                                        guard let self else { return }
                                        for wid in stillHidden { self.revealFromSpace(wid) }
                                        self.flushSpaces()
                                        let fallback = self.displays.first.map { self.homeSpace($0.id) } ?? 0
                                        SpaceHider.shared.tearDown(returningTo: { w in
                                            self.windows[w].map { self.homeSpace($0.display) } ?? fallback
                                        }, borderSurface: self.border?.surface)
                                        for pid in Array(self.appHidden) { self.unhideApp(pid, parkHidden: true) }
                                        BorderFollower.shared.setPaused(false)
                                        self.syncCompositorSpaces()
                                        self.updateWatched()
                                        self.updateCovers()
                                        self.applyCovers(hideRemoved: true)
                                        self.updateBorder()
                                        self.applyBorder()
                                        self.refreshBorderOrder()
                                    }
                                }
                            }
                        }
                        return
                    }

                    // Partial miss: park stragglers now, and recheck at +400 ms so a late-arriving
                    // off-screen Space hide never leaves a window stranded out of `spaceHidden`.
                    self.log("  \(stillMissed.count) window(s) didn't go into the hidden Space: parked at a corner instead")
                    for wid in stillMissed { self.spaceHidden.remove(wid); self.park(wid) }
                    self.updateCovers()
                    let parkedList = stillMissed
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self, !self.spaceHideFallback, hiddenSid != 0 else { return }
                        WindowManager.listQueue.async { [weak self] in
                            let lateHidden = parkedList.filter { SpaceHider.windowInSpace(CGWindowID($0), hiddenSid) }
                            guard !lateHidden.isEmpty else { return }
                            DispatchQueue.main.async {
                                guard let self, !self.spaceHideFallback else { return }
                                for wid in lateHidden {
                                    guard let m = self.windows[wid] else { continue }
                                    if self.isShowing(m) {
                                        self.spaceHidden.insert(wid)
                                        self.revealFromSpace(wid)
                                    } else {
                                        self.spaceHidden.insert(wid)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    var away: Bool { !SkyLight.currentSpaces(displays.map(\.id)).isSubset(of: homeSpaces) }
    func awayOn(_ d: CGDirectDisplayID) -> Bool { !SkyLight.currentSpaces([d]).isSubset(of: homeSpaces) }
    /// No display shows its desktop.
    var noDesktop: Bool { !displays.isEmpty && displays.allSatisfy { awayOn($0.id) } }
    /// Displays whose desktop isn't known yet: a fullscreen app's Space was showing there when
    /// Miter started (or the display arrived).
    var homeless = Set<CGDirectDisplayID>()

    /// Takes the Space `d` shows as its desktop, if it is one; else the first one it shows later.
    func adoptHome(_ d: CGDirectDisplayID) {
        if let space = SkyLight.currentSpaces([d]).first, SkyLight.isDesktop(space) {
            homeSpaces.insert(space)
            homeSpaceOf[d] = space
            homeless.remove(d)
        } else {
            homeless.insert(d)
        }
    }

    /// Started with a fullscreen app's Space showing: the saved layout counts from when the
    /// desktop first shows. True if that is now.
    @discardableResult func desktopMayBeBack() -> Bool {
        for d in displays where homeless.contains(d.id) { adoptHome(d.id) }
        guard trustedAt == nil, !screenUnreliable, !noDesktop else { return false }
        trustedAt = nowNS()
        log("the desktop is showing: looking for the saved layout's windows")
        return true
    }

    /// A test daemon (`--test`) closes only windows opened while it runs and test programs'
    /// own (those beside an `--allow-exec` program): never one the user had open.
    func mayClose(_ wid: WindowID, _ m: Managed) -> Bool {
        guard WindowManager.testDaemon, openBefore.contains(wid) else { return true }
        guard let exe = NSRunningApplication(processIdentifier: m.pid)?.executableURL?.resolvingSymlinksInPath().path else { return false }
        return WindowManager.testDirs.contains { exe.hasPrefix($0) }
    }
    static let testDaemon = CommandLine.arguments.contains("--test")
    static let testDirs: [String] = zip(CommandLine.arguments, CommandLine.arguments.dropFirst())
        .filter { $0.0 == "--allow-exec" }
        .map { URL(fileURLWithPath: $0.1).resolvingSymlinksInPath().deletingLastPathComponent().path + "/" }
    let openBefore: Set<WindowID> = testDaemon ? existingWindowIDs() : []

    nonisolated(unsafe) private static var existingLock = os_unfair_lock()
    nonisolated(unsafe) private static var existingCache: (at: UInt64, ids: Set<WindowID>) = (0, [])

    /// App windows (see `appLayers`) that exist at all (on any Space, minimised too).
    /// Shares a 15 ms TTL snapshot across concurrent `AppWorker.discover()` bursts.
    nonisolated static func existingWindowIDs(fresh: Bool = false) -> Set<WindowID> {
        if simulatedDark { return [] }      // as the WindowServer listed at a lock-screen wake (2026-12-18)
        let now = nowNS()
        if !fresh {
            os_unfair_lock_lock(&existingLock)
            let cached = existingCache
            os_unfair_lock_unlock(&existingLock)
            if cached.at != 0, now &- cached.at < 15_000_000 { return cached.ids }
        }
        let ids = SkyLight.allWindowIDs(layers: appLayers)
        os_unfair_lock_lock(&existingLock)
        existingCache = (nowNS(), ids)
        os_unfair_lock_unlock(&existingLock)
        return ids
    }

    /// Tests: empty the on-screen list, as a real sleep does.
    nonisolated(unsafe) static var simulatedDark = false

    /// Pending provisional Finder DMG re-checks (windows whose `AXDocument` wasn't readable at
    /// arrival). Tracked by `wid` so `replaceWindow`, `removeWindows`, and manual float/scratchpad
    /// commands stay in sync and speculative neighbor moves always settle cleanly.
    struct ProvisionalDMGCheck {
        let pid: pid_t
        let origDisp: CGDirectDisplayID
        let origWS: Int
        let slotHint: (display: CGDirectDisplayID, workspace: Int, splitTarget: WindowID?)?
        let spotHint: Dwindle.Spot?
        let tileHomeHint: (display: CGDirectDisplayID, workspace: Int)?
        let prevFocused: WindowID?
        var speculativeDisplay: CGDirectDisplayID?
        var attemptsLeft: Int
        var token: UInt64
    }
    var provisionalDMGChecks: [WindowID: ProvisionalDMGCheck] = [:]
    var provisionalDMGSeq: UInt64 = 0

    func scheduleProvisionalDMGRecheck(
        wid: WindowID,
        worker: AppWorker,
        origDisp: CGDirectDisplayID,
        origWS: Int,
        slotHint: (display: CGDirectDisplayID, workspace: Int, splitTarget: WindowID?)?,
        spotHint: Dwindle.Spot?,
        tileHomeHint: (display: CGDirectDisplayID, workspace: Int)?,
        prevFocused: WindowID?,
        speculativeDisplay: CGDirectDisplayID?,
        attemptsLeft: Int = 3
    ) {
        provisionalDMGSeq &+= 1
        let token = provisionalDMGSeq
        provisionalDMGChecks[wid] = ProvisionalDMGCheck(
            pid: worker.pid, origDisp: origDisp, origWS: origWS,
            slotHint: slotHint, spotHint: spotHint, tileHomeHint: tileHomeHint,
            prevFocused: prevFocused, speculativeDisplay: speculativeDisplay,
            attemptsLeft: attemptsLeft, token: token
        )
        armProvisionalDMGRecheck(wid: wid, worker: worker, token: token)
    }

    private func armProvisionalDMGRecheck(wid: WindowID, worker: AppWorker, token: UInt64) {
        // Delayed Finder AXDocument: hold floating for 0.12 s (up to 3 checks = 0.36 s while
        // `knownDoc == false`) so slow-populating DMGs never flash tiled, while virtual Finder
        // views (Recents / AirDrop / Search) with no AXDocument still promote to tiled cleanly.
        worker.recheckFinderVolume(wid, delay: 0.12) { [weak self] onVol, knownDoc in
            guard let self, var check = self.provisionalDMGChecks[wid], check.token == token else { return }
            @MainActor func rollbackSpeculative() {
                if let sd = check.speculativeDisplay { self.layout([sd], animated: false) }
            }
            guard let m = self.windows[wid], m.pid == check.pid, m.floating else {
                self.provisionalDMGChecks.removeValue(forKey: wid)
                rollbackSpeculative()
                return
            }
            if onVol {
                self.provisionalDMGChecks.removeValue(forKey: wid)
                rollbackSpeculative()
                self.log("  Finder volume window \(wid) confirmed after doc load: stays floating")
                return
            }
            if !knownDoc, check.attemptsLeft > 1, self.workers[check.pid] === worker {
                check.attemptsLeft -= 1
                self.provisionalDMGChecks[wid] = check
                self.armProvisionalDMGRecheck(wid: wid, worker: worker, token: token)
                return
            }
            self.provisionalDMGChecks.removeValue(forKey: wid)
            guard m.workspace != WindowManager.scratchpad else {
                rollbackSpeculative()
                return
            }
            var targetDisp = m.display
            var targetWS = m.workspace
            if m.display == check.origDisp, m.workspace == check.origWS {
                if let slotHint = check.slotHint {
                    targetDisp = slotHint.display
                    targetWS = slotHint.workspace
                } else if let tileHomeHint = check.tileHomeHint {
                    targetDisp = tileHomeHint.display
                    targetWS = tileHomeHint.workspace
                }
            }
            guard let d = self.displays.first(where: { $0.id == targetDisp }),
                  let set = self.spaces[d.id],
                  (0..<set.count).contains(targetWS) else {
                rollbackSpeculative()
                return
            }
            self.windows[wid]?.floating = false
            self.windows[wid]?.display = d.id
            self.windows[wid]?.workspace = targetWS
            if self.minSizes[wid] == nil, let bid = worker.bundleID, let seed = self.appMinSizes[bid] {
                let room = d.visible.inset(by: self.config.outerGap)
                self.minSizes[wid] = MinSize(width: min(seed.width, room.width), height: min(seed.height, room.height))
                self.unchecked.insert(wid)
            }
            let tree = set.trees[targetWS]
            if !tree.contains(wid) {
                let splitBy: WindowID? = {
                    if let st = check.slotHint?.splitTarget, tree.contains(st) { return st }
                    if targetWS == set.active, let f = self.focused, f != wid, tree.contains(f) { return f }
                    if let pf = check.prevFocused, tree.contains(pf) { return pf }
                    return set.lastFocused[targetWS].flatMap { tree.contains($0) ? $0 : nil }
                }()
                if !(check.spotHint.map { tree.insert(wid, at: $0) } ?? false) {
                    tree.insert(wid, splitting: splitBy, in: d.visible, gap: self.config.innerGap)
                }
            }
            let showingNow = self.windows[wid].map(self.isShowing) == true
            if showingNow, self.zoomed[d.id] != nil { self.zoomed[d.id] = nil }
            self.workers[m.pid]?.invalidate(wid)
            self.syncCompositorSpaces()
            self.updateWatched()
            var toLayout: Set<CGDirectDisplayID> = []
            if showingNow {
                if wid == self.focused { self.deferBorderLanding(for: wid) }
                toLayout.insert(d.id)
            } else {
                self.hide(wid)
            }
            if let sd = check.speculativeDisplay { toLayout.insert(sd) }
            if !toLayout.isEmpty { self.layout(toLayout) }
            if showingNow, wid == self.focused { self.updateBorder() }
            self.refreshBorderOrder()
            self.stateChanged()
        }
    }

    /// What the WindowServer says about a window, for the log: on screen or not, level.
    nonisolated static func serverState(_ wid: WindowID) -> String {
        guard let lvl = SkyLight.level(wid) else { return "WindowServer: no such window" }
        let on = SkyLight.isOrderedIn(wid) == true
        return "WindowServer: \(on ? "on screen" : "off screen"), layer \(lvl)"
    }

    nonisolated static func onScreenWindowIDs() -> Set<WindowID> {
        Set(onScreenWindows().keys)          // (empty while simulated dark)
    }

    /// App window levels: normal, floating, modal panel (wxWidgets apps like Bambu Studio
    /// show dialogs at the modal panel level).
    nonisolated static let appLayers: Set<Int> = [0, 3, 8]

    func sync(worker: AppWorker, found rawFound: [DiscoveredWindow], keep: Set<WindowID> = [], isFront: Bool? = nil, appFocused: WindowID? = nil) {
        let pid = worker.pid
        let syncNow = nowNS()
        terminatedAt = terminatedAt.filter { syncNow &- $0.value < 5_000_000_000 }
        let found = rawFound.filter { w in
            guard let t = terminatedAt[w.wid] else { return true }
            return syncNow &- t >= 2_000_000_000
        }
        let current = Set(windows.filter { $0.value.pid == pid }.map(\.key))
        // NOTE: never clear `fullscreenHome` here — the fullscreen-return handler below consumes
        // `fullscreenHome[w.wid]` to restore its exact saved tile `spot` (`leftTiles` / `spot` reuse).
        var touched = Set<CGDirectDisplayID>()
        let appIsFront = isFront ?? (activeAppPID == pid)

        // Native tabs (Ghostty, Safari, Finder…): AX lists only the selected tab's window, so a
        // tab switch, new tab or tab close looks like one window leaving and another arriving
        // at the same frame, in the same app: keep the tile and swap the window in it.
        var tabbedOld = Set<WindowID>(), tabbedNew = Set<WindowID>()
        let leaving = current.subtracting(found.map(\.wid)).subtracting(keep)
        if !leaving.isEmpty, found.contains(where: { !current.contains($0.wid) }) {
            for w in found where !current.contains(w.wid) && !w.dialog {   // a dialog is never a tab
                guard let old = leaving.first(where: { g in !tabbedOld.contains(g) && sameFrame(g, w.frame) }) else { continue }
                replaceWindow(old, with: w.wid, worker: worker)
                tabbedOld.insert(old); tabbedNew.insert(w.wid)
            }
        }

        var focusNew: WindowID?
        var addedShowing = false
        var newlyAddedWids: [CGWindowID] = []
        let prevFocusedTile = focused.flatMap { windows[$0]?.floating == false ? $0 : nil }
        for w in found where !current.contains(w.wid) && !tabbedNew.contains(w.wid) {
            newlyAddedWids.append(CGWindowID(w.wid))
            if let r = w.cornerRadius, corners[w.wid] == nil { corners[w.wid] = r }
            if let l = w.level, levels[w.wid] == nil { levels[w.wid] = l }
            let display = displayFor(w.frame)
            let ruled = config.appRules.contains {
                $0.floating && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title)
            }
            let saved = savedPlace(w.wid, pid: pid)
            let definitelyFloating = !w.resizable || ruled || w.dialog || (saved?.floating ?? w.dmgVolume)
            var inTree = placeInTrees(w.wid)
            // Not the saved owner: an older window with the same id. (The saved owner coming
            // back late, after the start-up grace, keeps its tile.)
            if inTree != nil, restored.place(of: w.wid, pid: pid) == nil {
                // The saved tile belongs to an older window with the same id.
                for set in spaces.values { set.remove(w.wid) }
                minSizes[w.wid] = nil
                inTree = nil
                log("  window \(w.wid): its saved tile was another process's window; placing it as new")
            }
            let provisionalDMG = w.dmgDocPending && !definitelyFloating && saved == nil && inTree == nil
            let floating = definitelyFloating || provisionalDMG
            // Seen before a restart: back to its saved workspace.
            var home = display
            var workspace = spaces[display.id]?.active ?? 0
            var preferredTileHome: (display: CGDirectDisplayID, workspace: Int)? = nil
            // After start-up, a new tiled window opens on the display in use, wherever its app put it.
            if nowNS() - startedAt > 2_000_000_000, let fd = focusedDisplay, fd != display.id,
               let d = displays.first(where: { $0.id == fd }) {
                if !floating {
                    home = d
                    workspace = spaces[fd]?.active ?? 0
                } else if provisionalDMG {
                    preferredTileHome = (d.id, spaces[fd]?.active ?? 0)
                }
            }
            if let place = saved, let d = displays.first(where: { $0.id == place.display }),
               let set = spaces[d.id], (0..<set.count).contains(place.workspace) {
                home = d
                workspace = place.workspace
            }
            var spot: Dwindle.Spot?
            if let inTree {
                home = inTree.display
                workspace = inTree.workspace
                if floating { spaces[home.id]?.remove(w.wid) }    // a rule made it float since
            }
            if let back = fullscreenHome.removeValue(forKey: w.wid), let d = displays.first(where: { $0.id == back.display }),
               let set = spaces[d.id], (0..<set.count).contains(back.workspace) {
                home = d
                workspace = back.workspace
                spot = back.spot
                preferredTileHome = nil
            }
            // A new window of an app with a workspace rule opens there.
            var rule: AppRule?
            if saved == nil, inTree == nil, spot == nil, let set = spaces[home.id],
               let r = config.appRules.first(where: { $0.workspace != nil && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title) }) {
                rule = r
                workspace = min(r.workspace!, set.count - 1)
                preferredTileHome = nil
                if workspace != set.active, let bid = worker.bundleID {
                    _ = takeSlot(bid)
                }
            }
            if let place = saved, place.workspace == WindowManager.scratchpad {
                // It was in the scratchpad: still there, still hidden.
                windows[w.wid] = Managed(pid: pid, display: home.id, floating: true, workspace: WindowManager.scratchpad)
                hide(w.wid)
                log("+ window \(w.wid) \(worker.name) back in the scratchpad")
                continue
            }
            windows[w.wid] = Managed(pid: pid, display: home.id, floating: floating, workspace: workspace)
            if floating {
                shown[w.wid] = w.frame
                BorderFollower.shared.seedFloatingFrame(w.wid, w.frame.cg)
            }
            // The minimum the app gives the WindowServer: laid out around from the start, checked
            // like any supposed minimum (an app may publish one it doesn't hold to).
            if !floating, minSizes[w.wid] == nil, let ms = w.minSize, ms.width > 1 || ms.height > 1 {
                let room = home.visible.inset(by: config.outerGap)
                minSizes[w.wid] = MinSize(width: min(ms.width, room.width), height: min(ms.height, room.height))
                unchecked.insert(w.wid)
                if ms.width > 300 || ms.height > 300 { log("  window \(w.wid): its app says at least \(Int(ms.width))×\(Int(ms.height))") }
            }
            // Its app's other windows wouldn't go below this: start from it, and check.
            if !floating, minSizes[w.wid] == nil, let bid = worker.bundleID, let seed = appMinSizes[bid] {
                let room = home.visible.inset(by: config.outerGap)
                minSizes[w.wid] = MinSize(width: min(seed.width, room.width), height: min(seed.height, room.height))
                unchecked.insert(w.wid)
            }
            // Parked before a restart (or crash): it comes back to where it was, not the corner.
            if floating, isOffscreen(w.frame), saved != nil,
               let p = restored.parked?[String(w.wid)], p.pid == pid {
                worker.seedParked(w.wid, Rect(x: p.x, y: p.y, width: p.width, height: p.height))
                parkedFrames[w.wid] = p
            }
            openedAt[w.wid] = w.frame
            if let set = spaces[home.id], workspace != set.active {
                if !floating, inTree == nil, !(spot.map { set.trees[workspace].insert(w.wid, at: $0) } ?? false) {
                    set.trees[workspace].insert(w.wid, splitting: set.lastFocused[workspace])
                }
                hide(w.wid)
                if provisionalDMG {
                    scheduleProvisionalDMGRecheck(
                        wid: w.wid, worker: worker, origDisp: home.id, origWS: workspace,
                        slotHint: nil, spotHint: spot, tileHomeHint: preferredTileHome,
                        prevFocused: prevFocusedTile, speculativeDisplay: nil
                    )
                }
                if let rule {
                    log("+ window \(w.wid) \(worker.name) opened on workspace \(workspace + 1) (rule)")
                    if rule.focus {
                        let (d, ws, wid) = (home.id, workspace, w.wid)
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.log("  rule: switching to workspace \(ws + 1): " + self.switchWorkspace(d, to: ws, focus: wid))
                        }
                    }
                } else {
                    log("+ window \(w.wid) \(worker.name) back on hidden workspace \(workspace + 1)")
                }
                continue
            }
            addedShowing = true
            if appHidden.contains(pid) { unhideApp(pid, parkHidden: true) }
            if rule?.focus == true {
                focusNew = w.wid
            } else if floating, nowNS() - startedAt > 1_000_000_000, let m = windows[w.wid], isShowing(m),
                      !appIsFront {
                // A background app's new floating window lands behind the focused app:
                // focus it.
                log("  window \(w.wid) opened in the background: focusing it")
                focusNew = w.wid
            }
            var deferredSlot: (display: CGDirectDisplayID, workspace: Int, splitTarget: WindowID?)? = nil
            if floating, let bid = worker.bundleID, let slot = takeSlot(bid) {
                // Floating after all: intent consumed.
                if provisionalDMG {
                    let slotWS = spaces[slot.display]?.active ?? slot.workspace
                    deferredSlot = (slot.display, slotWS, slot.splitTarget)
                }
                if isOffscreen(w.frame) { recenter(w.wid, pid: pid, frame: w.frame) }
            } else if !floating, let bid = worker.bundleID, let slot = takeSlot(bid),
                      let sd = displays.first(where: { $0.id == slot.display }) {
                // Fill the reserved intent on `slot.display`, inserting beside `slot.splitTarget` (or `focused`).
                let splitBy = slot.splitTarget.flatMap { trees[sd.id]?.contains($0) == true ? $0 : nil } ?? focused
                trees[sd.id]?.insert(w.wid, splitting: splitBy, in: sd.visible, gap: config.innerGap)
                if zoomed[sd.id] != nil { zoomed[sd.id] = nil }
                windows[w.wid]?.display = sd.id
                windows[w.wid]?.workspace = spaces[sd.id]?.active ?? 0
                focusNew = w.wid
                log("  window \(w.wid) took its reserved slot")
                touched.insert(sd.id)
            } else if !floating, inTree != nil {
                touched.insert(home.id)                                // its tile was restored
            } else if !floating {
                // `home`: where it was saved, if it was (else where it is now);
                // `spot`: the exact tile it left (fullscreen), if that still fits.
                if !(spot.map { trees[home.id]?.insert(w.wid, at: $0) ?? false } ?? false) {
                    trees[home.id]?.insert(w.wid, splitting: focused, in: home.visible, gap: config.innerGap)
                }
                if zoomed[home.id] != nil { zoomed[home.id] = nil }
                touched.insert(home.id)
            } else if isOffscreen(w.frame) {
                // Left off-screen (e.g. after a crash): back where it was if known, else centred.
                if parkedFrames[w.wid] != nil, let m = windows[w.wid] { unpark(w.wid, m) }
                else { recenter(w.wid, pid: pid, frame: w.frame) }
            }
            if provisionalDMG {
                scheduleProvisionalDMGRecheck(
                    wid: w.wid, worker: worker, origDisp: home.id, origWS: workspace,
                    slotHint: deferredSlot, spotHint: spot, tileHomeHint: preferredTileHome,
                    prevFocused: prevFocusedTile, speculativeDisplay: nil
                )
            }
            log("+ window \(w.wid) \(worker.name) \(floating ? (ruled ? "floating (rule)" : "floating") : "tiled")")
        }
        // A tile that left its place with no write of ours (an app restoring its own frame as
        // it launches): written again. Not during a drag, nor more than once a second.
        if NSEvent.pressedMouseButtons == 0, !away, !screenUnreliable {
            let now = nowNS()
            for w in found where current.contains(w.wid) {
                if putBackIfLeft(w.wid, frame: w.frame, name: worker.name, now: now), let d = windows[w.wid]?.display { touched.insert(d) }
            }
        }
        // A minimum the app published after the window was taken: laid out around now.
        for w in found where current.contains(w.wid) {
            if let r = w.cornerRadius, corners[w.wid] == nil { corners[w.wid] = r }
            if let l = w.level, levels[w.wid] == nil { levels[w.wid] = l }
            guard minSizes[w.wid] == nil, let ms = w.minSize, ms.width > 1 || ms.height > 1, let m = windows[w.wid], !m.floating,
                  let d = displays.first(where: { $0.id == m.display }) else { continue }
            let room = d.visible.inset(by: config.outerGap)
            minSizes[w.wid] = MinSize(width: min(ms.width, room.width), height: min(ms.height, room.height))
            unchecked.insert(w.wid)
            if ms.width > 300 || ms.height > 300 { log("  window \(w.wid): its app says at least \(Int(ms.width))×\(Int(ms.height))") }
            touched.insert(m.display)
        }
        let gone = current.subtracting(found.map(\.wid)).subtracting(keep).subtracting(tabbedOld)
        for wid in gone { if let d = windows[wid]?.display { touched.insert(d) } }
        removeWindows(Array(gone), relayout: false, why: "not in \(worker.name)'s window list")
        let membershipChanged = found.contains(where: { !current.contains($0.wid) }) || !gone.isEmpty
        if !newlyAddedWids.isEmpty && hidesInSpace {
            SpaceHider.shared.preregister(newlyAddedWids)
        }
        if membershipChanged {
            WindowEventMonitor.shared.setManaged(Set(windows.keys))
            updateWatched()
            refreshBorderOrder()   // a window came or went
        }
        let willFocusNew: WindowID? = focusNew
            ?? ((addedShowing && appIsFront && !closeHandoffPending && nowNS() &- lastCloseAt >= 300_000_000)
                ? appFocused.flatMap { wid in (windows[wid] != nil && !isClosing(wid)) ? wid : nil }
                : nil)
        if let wid = willFocusNew, let m = windows[wid], !m.floating, !current.contains(wid),
           isShowing(m), touched.contains(m.display) {
            deferBorderLanding(for: wid)
        }
        layout(touched)
        if let wid = focusNew {
            let isNewTile = windows[wid]?.floating == false && !current.contains(wid)
            DispatchQueue.main.async { [weak self] in self?.focus(wid, afterFrames: isNewTile) }
        } else if addedShowing, appIsFront {
            // Focus notifications fired while this window wasn't registered yet were dropped: catch up
            // immediately with `appFocused` already read by `discover()` (0 extra AX IPC).
            if let appFocused, windows[appFocused] != nil {
                focusChanged(pid: pid, to: appFocused)
            } else {
                refreshFocus(pid: pid)
            }
        }
        if !found.isEmpty || !gone.isEmpty { stateChanged() }
    }

    /// Phase 2 of synchronized new-window arrival (`kAXWindowCreatedNotification`): classifies the
    /// inspected window using exact `sync()` rules (tabs, `app_rules`, `fullscreenHome`, `minSizes`,
    /// `slots`), then inserts and lays out BOTH the new window AND its existing neighbors in the
    /// exact same turn — zero premature shrink hole, zero 50–250 ms post-show resize lag.
    func adoptCreated(_ w: DiscoveredWindow?, onScreen: Bool, inspectNS: UInt64, doneAt: UInt64, inspectDetail: String, eventAt: UInt64, worker: AppWorker, speculativeDisplay: CGDirectDisplayID? = nil) {
        let pid = worker.pid
        func rollbackSpeculative() {
            if let sd = speculativeDisplay { layout([sd], animated: false) }
        }
        // App quit or worker replaced while inspectCreated was in flight: never adopt a zombie tile.
        guard workers[pid] === worker else { rollbackSpeculative(); return }
        guard let w else { rollbackSpeculative(); rescanNow(pid); return }
        if windows[w.wid] != nil { rollbackSpeculative(); return }
        if w.dialog && !onScreen { rollbackSpeculative(); return }
        // Native tabs (same-app, same-frame arrival) and start-up/sleep/restore windows defer
        // cleanly to `rescanNow` so `sync()` decides whether the old window left `AXWindows`.
        if !w.dialog, windows.contains(where: {
            $0.value.pid == pid && !$0.value.floating && isShowing($0.value) && sameFrame($0.key, w.frame)
        }) {
            rollbackSpeculative()
            rescanNow(pid)
            return
        }
        let hasSlot = worker.bundleID.flatMap { slots[$0]?.isEmpty == false } == true
        if (starting && !hasSlot) || screenUnreliable || away || savedPlace(w.wid, pid: pid) != nil || placeInTrees(w.wid) != nil {
            rollbackSpeculative()
            rescanNow(pid)
            return
        }
        if let r = w.cornerRadius, corners[w.wid] == nil { corners[w.wid] = r }
        if let l = w.level, levels[w.wid] == nil { levels[w.wid] = l }

        let display = displayFor(w.frame)
        let ruled = config.appRules.contains {
            $0.floating && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title)
        }
        let definitelyFloating = !w.resizable || ruled || w.dialog || w.dmgVolume
        let provisionalDMG = w.dmgDocPending && !definitelyFloating
        let floating = definitelyFloating || provisionalDMG
        var home = display
        var workspace = spaces[display.id]?.active ?? 0
        var preferredTileHome: (display: CGDirectDisplayID, workspace: Int)? = nil
        if let fd = focusedDisplay, fd != display.id, let d = displays.first(where: { $0.id == fd }) {
            if !floating {
                home = d
                workspace = spaces[fd]?.active ?? 0
            } else if provisionalDMG {
                preferredTileHome = (d.id, spaces[fd]?.active ?? 0)
            }
        }
        var spot: Dwindle.Spot?
        if let back = fullscreenHome.removeValue(forKey: w.wid), let d = displays.first(where: { $0.id == back.display }),
           let set = spaces[d.id], (0..<set.count).contains(back.workspace) {
            home = d
            workspace = back.workspace
            spot = back.spot
            preferredTileHome = nil
        }
        var rule: AppRule?
        if spot == nil, let set = spaces[home.id],
           let r = config.appRules.first(where: { $0.workspace != nil && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title) }) {
            rule = r
            workspace = min(r.workspace!, set.count - 1)
            preferredTileHome = nil
            if workspace != set.active, let bid = worker.bundleID { _ = takeSlot(bid) }
        }
        windows[w.wid] = Managed(pid: pid, display: home.id, floating: floating, workspace: workspace)
        if floating {
            shown[w.wid] = w.frame
            BorderFollower.shared.seedFloatingFrame(w.wid, w.frame.cg)
        }
        if !floating, minSizes[w.wid] == nil, let ms = w.minSize, ms.width > 1 || ms.height > 1 {
            let room = home.visible.inset(by: config.outerGap)
            minSizes[w.wid] = MinSize(width: min(ms.width, room.width), height: min(ms.height, room.height))
            unchecked.insert(w.wid)
            if ms.width > 300 || ms.height > 300 { log("  window \(w.wid): its app says at least \(Int(ms.width))×\(Int(ms.height))") }
        }
        if !floating, minSizes[w.wid] == nil, let bid = worker.bundleID, let seed = appMinSizes[bid] {
            let room = home.visible.inset(by: config.outerGap)
            minSizes[w.wid] = MinSize(width: min(seed.width, room.width), height: min(seed.height, room.height))
            unchecked.insert(w.wid)
        }
        openedAt[w.wid] = w.frame
        let prevFocusedTile = focused.flatMap { windows[$0]?.floating == false ? $0 : nil }

        if let set = spaces[home.id], workspace != set.active {
            if let sd = speculativeDisplay { layout([sd], animated: false) }
            if !floating, !(spot.map { set.trees[workspace].insert(w.wid, at: $0) } ?? false) {
                set.trees[workspace].insert(w.wid, splitting: set.lastFocused[workspace])
            }
            hide(w.wid)
            if provisionalDMG {
                scheduleProvisionalDMGRecheck(
                    wid: w.wid, worker: worker, origDisp: home.id, origWS: workspace,
                    slotHint: nil, spotHint: spot, tileHomeHint: preferredTileHome,
                    prevFocused: prevFocusedTile, speculativeDisplay: nil
                )
            }
            WindowEventMonitor.shared.setManaged(Set(windows.keys))
            if let rule {
                log("+ window \(w.wid) \(worker.name) opened on workspace \(workspace + 1) (rule)")
                if rule.focus {
                    let (d, ws, wid) = (home.id, workspace, w.wid)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.log("  rule: switching to workspace \(ws + 1): " + self.switchWorkspace(d, to: ws, focus: wid))
                    }
                }
            } else {
                log("+ window \(w.wid) \(worker.name) back on hidden workspace \(workspace + 1)")
            }
            stateChanged()
            return
        }
        if appHidden.contains(pid) { unhideApp(pid, parkHidden: true) }
        var focusNew: WindowID?
        let appIsFront = activeAppPID == pid
        if rule?.focus == true {
            focusNew = w.wid
        } else if floating, !appIsFront {
            log("  window \(w.wid) opened in the background: focusing it")
            focusNew = w.wid
        }
        var touched: Set<CGDirectDisplayID> = []
        var deferredSlot: (display: CGDirectDisplayID, workspace: Int, splitTarget: WindowID?)? = nil
        if floating, let bid = worker.bundleID, let slot = takeSlot(bid) {
            if provisionalDMG {
                let slotWS = spaces[slot.display]?.active ?? slot.workspace
                deferredSlot = (slot.display, slotWS, slot.splitTarget)
            }
            appSuppressFollowUntil[pid] = max(appSuppressFollowUntil[pid] ?? 0, nowNS() + 300_000_000)
            if isOffscreen(w.frame) { recenter(w.wid, pid: pid, frame: w.frame) }
        } else if !floating, let bid = worker.bundleID, let slot = takeSlot(bid),
                  let sd = displays.first(where: { $0.id == slot.display }) {
            let splitBy = slot.splitTarget.flatMap { trees[sd.id]?.contains($0) == true ? $0 : nil } ?? focused
            trees[sd.id]?.insert(w.wid, splitting: splitBy, in: sd.visible, gap: config.innerGap)
            if zoomed[sd.id] != nil { zoomed[sd.id] = nil }
            windows[w.wid]?.display = sd.id
            windows[w.wid]?.workspace = spaces[sd.id]?.active ?? 0
            focusNew = w.wid
            touched.insert(sd.id)
            let now = nowNS()
            appSuppressFollowUntil[pid] = max(appSuppressFollowUntil[pid] ?? 0, now + 300_000_000)
            log(String(format: "  fast-placed window %u in its slot: %.1f ms after the event (%.1f ms of AX; %@ m=%.1f)",
                       w.wid, Double(now &- eventAt) / 1e6, Double(inspectNS) / 1e6, inspectDetail, Double(now &- doneAt) / 1e6))
            log("  window \(w.wid) took its reserved slot")
        } else if !floating {
            if !(spot.map { trees[home.id]?.insert(w.wid, at: $0) ?? false } ?? false) {
                trees[home.id]?.insert(w.wid, splitting: focused, in: home.visible, gap: config.innerGap)
            }
            if zoomed[home.id] != nil { zoomed[home.id] = nil }
            touched.insert(home.id)
        } else if isOffscreen(w.frame) {
            if parkedFrames[w.wid] != nil, let m = windows[w.wid] { unpark(w.wid, m) }
            else { recenter(w.wid, pid: pid, frame: w.frame) }
        }
        log("+ window \(w.wid) \(worker.name) \(floating ? (ruled ? "floating (rule)" : "floating") : "tiled")")
        if hidesInSpace { SpaceHider.shared.preregister([CGWindowID(w.wid)]) }
        if provisionalDMG {
            scheduleProvisionalDMGRecheck(
                wid: w.wid, worker: worker, origDisp: home.id, origWS: workspace,
                slotHint: deferredSlot, spotHint: spot, tileHomeHint: preferredTileHome,
                prevFocused: prevFocusedTile, speculativeDisplay: speculativeDisplay
            )
        }
        WindowEventMonitor.shared.setManaged(Set(windows.keys))
        updateWatched()
        refreshBorderOrder()
        let willFocusNew: WindowID? = focusNew
            ?? ((appIsFront && !isClosing(w.wid) && !closeHandoffPending && nowNS() &- lastCloseAt >= 300_000_000) ? w.wid : nil)
        if willFocusNew != nil { borderUntrackedFocus = false }
        if !floating, let wid = willFocusNew {
            // Hold off drawing the new focus border until `prePlace`/`applyFrames` completes on
            // `worker.queue` so slow-resizing apps (Music, Electron, Xcode) never show an empty
            // focus border box over the wallpaper while resizing into their new tile.
            deferBorderLanding(for: wid)
        }
        if !provisionalDMG, let sd = speculativeDisplay { touched.insert(sd) }
        // Synchronized arrival: both the new window AND existing neighbors receive their new tiles together.
        layout(touched)
        if let wid = willFocusNew {
            focus(wid, afterFrames: !floating)
            applyBorder()
        }
        // Fetch WindowServer metadata (`minSize`, `cornerRadius`, `level`) off the placement
        // critical path so `SLSWindowQueryWindows` never stalls `@MainActor`.
        fetchWindowMetaAsync(w.wid)
        stateChanged()
    }

    /// Computes the exact tile a new standard window of `worker` will receive using a non-mutating
    /// dry-run copy of the active workspace layout (zero premature neighbor shrink), so
    /// `inspectCreated` can size & position the window on the very first AX turn.
    func predictNewWindowTile(for worker: AppWorker) -> AppWorker.PrePlaceSpec? {
        let hasSlot = worker.bundleID.flatMap { slots[$0]?.isEmpty == false } == true
        guard (!stillRestoring(worker.pid) || hasSlot), !screenUnreliable, !away else { return nil }
        guard !fullscreenHome.values.contains(where: { $0.pid == worker.pid }) else { return nil }
        let d: Display
        let set: WorkspaceSet
        let splitBy: WindowID?
        if let bid = worker.bundleID, let slot = slots[bid]?.first {
            guard let sd = displays.first(where: { $0.id == slot.display }),
                  let s = spaces[sd.id], slot.workspace == s.active, zoomed[sd.id] == nil else { return nil }
            d = sd
            set = s
            splitBy = slot.splitTarget.flatMap { s.trees[s.active].contains($0) ? $0 : nil } ?? focused
        } else {
            guard let fd = (focusedDisplay.flatMap { id in displays.first { $0.id == id } }) ?? displays.first,
                  let s = spaces[fd.id], zoomed[fd.id] == nil else { return nil }
            d = fd
            set = s
            splitBy = focused
        }
        let ws = set.active
        var titleSkipRules: [AppRule] = []
        for r in config.appRules {
            let appMatches = (r.appID == nil || r.appID == worker.bundleID) && (r.appName == nil || r.appName == worker.name)
            guard appMatches, r.appID != nil || r.appName != nil || r.titleRegex != nil else { continue }
            let routesAway = r.floating || (r.workspace != nil && min(r.workspace!, set.count - 1) != ws)
            guard routesAway else { continue }
            if r.titleRegex == nil { return nil }   // app always floats or goes to another workspace
            titleSkipRules.append(r)
        }
        let dummy: WindowID = 0
        let seedMin: MinSize = {
            guard let bid = worker.bundleID, let seed = appMinSizes[bid] else { return WindowManager.tileFloor }
            let room = d.visible.inset(by: config.outerGap)
            return MinSize(width: max(min(seed.width, room.width), WindowManager.tileFloor.width),
                           height: max(min(seed.height, room.height), WindowManager.tileFloor.height))
        }()
        let existingLookup = minSizeLookup
        let dryLookup: (WindowID) -> MinSize? = { w in w == dummy ? seedMin : existingLookup(w) }
        let allFrames: [WindowID: Rect]
        if set.modes[ws] == .master {
            allFrames = MasterStack.frames(set.trees[ws].windowIDs + [dummy], in: d.visible,
                                           gap: config.innerGap, outer: config.outerGap,
                                           ratio: set.masterRatio[ws], minSize: dryLookup)
        } else {
            let dry = Dwindle()
            dry.restore(set.trees[ws].saved)
            dry.minSize = dryLookup
            dry.insert(dummy, splitting: splitBy, in: d.visible, gap: config.innerGap)
            allFrames = dry.frames(in: d.visible, gap: config.innerGap, outer: config.outerGap,
                                   stackOffset: config.stackOffset)
        }
        guard let target = allFrames[dummy] else { return nil }
        let existingTiles: [(wid: WindowID, frame: Rect)] = windows.compactMap { wid, m in
            guard m.pid == worker.pid, !m.floating, isShowing(m),
                  let f = restingFrame(wid) ?? shown[wid] else { return nil }
            return (wid, f)
        }
        // Only pre-move OTHER-app neighbors when a reserved slot exists (high confidence a real tile
        // is arriving); same-app neighbors stay behind `inspectCreated` on that app's serial queue.
        var otherNeighbors: [(pid: pid_t, wid: WindowID, rect: Rect)] = []
        if let bid = worker.bundleID, slots[bid]?.isEmpty == false {
            for (wid, rect) in allFrames where wid != dummy {
                guard let m = windows[wid], m.pid != worker.pid, !m.floating,
                      !dragging.contains(wid), shown[wid] != rect else { continue }
                otherNeighbors.append((m.pid, wid, rect))
            }
        }
        return AppWorker.PrePlaceSpec(rect: target, existingTiles: existingTiles, titleSkipRules: titleSkipRules,
                                      displayID: d.id, otherAppNeighbors: otherNeighbors)
    }

    /// Whether `wid` was last at `frame` (a new tab window takes its tab group's frame).
    func sameFrame(_ wid: WindowID, _ frame: Rect) -> Bool {
        func near(_ r: Rect) -> Bool {
            abs(r.x - frame.x) <= 6 && abs(r.y - frame.y) <= 6 && abs(r.width - frame.width) <= 6 && abs(r.height - frame.height) <= 6
        }
        // Short-circuit on cached frames first so hidden windows never trigger main-thread SkyLight.bounds.
        // Match predictNewWindowTile's restingFrame (actualFrames ?? lastFrames) frame source too.
        if let r = actualFrames[wid], near(r) { return true }
        if let r = lastFrames[wid], near(r) { return true }
        if let r = shown[wid], near(r) { return true }
        guard let m = windows[wid], isShowing(m),
              let b = SkyLight.bounds(wid) else { return false }
        return near(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height))
    }

    /// `new` takes `old`'s place everywhere: tile, workspace, zoom, focus, learned size.
    func replaceWindow(_ old: WindowID, with new: WindowID, worker: AppWorker) {
        guard let m = windows.removeValue(forKey: old) else { return }
        syncFastMoveTracks()
        let wasComp = anims[old]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(old))
        anims[old] = nil
        if wasComp { finishCompositorTransform(old) }
        windows[new] = m
        if let set = spaces[m.display] {
            for i in 0..<set.count {
                set.trees[i].swap(old, new)
                if set.lastFocused[i] == old { set.lastFocused[i] = new }
            }
        }
        if zoomed[m.display] == old { zoomed[m.display] = new }
        if let r = lastFrames.removeValue(forKey: old) { lastFrames[new] = r }
        if let r = shown.removeValue(forKey: old) { shown[new] = r }
        if let r = minSizes.removeValue(forKey: old) { minSizes[new] = r }
        if unchecked.remove(old) != nil { unchecked.insert(new) }
        if let r = actualFrames.removeValue(forKey: old) { actualFrames[new] = r }
        if let r = restedAs.removeValue(forKey: old) { restedAs[new] = r }
        if let t = framedAt.removeValue(forKey: old) { framedAt[new] = t }
        if let r = parkedFrames.removeValue(forKey: old) { parkedFrames[new] = r }
        if let v = putBackPaused.removeValue(forKey: old) { putBackPaused[new] = v }
        if var check = provisionalDMGChecks.removeValue(forKey: old) {
            provisionalDMGSeq &+= 1
            check.token = provisionalDMGSeq
            provisionalDMGChecks[new] = check
            armProvisionalDMGRecheck(wid: new, worker: worker, token: check.token)
        }
        if let v = quickReturns.removeValue(forKey: old) { quickReturns[new] = v }
        if let v = lastPutBack.removeValue(forKey: old) { lastPutBack[new] = v }
        if let v = lastSelfSize.removeValue(forKey: old) { lastSelfSize[new] = v }
        if let v = corners.removeValue(forKey: old) { corners[new] = v }
        if let v = levels.removeValue(forKey: old) { levels[new] = v }
        if borderPendingLanding == old { borderPendingLanding = new }
        if pendingReveal.remove(old) != nil { pendingReveal.insert(new) }
        let wasPendingHide = pendingHide.remove(old) != nil
        if spaceHidden.remove(old) != nil || wasPendingHide { hideInSpace(new) }   // queues pendingHide + flush for promoted tab
        if clippedTiles.remove(old) != nil { clippedTiles.insert(new) }
        if dragging.remove(old) != nil { dragging.insert(new) }
        if borderDragHold == old { borderDragHold = new }
        if lastTile == old { lastTile = new }
        if lastFloating == old { lastFloating = new }
        openedAt[old] = nil
        closePopouts[old] = nil
        closing[old] = nil
        elementIDs = elementIDs.filter { $0.value != old }
        if let dim = dimOverlays.removeValue(forKey: old) { WindowManager.dimQueue.async { dim.close() } }
        inactiveBorders.removeValue(forKey: old)?.close()
        SpaceHider.shared.forget(CGWindowID(old))
        if hidesInSpace { SpaceHider.shared.preregister([CGWindowID(new)]) }
        worker.adopt(old, as: new, at: lastFrames[new] ?? shown[new])
        leftThisRun.insert(old)
        let hKey = "\(m.display):\(m.workspace)"
        if let idx = focusHistory[hKey]?.firstIndex(of: old) { focusHistory[hKey]?[idx] = new }
        if focused == old {
            borderUntrackedFocus = false
            focused = new
        } else if activeAppPID == worker.pid {
            borderUntrackedFocus = false
        }
        NativeDimmer.shared.clear(windowIDs: [CGWindowID(old)])
        syncCompositorSpaces()
        updateWatched()
        updateBorder()
        tabbedPIDs.insert(worker.pid)
        log("~ window \(old) → \(new) \(worker.name) (tab)")
    }

    /// Best remaining showing window to focus on `(d, ws)` after a window closes (MRU first).
    func nextFocusAfterClose(on d: CGDirectDisplayID, workspace ws: Int) -> WindowID? {
        guard let set = spaces[d], set.active == ws else { return nil }
        let key = "\(d):\(ws)"
        if let prev = focusHistory[key]?.reversed().first(where: { wid in
            guard let m = windows[wid], m.display == d, m.workspace == ws, !isClosing(wid) else { return false }
            return true
        }) {
            return prev
        }
        if let lf = set.lastFocused[ws], let m = windows[lf], m.display == d, m.workspace == ws, !isClosing(lf) {
            return lf
        }
        if let tile = set.activeTree.windowIDs.last(where: { windows[$0] != nil && !isClosing($0) }) {
            return tile
        }
        return windows.first { !isClosing($0.key) && $0.value.floating && $0.value.display == d && $0.value.workspace == ws }?.key
    }

    /// Tiles windows just left (for a window that turns out to have gone fullscreen).
    var leftTiles: [WindowID: (home: (display: CGDirectDisplayID, workspace: Int, spot: Dwindle.Spot?), at: UInt64)] = [:]

    func removeWindows(_ wids: [WindowID], relayout: Bool = true, why: String) {
        syncFastMoveTracks()
        var touched = Set<CGDirectDisplayID>()
        var closedFocusedOn: (display: CGDirectDisplayID, workspace: Int, fromScratchpad: Bool)?
        var removedShowing = false
        var removedShowingPids = Set<pid_t>()
        var removedScratchpad = false
        let now = nowNS()
        leftTiles = leftTiles.filter { now - $0.value.at < 30_000_000_000 }
        elementIDs = elementIDs.filter { !wids.contains($0.value) }
        for wid in wids {
            guard let m = windows.removeValue(forKey: wid) else { continue }
            let knownClosed = terminatedAt[wid] != nil || closing[wid] != nil
            // fullscreenHome wins unconditionally (window entering native fullscreen can have closing set);
            // only skip the SkyLight SLS spaces() query for already-closed windows.
            let wentFullscreen = fullscreenHome[wid] != nil || (!knownClosed && (awayOn(m.display)
                || SpaceHider.shared.spaces(of: CGWindowID(wid)).contains { !SkyLight.isDesktop($0) }))
            if isShowing(m), !wentFullscreen { removedShowing = true; removedShowingPids.insert(m.pid) }
            if m.workspace == WindowManager.scratchpad { removedScratchpad = true }
            if !wentFullscreen, focused == wid || (closing[wid] != nil && focused == nil) {
                if m.workspace == WindowManager.scratchpad {
                    if let d = focusedDisplay ?? displays.first?.id, let set = spaces[d] {
                        closedFocusedOn = (d, set.active, true)
                    }
                } else if spaces[m.display]?.active == m.workspace {
                    closedFocusedOn = (m.display, m.workspace, false)
                }
            }
            focusHistory["\(m.display):\(m.workspace)"]?.removeAll { $0 == wid }
            spaceHidden.remove(wid); pendingHide.remove(wid); spaceShownAt[wid] = nil; forgetSpaceState(wid, display: m.display)
            if !m.floating, let set = spaces[m.display], m.workspace >= 0, m.workspace < set.count {
                leftTiles[wid] = ((m.display, m.workspace, set.trees[m.workspace].spot(of: wid)), now)
            }
            spaces[m.display]?.remove(wid)
            if zoomed[m.display] == wid { zoomed[m.display] = nil }
            dragging.remove(wid)
            heldMoves.remove(wid)
            if borderDragHold == wid { borderDragHold = nil; dragFollowed = false }
            inactiveBorders.removeValue(forKey: wid)?.close()
            floatFollow.removeValue(forKey: wid)?.forEach { $0.cancel() }
            workers[m.pid]?.forget(wid)
            lastFrames[wid] = nil
            actualFrames[wid] = nil
            restedAs[wid] = nil
            askedAt[wid] = nil
            framedAt[wid] = nil
            minSizes[wid] = nil
            unchecked.remove(wid)
            rechecked.remove(wid)
            anims[wid] = nil
            shown[wid] = nil
            parkedFrames[wid] = nil
            corners[wid] = nil
            levels[wid] = nil
            pendingMetaFetch.remove(wid)
            if let check = provisionalDMGChecks.removeValue(forKey: wid), let sd = check.speculativeDisplay {
                if relayout { touched.insert(sd) } else { layout([sd], animated: false) }
            }
            openedAt[wid] = nil
            touched.insert(m.display)
            if focused == wid { focused = nil }
            if borderPendingLanding == wid { borderPendingLanding = nil }
            if borderPendingUnhide == wid { borderPendingUnhide = nil }
            closing[wid] = nil
            recentlyRemovedAt[wid] = now
            leftThisRun.insert(wid)
            log("- window \(wid) (\(why))")
        }
        if removedShowing { lastCloseAt = now }
        if removedScratchpad, !windows.values.contains(where: { $0.workspace == WindowManager.scratchpad }) {
            if scratchVisible {
                scratchVisible = false
                scratchAnim = nil
                SpaceHider.shared.finishScratchpad(visible: false)
            }
        }
        if !wids.isEmpty {
            let cgWids = wids.map { CGWindowID($0) }
            NativeDimmer.shared.clear(windowIDs: cgWids)
            WindowEventMonitor.shared.setManaged(Set(windows.keys))
            BorderFollower.shared.setAnimating(Set(anims.keys))
            updateWatched()
            updateCovers()
            stateChanged()
        }
        if relayout { layout(touched) }
        if let (d, ws, fromScratch) = closedFocusedOn {
            closeHandoffPending = true
            // Return focus to the most recently focused remaining window in this workspace (MRU).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.closeHandoffPending = false
                if fromScratch, self.scratchVisible,
                   let otherScratch = self.windows.first(where: { $0.value.workspace == WindowManager.scratchpad && !self.isClosing($0.key) })?.key {
                    self.focus(otherScratch)
                    return
                }
                guard self.spaces[d]?.active == ws, !self.awayOn(d) else { return }
                if let cur = self.focused, let cm = self.windows[cur], cm.display == d, cm.workspace == ws, !self.isClosing(cur) { return }
                if let next = self.nextFocusAfterClose(on: d, workspace: ws) {
                    self.focus(next)
                } else {
                    self.focused = nil
                    self.focusDesktop()
                }
            }
        }
        // If closing a split-workspace app's last showing window leaves only hidden-workspace
        // windows of that app, immediately re-hide it cleanly instead of leaving corner slivers.
        if mayHideApps, !removedShowingPids.isEmpty {
            let pids = removedShowingPids
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mayHideApps else { return }
                var hidAny = false
                for pid in pids where self.canAppHide(pid) {
                    if let f = self.focused, let fm = self.windows[f], fm.pid != pid {
                        WindowManager.appSwitch.activate(pid: fm.pid, wid: CGWindowID(f))
                    } else if self.focused == nil {
                        self.focusDesktop()
                    }
                    if self.hideAppIfEligible(pid) { hidAny = true }
                }
                if hidAny { self.updateCovers() }
            }
        }
    }

    /// Rescans apps whose windows left or appeared on screen without an AX event
    /// (apps that hide windows instead of closing them).
    func checkOnScreen() {
        guard !screenUnreliable else { return }
        // Read off the main thread (see `lastOrder`). One read at a time; a request during it reads again after.
        if onScreenReading { onScreenStale = true; return }
        onScreenReading = true
        WindowManager.listQueue.async { [weak self] in
            let onScreen = WindowManager.onScreenWindows()
            DispatchQueue.main.async {
                guard let self else { return }
                self.onScreenReading = false
                if self.onScreenStale { self.onScreenStale = false; self.checkOnScreen(); return }
                self.checkOnScreen(onScreen)
            }
        }
    }
    var onScreenReading = false, onScreenStale = false

    func checkOnScreen(_ onScreen: [WindowID: pid_t]) {
        guard !screenUnreliable else { return }
        var goneApps = Set<pid_t>()
        var newApps = Set<pid_t>()
        for (wid, m) in windows where onScreen[wid] == nil && !dragging.contains(wid) {
            let showing = m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
            if showing { goneApps.insert(m.pid) }
        }
        for (wid, pid) in onScreen where windows[wid] == nil && !lastOnScreen.contains(wid) {
            if workers[pid] == nil, let a = NSRunningApplication(processIdentifier: pid) { addApp(a) }   // missed at launch
            if workers[pid] != nil { newApps.insert(pid) }
        }
        lastOnScreen = Set(onScreen.keys)
        // Give `kAXWindowCreatedNotification` -> `inspectCreated` a 40 ms head start so `checkOnScreen`
        // never jams a full `discover()` ahead of fast new-window placement on the app's serial queue.
        for pid in newApps where !inspectInFlight.contains(pid) { scheduleRescan(pid, delay: 0.04) }
        for pid in goneApps.subtracting(newApps) { scheduleRescan(pid) }
    }
    var lastOnScreen = Set<WindowID>()

    nonisolated(unsafe) private static var onScreenLock = os_unfair_lock()
    nonisolated(unsafe) private static var onScreenCache: (at: UInt64, map: [WindowID: pid_t]) = (0, [:])

    nonisolated static func seedOnScreenCache(_ map: [WindowID: pid_t]) {
        os_unfair_lock_lock(&onScreenLock)
        onScreenCache = (nowNS(), map)
        os_unfair_lock_unlock(&onScreenLock)
    }

    /// App windows on screen (see `appLayers`), with their owners. Shares a 15 ms TTL snapshot
    /// across concurrent `AppWorker.discover()` bursts (startup, wake, Space change) to eliminate
    /// thundering-herd `CGWindowListCopyWindowInfo` stalls.
    nonisolated static func onScreenWindows(fresh: Bool = false) -> [WindowID: pid_t] {
        if simulatedDark { return [:] }
        let now = nowNS()
        if !fresh {
            os_unfair_lock_lock(&onScreenLock)
            let cached = onScreenCache
            os_unfair_lock_unlock(&onScreenLock)
            if cached.at != 0, now &- cached.at < 15_000_000 { return cached.map }
        }
        var out: [WindowID: pid_t] = [:]
        let me = getpid()                     // not our own (parking covers are at the floating level)
        for item in SkyLight.onScreenWindowList(layers: appLayers) where item.pid != me {
            out[WindowID(item.wid)] = item.pid
        }
        os_unfair_lock_lock(&onScreenLock)
        onScreenCache = (nowNS(), out)
        os_unfair_lock_unlock(&onScreenLock)
        return out
    }

    /// Synchronous WindowServer termination (`804` on `cid3`): immediately hides the border on close
    /// (`0 ms` lag), records `terminatedAt` so in-flight `discover()` can't revive the dead ID, and
    /// after a 12 ms native-tab check removes and reflows directly if no unmanaged same-PID window
    /// took its place (apps observed using native tabs always route through full `sync()`).
    func handleWindowTerminated(_ wid: WindowID) {
        let at = nowNS()
        terminatedAt[wid] = at
        guard let m = windows[wid] else { return }
        if !isClosing(wid) {
            if isShowing(m) { lastCloseAt = at }   // hidden-workspace closes must not suppress focus-follow
            closing[wid] = at
            if wid == focused { updateBorder(); applyBorder() }
        } else {
            fullscreenHome.removeValue(forKey: wid)
        }
        let pid = m.pid
        let disp = m.display
        if tabbedPIDs.contains(pid) || screenUnreliable || awayOn(disp) {
            scheduleRescan(pid, delay: 0.015)
            return
        }
        // Fast +12 ms native-tab check off-main: if no unmanaged same-PID window appeared on screen,
        // remove and reflow immediately (~13 ms instead of waiting 50–230 ms on full AX discover).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
            guard let self, self.windows[wid] != nil else { return }
            WindowManager.listQueue.async { [weak self] in
                let on = WindowManager.onScreenWindows(fresh: true)
                DispatchQueue.main.async {
                    guard let self, self.windows[wid] != nil else { return }
                    let possibleTab = on.contains { otherWid, owner in
                        owner == pid && otherWid != wid && self.windows[otherWid] == nil
                    }
                    if !possibleTab {
                        self.removeWindows([wid], why: "closed (804)")
                        return
                    }
                    self.rescanNow(pid, for: wid)
                    // Hard <0.25 s removal ceiling if discover stalls on a hung app.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                        guard let self, self.windows[wid] != nil,
                              self.terminatedAt[wid].map({ nowNS() - $0 < 1_000_000_000 }) == true else { return }
                        self.removeWindows([wid], why: "closed (804 confirmed)")
                    }
                }
            }
        }
    }

    /// WindowServer Space-membership map (`1325` on `cid3`, instant 0 ms for launching/retrying PIDs,
    /// coalesced 12 ms otherwise): catches cold-launching apps before `AXObserver` is ready, apps
    /// re-showing hidden windows without `kAXWindowCreatedNotification` (Shapr3D, Bambu, Bear, Electron),
    /// and `LSUIElement` / `.accessory` apps (e.g. LocalSend) mapping a real layer-0 window.
    func handleSpaceWindowAdded(pid: pid_t, wid: WindowID, level: Int32) {
        let knownSkip = loggedSkips[wid].map { $0.hasPrefix("AXHelpTag/") || $0.hasSuffix("/AXUnknown") } == true
        guard !screenUnreliable, windows[wid] == nil, !knownSkip, !inspectInFlight.contains(pid) else { return }
        let recentlyLaunched = launchingPIDs.contains(pid)
            || launchedAt[pid].map { nowNS() &- $0 < 10_000_000_000 } == true
        if recentlyLaunched { launchingOnScreen.insert(pid) }
        if workers[pid] == nil {
            if let a = NSRunningApplication(processIdentifier: pid) {
                let bid = a.bundleIdentifier
                let isNonApple = bid.map { !$0.hasPrefix("com.apple.") } ?? false
                let hasSlot = bid.map { slots[$0]?.isEmpty == false } ?? false
                let allowAcc = (isNonApple || hasSlot) && level == 0
                if a.activationPolicy == .regular || (allowAcc && a.activationPolicy == .accessory) {
                    launchingOnScreen.insert(pid)
                }
                addApp(a, allowAccessory: allowAcc)
            }
            return
        }
        // Cold-launching or AX-retrying apps lack a working AXObserver: rescan immediately.
        // Already-running apps give `kAXWindowCreatedNotification` (`inspectCreated` + zero-hop
        // `prePlace`) a brief head start before falling back to `discover()` (which still catches
        // silent hidden->shown windows like Shapr3D/Bear/Electron).
        if recentlyLaunched || axRetry[pid] != nil || workers[pid]?.observer == nil {
            rescanNow(pid, for: wid)
        } else {
            let hasSlot = workers[pid]?.bundleID.flatMap { slots[$0]?.isEmpty == false } == true
            scheduleRescan(pid, delay: hasSlot ? 0.045 : 0.035)
        }
    }

    /// WindowServer Space-membership removal (`1326` on `cid3`, coalesced 35 ms + verified `!isOrderedIn` off-main):
    /// catches `orderOut:` / Mac Catalyst closes (e.g. Clock) that neither destroy the window (`804`)
    /// nor emit `kAXUIElementDestroyedNotification`.
    func handleSpaceWindowRemoved(_ wid: WindowID) {
        guard !screenUnreliable, !away, wsTransitions.isEmpty, scratchAnim == nil else { return }
        guard let m = windows[wid], isShowing(m), !dragging.contains(wid),
              !spaceHidden.contains(wid), !SpaceHider.shared.isTransforming(CGWindowID(wid)),
              !appHidden.contains(m.pid), !appHideLate.contains(m.pid),
              appHideExpected[m.pid].map({ nowNS() >= $0 }) ?? true else { return }
        if let shown = spaceShownAt[wid], nowNS() &- shown < 800_000_000 { return }
        if isClosing(wid) {
            removeWindows([wid], why: "closed (ordered out)")
        } else {
            scheduleRescan(m.pid, delay: 0.02)
        }
    }

    /// Speculative modifier-down pre-wakeup: warms hidden-workspace apps onto P-cores via a
    /// non-mutating `AXEnhancedUserInterface` read 40–100 ms before the workspace digit key lands.
    func prewarmHiddenWorkers() {
        guard !screenUnreliable, !hidesInSpace else { Workgroup.shared.finishIfIdle(); return }
        var pids = Set<pid_t>()
        for (_, m) in windows where !isShowing(m) && !appHidden.contains(m.pid) {
            pids.insert(m.pid)
        }
        var candidates: [AppWorker] = []
        for pid in pids {
            if let w = workers[pid], w.needsPrewarm { candidates.append(w) }
        }
        guard !candidates.isEmpty else { Workgroup.shared.finishIfIdle(); return }
        Workgroup.shared.beginBurst(deadlineMs: 4.0, tailMs: 80.0)
        for w in candidates { w.prewarm() }
    }

    func refreshFocus(pid: pid_t) {
        // andFront: true checks isFrontProcess off-main on focusQueue (no main IPC); also re-check activeAppPID on main.
        workers[pid]?.readFocused(andFront: true) { [weak self] res, front in
            guard let self, front, self.activeAppPID == pid else { return }
            self.focusChanged(pid: pid, result: res)
        }
    }

    /// The app in front says `wid` is its focused window (convenience overload for known IDs).
    func focusChanged(pid: pid_t, to wid: WindowID?) {
        focusChanged(pid: pid, result: wid.map { .window($0) } ?? .none)
    }

    /// The app in front reported `result` for its focused window.
    func focusChanged(pid: pid_t, result: AppWorker.FocusedWindowResult) {
        let wid: WindowID
        switch result {
        case .error:
            // Transient AX error/timeout (kAXErrorCannotComplete): keep current border and retry once.
            if activeAppPID == pid {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, self.activeAppPID == pid else { return }
                    self.refreshFocus(pid: pid)
                }
            }
            return
        case .none:
            if activeAppPID == pid { borderUntrackedFocus = true; updateBorder() }
            return
        case .window(let w):
            wid = w
        }
        // Focus moved to a window we don't manage (Quick Look, app dialog, sheet, tab not yet adopted):
        // rescan if new, and never leave a bright border lit on a background window of another app.
        guard let m = windows[wid] else {
            if activeAppPID == pid { borderUntrackedFocus = true; updateBorder() }
            if !inspectInFlight.contains(pid) { scheduleRescan(pid) }
            return
        }
        guard !isClosing(wid) else { return }
        let now = nowNS()
        // Suppress Finder bouncing focus back to a Finder window on another display right after
        // empty-display `focusDesktop()`.
        if desktopFocusedDisplay != nil, pid == cachedFinderPID, now &- desktopFocusAt < 400_000_000 {
            return
        }
        borderUntrackedFocus = false
        desktopFocusedDisplay = nil
        // Scratchpad window (`workspace == -1`): accept when visible; never call `switchWorkspace(to: -1)`.
        if m.workspace == WindowManager.scratchpad {
            if scratchVisible {
                focused = wid
                updateBorder()
                return
            }
            if now &- lastCloseAt < 1_000_000_000 {
                let d = focusedDisplay ?? m.display
                if let set = spaces[d], let stay = nextFocusAfterClose(on: d, workspace: set.active) {
                    focus(stay)
                } else {
                    focused = nil; updateBorder(); focusDesktop()
                }
                return
            }
            if shouldSuppressFollow(for: pid, now: now) { return }
            _ = handleToggleScratchpad()
            focus(wid)
            return
        }
        // Hidden workspace window: decide before mutating `focused` / `focusedDisplay`.
        if !isShowing(m) {
            if now &- lastCloseAt < 1_000_000_000 {
                let d = focusedDisplay ?? m.display
                if let set = spaces[d] {
                    if let stay = nextFocusAfterClose(on: d, workspace: set.active) {
                        focus(stay)
                    } else {
                        focused = nil; updateBorder(); focusDesktop()
                    }
                    log("after a close, \(name(wid)) activated a window on hidden workspace \(m.workspace + 1): staying on \(set.active + 1)")
                }
                return
            }
            if shouldSuppressFollow(for: pid, now: now) { return }
            focused = wid
            updateBorder()
            let what = switchWorkspace(m.display, to: m.workspace, focus: wid)
            log("app activated a hidden window → \(what)")
            return
        }
        // Multi-window app close race: macOS auto-focused a sibling window of the same app right
        // after a close; honor MRU history if another window was more recently focused here.
        if now &- lastCloseAt < 250_000_000,
           let closingSibling = closing.keys.first(where: { isClosing($0) && $0 != wid && windows[$0]?.pid == pid && windows[$0]?.display == m.display && windows[$0]?.workspace == m.workspace }),
           focused == closingSibling || closeHandoffPending,
           let mru = nextFocusAfterClose(on: m.display, workspace: m.workspace), mru != wid {
            focus(mru)
            return
        }
        // Keep Dwindle's active stack member in sync when the user clicks a peeking stacked window.
        if !m.floating, let set = spaces[m.display], set.modes.indices.contains(m.workspace), set.modes[m.workspace] == .dwindle {
            trees[m.display]?.activate(wid)
        }
        focused = wid
        updateBorder()
    }


    // MARK: AX observers

    func installObserver(_ worker: AppWorker) {
        var obs: AXObserver?
        guard AXObserverCreate(worker.pid, axCallback, &obs) == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(worker).toOpaque()
        let addFn = HIServices.addNotificationAsync
        for n in [kAXWindowCreatedNotification, kAXSheetCreatedNotification,
                  kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                  kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowDeminiaturizedNotification,
                  kAXWindowMovedNotification, kAXWindowResizedNotification] {
            if let addFn {
                _ = addFn(obs, worker.appElement, n as CFString, ref)
            } else {
                AXObserverAddNotification(obs, worker.appElement, n as CFString, ref)
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        worker.observer = obs
    }

    /// An AX element's window id, remembered: asking can be a round trip to the app.
    var elementIDs: [AXUIElement: WindowID] = [:]
    func windowID(of element: AXUIElement) -> WindowID? {
        if let wid = elementIDs[element] { return wid }
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &wid) == .success, wid != 0 else { return nil }
        elementIDs[element] = wid
        return wid
    }

    /// True when the pointer is within 28 px of any edge/corner of `r` (AX top-left coords),
    /// where a macOS window edge-resize drag can actually occur.
    func nearWindowEdge(_ r: Rect) -> Bool {
        let p = NSEvent.mouseLocation
        let y = (cachedPrimaryHeight > 0 ? cachedPrimaryHeight : (NSScreen.screens.first?.frame.height ?? 0)) - p.y
        let m = 28.0
        let inOuter = p.x >= r.x - m && p.x <= r.maxX + m && y >= r.y - m && y <= r.maxY + m
        let inInner = p.x > r.x + m && p.x < r.maxX - m && y > r.y + m && y < r.maxY - m
        return inOuter && !inInner
    }

    /// Is this tile moving because we moved it? One being animated or placed in the last half
    /// second (its app is rescanned after the release), or one the pointer isn't on (a drag
    /// or an edge resize has the pointer on the window).
    func movedByUs(_ wid: WindowID) -> Bool {
        if anims[wid] != nil || framedAt[wid].map({ nowNS() &- $0 < 500_000_000 }) == true {
            heldMoves.insert(wid)
            return true
        }
        guard let b = SkyLight.bounds(wid) else { return false }
        let p = NSEvent.mouseLocation
        let primaryH = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : (NSScreen.screens.first?.frame.height ?? 0)
        return !b.insetBy(dx: -40, dy: -40).contains(CGPoint(x: p.x, y: primaryH - p.y))
    }
    /// Tiles that moved with a button down while we were placing them.
    var heldMoves = Set<WindowID>()

    /// A floating window that moved by itself (or that we moved): its border goes along. Its
    /// frame is read a little later (another process sees it about a frame after the app set
    /// it), off the main thread, once per burst of notifications.
    func followFloating(_ wid: WindowID) {
        for w in floatFollow[wid] ?? [] { w.cancel() }
        floatFollow[wid] = [0.03, 0.15].map { delay in
            // @Sendable: runs on listQueue, not as part of this main-actor function.
            let work = DispatchWorkItem { @Sendable [weak self] in
                let b = SkyLight.bounds(wid)
                DispatchQueue.main.async {
                    guard let self, let b, let m = self.windows[wid], m.floating, self.isShowing(m),
                          NSEvent.pressedMouseButtons & 1 == 0 else { return }
                    let r = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                    guard self.shown[wid] != r else { return }
                    self.shown[wid] = r
                    if wid == self.focused { self.updateBorder() }
                }
            }
            WindowManager.listQueue.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
        floatFollow = floatFollow.filter { windows[$0.key] != nil }
    }
    var floatFollow: [WindowID: [DispatchWorkItem]] = [:]

    fileprivate func handle(_ notification: String, element: AXUIElement, worker: AppWorker) {
        switch notification {
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            floatingCache = nil
            // Our own writes fire these too; a held left button means a user drag.
            let pressed = NSEvent.pressedMouseButtons & 1 != 0
            // Only a showing floating window's move or a drag matters; skip `_AXUIElementGetWindow`
            // on main during 120 Hz animations when floating windows live on hidden workspaces.
            guard pressed || windows.values.contains(where: { $0.floating && isShowing($0) }) else { return }
            guard let wid = windowID(of: element) else { return }
            if windows[wid]?.floating == true, !pressed { followFloating(wid) }
            if windows[wid]?.floating == true, wid != focused { refreshBorderOrder() }
            guard pressed, let m = windows[wid] else { return }
            // A button that happens to be down while a layout moves tiles isn't a drag.
            if !m.floating, !dragging.contains(wid), movedByUs(wid) { return }
            // An app resizing itself on mouseDown (e.g. clicking inside the window's interior)
            // isn't a user edge-resize drag: defer to `noteSelfChange` on mouse-up instead.
            // Check both the resting tile and the live WindowServer bounds so a fast edge drag
            // (>28 px before the first AX notification arrives) is still recognized as a drag.
            if !m.floating, !dragging.contains(wid), let tile = restingFrame(wid) {
                let live = SkyLight.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
                let onEdge = nearWindowEdge(tile) || (live.map { nearWindowEdge($0) } ?? false)
                if !onEdge {
                    if notification == kAXWindowResizedNotification
                        || live.map({ abs($0.width - tile.width) > 4 || abs($0.height - tile.height) > 4 }) == true {
                        pendingSelfCheck.insert(wid)
                        return
                    }
                }
            }
            // The border steps aside until mouse-up.
            if borderDragHold != wid { borderDragStarts(wid, now: wid == focused ? SkyLight.bounds(wid) : nil) }
            guard !m.floating, lastFrames[wid] != nil else { return }
            if dragging.insert(wid).inserted {
                syncFastMoveTracks()
                let wasComp = anims[wid]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(wid))
                anims[wid] = nil
                if wasComp { finishCompositorTransform(wid) }
                log("drag started: \(wid) \(name(wid))")
            }
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:   // a tab switch sends only MainWindowChanged
            // Whether the app is in front is asked on its queue: just after a focus change
            // the answer takes ~10 ms.
            worker.readFocused(andFront: true) { [weak self] res, front in
                if front {
                    self?.focusChanged(pid: worker.pid, result: res)
                } else if case .window(let wid) = res, self?.windows[wid] == nil {
                    self?.scheduleRescan(worker.pid)   // a background app switched windows (a tab)
                }
            }
            // A sheet coming up raises its window over the border, with no other event.
            if let f = focused, windows[f]?.pid == worker.pid { refreshBorderOrder() }
            checkOnScreen()
        case kAXSheetCreatedNotification:
            abortClosePopouts(for: worker.pid)
            if let f = focused, windows[f]?.pid == worker.pid { refreshBorderOrder() }
            scheduleRescan(worker.pid)
        case kAXWindowCreatedNotification:
            abortClosePopouts(for: worker.pid)
            let eventAt = nowNS()
            let alreadyInspecting = inspectInFlight.contains(worker.pid)
            inspectInFlight.insert(worker.pid)
            let prePlace = alreadyInspecting ? nil : predictNewWindowTile(for: worker)
            var specDisplay: CGDirectDisplayID? = nil
            // Early parallel neighbor placement (~60 ms sooner): when a reserved slot exists,
            // dispatch OTHER-app neighbors right now in parallel with `inspectCreated` (rolled
            // back cleanly in `adoptCreated` if the arriving window is a dialog/tab/routed away).
            if let pre = prePlace, !pre.otherAppNeighbors.isEmpty {
                syncFastMoveTracks()
                specDisplay = pre.displayID
                var byPid: [pid_t: [(WindowID, Rect)]] = [:]
                for n in pre.otherAppNeighbors {
                    if let existingAnim = anims.removeValue(forKey: n.wid), existingAnim.isCompositor {
                        finishCompositorTransform(n.wid)
                    }
                    lastFrames[n.wid] = n.rect
                    shown[n.wid] = n.rect
                    actualFrames[n.wid] = nil
                    framedAt[n.wid] = eventAt
                    landingSince[n.wid] = eventAt
                    byPid[n.pid, default: []].append((n.wid, n.rect))
                }
                BorderFollower.shared.setAnimating(Set(anims.keys))
                for (npid, batch) in byPid {
                    workers[npid]?.submit(batch, final: true)
                }
            }
            // Zero-hop synchronized arrival for EVERY new window: batched AX inspection plus
            // immediate pre-placement to the dry-run predicted tile on the very first AX turn.
            worker.inspectCreated(element, eventAt: eventAt, prePlace: prePlace) { [weak self] win, onScreen, ns, doneAt, detail in
                self?.inspectInFlight.remove(worker.pid)
                self?.adoptCreated(win, onScreen: onScreen, inspectNS: ns, doneAt: doneAt, inspectDetail: detail, eventAt: eventAt, worker: worker, speculativeDisplay: specDisplay)
            }
        case kAXUIElementDestroyedNotification:
            let at = nowNS()
            if let wid = elementIDs[element] ?? worker.cachedWindowID(for: element) ?? windowID(of: element) {
                closing[wid] = at
                // Only visible-window closes suppress focus-follow / new-window focus briefly.
                if let m = windows[wid], isShowing(m) { lastCloseAt = at }
            }
            scheduleRescan(worker.pid, delay: 0.010)
        default:
            scheduleRescan(worker.pid)
        }
    }
}

func fmt(_ r: Rect) -> String { "(\(Int(r.x)),\(Int(r.y)) \(Int(r.width))x\(Int(r.height)))" }

/// Global so the C callbacks can reach it.
@MainActor var manager: WindowManager!

private let axCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let worker = Unmanaged<AppWorker>.fromOpaque(refcon).takeUnretainedValue()
    // Observers run on the main run loop.
    let name = notification as String
    nonisolated(unsafe) let el = element
    MainActor.assumeIsolated { manager.handle(name, element: el, worker: worker) }
}

extension Rect {
    var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

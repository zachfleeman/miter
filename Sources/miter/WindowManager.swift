import AppKit
import ApplicationServices
import LayoutCore
import ConfigText

enum Command {
    case focus(Direction)
    case swap(Direction)
    case toggleSplit
    case toggleFloat
    case focusFloating            // toggle between tiles and floating windows
    case zoom                     // fill the display within gaps
    case fullscreen               // native macOS fullscreen
    case close
    case closeWindow(WindowID)
    case resize(pixels: Double, axis: Orientation?, window: WindowID?)
    case setFocusFollowsMouse(Bool)
    case switchWorkspace(Int)                       // 0-based
    case moveToWorkspace(Int, follow: Bool)
    case stepWorkspace(forward: Bool, skipEmpty: Bool)
    case lastWorkspace
    case setAnimate(Bool)
    case focusWindow(WindowID)
    case cycle(forward: Bool)
    case exec([String])
    case swallow                  // consume the key
    case focusDisplay(Direction)
    case cycleDisplay(forward: Bool)
    case focusDisplayIndex(Int)                     // 0: the main display, then left to right
    case moveToDisplay(Direction)                   // the focused window, to that display's workspace
    case moveWorkspaceToDisplay(Direction, wrap: Bool)
    case simulateDisplay(UInt32, on: Bool)          // tests: a display drops out and returns
    case cycleLayout
    case setLayout(LayoutMode)
    case toggleScratchpad
    case moveToScratchpad
    case toggleStack
    case join(Direction)
    case unjoin
    case newWindow(app: String, menu: String, item: String)
    case retile
    case reload
    case dump
    case doctor
    case openSettings
    case closeSettings
    case rule([String])
    case key([String])
    case snapshotSettings(pane: String, path: String)
    case setConfig(section: String, key: String, value: String)   // writes the config file
    case simulateScreen(Bool)    // tests: fake sleep/wake
    case simulateLock(Bool)      // tests: fake lock/unlock
    case simulateHang(Double)    // tests: the main thread stops answering for that long
    case simulateFault(String, Bool)   // tests: "space-hide" (hiding in our Space does nothing), "ax-batch" (batched AX reads refused)
    case quit

    /// Text form, for `miter ctl …`.
    init?(_ text: String) {
        let p = text.split(separator: " ").map(String.init)
        guard let head = p.first?.lowercased() else { return nil }
        func dir(_ i: Int) -> Direction? {
            guard p.count > i else { return nil }
            switch p[i].lowercased() {
            case "left", "l": return .left
            case "right", "r": return .right
            case "up", "u": return .up
            case "down", "d": return .down
            default: return nil
            }
        }
        switch head {
        case "focus":
            if p.count > 1, let wid = WindowID(p[1]) { self = .focusWindow(wid); break }
            guard let d = dir(1) else { return nil }
            self = .focus(d)
        case "swap": guard let d = dir(1) else { return nil }; self = .swap(d)
        case "togglesplit": self = .toggleSplit
        case "stack": self = .toggleStack
        case "display":     // display <direction>|next|prev
            if p.count > 1, p[1] == "next" || p[1] == "prev" { self = .cycleDisplay(forward: p[1] == "next"); break }
            if p.count > 1, p[1] == "main" { self = .focusDisplayIndex(0); break }
            if p.count > 1, let n = Int(p[1]) { self = .focusDisplayIndex(n); break }
            guard let d = dir(1) else { return nil }; self = .focusDisplay(d)
        case "todisplay": guard let d = dir(1) else { return nil }; self = .moveToDisplay(d)
        case "wsdisplay":   // wsdisplay <direction> [wrap]
            guard let d = dir(1) else { return nil }
            self = .moveWorkspaceToDisplay(d, wrap: p.count > 2 && p[2] == "wrap")
        case "simulate-display-off", "simulate-display-on":
            guard p.count > 1, let id = UInt32(p[1]) else { return nil }
            self = .simulateDisplay(id, on: head.hasSuffix("on"))
        case "layout":   // layout [dwindle|master]: cycle, or set
            switch p.count > 1 ? p[1] : "" {
            case "dwindle": self = .setLayout(.dwindle)
            case "master": self = .setLayout(.master)
            default: self = .cycleLayout
            }
        case "scratchpad": self = .toggleScratchpad
        case "toscratch": self = .moveToScratchpad
        case "join": guard let d = dir(1) else { return nil }; self = .join(d)
        case "unjoin": self = .unjoin
        case "float": self = .toggleFloat
        case "focusfloat": self = .focusFloating
        case "zoom": self = .zoom
        case "fullscreen": self = .fullscreen
        case "close":
            if p.count > 1, let wid = WindowID(p[1]) { self = .closeWindow(wid) } else { self = .close }
        case "resize":   // resize <px> [width|height] [wid]
            let px = p.count > 1 ? Double(p[1]) ?? 50 : 50
            let axis: Orientation? = p.count > 2 ? (p[2] == "height" ? .vertical : p[2] == "width" ? .horizontal : nil) : nil
            let wid = p.count > 3 ? WindowID(p[3]) : nil
            self = .resize(pixels: px, axis: axis, window: wid)
        case "ffm": self = .setFocusFollowsMouse(p.count > 1 && p[1] == "on")
        case "workspace":   // workspace <1-10>
            guard p.count > 1, let n = Int(p[1]) else { return nil }; self = .switchWorkspace(n - 1)
        case "move":        // move <1-10> [nofollow]
            guard p.count > 1, let n = Int(p[1]) else { return nil }
            self = .moveToWorkspace(n - 1, follow: !(p.count > 2 && p[2] == "nofollow"))
        case "nextws": self = .stepWorkspace(forward: true, skipEmpty: p.count > 1 && p[1] == "skip")
        case "prevws": self = .stepWorkspace(forward: false, skipEmpty: p.count > 1 && p[1] == "skip")
        case "lastws": self = .lastWorkspace
        case "animate": self = .setAnimate(p.count > 1 && p[1] == "on")
        case "next": self = .cycle(forward: true)
        case "prev": self = .cycle(forward: false)
        case "exec": guard p.count > 1 else { return nil }; self = .exec(Array(p.dropFirst()))
        case "newwindow":   // newwindow <app> [menu item…]
            guard p.count > 1 else { return nil }
            self = .newWindow(app: p[1], menu: "File", item: p.count > 2 ? p[2...].joined(separator: " ") : "New Window")
        case "retile": self = .retile
        case "reload": self = .reload
        case "dump": self = .dump
        case "doctor": self = .doctor
        case "rule": self = .rule(Array(p.dropFirst()))
        case "key": self = .key(Array(p.dropFirst()))
        case "settings":
            if p.count > 3, p[1] == "snapshot" { self = .snapshotSettings(pane: p[2], path: p[3]) }
            else { self = p.count > 1 && p[1] == "close" ? .closeSettings : .openSettings }
        case "set":         // set <section> <key> <value...>
            guard p.count > 3 else { return nil }
            self = .setConfig(section: p[1], key: p[2], value: p[3...].joined(separator: " "))
        case "simulate-sleep": self = .simulateScreen(true)
        case "simulate-wake": self = .simulateScreen(false)
        case "simulate-hang": guard p.count > 1, let s = Double(p[1]) else { return nil }; self = .simulateHang(s)
        case "simulate-fault": guard p.count > 2, ["space-hide", "ax-batch"].contains(p[1]), ["on", "off"].contains(p[2]) else { return nil }
            self = .simulateFault(p[1], p[2] == "on")
        case "simulate-lock": self = .simulateLock(true)
        case "simulate-unlock": self = .simulateLock(false)
        case "quit": self = .quit
        default: return nil
        }
    }
}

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
    private(set) var config: Config
    private(set) var workers: [pid_t: AppWorker] = [:]
    private(set) var windows: [WindowID: Managed] = [:]
    private var spaces: [CGDirectDisplayID: WorkspaceSet] = [:]
    /// `trees[d]` is display d's *active* workspace tree.
    @MainActor private struct ActiveTrees {
        unowned let wm: WindowManager
        subscript(d: CGDirectDisplayID) -> Dwindle? { wm.spaces[d]?.activeTree }
    }
    private var trees: ActiveTrees { ActiveTrees(wm: self) }
    private var suppressFollowUntil: UInt64 = 0   // ignore focus-driven switches until then
    /// When a window last closed: the app's next window activating then isn't a workspace switch.
    private var lastCloseAt: UInt64 = 0
    /// The window a close command asked its app to close, for a second or until it's gone.
    /// Its border goes at once (some apps take half a second to close a window) and it isn't
    /// focused again (an app that only hides it would show it again).
    private var closing: (wid: WindowID, at: UInt64)?
    private func isClosing(_ wid: WindowID) -> Bool {
        closing.map { $0.wid == wid && nowNS() &- $0.at < 1_000_000_000 } ?? false
    }
    private func askToClose(_ wid: WindowID, _ m: Managed) {
        lastCloseAt = nowNS()
        closing = (wid, lastCloseAt)
        workers[m.pid]?.close(wid)
        updateBorder()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) { [weak self] in
            // Still open (the app asked something first): its border is back.
            guard let self, self.closing?.wid == wid else { return }
            self.closing = nil
            self.updateBorder()
        }
    }
    private var zoomed: [CGDirectDisplayID: WindowID] = [:]
    private var displays: [Display] = []
    private var lastFrames: [WindowID: Rect] = [:]
    private var focused: WindowID? {
        didSet {
            // The border follows focus (updateBorder coalesces repeat calls).
            if focused != oldValue { updateBorder() }
            // Commands on an empty workspace act on the display focus was last on.
            guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad else { return }
            focusedDisplay = m.display
            if let set = spaces[m.display], m.workspace == set.active { set.lastFocused[m.workspace] = f }
            if m.floating { lastFloating = f } else { lastTile = f }
        }
    }
    private var lastFloating: WindowID?
    private var lastTile: WindowID?
    private var focusedDisplay: CGDirectDisplayID? {
        didSet { if focusedDisplay != oldValue { refreshBar() } }
    }
    /// Workspaces numbered once across displays, each on one display (config's mode, when
    /// there are at least as many workspaces as displays). See CLAUDE.md, Displays.
    private var global: Bool {
        config.globalWorkspaces && (spaces.values.map(\.count).min() ?? config.workspaceCount) >= max(1, displays.count)
    }
    /// The workspace in focus before the last switch (global mode's "last workspace").
    private var globalPrevious: Int?
    /// Saved places moved at start (two displays had the same workspace number).
    private var startMoves: [CGDirectDisplayID: [Int: (display: CGDirectDisplayID, workspace: Int)]] = [:]
    /// Tests: displays taken as unplugged.
    nonisolated(unsafe) static var simulatedOff = Set<CGDirectDisplayID>()
    private var pendingRescan = Set<pid_t>()
    /// Asleep, locked or displays changing: the on-screen list can't be trusted.
    private var screenAsleep = false
    private var settleUntil: UInt64 = 0
    private var screenUnreliable: Bool { screenAsleep || locked || nowNS() < settleUntil }
    /// The lock screen is up (AX lists nothing then; windows haven't closed).
    private var locked = false
    /// Apps whose unlisted windows were kept while asleep or locked (logged once per sleep).
    private var keptAsleep = Set<pid_t>()
    nonisolated(unsafe) static var simulatedLocked = false
    /// When the screen could first be trusted in this run; nil until then (started at the lock
    /// screen or with the display asleep). The start-up grace periods count from here, and
    /// nothing is saved before: the saved state is all that's known of the layout.
    private var trustedAt: UInt64?
    private var sinceTrusted: UInt64? { trustedAt.map { nowNS() > $0 ? nowNS() - $0 : 0 } }
    private static var displayAsleep: Bool { simulatedDark || CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    private var sessionLocked: Bool {
        WindowManager.simulatedLocked
            || CGSessionCopyCurrentDictionary().map { ($0 as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool ?? false } == true
    }
    /// loginwindow's own state (darwin notify keys any process can read, 14-22 µs): the shield
    /// window is up 64 ms after a lock, `screenIsLocked` 129 ms after, per its log (second research
    /// pass). Logged at every screen change, not used yet: never seen set on a real lock, and the
    /// shield goes up at display sleep too (counted as locked, it could outlast a wake).
    private static let lockShield = ["com.apple.sessionagent.shieldWindowIsShowing", "com.apple.sessionagent.screenIsLocked"].map(NotifyState.init)
    private var mouseRejected: (wid: WindowID, at: UInt64)?
    static let screenWideOverlayOwners: Set<String> = ["Notification Center", "Siri"]
    private let covers = ParkingCovers()
    private var dragging = Set<WindowID>()
    private lazy var border: Border? = makeBorder()
    private func makeBorder() -> Border? {
        config.border ? Border(width: config.borderWidth, radius: config.borderRadius, colors: config.borderColors, angle: config.borderAngle, ordered: WindowManager.bordersOrdered) : nil
    }
    static let scratchpad = -1              // Managed.workspace of scratchpad windows
    /// Minimum sizes learned from windows that refused to shrink.
    private var minSizes: [WindowID: MinSize] = [:]
    /// The last minimum learned per app (bundle id): a new window starts from it, unchecked.
    private var appMinSizes: [String: MinSize] = [:]
    /// Windows whose minimum is only supposed (their app's, or one a resize ran into):
    /// checked the first time it shapes the layout (`checkMinimums`).
    private var unchecked: Set<WindowID> = []
    /// A resize held by minimum sizes, repeated if a check finds one of them gone.
    private var heldResize: (wid: WindowID, px: Double, axis: Orientation?, at: UInt64)?
    /// Where tiles rest when that isn't their tile (a size the app wouldn't take).
    private var actualFrames: [WindowID: Rect] = [:]
    /// The last frame each such tile was asked for and where it rested: asked for that size
    /// again, it is expected to rest the same way (until the worker says).
    private var restedAs: [WindowID: (asked: Rect, actual: Rect)] = [:]
    private var askedAt: [WindowID: UInt64] = [:]     // when each window was last asked for less
    private var framedAt: [WindowID: UInt64] = [:]    // when each tile's frame last changed (or was put back)
    /// Parked floating windows' frames to come back to, saved at once (a crash mustn't strand them).
    private var parkedFrames: [WindowID: SavedState.ParkedFrame] = [:]
    private var corners: [WindowID: CGFloat] = [:]
    private var fullscreenHome: [WindowID: (display: CGDirectDisplayID, workspace: Int, spot: Dwindle.Spot?, pid: pid_t)] = [:]
    private var scratchVisible = false   // scratchpad windows are showing
    private var lastBlocker = ""
    private var lastBlockerLogged: UInt64 = 0

    // Animation. `shown` is the frame last sent to each window, so a new
    // animation starts where the window visibly is.
    private struct Anim { var from: Rect; var to: Rect; var start: UInt64; let pid: pid_t }
    private var anims: [WindowID: Anim] = [:]
    private var shown: [WindowID: Rect] = [:]
    private var openedAt: [WindowID: Rect] = [:]   // first frame of a new window
    private var ticker: DispatchSourceTimer?
    private var curve: CubicBezier { config.animationCurve }

    /// Apps slower than this (ms per resize) resize once instead of animating.
    static let slowResizeMs = 30.0

    // Tiles reserved for windows the daemon asked apps to open, by bundle id.
    // Placeholder ids sit above real window ids.
    private struct Slot { let id: WindowID; let display: CGDirectDisplayID }
    private var slots: [String: [Slot]] = [:]
    private var nextPlaceholder: WindowID = 0xFFFF_0000
    var onConfigReload: ((Config) -> Void)?
    /// Tiling stopped (Accessibility permission off) or resumed.
    var onTilingChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onCloseSettings: (() -> Void)?
    var onRule: (([String]) -> Void)?
    var onKey: (([String]) -> Void)?
    var onSnapshotSettings: ((String, String) -> Void)?
    /// Modification time and size of the config file as last loaded.
    private var configStamp: Config.Stamp?
    private var configWatch: FileWatcher?

    /// Reloads when the config file changes (file-system events, no polling).
    private func watchConfig() {
        configStamp = Config.stamp(config.file)
        configWatch = FileWatcher(path: config.file) { [weak self] in
            guard let self, self.config.hotReload else { return }
            let now = Config.stamp(self.config.file)
            guard now != self.configStamp else { return }
            self.configStamp = now
            self.log("config file changed: reloading")
            self.run(.reload)
        }
    }
    /// Called off the hot path with the active workspace and the non-empty ones.
    var onBarChanged: ((StatusBar.State) -> Void)?
    /// The previous run's saved state (read-only).
    private let restored = SavedState.load()
    private var savePending = false
    let verbose: Bool

    init(config: Config, verbose: Bool) {
        self.config = config
        self.verbose = verbose
    }

    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    func log(_ s: @autoclosure () -> String) {
        guard verbose else { return }
        print(String(format: "[%.1f] ", Double(nowNS()) / 1e6) + WindowManager.clock.string(from: Date()) + " " + s())
        fflush(stdout)
    }

    // MARK: Startup

    func start() {
        if hidesInSpace {
            // 10 s (tests: scaled with the grace periods).
            let counter = hiddenCount
            SpaceHider.shared.startWatchdog(seconds: 10 * WindowManager.graceScale) { counter.load() > 0 }
        }
        BorderFollower.shared.onResized = { [weak self] wid in MainActor.assumeIsolated { self?.followedResized(wid) } }
        BorderFollower.shared.onReordered = { [weak self] wid in
            MainActor.assumeIsolated { if wid == self?.focused { self?.recutBorder() } }
        }
        if WindowManager.bordersFollow, config.border { BorderFollower.shared.start() }
        displays = WindowManager.readDisplays()
        for d in displays {
            let set = newWorkspaceSet()
            if let a = restored.active[String(d.id)] { set.activate(a) }
            spaces[d.id] = set
        }
        restoreLayouts()
        if global { fixWorkspaces(atStart: true) }
        covers.prepare(displays: displays) { [unowned self] d in self.leftCorner(d) }
        log("displays: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        for d in displays { adoptHome(d.id) }

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated { if let a = NSRunningApplication(processIdentifier: p) { self?.addApp(a, launching: true) } }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated { self?.removeApp(p) }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let p = WindowManager.pid(n) else { return }
            MainActor.assumeIsolated {
                // An app missed at launch (not a regular app yet then) is adopted when it activates.
                if self?.workers[p] == nil, let a = NSRunningApplication(processIdentifier: p) { self?.addApp(a) }
                self?.refreshFocus(pid: p); self?.checkOnScreen(); self?.refreshBorderHoles()
            }
        }
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let p = WindowManager.pid(n) else { return }
                MainActor.assumeIsolated { self?.scheduleRescan(p) }
            }
        }
        // Space switches (native fullscreen) change which windows AX lists.
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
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
        // The border hides while Miter (Settings) is active.
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateBorder() }
            }
        }
    }

    nonisolated private static func pid(_ n: Notification) -> pid_t? {
        (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
    }

    // MARK: Apps & windows

    private func addApp(_ app: NSRunningApplication, launching: Bool = false) {
        let pid = app.processIdentifier
        guard pid != getpid(), workers[pid] == nil, !app.isTerminated else { return }
        guard app.activationPolicy == .regular else {
            // Some apps (Shapr3D) become regular a moment after launch: look again.
            if launching {
                for delay in [0.5, 1.5, 4.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.addApp(app) }
                }
            }
            return
        }
        let launchedSince = nowNS() - startedAt > 2_000_000_000   // launched while miter runs
        if launchedSince { log("+ app \(app.localizedName ?? "?") (\(pid))") }
        let worker = AppWorker(app: app)
        // Launching apps can make windows ordinary late, with no event: rescan.
        if launchedSince {
            for delay in [1.0, 2.5, 5.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.rescan(app.processIdentifier) }
            }
        }
        worker.onMinSize = { [weak self] wid, w, h in
            DispatchQueue.main.async { self?.learnMinSize(wid, width: w, height: h) }
        }
        worker.onLanded = { [weak self] wid, asked, actual in
            DispatchQueue.main.async { self?.landed(wid, asked: asked, actual: actual) }
        }
        workers[pid] = worker
        installObserver(worker)
        rescan(pid)
    }

    private func screenChanged(_ what: String, asleep: Bool) {
        // Which lock signals say what, at each change: loginwindow's keys haven't been seen set yet.
        let session = CGSessionCopyCurrentDictionary().map { ($0 as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool ?? false } == true
        log("screen: \(what) (session locked \(session ? 1 : 0), " + WindowManager.lockShield.map {
            "\($0.name.replacingOccurrences(of: "com.apple.sessionagent.", with: "")) \($0.isSet ? 1 : 0)" }.joined(separator: ", ") + ")")
        if what.hasSuffix("screenIsLocked") || what == "simulated lock" { locked = true }
        if what.hasSuffix("screenIsUnlocked") || what == "simulated unlock" { locked = false }
        if asleep { screenAsleep = true; return }
        // Any wake while the lock screen is up (DidWake and ScreensDidWake both come then):
        // stay asleep until it's unlocked.
        if sessionLocked { locked = true; screenAsleep = true; return }
        locked = false
        guard screenAsleep else { return }
        screenAsleep = false
        keptAsleep = []
        settleUntil = nowNS() + 3_000_000_000
        if trustedAt == nil, !noDesktop { trustedAt = settleUntil }      // (else: when a desktop shows)
        // Rescan once things settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            guard let self, !self.screenUnreliable else { return }
            self.log("screen back: rescanning all apps")
            for pid in self.workers.keys { self.scheduleRescan(pid) }
        }
    }

    private func removeApp(_ pid: pid_t) {
        guard let worker = workers.removeValue(forKey: pid) else { return }
        if let obs = worker.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        removeWindows(windows.filter { $0.value.pid == pid }.map(\.key), why: "app quit")
    }

    func scheduleRescan(_ pid: pid_t) {
        // Coalesce bursts of notifications into one rescan.
        guard pendingRescan.insert(pid).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.pendingRescan.remove(pid)
            self?.rescan(pid)
        }
    }

    private func rescan(_ pid: pid_t) {
        guard let worker = workers[pid] else { return }
        let hidden = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
        worker.discover { [weak self] found, appFocused, skipped, stuck in
            guard let self, self.workers[pid] != nil else { return }
            let onScreen = WindowManager.onScreenWindowIDs()
            // Dialogs count only while on screen (some apps keep closed windows as hidden dialogs).
            var skipped = skipped
            let found = found?.filter { w in
                if w.dialog, !onScreen.contains(w.wid),
                   !(self.windows[w.wid] != nil && (self.screenUnreliable || self.away)) { skipped[w.wid] = "hidden dialog (\(WindowManager.serverState(w.wid)))"; return false }
                return true
            }
            let mine = self.windows.filter { $0.value.pid == pid }
            // Should be showing but isn't on screen: closed or hidden, whatever AX says.
            let scannedAt = nowNS(), shownAt = self.spaceShownAt
            let arriving = { (w: WindowID) -> Bool in if let t = shownAt[w] { return scannedAt &- t < 800_000_000 }; return false }
            let vanished = self.away || self.screenUnreliable ? [] : Set(mine.filter { !onScreen.contains($0.key) && self.isShowing($0.value) && !arriving($0.key) }.map(\.key))
            guard let found else {
                // App didn't answer: keep its windows (except ones off screen) and retry.
                if !vanished.isEmpty { self.removeWindows(Array(vanished), why: "left the screen; app not answering") }
                self.retry(pid, "\(worker.name) not responding; keeping its windows")
                return
            }
            let listed = Set(found.map(\.wid))
            let unlisted = hidden ? [] : mine.keys.filter { !listed.contains($0) && skipped[$0] == nil && !stuck.contains($0) }
            // A window of this app on screen that its AX list doesn't have yet (an Electron app
            // still building its AX tree): look again, for up to 10 s per window.
            let now = nowNS()
            let unseen = WindowManager.onScreenWindows().filter { wid, p in
                p == pid && !listed.contains(wid) && skipped[wid] == nil && self.windows[wid] == nil
            }.map(\.key)
            self.unlistedSince = self.unlistedSince.filter { now - $0.value < 60_000_000_000 }
            for wid in unseen where self.unlistedSince[wid] == nil { self.unlistedSince[wid] = now }
            let waiting = unseen.filter { now - (self.unlistedSince[$0] ?? now) < 10_000_000_000 }
            // Native fullscreen by the green button (or the app): remember the tile so
            // the window comes back to it, as the fullscreen command does.
            // It usually leaves the AX list first (and is removed), so use the tile it just left.
            for (wid, why) in skipped where why.hasSuffix(" fullscreen") && self.fullscreenHome[wid] == nil {
                if let m = self.windows[wid] {
                    self.fullscreenHome[wid] = (m.display, m.workspace, self.spaces[m.display]?.trees[m.workspace].spot(of: wid), pid)
                } else if let left = self.leftTiles[wid], nowNS() - left.at < 30_000_000_000 {
                    self.fullscreenHome[wid] = (left.home.display, left.home.workspace, left.home.spot, pid)
                } else { continue }
                self.log("  window \(wid) went fullscreen; its tile is kept for its return")
                self.stateChanged()
            }
            for (wid, why) in skipped where self.loggedSkips[wid] != why && why != "closed" {
                self.loggedSkips[wid] = why
                self.log("  \(worker.name): not tiling window \(wid) (\(why))")
            }
            if !unlisted.isEmpty, self.away {
                // Another Space is showing: the desktop's windows are just out of sight.
                self.sync(worker: worker, found: found, keep: Set(unlisted).intersection(WindowManager.existingWindowIDs()).union(stuck))
                return
            }
            // Still on screen but missing from AX: an AX glitch, not a close. Keep them
            // and timed-out windows, unless they've left the screen.
            // Asleep or at the lock screen, AX and the WindowServer can both list nothing: nothing closed.
            let glitched = self.screenAsleep || self.locked ? Set(unlisted)
                : Set(unlisted).intersection(self.screenUnreliable ? WindowManager.existingWindowIDs() : onScreen)
            if self.screenAsleep || self.locked, !unlisted.isEmpty, self.keptAsleep.insert(pid).inserted {
                self.log("  \(worker.name): \(unlisted.count) window(s) not listed while \(self.locked ? "locked" : "asleep"): kept (session locked \(self.sessionLocked))")
            }
            let keep = glitched.union(stuck.subtracting(vanished))
            self.sync(worker: worker, found: hidden ? [] : found, keep: keep)
            // At the lock screen, or with another Space showing, it lists nothing: that doesn't count.
            if !self.screenUnreliable, !self.away { self.scannedSinceStart.insert(pid) }
            if !glitched.isEmpty {
                if !AXIsProcessTrusted() { self.onTilingChanged?(false) }
                self.retry(pid, "\(worker.name): AX didn't list \(glitched.count) window(s) that are still on screen; keeping them"
                    + (AXIsProcessTrusted() ? "" : " (Accessibility permission is off)"))
            } else if !stuck.isEmpty {
                self.retry(pid, "\(worker.name): \(stuck.count) window(s) didn't answer in time; leaving them as they are")
            } else if !waiting.isEmpty {
                self.retry(pid, "\(worker.name): \(waiting.count) window(s) on screen aren't in its AX list yet")
            } else if self.axRetry.removeValue(forKey: pid) != nil {
                // AX recovered: an observer made while it was broken may never fire.
                self.log("  \(worker.name): AX is back; listening again")
                if AXIsProcessTrusted() { self.onTilingChanged?(true) }
                if let obs = worker.observer {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                }
                self.installObserver(worker)
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let appFocused,
               self.windows[appFocused] != nil {
                self.focused = appFocused
            }
        }
    }

    private var loggedSkips: [WindowID: String] = [:]
    /// Windows that left during this run. If they reappear they're new windows,
    /// not put back in their saved place.
    private var leftThisRun = Set<WindowID>()
    /// Tests (`--test --grace-scale 0.25`) run the start-up waits shorter: the same logic, less waiting.
    static let graceScale: Double = {
        let a = CommandLine.arguments
        guard a.contains("--test"), let i = a.firstIndex(of: "--grace-scale"), i + 1 < a.count,
              let v = Double(a[i + 1]), v > 0, v <= 1 else { return 1 }
        return v
    }()
    private static let startupGrace = UInt64(15e9 * graceScale)
    private var starting: Bool { sinceTrusted.map { $0 < WindowManager.startupGrace } ?? true }
    /// Apps whose windows have been listed since start. One that's busy at start (Xcode
    /// opening a project) keeps its saved places until it answers, up to a minute.
    private var scannedSinceStart = Set<pid_t>()
    private static let restoreGrace = UInt64(60e9 * graceScale)
    private func stillRestoring(_ pid: pid_t) -> Bool {
        starting || (!scannedSinceStart.contains(pid) && (sinceTrusted ?? 0) < WindowManager.restoreGrace)
    }

    private func savedPlace(_ wid: WindowID, pid: pid_t) -> SavedState.Place? {
        guard stillRestoring(pid), !leftThisRun.contains(wid), var p = restored.place(of: wid, pid: pid) else { return nil }
        if let to = startMoves[p.display]?[p.workspace] { p.display = to.display; p.workspace = to.workspace }
        return p
    }
    private let startedAt = nowNS()

    private func isShowing(_ m: Managed) -> Bool {
        m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
    }

    /// Schedules one rescan per app, backing off 0.25 → 16 s; logs once per episode.
    private func retry(_ pid: pid_t, _ reason: String) {
        guard !retryPending.contains(pid) else { return }
        if axRetry[pid] == nil { log("  \(reason), retrying") }
        let delay = axRetry[pid].map { min(16, $0 * 2) } ?? 0.25   // a briefly busy app is back soon
        axRetry[pid] = delay
        retryPending.insert(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.retryPending.remove(pid)
            self?.rescan(pid)
        }
    }
    private var retryPending = Set<pid_t>()
    /// When an on-screen window was first missing from its app's AX list.
    private var unlistedSince: [WindowID: UInt64] = [:]

    /// Current retry delay (s) per app.
    private var axRetry: [pid_t: Double] = [:]

    /// The desktop Spaces miter manages. Another Space showing (a fullscreen app)
    /// means `away`: AX then leaves out the desktop's windows.
    private var homeSpaces = Set<UInt64>()
    /// Each display's desktop Space (where windows hidden in a Space of ours come back to).
    private var homeSpaceOf: [CGDirectDisplayID: UInt64] = [:]

    // MARK: Hiding in a Space of our own (SpaceHider)

    /// Workspaces that aren't showing put their windows in a Space of ours (`hide_in_space`, or
    /// --hide-in-space), not at a display corner; corner parking is the fallback for any window
    /// the operation doesn't take.
    private lazy var hidesInSpace: Bool = (config.hideInSpace || CommandLine.arguments.contains("--hide-in-space"))
        && SpaceHider.shared.available
    private var spaceHidden = Set<WindowID>() { didSet { hiddenCount.set(spaceHidden.count) } }
    /// `spaceHidden.count`, readable off main (the watchdog).
    private let hiddenCount = AtomicCount()
    /// When a window was put back on screen: scans don't take it for closed while it arrives.
    private var spaceShownAt: [WindowID: UInt64] = [:]
    private var pendingHide = Set<WindowID>()
    private var pendingShow: [UInt64: Set<WindowID>] = [:]
    private var spaceFlushQueued = false

    /// The Space a display's windows come back to: its home desktop.
    private func homeSpace(_ d: CGDirectDisplayID) -> UInt64 {
        if let h = homeSpaceOf[d] { return h }       // not another macOS desktop the user switched to
        if let s = SkyLight.currentSpaces([d]).first, SkyLight.isDesktop(s) { return s }
        return SkyLight.currentSpaces([d]).first ?? 0
    }

    private func forgetSpaceState(_ wid: WindowID) {
        for d in Array(revealPending.keys) { revealPending[d]?.remove(wid) }
        for d in Array(revealReady.keys) { revealReady[d]?.remove(wid) }
        foundAt[wid] = nil
        for d in Array(heldHides.keys) { heldHides[d]?.remove(wid) }
    }

    private func hideInSpace(_ wid: WindowID) {
        spaceHidden.insert(wid)
        pendingHide.insert(wid)
        for k in pendingShow.keys { pendingShow[k]?.remove(wid) }
        queueSpaceFlush()
    }

    /// Back on screen, if it was hidden in our Space; true if it was.
    @discardableResult
    private func revealFromSpace(_ wid: WindowID) -> Bool {
        guard let m = windows[wid], spaceHidden.remove(wid) != nil else { return false }
        pendingHide.remove(wid)
        pendingShow[homeSpace(m.display), default: []].insert(wid)
        spaceShownAt[wid] = nowNS()
        queueSpaceFlush()
        return true
    }

    /// Revealed once their new frame has landed, per display; a switch holds its outgoing windows
    /// (`heldHides`) until these are back, so the two go in one flush.
    private var revealPending: [CGDirectDisplayID: Set<WindowID>] = [:]
    /// Ready to come back, held so a display's incoming windows all show in one flush.
    private var revealReady: [CGDirectDisplayID: Set<WindowID>] = [:]
    private var heldHides: [CGDirectDisplayID: Set<WindowID>] = [:]
    /// Where a window was when Miter took it: what a reveal waits for it to leave, before any
    /// frame of ours (one restored onto a hidden workspace at start).
    private var foundAt: [WindowID: Rect] = [:]

    /// Frames written for windows waiting to come back: back now if their workspace still shows
    /// (a switch since may have hidden it again).
    private func revealLanded(_ wids: [WindowID]) {
        var touched = Set<CGDirectDisplayID>()
        for wid in wids {
            guard let m = windows[wid] else { continue }
            touched.insert(m.display)
            revealPending[m.display]?.remove(wid)
            revealReady[m.display, default: []].insert(wid)
        }
        // The last of a display's windows is in: all of them come back, and the outgoing go, at once.
        for d in touched where revealPending[d]?.isEmpty ?? true { releaseHeld(d) }
        flushSpaces()
        updateBorder()
    }

    /// Nothing waits on `d` any more: the incoming windows held for it come back, and the
    /// outgoing ones a switch held back (still not showing) go, in the same flush.
    private func releaseHeld(_ d: CGDirectDisplayID) {
        revealPending[d] = nil
        for wid in revealReady.removeValue(forKey: d) ?? [] {
            if let m = windows[wid], isShowing(m), spaceHidden.contains(wid) { revealFromSpace(wid) }
        }
        guard let held = heldHides.removeValue(forKey: d) else { return }
        for wid in held { if let m = windows[wid], !isShowing(m), !spaceHidden.contains(wid) { hide(wid) } }
    }

    /// Windows that are showing now on `which` and still hidden in our Space.
    private func revealCandidates(on which: Set<CGDirectDisplayID>) -> Set<WindowID> {
        guard hidesInSpace, !spaceHidden.isEmpty else { return [] }
        return spaceHidden.filter { w in windows[w].map { which.contains($0.display) && isShowing($0) } ?? false }
    }

    private func queueSpaceFlush() {
        guard !spaceFlushQueued else { return }
        spaceFlushQueued = true
        DispatchQueue.main.async { [weak self] in self?.flushSpaces() }
    }

    /// One operation for everything hidden in this turn, one per Space for everything shown.
    private func flushSpaces() {
        spaceFlushQueued = false
        // Show first: between the two operations a frame may have both workspaces, never neither.
        for (sid, wids) in pendingShow where !wids.isEmpty { SpaceHider.shared.show(wids.map { CGWindowID($0) }, on: sid) }
        pendingShow = [:]
        if !pendingHide.isEmpty {
            let wids = Array(pendingHide)
            pendingHide = []
            SpaceHider.shared.hide(wids.map { CGWindowID($0) })
            verifyHidden(wids)
        }
    }

    /// A window the operation didn't take (still on screen 150 ms later) is parked instead.
    private func verifyHidden(_ wids: [WindowID]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            WindowManager.listQueue.async {
                let on = Set(WindowManager.onScreenWindows().keys)
                DispatchQueue.main.async {
                    guard let self else { return }
                    let missed = wids.filter { self.spaceHidden.contains($0) && on.contains($0) }
                    guard !missed.isEmpty else { return }
                    self.log("  \(missed.count) window(s) didn't go into the hidden Space: parked at a corner instead")
                    for wid in missed { self.spaceHidden.remove(wid); self.park(wid) }
                    if missed.count == wids.count, wids.count > 1 {
                        // None went: the operation doesn't work here (an update?). Corners from now on.
                        self.log("  hiding in a Space of ours isn't working: parking at corners for the rest of this run")
                        self.hidesInSpace = false
                        let stillHidden = Array(self.spaceHidden)
                        for (wid, m) in self.windows where !self.isShowing(m) { self.park(wid) }   // lands while hidden
                        // Out of our Space once those writes are in: they come back at the corner, not in view.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                            guard let self else { return }
                            for wid in stillHidden { self.revealFromSpace(wid) }
                            self.flushSpaces()
                        }
                    }
                    self.updateCovers()
                }
            }
        }
    }
    private var away: Bool { !SkyLight.currentSpaces(displays.map(\.id)).isSubset(of: homeSpaces) }
    private func awayOn(_ d: CGDirectDisplayID) -> Bool { !SkyLight.currentSpaces([d]).isSubset(of: homeSpaces) }
    /// No display shows its desktop.
    private var noDesktop: Bool { !displays.isEmpty && displays.allSatisfy { awayOn($0.id) } }
    /// Displays whose desktop isn't known yet: a fullscreen app's Space was showing there when
    /// Miter started (or the display arrived).
    private var homeless = Set<CGDirectDisplayID>()

    /// Takes the Space `d` shows as its desktop, if it is one; else the first one it shows later.
    private func adoptHome(_ d: CGDirectDisplayID) {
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
    @discardableResult private func desktopMayBeBack() -> Bool {
        for d in displays where homeless.contains(d.id) { adoptHome(d.id) }
        guard trustedAt == nil, !screenUnreliable, !noDesktop else { return false }
        trustedAt = nowNS()
        log("the desktop is showing: looking for the saved layout's windows")
        return true
    }

    /// A test daemon (`--test`) closes only windows opened while it runs and test programs'
    /// own (those beside an `--allow-exec` program): never one the user had open.
    private func mayClose(_ wid: WindowID, _ m: Managed) -> Bool {
        guard WindowManager.testDaemon, openBefore.contains(wid) else { return true }
        guard let exe = NSRunningApplication(processIdentifier: m.pid)?.executableURL?.resolvingSymlinksInPath().path else { return false }
        return WindowManager.testDirs.contains { exe.hasPrefix($0) }
    }
    private static let testDaemon = CommandLine.arguments.contains("--test")
    private static let testDirs: [String] = zip(CommandLine.arguments, CommandLine.arguments.dropFirst())
        .filter { $0.0 == "--allow-exec" }
        .map { URL(fileURLWithPath: $0.1).resolvingSymlinksInPath().deletingLastPathComponent().path + "/" }
    private let openBefore: Set<WindowID> = testDaemon ? existingWindowIDs() : []

    /// App windows (see `appLayers`) that exist at all (on any Space, minimised too).
    nonisolated static func existingWindowIDs() -> Set<WindowID> {
        if simulatedDark { return [] }      // as the WindowServer listed at a lock-screen wake (2026-12-18)
        let list = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { w in
            appLayers.contains(w[kCGWindowLayer as String] as? Int ?? -1) ? (w[kCGWindowNumber as String] as? WindowID) : nil
        })
    }

    /// Tests: empty the on-screen list, as a real sleep does.
    nonisolated(unsafe) static var simulatedDark = false

    /// What the WindowServer says about a window, for the log: on screen or not, level, alpha.
    nonisolated static func serverState(_ wid: WindowID) -> String {
        guard let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first else { return "WindowServer: no such window" }
        let on = (w[kCGWindowIsOnscreen as String] as? Bool) == true
        return "WindowServer: \(on ? "on screen" : "off screen"), layer \(w[kCGWindowLayer as String] as? Int ?? -1), alpha \(w[kCGWindowAlpha as String] as? Double ?? -1)"
    }

    nonisolated static func onScreenWindowIDs() -> Set<WindowID> {
        Set(onScreenWindows().keys)          // (empty while simulated dark)
    }

    /// App window levels: normal, floating, modal panel (wxWidgets apps like Bambu Studio
    /// show dialogs at the modal panel level).
    nonisolated private static let appLayers: Set<Int> = [0, 3, 8]

    private func sync(worker: AppWorker, found: [DiscoveredWindow], keep: Set<WindowID> = []) {
        let pid = worker.pid
        let current = Set(windows.filter { $0.value.pid == pid }.map(\.key))
        var touched = Set<CGDirectDisplayID>()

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

        for w in found where !current.contains(w.wid) && !tabbedNew.contains(w.wid) {
            let display = displayFor(w.frame)
            let ruled = config.appRules.contains {
                $0.floating && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title)
            }
            let floating = !w.resizable || ruled || w.dialog || savedPlace(w.wid, pid: pid)?.floating == true   // floated by hand before a restart
            // Seen before a restart: back to its saved workspace.
            var home = display
            var workspace = spaces[display.id]?.active ?? 0
            // Shared workspaces: a new window opens on the display in use, wherever its app put it.
            if global, !floating, nowNS() - startedAt > 2_000_000_000, let fd = focusedDisplay, fd != display.id,
               let d = displays.first(where: { $0.id == fd }) {
                home = d
                workspace = spaces[fd]?.active ?? 0
            }
            if let place = savedPlace(w.wid, pid: pid), let d = displays.first(where: { $0.id == place.display }),
               let set = spaces[d.id], (0..<set.count).contains(place.workspace) {
                home = d
                workspace = place.workspace
            }
            var spot: Dwindle.Spot?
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
            }
            // A new window of an app with a workspace rule opens there.
            var rule: AppRule?
            if savedPlace(w.wid, pid: pid) == nil, inTree == nil, spot == nil, let set = spaces[home.id],
               let r = config.appRules.first(where: { $0.workspace != nil && $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title) }) {
                rule = r
                workspace = min(r.workspace!, set.count - 1)
                if global, let t = displays.first(where: { $0.id == workspaceMap().target(workspace, from: home.id) }) { home = t }
                if workspace != set.active, let bid = worker.bundleID, let slot = takeSlot(bid) {
                    spaces[slot.display]?.remove(slot.id)            // its reserved tile here goes unused
                    touched.insert(slot.display)
                }
            }
            if let place = savedPlace(w.wid, pid: pid), place.workspace == WindowManager.scratchpad {
                // It was in the scratchpad: still there, still hidden.
                windows[w.wid] = Managed(pid: pid, display: home.id, floating: true, workspace: WindowManager.scratchpad)
                hide(w.wid)
                log("+ window \(w.wid) \(worker.name) back in the scratchpad")
                continue
            }
            windows[w.wid] = Managed(pid: pid, display: home.id, floating: floating, workspace: workspace)
            foundAt[w.wid] = w.frame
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
            if floating, isOffscreen(w.frame), savedPlace(w.wid, pid: pid) != nil,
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
            if rule?.focus == true {
                let wid = w.wid
                DispatchQueue.main.async { [weak self] in self?.focus(wid) }
            } else if floating, nowNS() - startedAt > 1_000_000_000, let m = windows[w.wid], isShowing(m),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                // A background app's new floating window lands behind the focused app:
                // focus it.
                let wid = w.wid
                log("  window \(wid) opened in the background: focusing it")
                DispatchQueue.main.async { [weak self] in self?.focus(wid) }
            }
            if floating, let bid = worker.bundleID, let slot = takeSlot(bid) {
                // Floating after all: free the reserved tile.
                spaces[slot.display]?.remove(slot.id)
                touched.insert(slot.display)
                if isOffscreen(w.frame) { recenter(w.wid, pid: pid, frame: w.frame) }
            } else if !floating, let bid = worker.bundleID, let slot = takeSlot(bid) {
                // Fill the tile reserved when the daemon asked for this window.
                trees[slot.display]?.swap(slot.id, w.wid)
                windows[w.wid]?.display = slot.display
                log("  window \(w.wid) took its reserved slot")
                touched.insert(slot.display)
            } else if !floating, inTree != nil {
                touched.insert(home.id)                                // its tile was restored
            } else if !floating {
                // `home`: where it was saved, if it was (else where it is now);
                // `spot`: the exact tile it left (fullscreen), if that still fits.
                if !(spot.map { trees[home.id]?.insert(w.wid, at: $0) ?? false } ?? false) {
                    trees[home.id]?.insert(w.wid, splitting: focused, in: home.visible, gap: config.innerGap)
                }
                touched.insert(home.id)
            } else if isOffscreen(w.frame) {
                // Left off-screen (e.g. after a crash): back where it was if known, else centred.
                if parkedFrames[w.wid] != nil, let m = windows[w.wid] { unpark(w.wid, m) }
                else { recenter(w.wid, pid: pid, frame: w.frame) }
            }
            log("+ window \(w.wid) \(worker.name) \(floating ? (ruled ? "floating (rule)" : "floating") : "tiled")")
        }
        // A tile that left its place with no write of ours (an app restoring its own frame as
        // it launches): written again. Not during a drag, nor more than once a second.
        if NSEvent.pressedMouseButtons == 0, !away, !screenUnreliable {
            let now = nowNS()
            for w in found where current.contains(w.wid) {
                guard let m = windows[w.wid], !m.floating, isShowing(m), anims[w.wid] == nil, !dragging.contains(w.wid),
                      let rest = restingFrame(w.wid), let since = framedAt[w.wid], now &- since > 1_000_000_000,
                      abs(w.frame.x - rest.x) > 4 || abs(w.frame.y - rest.y) > 4
                        || abs(w.frame.width - rest.width) > 4 || abs(w.frame.height - rest.height) > 4 else { continue }
                framedAt[w.wid] = now
                log("  \(w.wid) \(worker.name) left its tile by itself (\(Int(w.frame.x)),\(Int(w.frame.y)) \(Int(w.frame.width))x\(Int(w.frame.height))); putting it back")
                worker.invalidate(w.wid)
                touched.insert(m.display)
            }
        }
        // A minimum the app published after the window was taken: laid out around now.
        for w in found where current.contains(w.wid) {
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
        if found.contains(where: { !current.contains($0.wid) }) || !gone.isEmpty { refreshBorderHoles() }   // a window came or went
        layout(touched)
        if !found.isEmpty || !gone.isEmpty { stateChanged() }
    }

    /// Whether `wid` was last at `frame` (a new tab window takes its tab group's frame).
    private func sameFrame(_ wid: WindowID, _ frame: Rect) -> Bool {
        func near(_ r: Rect) -> Bool {
            abs(r.x - frame.x) <= 6 && abs(r.y - frame.y) <= 6 && abs(r.width - frame.width) <= 6 && abs(r.height - frame.height) <= 6
        }
        // Target, last shown or actual: a window mid-animation or snapped to cells may be at any.
        return [lastFrames[wid], shown[wid], SkyLight.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }]
            .contains { $0.map(near) ?? false }
    }

    /// `new` takes `old`'s place everywhere: tile, workspace, zoom, focus, learned size.
    private func replaceWindow(_ old: WindowID, with new: WindowID, worker: AppWorker) {
        guard let m = windows.removeValue(forKey: old) else { return }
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
        actualFrames[old] = nil
        restedAs[old] = nil
        if let r = parkedFrames.removeValue(forKey: old) { parkedFrames[new] = r }
        openedAt[old] = nil
        anims[old] = nil
        inactiveBorders.removeValue(forKey: old)?.close()
        worker.adopt(old, as: new, at: lastFrames[new] ?? shown[new])
        leftThisRun.insert(old)
        if focused == old { focused = new }
        log("~ window \(old) → \(new) \(worker.name) (tab)")
    }

    /// Tiles windows just left (for a window that turns out to have gone fullscreen).
    private var leftTiles: [WindowID: (home: (display: CGDirectDisplayID, workspace: Int, spot: Dwindle.Spot?), at: UInt64)] = [:]

    private func removeWindows(_ wids: [WindowID], relayout: Bool = true, why: String) {
        var touched = Set<CGDirectDisplayID>()
        let now = nowNS()
        leftTiles = leftTiles.filter { now - $0.value.at < 30_000_000_000 }
        elementIDs = elementIDs.filter { !wids.contains($0.value) }
        for wid in wids {
            guard let m = windows.removeValue(forKey: wid) else { continue }
            spaceHidden.remove(wid); pendingHide.remove(wid); spaceShownAt[wid] = nil; forgetSpaceState(wid)
            if !m.floating {
                leftTiles[wid] = ((m.display, m.workspace, spaces[m.display]?.trees[m.workspace].spot(of: wid)), now)
            }
            spaces[m.display]?.remove(wid)
            if zoomed[m.display] == wid { zoomed[m.display] = nil }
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
            openedAt[wid] = nil
            touched.insert(m.display)
            if focused == wid { focused = nil }
            if closing?.wid == wid { closing = nil }
            leftThisRun.insert(wid)
            log("- window \(wid) (\(why))")
        }
        if !wids.isEmpty { updateCovers(); stateChanged() }
        if relayout { layout(touched) }
    }

    /// Rescans apps whose windows left or appeared on screen without an AX event
    /// (apps that hide windows instead of closing them).
    private func checkOnScreen() {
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
    private var onScreenReading = false, onScreenStale = false

    private func checkOnScreen(_ onScreen: [WindowID: pid_t]) {
        guard !screenUnreliable else { return }
        var apps = Set<pid_t>()
        for (wid, m) in windows where onScreen[wid] == nil && !dragging.contains(wid) {
            let showing = m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
            if showing { apps.insert(m.pid) }
        }
        for (wid, pid) in onScreen where windows[wid] == nil && !lastOnScreen.contains(wid) {
            if workers[pid] == nil, let a = NSRunningApplication(processIdentifier: pid) { addApp(a) }   // missed at launch
            if workers[pid] != nil { apps.insert(pid) }
        }
        lastOnScreen = Set(onScreen.keys)
        for pid in apps { scheduleRescan(pid) }
    }
    private var lastOnScreen = Set<WindowID>()

    /// App windows on screen (see `appLayers`), with their owners.
    nonisolated static func onScreenWindows() -> [WindowID: pid_t] {
        if simulatedDark { return [:] }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: [WindowID: pid_t] = [:]
        let me = getpid()                     // not our own (parking covers are at the floating level)
        for w in list where appLayers.contains(w[kCGWindowLayer as String] as? Int ?? -1) {
            if let wid = w[kCGWindowNumber as String] as? WindowID, let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me { out[wid] = pid }
        }
        return out
    }

    private func refreshFocus(pid: pid_t) {
        workers[pid]?.readFocused { [weak self] wid, _ in self?.focusChanged(pid: pid, to: wid) }
    }

    /// The app in front says `wid` is its focused window.
    private func focusChanged(pid: pid_t, to wid: WindowID?) {
        guard let wid else { return }
        // Focus moved to a window we don't know yet (a tab switch, a new tab): rescan the app.
        guard let m = windows[wid] else { scheduleRescan(pid); return }
        // A hidden window taking focus right after our own switch (Finder, activated for an
        // empty workspace or display): the user isn't there.
        if !isShowing(m), nowNS() <= suppressFollowUntil, nowNS() - lastCloseAt >= 1_000_000_000 { return }
        focused = wid
        updateBorder()
        // An app activated a window on a hidden workspace: show that workspace,
        // except just after our own switch or a close.
        if let set = spaces[m.display], m.workspace != set.active, nowNS() - lastCloseAt < 1_000_000_000 {
            // After a close, stay on this workspace.
            // Not the window being closed: its app may only have hidden it, and would show it again.
            let stay = set.lastFocused[set.active].flatMap { windows[$0]?.workspace == set.active && !isClosing($0) ? $0 : nil }
                ?? set.activeTree.windowIDs.first { windows[$0] != nil && !isClosing($0) }
            if let stay { focus(stay) } else { focused = nil; updateBorder(); focusDesktop() }
            log("after a close, \(name(wid)) activated a window on hidden workspace \(m.workspace + 1): staying on \(set.active + 1)")
            return
        }
        if let set = spaces[m.display], m.workspace != set.active, nowNS() > suppressFollowUntil {
            let what = switchWorkspace(m.display, to: m.workspace, focus: wid)
            log("app activated a hidden window → \(what)")
        }
    }

    // MARK: Layout

    /// `instantFor`: this app's windows skip animation, keeping its main thread
    /// free for the new window it's opening.
    private func layout(_ which: Set<CGDirectDisplayID>, instantFor instantApp: String? = nil, animated: Bool = true) {
        floatingCache = nil
        overlapCache.removeAll()
        guard !which.isEmpty else { return }
        // Hidden in our Space and showing now: back on screen, at once if its frame is as it was,
        // else once the write has landed (no frame of the old place).
        let revealing = revealCandidates(on: which)
        var revealAfter: [pid_t: [WindowID]] = [:]
        var revealFrom: [WindowID: Rect] = [:]
        var perApp: [pid_t: [(WindowID, Rect)]] = [:]
        for d in displays where which.contains(d.id) {
            guard trees[d.id] != nil else { continue }
            var frames = tileFrames(d)
            if let z = zoomed[d.id], frames[z] != nil {
                frames[z] = d.visible.inset(by: config.outerGap).rounded
            }
            for (wid, rect) in frames {
                guard let pid = windows[wid]?.pid else { continue }   // placeholder slot
                if lastFrames[wid] != rect {
                    actualFrames[wid] = expectedRest(wid, asked: rect)   // the worker reports where it lands
                    framedAt[wid] = nowNS()
                }
                if dragging.contains(wid) { lastFrames[wid] = rect; continue }   // don't fight the user
                lastFrames[wid] = rect
                if anims[wid]?.to == rect { continue }   // already heading there
                // New windows go straight into their tile.
                let isNew = openedAt[wid] != nil
                let instant = instantApp != nil && workers[pid]?.bundleID == instantApp
                if animated, config.animate, config.animationDuration > 0, !isNew, !instant, var from = shown[wid], from != rect {
                    let resizing = from.width != rect.width || from.height != rect.height
                    if resizing, (workers[pid]?.resizeCostMs ?? 0) > WindowManager.slowResizeMs {
                        // Slow resizer: resize once; animate only the position.
                        let rightFixed = abs((from.x + from.width) - (rect.x + rect.width)) < 1
                        let bottomFixed = abs((from.y + from.height) - (rect.y + rect.height)) < 1
                        from = Rect(x: rightFixed ? rect.x : from.x, y: bottomFixed ? rect.y : from.y,
                                    width: rect.width, height: rect.height)
                    }
                    if from == rect {
                        anims[wid] = nil
                        shown[wid] = rect
                        perApp[pid, default: []].append((wid, rect))
                    } else {
                        // Start one frame in, so the first step is sent now.
                        anims[wid] = Anim(from: from, to: rect, start: nowNS() &- 8_333_333, pid: pid)
                        if resizing, from.width == rect.width, from.height == rect.height {
                            shown[wid] = from
                            workers[pid]?.submit([(wid, from)], final: false)   // the one resize, now
                        }
                    }
                } else {
                    anims[wid] = nil
                    if revealing.contains(wid), shown[wid] != rect {
                        revealAfter[pid, default: []].append(wid)
                        revealFrom[wid] = shown[wid] ?? foundAt[wid]
                    }
                    shown[wid] = rect
                    perApp[pid, default: []].append((wid, rect))
                }
                openedAt[wid] = nil
            }
        }
        let waiting = Set(revealAfter.values.flatMap { $0 })
        var waitingOn: [CGDirectDisplayID: Set<WindowID>] = [:]
        for wid in waiting { if let d = windows[wid]?.display { waitingOn[d, default: []].insert(wid) } }
        for wid in revealing where !waiting.contains(wid) {
            // Its frame is right already, but a window on the same display waits: they show together.
            if let d = windows[wid]?.display, waitingOn[d] != nil || !(revealPending[d] ?? []).isEmpty {
                revealReady[d, default: []].insert(wid)
            } else {
                revealFromSpace(wid)
            }
        }
        for (d, wids) in waitingOn {
            revealPending[d, default: []].formUnion(wids)
            // An app that never finishes the write: back anyway after 120 ms (and a switch's
            // outgoing windows go with them).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self else { return }
                let late = wids.intersection(self.revealPending[d] ?? [])
                guard !late.isEmpty else { return }
                self.log("  \(late.count) window(s) shown before their frame landed (120 ms)")
                self.revealLanded(Array(late))
            }
        }
        for (pid, batch) in perApp {
            let name = workers[pid]?.name ?? "?"
            let count = batch.count
            let since = commandAt
            let toReveal = revealAfter[pid] ?? []
            // Where each should be once the write has landed: its tile, or where it rested before.
            let targets: [WindowManager.Landing] = batch.filter { toReveal.contains($0.0) }.map {
                WindowManager.Landing(wid: $0.0, target: $0.1, rest: expectedRest($0.0, asked: $0.1), before: revealFrom[$0.0])
            }
            workers[pid]?.submit(batch, final: true) { [weak self] ns, _ in
                let end = nowNS()
                if !targets.isEmpty {
                    // The app took the write; the WindowServer has the frame a little later (a grow
                    // took 13 ms more). Shown before that, it comes back at the old size.
                    WindowManager.landQueue.async {
                        WindowManager.waitForFrames(targets, timeoutMS: 80)
                        DispatchQueue.main.async { self?.revealLanded(toReveal) }
                    }
                }
                DispatchQueue.main.async {
                    let ms = { (t: UInt64) in Double(Int64(bitPattern: t &- since)) / 1e6 }
                    self?.log(String(format: "  applied %d frame(s) to %@ in %.1f ms (AX from +%.1f to +%.1f ms, logged +%.1f, after the command)",
                                     count, name, Double(ns) / 1e6, ms(end - ns), ms(end), ms(nowNS())))
                }
            }
        }
        if let f = focused, anims[f] != nil, borderFadedFor != f, let border {
            border.fadeOut()           // before the first frame moves the window
            borderFadedFor = f
        }
        updateBorder()
        if !anims.isEmpty {
            tick()            // first frame goes out with the key press
            if !anims.isEmpty { startTicker() }
        }
        for d in displays where which.contains(d.id) {
            if let z = zoomed[d.id], let m = windows[z] { workers[m.pid]?.raise(z) }
            checkMinimums(d)
        }
    }

    private func layoutAll() { layout(Set(displays.map(\.id))) }

    /// Swaps two tiles, across displays too.
    private func swapTiles(_ a: WindowID, _ b: WindowID) {
        guard let ma = windows[a], let mb = windows[b] else { return }
        trees[ma.display]?.swap(a, b)
        if mb.display != ma.display { trees[mb.display]?.swap(a, b) }
        windows[a]?.display = mb.display; windows[a]?.workspace = mb.workspace
        windows[b]?.display = ma.display; windows[b]?.workspace = ma.workspace
        stateChanged()
    }

    // MARK: Minimum sizes

    /// Minimum tile size, so a neighbour's minimum can't squeeze a tile away.
    static let tileFloor = MinSize(width: 150, height: 100)

    private var minSizeLookup: (WindowID) -> MinSize? {
        { [weak self] wid in
            MainActor.assumeIsolated {   // layout runs on main
                let learned = self?.minSizes[wid] ?? .zero
                return MinSize(width: max(learned.width, WindowManager.tileFloor.width),
                               height: max(learned.height, WindowManager.tileFloor.height))
            }
        }
    }

    private func newWorkspaceSet() -> WorkspaceSet {
        let set = WorkspaceSet(count: config.workspaceCount, masterRatio: config.masterRatio)
        for tree in set.trees { tree.minSize = minSizeLookup }
        applyWorkspaceLayouts(set)
        return set
    }

    /// Applies workspace_rules' layouts (at start and on reload).
    private func applyWorkspaceLayouts(_ set: WorkspaceSet) {
        for (i, mode) in config.workspaceLayouts where i < set.count { set.modes[i] = mode }
    }

    /// A tile stayed bigger than its slot: lay out again giving it at least that
    /// size (capped at its display).
    private func learnMinSize(_ wid: WindowID, width: Double?, height: Double?) {
        guard let m = windows[wid], !m.floating, !dragging.contains(wid),
              let d = displays.first(where: { $0.id == m.display }) else { return }
        let room = d.visible.inset(by: config.outerGap)
        let old = minSizes[wid] ?? .zero
        var new = old
        if let width { new.width = max(old.width, min(width, room.width)) }
        if let height { new.height = max(old.height, min(height, room.height)) }
        guard new != old else { return }
        minSizes[wid] = new
        unchecked.remove(wid)
        if let bid = workers[m.pid]?.bundleID { appMinSizes[bid] = new }
        log("\(wid) \(name(wid)) won't go below \(Int(new.width))×\(Int(new.height)); laying out around it")
        layout([m.display])
        stateChanged()
        // Once more when it has settled, by asking: an app caught mid-way through moving
        // its own window can look held (see CLAUDE.md).
        if rechecked.insert(wid).inserted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.minSizes[wid] != nil, let d = self.displays.first(where: { $0.id == self.windows[wid]?.display }) else { return }
                self.unchecked.insert(wid)
                self.checkMinimums(d)
            }
        }
    }
    private var rechecked: Set<WindowID> = []

    /// Asks each unchecked window whose minimum shapes the layout for the size it would
    /// have without it (`AppWorker.askForLess`): a real minimum shows nothing.
    private func checkMinimums(_ d: Display) {
        guard !unchecked.isEmpty, zoomed[d.id] == nil else { return }
        let frames = tileFrames(d)
        for wid in unchecked where frames[wid] != nil && anims[wid] == nil && !dragging.contains(wid) {
            guard let m = windows[wid], let rect = frames[wid], let supposed = minSizes[wid] else { unchecked.remove(wid); continue }
            minSizes[wid] = nil
            let free = tileFrames(d)[wid] ?? rect
            minSizes[wid] = supposed
            let width = free.width < rect.width - 1 ? free.width : nil
            let height = free.height < rect.height - 1 ? free.height : nil
            guard width != nil || height != nil else { continue }       // not in the way yet
            unchecked.remove(wid)
            // Not on every repeat of a held key: each question is a resize request to the app.
            let now = nowNS()
            if let last = askedAt[wid], now - last < 1_000_000_000 { continue }
            askedAt[wid] = now
            log("  asking \(wid) \(name(wid)) whether it still won't go below \(Int(supposed.width))×\(Int(supposed.height))")
            workers[m.pid]?.askForLess(wid, width: width, height: height) { [weak self] got in
                DispatchQueue.main.async { self?.minimumChecked(wid, askedWidth: width, askedHeight: height, got: got) }
            }
        }
    }

    private func minimumChecked(_ wid: WindowID, askedWidth: Double?, askedHeight: Double?, got: Rect?) {
        guard let got, let m = windows[wid], var min = minSizes[wid] else { return }
        let old = min
        // It took less: its minimum is what it stopped at, or none if it went all the way.
        if let w = askedWidth, got.width < old.width - 4 { min.width = got.width > w + AppWorker.minSizeSlack ? got.width : 0 }
        if let h = askedHeight, got.height < old.height - 4 { min.height = got.height > h + AppWorker.minSizeSlack ? got.height : 0 }
        guard min != old else {
            // Smaller than its tile after the question (the tile was more than its minimum): put it back.
            if let t = lastFrames[wid], got.width < t.width - 1 || got.height < t.height - 1 { layout([m.display]) }
            return
        }
        minSizes[wid] = min == .zero ? nil : min
        if let bid = workers[m.pid]?.bundleID { appMinSizes[bid] = min == .zero ? nil : min }
        log("\(wid) \(name(wid)) goes below \(Int(old.width))×\(Int(old.height)) after all (now \(Int(min.width))×\(Int(min.height)))")
        shown[wid] = got
        actualFrames[wid] = nil
        if let h = heldResize, nowNS() - h.at < 1_000_000_000 {
            heldResize = nil
            log("  " + handleResize(h.px, h.axis, h.wid))          // the resize it was holding
        } else {
            layout([m.display])
        }
        stateChanged()
    }

    /// A tile came to rest at `actual` after `asked` was sent (or back on it).
    private func landed(_ wid: WindowID, asked: Rect, actual: Rect) {
        guard let m = windows[wid], !m.floating, lastFrames[wid] == asked else { return }
        let off = actual != asked ? actual : nil
        restedAs[wid] = off.map { (asked, $0) }
        guard actualFrames[wid] != off else { return }
        actualFrames[wid] = off
        overlapCache[m.display] = nil
        if wid == focused { updateBorder() } else { refreshBorderHoles() }
    }

    /// Where a tile rests: in its tile, unless its app wouldn't take that frame.
    private func restingFrame(_ wid: WindowID) -> Rect? { actualFrames[wid] ?? lastFrames[wid] }

    /// Where `wid` will rest if asked for `rect`, when that's known not to be `rect`: it
    /// rested off a frame of this size before (so the border is right on its first paint).
    private func expectedRest(_ wid: WindowID, asked rect: Rect) -> Rect? {
        guard let r = restedAs[wid], r.asked.width == rect.width, r.asked.height == rect.height else { return nil }
        return Rect(x: rect.x + r.actual.x - r.asked.x, y: rect.y + r.actual.y - r.asked.y, width: r.actual.width, height: r.actual.height)
    }

    /// Whether tiles on `d` overlap as they rest (minimums that don't fit, or a window that
    /// didn't take its tile's size): then one can be in front of another's border, and focus raises.
    private func tilesOverlap(_ d: CGDirectDisplayID) -> Bool {
        if let known = overlapCache[d] { return known }
        let tree = trees[d]
        let tiles = (tree?.windowIDs ?? []).filter { $0 != zoomed[d] }.compactMap { w in restingFrame(w).map { (w, $0.cg.insetBy(dx: 0.5, dy: 0.5)) } }
        var found = false
        outer: for (i, a) in tiles.enumerated() {
            for b in tiles[(i + 1)...] where a.1.intersects(b.1) && tree?.stack(of: a.0)?.contains(b.0) != true {
                found = true
                break outer
            }
        }
        overlapCache[d] = found
        return found
    }
    private var overlapCache: [CGDirectDisplayID: Bool] = [:]

    /// Whether a tile on `d` can be over another tile's border: overlapping tiles, or a
    /// gap narrower than the border.
    private func tilesCanCover(_ d: CGDirectDisplayID) -> Bool {
        tilesOverlap(d) || (config.border && config.innerGap < config.borderWidth)
    }

    /// Tile frames for workspace `ws` (default: the showing one) of display `d`.
    private func tileFrames(_ d: Display, workspace ws: Int? = nil) -> [WindowID: Rect] {
        guard let set = spaces[d.id] else { return [:] }
        let i = ws ?? set.active
        let tree = set.trees[i]
        if set.modes[i] == .master {
            return MasterStack.frames(tree.windowIDs, in: d.visible, gap: config.innerGap,
                                      outer: config.outerGap, ratio: set.masterRatio[i], minSize: minSizeLookup)
        }
        return tree.frames(in: d.visible, gap: config.innerGap, outer: config.outerGap, stackOffset: config.stackOffset)
    }

    // MARK: Animation

    private func startTicker() {
        guard ticker == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))  // ~120 Hz
        t.setEventHandler { [weak self] in self?.tick() }
        ticker = t
        t.resume()
    }

    private func tick() {
        let now = nowNS()
        let duration = config.animationDuration * 1e9
        var moving: [pid_t: [(WindowID, Rect)]] = [:]
        var landed: [pid_t: [(WindowID, Rect)]] = [:]
        for (wid, a) in anims {
            let progress = min(1, Double(now - a.start) / duration)
            if progress >= 1 {
                shown[wid] = a.to
                landed[a.pid, default: []].append((wid, a.to))
                anims[wid] = nil
            } else {
                let r = a.from.lerp(to: a.to, curve(progress)).rounded
                shown[wid] = r
                moving[a.pid, default: []].append((wid, r))
            }
        }
        for (pid, batch) in moving { workers[pid]?.submit(batch, final: false) }
        defer { if !landed.isEmpty, anims.isEmpty, !unchecked.isEmpty { for d in displays { checkMinimums(d) } } }
        if let f = focused, landed.values.contains(where: { $0.contains { $0.0 == f } }) { updateBorder() }
        else if !landed.isEmpty, anims.isEmpty { updateInactiveBorders() }   // the others' borders come back
        for (pid, batch) in landed {
            let name = workers[pid]?.name ?? "?"
            let count = batch.count
            workers[pid]?.submit(batch, final: true) { [weak self] _, steps in
                DispatchQueue.main.async { self?.log("  animated \(count) window(s) of \(name): \(steps) frame(s) applied") }
            }
        }
        if anims.isEmpty {
            ticker?.cancel()
            ticker = nil
        }
    }

    /// The window the border faded out for while it animates.
    private var borderFadedFor: WindowID?

    // MARK: Displays

    static func readDisplays() -> [Display] {
        guard let primary = NSScreen.screens.first else { return [] }
        let primaryHeight = primary.frame.height
        return NSScreen.screens.compactMap { s in
            let vf = s.visibleFrame
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            guard !simulatedOff.contains(id) else { return nil }
            let f = s.frame
            return Display(id: id, visible: Rect(x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height),
                           frame: Rect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height))
        }
    }

    private func displayFor(_ frame: Rect) -> Display {
        let cx = frame.midX, cy = frame.midY
        return displays.first { cx >= $0.visible.x && cx < $0.visible.maxX && cy >= $0.visible.y - 40 && cy < $0.visible.maxY }
            ?? displays[0]
    }

    /// Workspaces of displays that went away, restored if the display returns.
    private var departed: [CGDirectDisplayID: (set: WorkspaceSet, active: Int)] = [:]
    /// Where each window lived before its display went away.
    private var exiled: [WindowID: (display: CGDirectDisplayID, workspace: Int, host: CGDirectDisplayID)] = [:]

    private func displaysChanged() {
        WindowManager.nameCache = [:]
        let new = WindowManager.readDisplays()
        let before = snapshot(), old = displays
        var arrived: [CGDirectDisplayID] = []
        // Windows shuffle between displays briefly: don't treat missing ones as closed.
        settleUntil = nowNS() + 3_000_000_000
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            guard let self, !self.screenUnreliable else { return }
            for pid in self.workers.keys { self.scheduleRescan(pid) }
        }
        let newIDs = Set(new.map(\.id))
        let primary = new.first?.id ?? 0
        for (id, set) in spaces where !newIDs.contains(id) {
            // Display gone: its windows join the primary display's matching workspaces.
            let target = spaces[primary] ?? newWorkspaceSet()
            spaces[primary] = target
            for i in 0..<set.count {
                let j = min(i, target.count - 1)
                for wid in set.trees[i].windowIDs {
                    exiled[wid] = (id, i, primary)
                    windows[wid]?.display = primary
                    windows[wid]?.workspace = j
                    target.trees[j].insert(wid, splitting: nil)
                }
            }
            for (wid, m) in windows where m.display == id {
                if m.floating { exiled[wid] = (id, m.workspace, primary) }
                windows[wid]?.display = primary
            }
            departed[id] = (set, set.active)
            spaces[id] = nil
            zoomed[id] = nil
            log("display \(id) went away: its windows moved to display \(primary) for now")
        }
        for d in new where spaces[d.id] == nil {
            adoptHome(d.id)
            guard let back = departed.removeValue(forKey: d.id) else { spaces[d.id] = newWorkspaceSet(); arrived.append(d.id); continue }
            // It came back: its windows return, unless they've been moved since.
            let set = back.set
            spaces[d.id] = set
            set.activate(back.active)
            var returned = 0
            for (wid, home) in exiled where home.display == d.id {
                exiled[wid] = nil
                guard let m = windows[wid], m.display == home.host,
                      m.workspace == min(home.workspace, (spaces[home.host]?.count ?? 1) - 1) else {
                    set.remove(wid); continue                       // closed or moved meanwhile
                }
                // Shared workspaces: one showing on the other display by now stays there.
                if global, spaces[home.host]?.active == m.workspace { set.remove(wid); continue }
                spaces[home.host]?.remove(wid)
                windows[wid]?.display = d.id
                windows[wid]?.workspace = home.workspace
                returned += 1
            }
            for wid in set.allWindows where windows[wid]?.display != d.id { set.remove(wid) }
            log("display \(d.id) came back: \(returned) window(s) returned to it")
        }
        displays = new
        log("displays changed: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        if global {
            // A new display shows a workspace of its own (one pinned to it, else the lowest free).
            for d in arrived { apply(workspaceMap().arrive(d)) }
            let fixes = workspaceMap().fixes()
            apply(fixes)
            apply(workspaceMap().pinMoves())
            if !arrived.isEmpty || !fixes.isEmpty {
                log("workspaces: " + displays.map { "display \($0.id) shows \((spaces[$0.id]?.active ?? 0) + 1)" }.joined(separator: ", "))
            }
        }
        settle(before, old: old)
        // Windows on workspaces that aren't showing stay parked.
        for (wid, m) in windows where m.workspace != (spaces[m.display]?.active ?? 0) && m.workspace != WindowManager.scratchpad {
            hide(wid)
        }
        updateCovers()
        stateChanged()
        layoutAll()
    }

    // MARK: Focus follows mouse

    /// Called on every mouse move. Hit-tests known frames; reads the window list
    /// only when the pointer enters a different window.
    func mouseMoved(to p: CGPoint) {
        guard config.focusFollowsMouse, NSEvent.pressedMouseButtons == 0 else { return }
        var hit: WindowID?
        if let d = displays.first(where: { contains($0.visible, p) }), let z = zoomed[d.id],
           let r = lastFrames[z], contains(r, p) {
            hit = z
        } else {
            // Floating windows sit above the tiles: test them first.
            hit = visibleFloating().first { contains($0.value, p) }?.key
                ?? frontFrames().first { contains($0.value, p) }?.key
        }
        guard let hit, hit != focused, windows[hit] != nil else { return }
        if let r = mouseRejected, r.wid == hit, nowNS() - r.at < 150_000_000 { return }
        // The guess comes from known frames; the WindowServer says what's really on top
        // (another managed window, or a menu/popover/Dock that should keep focus put).
        let top = topWindow(at: p)
        guard let target = top.wid, target != focused, let m = windows[target] else {
            mouseRejected = (hit, nowNS())
            if let blocker = top.blocker, blocker != lastBlocker || nowNS() - lastBlockerLogged > 2_000_000_000 {
                log("mouse focus blocked by \(blocker)")
                lastBlocker = blocker
                lastBlockerLogged = nowNS()
            }
            return
        }
        focused = target
        workers[m.pid]?.focus(target, raise: zoomed[m.display] != nil || tilesOverlap(m.display))
        updateBorder()
        applyBorder()
        log("mouse → focus \(target) \(workers[m.pid]?.name ?? "")")
    }

    /// Hides the border as soon as the focused window is dragged (the
    /// WindowServer moves it before the app reports it).
    func mouseDragged() {
        guard borderDragHold == nil, let border, let f = focused, let drawn = borderDrawnAt,
              let now = SkyLight.bounds(f) else { return }
        guard abs(now.minX - drawn.minX) > 1 || abs(now.minY - drawn.minY) > 1
                || abs(now.width - drawn.width) > 1 || abs(now.height - drawn.height) > 1 else { return }
        _ = border
        borderDragStarts(f, now: now)
    }

    /// Left button released: settle drags (resized → move dividers; moved → swap
    /// or move to an empty display, else snap back).
    func mouseUp(at p: CGPoint) {
        if dragging.isEmpty { refreshBorderHoles() }      // the click may have reordered windows
        // The border fades back in once the drop is handled.
        let released = borderDragHold != nil
        if let held = borderDragHold, windows[held]?.floating == true, let b = SkyLight.bounds(held) {
            shown[held] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)   // where it was dropped
        }
        borderDragHold = nil
        dragFollowed = false
        defer { if released { updateBorder() } }
        // A drag that began and ended while its tile was still being placed wasn't taken for
        // one: once the tile has rested, its app is looked at again (a tile off its place is
        // written back).
        let late = Set(heldMoves.subtracting(dragging).compactMap { windows[$0]?.pid })
        heldMoves.removeAll()
        if !late.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in late.forEach { self?.scheduleRescan($0) } }
        }
        guard !dragging.isEmpty else { return }
        let dragged = dragging
        dragging.removeAll()
        for wid in dragged {
            guard let m = windows[wid], !m.floating, let tile = restingFrame(wid),
                  let b = SkyLight.bounds(wid) else { continue }
            let t0 = nowNS()
            var touched: Set<CGDirectDisplayID> = [m.display]
            var what: String
            let dw = b.width - tile.width, dh = b.height - tile.height
            if abs(dw) > 4 || abs(dh) > 4 {
                // Resized by an edge: shift the nearest divider on each axis.
                if let d = displays.first(where: { $0.id == m.display }), let tree = trees[m.display] {
                    if abs(dw) > 4 { tree.resize(wid, by: dw, axis: .horizontal, in: d.visible, gap: config.innerGap, outer: config.outerGap) }
                    if abs(dh) > 4 { tree.resize(wid, by: dh, axis: .vertical, in: d.visible, gap: config.innerGap, outer: config.outerGap) }
                }
                what = "resized \(wid) \(name(wid)) by \(Int(dw))×\(Int(dh)) px → split adjusted"
            } else if let target = lastFrames.first(where: { $0.key != wid && contains($0.value, p) })?.key,
                      let tm = windows[target], !tm.floating {
                swapTiles(wid, target)
                touched.insert(tm.display)
                what = "dropped \(wid) \(name(wid)) on \(target) \(name(target)) → swapped"
            } else if let d = displays.first(where: { contains($0.frame, p) }), d.id != m.display,
                      trees[d.id]?.isEmpty == true, let set = spaces[d.id] {
                spaces[m.display]?.remove(wid)
                set.activeTree.insert(wid, splitting: nil, in: d.visible, gap: config.innerGap)
                windows[wid]?.display = d.id
                windows[wid]?.workspace = set.active
                lastFrames[wid] = nil
                touched.insert(d.id)
                what = "dropped \(wid) \(name(wid)) on display \(d.id) → moved there"
                stateChanged()
            } else {
                what = "dropped \(wid) \(name(wid)) → back to its tile"
            }
            // Forget what we last sent, so layout really moves it.
            shown[wid] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
            workers[m.pid]?.invalidate(wid)
            layout(touched)
            log(String(format: "%@  [%.0f µs]", what, Double(nowNS() - t0) / 1e3))
        }
    }

    private func contains(_ r: Rect, _ p: CGPoint) -> Bool {
        p.x >= r.x && p.x < r.maxX && p.y >= r.y && p.y < r.maxY
    }

    /// Topmost window under `p` that could take a click, or what blocks it.
    private func topWindow(at p: CGPoint) -> (wid: WindowID?, blocker: String?) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return (nil, "no window list") }
        let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))
        for w in list {
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary), rect.contains(p) else { continue }
            if (w[kCGWindowAlpha as String] as? Double ?? 1) < 0.01 { continue }
            if (w[kCGWindowOwnerPID as String] as? Int32) == getpid() { continue }   // our border and covers
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            // The software cursor is a window too; it never takes clicks.
            if layer >= cursorLevel { continue }
            // Notification Center/Siri banners sit in a full-screen click-through overlay.
            if layer != 0, let owner = w[kCGWindowOwnerName as String] as? String,
               WindowManager.screenWideOverlayOwners.contains(owner),
               displays.contains(where: { rect.width >= $0.frame.width * 0.9 && rect.height >= $0.frame.height * 0.9 }) {
                continue
            }
            if layer == 0 { return (w[kCGWindowNumber as String] as? WindowID, nil) }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            return (nil, "\(owner) layer \(layer) at \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))")
        }
        return (nil, "nothing under the pointer")
    }

    // MARK: Commands

    private func handleNewWindow(_ spec: String, _ menu: String, _ item: String) -> String {
        var what = ""
        // Ghostty is the default terminal; without it, Terminal.
        let fallbacks = ["com.mitchellh.ghostty": "com.apple.Terminal"]
        guard let target = resolveApp(spec) ?? fallbacks[spec].flatMap({ resolveApp($0) }) else {
            what = "new window: can't find app \(spec)"; return what
        }
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty
        reserveSlot(for: target.bundleID, timeout: isRunning ? 1.5 : 6)
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first,
           let worker = workers[running.processIdentifier] {
            worker.pressMenuItem(menu: menu, item: item) { [weak self] ok, ns in
                if ok {
                    self?.log(String(format: "  pressed %@ › %@ in %@ (%.1f ms)", menu, item, worker.name, Double(ns) / 1e6))
                } else {
                    self?.log("  \(menu) › \(item) not found in \(worker.name); opening the app")
                    NSWorkspace.shared.openApplication(at: target.url, configuration: .init())
                }
            }
            what = "new window: \(worker.name)"
        } else {
            NSWorkspace.shared.openApplication(at: target.url, configuration: .init())
            what = "new window: launching \(target.url.lastPathComponent)"
        }
        return what
    }

    private func handleFocusDisplay(_ dir: Direction) -> String {
        guard let current = commandDisplay(), let target = display(dir, from: current, wrap: false) else { return "focus display \(dir): none" }
        return "focus display \(target) " + focusDisplayContent(target)
    }

    private func handleCycleDisplay(_ forward: Bool) -> String {
        let order = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
        guard order.count > 1, let current = commandDisplay(), let i = order.firstIndex(where: { $0.id == current }) else {
            return "focus display \(forward ? "next" : "previous"): none"
        }
        let target = order[(i + (forward ? 1 : order.count - 1)) % order.count].id
        return "focus display \(target) " + focusDisplayContent(target)
    }

    /// The nearest display in `dir` from `from`; with `wrap`, the farthest the other way if none.
    private func display(_ dir: Direction, from id: CGDirectDisplayID, wrap: Bool) -> CGDirectDisplayID? {
        guard let from = displays.first(where: { $0.id == id }) else { return nil }
        func ahead(_ d: Display) -> Double {          // how far `d` is in `dir`
            switch dir {
            case .right: d.frame.midX - from.frame.midX
            case .left: from.frame.midX - d.frame.midX
            case .down: d.frame.midY - from.frame.midY
            case .up: from.frame.midY - d.frame.midY
            }
        }
        func distance(_ d: Display) -> Double { abs(d.frame.midX - from.frame.midX) + abs(d.frame.midY - from.frame.midY) }
        let others = displays.filter { $0.id != id }
        if let near = others.filter({ ahead($0) > 0 }).min(by: { distance($0) < distance($1) }) { return near.id }
        guard wrap else { return nil }
        return others.filter { ahead($0) < 0 }.min { ahead($0) < ahead($1) }?.id
    }

    /// Focus goes to display `d`: its remembered window, or the display itself if it shows nothing
    /// (the pointer moves there; commands and new windows go there).
    @discardableResult
    private func focusDisplayContent(_ d: CGDirectDisplayID, prefer: WindowID? = nil) -> String {
        guard let set = spaces[d], let disp = displays.first(where: { $0.id == d }) else { return "(gone)" }
        let here = { (w: WindowID) -> Bool in self.windows[w].map { $0.display == d && $0.workspace == set.active } ?? false }
        let floatingHere = windows.first { $0.value.display == d && $0.value.workspace == set.active && $0.value.floating }?.key
        if let w = prefer.flatMap({ here($0) ? $0 : nil }) ?? set.lastFocused[set.active].flatMap({ here($0) ? $0 : nil })
            ?? set.activeTree.windowIDs.first ?? floatingHere {
            focus(w)
            return "→ \(w) \(name(w))"
        }
        focused = nil
        focusedDisplay = d
        suppressFollowUntil = nowNS() + 400_000_000
        CGWarpMouseCursorPosition(CGPoint(x: disp.visible.midX, y: disp.visible.midY))
        focusDesktop()
        refreshBar()
        return "(empty)"
    }

    // MARK: Workspaces shared across displays

    /// Where each workspace is, for the rules in `WorkspaceMap`. `saved`: also the saved places
    /// of windows not back yet (at start: a floating window is in no tile).
    private func workspaceMap(saved: Bool = false) -> WorkspaceMap {
        let ids = displays.map(\.id).filter { spaces[$0] != nil }
        var occupied: [CGDirectDisplayID: Set<Int>] = [:]
        for d in ids { if let set = spaces[d] { occupied[d] = Set((0..<set.count).filter { !set.isEmpty($0) }) } }
        for m in windows.values where m.workspace >= 0 && ids.contains(m.display) { occupied[m.display, default: []].insert(m.workspace) }
        if saved {
            for (key, p) in restored.windows where p.workspace >= 0 && ids.contains(p.display)
                && WindowID(key).map({ windows[$0] == nil }) == true && NSRunningApplication(processIdentifier: p.pid) != nil {
                occupied[p.display, default: []].insert(p.workspace)
            }
        }
        var active: [CGDirectDisplayID: Int] = [:], previous: [CGDirectDisplayID: Int] = [:]
        for d in ids { active[d] = spaces[d]?.active; previous[d] = spaces[d]?.previous }
        return WorkspaceMap(count: spaces.values.map(\.count).min() ?? config.workspaceCount, order: ids,
                            active: active, occupied: occupied, pins: pins(), previous: previous)
    }

    /// workspace_rules' displays, for those connected.
    private func pins() -> [Int: CGDirectDisplayID] {
        config.workspaceDisplays.compactMapValues { wanted in wanted.lazy.compactMap { self.display(named: $0) }.first }
    }

    /// A display by Rift's names: builtin, left, right, top, bottom, its name or its UUID.
    private func display(named s: String) -> CGDirectDisplayID? {
        switch s.lowercased() {
        case "builtin": return displays.first { CGDisplayIsBuiltin($0.id) != 0 }?.id
        case "left": return displays.min { $0.frame.midX < $1.frame.midX }?.id
        case "right": return displays.max { $0.frame.midX < $1.frame.midX }?.id
        case "top": return displays.min { $0.frame.midY < $1.frame.midY }?.id
        case "bottom": return displays.max { $0.frame.midY < $1.frame.midY }?.id
        default:
            return displays.first {
                WindowManager.displayName($0.id) == s || WindowManager.displayUUID($0.id)?.caseInsensitiveCompare(s) == .orderedSame
            }?.id
        }
    }

    static func displayName(_ id: CGDirectDisplayID) -> String? {
        if let n = nameCache[id] { return n }
        let n = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }?.localizedName
        nameCache[id] = n
        return n
    }
    /// Cleared when displays change.
    private static var nameCache: [CGDirectDisplayID: String] = [:]

    static func displayUUID(_ id: CGDirectDisplayID) -> String? {
        guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String?
    }

    /// Makes every workspace live on one display and every display show one of its own.
    private func fixWorkspaces(atStart: Bool = false) {
        guard global else { return }
        let before = snapshot()
        let fixes = workspaceMap(saved: atStart).fixes()
        apply(fixes, atStart: atStart)
        let pinned = atStart ? [] : workspaceMap().pinMoves()      // hidden ones pinned elsewhere go there
        apply(pinned)
        guard !(fixes + pinned).isEmpty else { return }
        if !atStart { settle(before, old: displays) }
        log("workspaces: " + (fixes + pinned).map(describe).joined(separator: ", "))
    }

    private func describe(_ c: WorkspaceMap.Change) -> String {
        switch c {
        case .renumber(let d, let i, let j): "display \(d)'s \(i + 1) is now \(j + 1)"
        case .transfer(let i, let a, let b): "\(i + 1) moved from display \(a) to \(b)"
        case .merge(let i, let a, let b): "\(i + 1) of display \(a) joined display \(b)'s"
        case .show(let d, let i): "display \(d) shows \(i + 1)"
        }
    }

    /// Carries out workspace changes in the model; `settle` then moves the windows.
    private func apply(_ changes: [WorkspaceMap.Change], atStart: Bool = false) {
        for c in changes {
            switch c {
            case .renumber(let d, let i, let j):
                guard let set = spaces[d] else { continue }
                set.exchange(i, with: set, j)
                for (wid, m) in windows where m.display == d && m.workspace == i { windows[wid]?.workspace = j }
                for (wid, h) in fullscreenHome where h.display == d && h.workspace == i { fullscreenHome[wid]?.workspace = j }
                if set.active == i { set.relabel(active: j) }
                if atStart { startMoves[d, default: [:]][i] = (d, j) }
            case .transfer(let i, let a, let b):
                guard let sa = spaces[a], let sb = spaces[b] else { continue }
                sa.exchange(i, with: sb, i)
                carryWorkspace(i, from: a, to: b)
                if atStart { startMoves[a, default: [:]][i] = (b, i) }
            case .merge(let i, let a, let b):
                guard let sa = spaces[a], let sb = spaces[b] else { continue }
                for wid in sa.trees[i].windowIDs { sa.trees[i].remove(wid); sb.trees[i].insert(wid, splitting: sb.lastFocused[i]) }
                carryWorkspace(i, from: a, to: b)
                if atStart { startMoves[a, default: [:]][i] = (b, i) }
            case .show(let d, let i):
                spaces[d]?.activate(i)
            }
        }
    }

    /// Workspace `i`'s windows on display `a` now belong to display `b`.
    private func carryWorkspace(_ i: Int, from a: CGDirectDisplayID, to b: CGDirectDisplayID) {
        for (wid, m) in windows where m.display == a && m.workspace == i {
            windows[wid]?.display = b
            if zoomed[a] == wid { zoomed[a] = nil }
        }
        for (wid, h) in fullscreenHome where h.display == a && h.workspace == i { fullscreenHome[wid]?.display = b }
    }

    private typealias Placement = [WindowID: (display: CGDirectDisplayID, showing: Bool)]
    private func snapshot() -> Placement {
        windows.reduce(into: [:]) { $0[$1.key] = ($1.value.display, isShowing($1.value)) }
    }

    /// After windows changed display or workspace: those now hidden park (at their display's
    /// corner), those now showing come back, floating ones keep their place relative to the
    /// display they moved to, and the displays involved are laid out again.
    private func settle(_ before: Placement, old: [Display]) {
        var touched = Set<CGDirectDisplayID>(), outgoing: [WindowID] = []
        for (wid, m) in windows where m.workspace != WindowManager.scratchpad {
            guard let was = before[wid] else { continue }
            let now = isShowing(m)
            guard was.display != m.display || was.showing != now else { continue }
            touched.formUnion([m.display, was.display])
            let from = (old + displays).first { $0.id == was.display }, to = displays.first { $0.id == m.display }
            var carry: (@Sendable (Rect) -> Rect)?
            if let from, let to, from.id != to.id {
                let (a, b) = (from.visible, to.visible)
                carry = { WindowManager.carry($0, from: a, to: b) }
            }
            if was.display != m.display { lastFrames[wid] = nil; workers[m.pid]?.invalidate(wid) }
            if m.floating {
                switch (was.showing, now) {
                case (true, true):
                    if let carry, let b = SkyLight.bounds(wid) {
                        let r = carry(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height))
                        shown[wid] = r
                        workers[m.pid]?.submit([(wid, r)], final: true)
                    }
                case (false, true): unpark(wid, m, carry: carry)
                default: hide(wid, carry: carry); outgoing.append(wid)
                }
            } else if !now {
                hide(wid); outgoing.append(wid)
            }
        }
        layout(Set(touched.filter { id in displays.contains { $0.id == id } }), animated: false)
        updateCovers()
        stateChanged()
        checkParkedExposure(outgoing)
    }

    /// `r` moved from area `a` to area `b`, at the same relative place, kept inside `b`.
    nonisolated static func carry(_ r: Rect, from a: Rect, to b: Rect) -> Rect {
        let w = min(r.width, b.width), h = min(r.height, b.height)
        let cx = b.x + (r.midX - a.x) / max(1, a.width) * b.width, cy = b.y + (r.midY - a.y) / max(1, a.height) * b.height
        return Rect(x: min(max(cx - w / 2, b.x), b.maxX - w), y: min(max(cy - h / 2, b.y), b.maxY - h), width: w, height: h).rounded
    }

    /// Workspace `i`, wherever it is: a hidden or free one shows on its display (a free one on
    /// the display in use, or the one it's pinned to), and focus goes there.
    private func switchGlobal(to wanted: Int, focus target: WindowID? = nil) -> String {
        guard let from = commandDisplay(), let current = spaces[from]?.active else { return "workspace: no display" }
        let map = workspaceMap()
        guard (0..<map.count).contains(wanted) else { return "workspace \(wanted + 1): none" }
        var i = wanted
        if i == current, target == nil {
            guard config.backAndForth, let p = globalPrevious, p != i else { return "workspace \(i + 1): already showing" }
            i = p
        }
        let to = map.target(i, from: from)
        if i != current { globalPrevious = current }
        if spaces[to]?.active == i {
            return "workspace \(i + 1) on display \(to) " + focusDisplayContent(to, prefer: target)
        }
        return switchWorkspace(to, to: i, focus: target, backAndForth: false)
    }

    /// Next or previous workspace by number, across displays.
    private func stepGlobal(forward: Bool, skipEmpty: Bool) -> String {
        guard let from = commandDisplay(), let current = spaces[from]?.active else { return "workspace: no display" }
        let map = workspaceMap()
        var i = current
        for _ in 0..<map.count {
            i += forward ? 1 : -1
            if i < 0 || i >= map.count {
                guard config.wrapWorkspaces else { break }
                i = (i + map.count) % map.count
            }
            if i == current { break }
            if !skipEmpty || map.occupied.values.contains(where: { $0.contains(i) }) { return switchGlobal(to: i) }
        }
        return "\(forward ? "next" : "previous") workspace: none"
    }

    /// Moves the focused window to workspace `j`, on whichever display has it.
    private func moveFocusedGlobal(to j: Int, follow: Bool) -> String {
        guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad,
              (0..<(spaces[m.display]?.count ?? 0)).contains(j) else { return "move: nothing to move" }
        let to = workspaceMap().target(j, from: m.display)
        if to == m.display { return moveFocused(to: j, follow: follow) }
        return moveWindow(f, to: to, workspace: j, follow: follow)
    }

    /// Moves window `f` to workspace `j` of display `t` (showing it there if `follow`).
    private func moveWindow(_ f: WindowID, to t: CGDirectDisplayID, workspace j: Int, follow: Bool) -> String {
        guard let m = windows[f], let src = spaces[m.display], let dst = spaces[t],
              let td = displays.first(where: { $0.id == t }), (0..<dst.count).contains(j) else { return "move: nothing to move" }
        let before = snapshot(), from = m.display, current = src.active
        if !m.floating {
            src.remove(f)
            dst.trees[j].insert(f, splitting: dst.lastFocused[j], in: td.visible, gap: config.innerGap)
            if zoomed[from] == f { zoomed[from] = nil }
        } else if src.lastFocused[m.workspace] == f {
            src.lastFocused[m.workspace] = nil
        }
        windows[f]?.display = t
        windows[f]?.workspace = j
        dst.lastFocused[j] = f
        if follow, dst.active != j {
            if let showing = focused, showing != f, windows[showing]?.display == t { dst.lastFocused[dst.active] = showing }
            dst.activate(j)
        }
        if follow, global, j != current { globalPrevious = current }
        settle(before, old: displays)
        if follow { focus(f, afterFrames: true) } else { focusDisplayContent(from) }
        return "moved \(f) \(name(f)) to workspace \(j + 1) on display \(t)\(follow ? " and followed" : "")"
    }

    /// The focused window goes to the workspace showing on the display in `dir`.
    private func handleMoveToDisplay(_ dir: Direction) -> String {
        guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad,
              let t = display(dir, from: m.display, wrap: false), let set = spaces[t] else { return "move to display \(dir): none" }
        return moveWindow(f, to: t, workspace: set.active, follow: true)
    }

    /// The workspace in focus moves, windows and all, to the display in `dir`, and shows there;
    /// the display it left shows another of its own.
    private func handleMoveWorkspaceToDisplay(_ dir: Direction, wrap: Bool) -> String {
        guard global else { return "move workspace to display: needs virtual_workspaces mode = \"global\"" }
        guard let a = commandDisplay(), let sa = spaces[a], let b = display(dir, from: a, wrap: wrap), let sb = spaces[b] else {
            return "move workspace to display \(dir): none"
        }
        let i = sa.active
        let before = snapshot()
        if let f = focused, windows[f]?.display == a, windows[f]?.workspace == i { sa.lastFocused[i] = f }
        sa.exchange(i, with: sb, i)
        carryWorkspace(i, from: a, to: b)
        let leave = workspaceMap().vacate(a, previous: sa.previous)   // a still shows i: another of its own
        guard !leave.isEmpty else {
            sb.exchange(i, with: sa, i)
            carryWorkspace(i, from: b, to: a)
            return "move workspace to display: no other workspace for display \(a) to show"
        }
        sb.activate(i)
        apply(leave)
        settle(before, old: displays)
        return "workspace \(i + 1) moved to display \(b) " + focusDisplayContent(b)
    }

    private func handleToggleScratchpad() -> String {
        var what = ""
        let scratch = windows.filter { $0.value.workspace == WindowManager.scratchpad }.map(\.key).sorted()
        guard !scratch.isEmpty, let d = displays.first(where: { $0.id == commandDisplay() }) ?? displays.first else {
            what = "scratchpad: empty"; return what
        }
        scratchVisible.toggle()
        if scratchVisible {
            // Centred over the current workspace, cascading.
            for (i, wid) in scratch.enumerated() {
                guard let m = windows[wid] else { continue }
                windows[wid]?.display = d.id
                let w = (d.visible.width * 0.7).rounded(), h = (d.visible.height * 0.7).rounded()
                let r = Rect(x: d.visible.midX - w / 2 + Double(i) * 30, y: d.visible.midY - h / 2 + Double(i) * 30,
                             width: w, height: h).rounded
                revealFromSpace(wid)
                shown[wid] = r
                workers[m.pid]?.invalidate(wid)
                workers[m.pid]?.submit([(wid, r)], final: true)
            }
            if let last = scratch.last { focus(last) }
        } else {
            for wid in scratch { hide(wid) }
            let set = spaces[d.id]
            if let set, let back = set.lastFocused[set.active] ?? set.activeTree.windowIDs.first { focus(back) }
        }
        what = "scratchpad \(scratchVisible ? "shown" : "hidden")"
        return what
    }

    private func handleReload() -> String {
        let old = config
        config = Config.load(path: config.file, fallbackMod: .maskCommand)
        configStamp = Config.stamp(config.file)
        resolvedApps = [:]
        if (old.border, old.borderWidth, old.borderRadius, old.borderAngle) != (config.border, config.borderWidth, config.borderRadius, config.borderAngle)
            || old.borderColors != config.borderColors || old.inactiveColors != config.inactiveColors || old.inactiveBorder != config.inactiveBorder {
            for b in inactiveBorders.values { b.close() }
            inactiveBorders = [:]
            border?.close()                          // one border window, never two
            border = makeBorder()
            if config.border, WindowManager.bordersFollow { BorderFollower.shared.start() }
            borderFadedFor = nil
            updateBorder()
        }
        if old.masterRatio != config.masterRatio {
            // Workspaces still at the old default master width follow the new one.
            for set in spaces.values { for i in 0..<set.count where abs(set.masterRatio[i] - old.masterRatio) < 0.001 { set.masterRatio[i] = config.masterRatio } }
        }
        onConfigReload?(config)
        for set in spaces.values { applyWorkspaceLayouts(set) }
        fixWorkspaces()                       // mode or pins may have changed
        refreshBar()
        layoutAll()
        return "reloaded config: \(config.bindings.count) keys, gaps \(Int(config.innerGap))/\(Int(config.outerGap)), focus follows mouse \(config.focusFollowsMouse ? "on" : "off")"
    }

    /// When the last command started (for timing the work it causes).
    private(set) var commandAt: UInt64 = 0

    /// Runs a command; returns what it did (one line), as logged.
    @discardableResult
    func run(_ command: Command, from source: String = "") -> String {
        floatingCache = nil
        // Still holding the saved layout from the start, and the screen is in use (an unlock,
        // a wake or a Space change that never arrived): the wait ends here.
        if trustedAt == nil {
            if screenAsleep || locked {
                if !sessionLocked, !WindowManager.displayAsleep { screenChanged("in use again (seen at a command)", asleep: false) }
            } else if desktopMayBeBack() {
                for pid in workers.keys { scheduleRescan(pid) }
            }
        }
        let t0 = nowNS()
        commandAt = t0
        var what = ""
        switch command {
        case .focus(let dir):
            guard let target = neighbor(dir) else { what = "focus \(dir): nothing"; break }
            focus(target)
            what = "focus \(dir) → \(target) \(name(target))"

        case .swap(let dir):
            what = handleSwap(dir)

        case .toggleSplit:
            guard let f = focused, let m = windows[f], !m.floating else { break }
            trees[m.display]?.toggleSplit(f)
            layout([m.display])
            what = "togglesplit \(f)"

        case .toggleFloat:
            what = handleToggleFloat()

        case .focusFloating:
            what = focusFloating()

        case .zoom:
            guard let f = focused, let m = windows[f], !m.floating else { break }
            zoomed[m.display] = zoomed[m.display] == f ? nil : f
            layout([m.display])
            what = "zoom \(f) \(zoomed[m.display] == f ? "on" : "off")"

        case .fullscreen:
            what = handleFullscreen()

        case .close:
            guard let f = focused, let m = windows[f] else { break }
            guard mayClose(f, m) else { what = "close \(f): refused (open before this test daemon started)"; break }
            askToClose(f, m)
            what = "close \(f)"

        case .closeWindow(let wid):
            guard let m = windows[wid] else { what = "close \(wid): not managed"; break }
            guard mayClose(wid, m) else { what = "close \(wid): refused (open before this test daemon started)"; break }
            askToClose(wid, m)
            what = "close \(wid)"

        case .resize(let px, let axis, let window):
            what = handleResize(px, axis, window)

        case .setAnimate(let on):
            config.animate = on
            what = "animate \(on ? "on" : "off")"

        case .focusWindow(let wid):
            guard windows[wid] != nil else { what = "focus \(wid): not managed"; break }
            if windows[wid]?.workspace == WindowManager.scratchpad, !scratchVisible { run(.toggleScratchpad) }
            focus(wid)
            what = "focus → \(wid) \(name(wid))"

        case .switchWorkspace(let i):
            if global { what = switchGlobal(to: i); break }
            guard let d = commandDisplay() else { break }
            what = switchWorkspace(d, to: i)

        case .moveToWorkspace(let j, let follow):
            what = global ? moveFocusedGlobal(to: j, follow: follow) : moveFocused(to: j, follow: follow)

        case .stepWorkspace(let forward, let skipEmpty) where global:
            what = stepGlobal(forward: forward, skipEmpty: skipEmpty)

        case .lastWorkspace where global:
            guard let p = globalPrevious else { what = "last workspace: none"; break }
            what = switchGlobal(to: p)

        case .cycleDisplay(let forward):
            what = handleCycleDisplay(forward)

        case .focusDisplayIndex(let n):
            // Rift's N: the main display first, then the others left to right.
            let order = displays.prefix(1) + displays.dropFirst().sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
            guard order.indices.contains(n) else { what = "focus display \(n): none"; break }
            what = "focus display \(order[n].id) " + focusDisplayContent(order[n].id)

        case .moveToDisplay(let dir):
            what = handleMoveToDisplay(dir)

        case .moveWorkspaceToDisplay(let dir, let wrap):
            what = handleMoveWorkspaceToDisplay(dir, wrap: wrap)

        case .simulateDisplay(let id, let on):
            if on { WindowManager.simulatedOff.remove(id) } else { WindowManager.simulatedOff.insert(id) }
            displaysChanged()
            what = "display \(id) \(on ? "back" : "taken away") (simulated)"

        case .stepWorkspace(let forward, let skipEmpty):
            guard let d = commandDisplay(), let set = spaces[d],
                  let i = set.step(forward: forward, skipEmpty: skipEmpty, wrap: config.wrapWorkspaces) else {
                what = "\(forward ? "next" : "previous") workspace: none"; break
            }
            what = switchWorkspace(d, to: i)

        case .lastWorkspace:
            guard let d = commandDisplay(), let p = spaces[d]?.previous else { what = "last workspace: none"; break }
            what = switchWorkspace(d, to: p)

        case .setFocusFollowsMouse(let on):
            config.focusFollowsMouse = on
            what = "focus follows mouse \(on ? "on" : "off")"

        case .cycle(let forward):
            guard let f = focused, let m = windows[f], let ids = trees[m.display]?.windowIDs,
                  let i = ids.firstIndex(of: f), ids.count > 1 else { break }
            let target = ids[(i + (forward ? 1 : ids.count - 1)) % ids.count]
            focus(target)
            what = "\(forward ? "next" : "prev") window → \(target) \(name(target))"

        case .newWindow(let spec, let menu, let item):
            what = handleNewWindow(spec, menu, item)

        case .swallow:
            return "swallowed a key"

        case .focusDisplay(let dir):
            what = handleFocusDisplay(dir)

        case .cycleLayout, .setLayout:
            guard let d = commandDisplay(), let set = spaces[d] else { break }
            if case .setLayout(let mode) = command { set.modes[set.active] = mode }
            else { set.modes[set.active] = set.modes[set.active] == .dwindle ? .master : .dwindle }
            layout([d])
            stateChanged()
            what = "layout → \(set.modes[set.active] == .master ? "master-stack" : "dwindle")"

        case .moveToScratchpad:
            what = handleMoveToScratchpad()

        case .toggleScratchpad:
            what = handleToggleScratchpad()

        case .toggleStack:
            what = handleToggleStack()

        case .join(let dir):
            what = handleJoin(dir)

        case .unjoin:
            what = handleUnjoin()

        case .exec(let argv):
            what = handleExec(argv)

        case .retile:
            minSizes.removeAll()          // relearned if they still apply
            appMinSizes.removeAll()
            unchecked.removeAll()
            for (wid, m) in windows { workers[m.pid]?.invalidate(wid) }
            for pid in workers.keys { rescan(pid) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.layoutAll() }
            what = "retile"

        case .reload:
            what = handleReload()

        case .openSettings:
            onOpenSettings?()
            what = "settings window"

        case .snapshotSettings(let pane, let path):
            onSnapshotSettings?(pane, path)
            what = "settings snapshot \(pane) → \(path)"

        case .key(let args):
            onKey?(args)
            what = "key \(args.joined(separator: " "))"

        case .rule(let args):
            onRule?(args)
            what = "rule \(args.joined(separator: " "))"

        case .closeSettings:
            onCloseSettings?()
            what = "settings window closed"

        case .setConfig(let section, let key, let value):
            let ok = ConfigFile.set([(section, key, TOMLEdit.Value(parsing: value))], in: config.file)
            what = ok ? "set [\(section)] \(key) = \(TOMLEdit.Value(parsing: value).toml) in \(config.file)" : "couldn't write \(config.file)"
            if ok { run(.reload) }

        case .simulateHang(let seconds):
            Thread.sleep(forTimeInterval: seconds)
            what = "hung for \(seconds) s (simulated)"

        case .simulateFault(let name, let on):
            (name == "space-hide" ? SpaceHider.failHides : AppWorker.failBatch).set(on ? 1 : 0)
            what = "simulated fault \(name) \(on ? "on" : "off")"

        case .simulateLock(let on):
            WindowManager.simulatedLocked = on
            WindowManager.simulatedDark = on
            screenChanged(on ? "simulated lock" : "simulated unlock", asleep: on)
            what = "simulate \(on ? "lock" : "unlock")"

        case .simulateScreen(let asleep):
            WindowManager.simulatedDark = asleep || WindowManager.simulatedLocked   // the lock screen hides windows until unlock
            screenChanged(asleep ? "simulated sleep" : "simulated wake", asleep: asleep)
            what = "simulate \(asleep ? "sleep" : "wake")"

        case .dump:
            return dump()
        case .doctor:
            return doctor()

        case .quit:
            restoreAndExit()
        }
        applyBorder()          // with the key press, not behind the events the command causes
        log(String(format: "%@  [%@%.0f µs hot path]", what, source.isEmpty ? "" : source + ", ", Double(nowNS() - t0) / 1e3))
        return what
    }

    private func handleSwap(_ dir: Direction) -> String {
        guard let f = focused, let fm = windows[f], !fm.floating,
              let target = neighbor(dir), let tm = windows[target], !tm.floating else { return "swap: nothing" }
        swapTiles(f, target)
        focusedDisplay = tm.display
        layout([fm.display, tm.display])
        return "swap \(dir) \(f)↔\(target)"
    }

    private func handleToggleFloat() -> String {
        guard let f = focused, let m = windows[f] else { return "" }
        if m.floating {
            windows[f]?.floating = false
            let d = displays.first { $0.id == m.display } ?? displays[0]
            trees[m.display]?.insert(f, splitting: nil, in: d.visible, gap: config.innerGap)
        } else {
            windows[f]?.floating = true
            trees[m.display]?.remove(f)
            if zoomed[m.display] == f { zoomed[m.display] = nil }
            lastFrames[f] = nil
        }
        workers[m.pid]?.invalidate(f)
        layout([m.display])
        return "float \(f) → \(windows[f]?.floating == true ? "floating" : "tiled")"
    }

    private func handleFullscreen() -> String {
        var what = ""
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if let f = focused, let m = windows[f], m.pid == front {
            // Leaving native fullscreen makes a new window; this puts it back in place.
            fullscreenHome[f] = (m.display, m.workspace, trees[m.display]?.spot(of: f), m.pid)
            workers[m.pid]?.toggleFullscreen(f)
            what = "fullscreen \(f)"
        } else if let w = workers[front] {
            w.toggleFullscreen(nil)       // the app's window may be fullscreen (unmanaged)
            what = "fullscreen: \(w.name)'s focused window"
        }
        return what
    }

    private func handleResize(_ px: Double, _ axis: Orientation?, _ window: WindowID?) -> String {
        guard let f = window ?? focused, let m = windows[f], !m.floating,
              let d = displays.first(where: { $0.id == m.display }), let tree = trees[m.display] else { return "" }
        if let set = spaces[m.display], set.modes[set.active] == .master, axis != .vertical {
            let grow = tree.windowIDs.first == f ? px : -px
            set.masterRatio[set.active] = min(0.9, max(0.1, set.masterRatio[set.active] + grow / d.visible.width))
            layout([m.display])
            return "master width \(Int(set.masterRatio[set.active] * 100))%"
        }
        // resize_window_by has no axis: try width, then height.
        let axes: [Orientation] = axis.map { [$0] } ?? [.horizontal, .vertical]
        var held = false
        let done = axes.first {
            let outcome = tree.tryResize(f, by: px, axis: $0, in: d.visible, gap: config.innerGap, outer: config.outerGap)
            if outcome == .held { held = true }
            return outcome == .moved
        }
        if done == nil, held {
            // Minimum sizes hold it: check they're still true; if one isn't, this runs again.
            unchecked.formUnion(tree.windowIDs.filter { minSizes[$0] != nil })
            heldResize = (f, px, axis, nowNS())
        }
        layout([m.display])
        return "resize \(f) \(done == .vertical ? "height" : "width") by \(Int(px))px\(done != nil ? "" : held ? " (held: a minimum size is in the way)" : " (no divider)")"
    }

    private func handleMoveToScratchpad() -> String {
        guard let f = focused, let m = windows[f] else { return "" }
        if !m.floating {
            spaces[m.display]?.remove(f)
            lastFrames[f] = nil
            layout([m.display])
        }
        windows[f]?.floating = true
        windows[f]?.workspace = WindowManager.scratchpad
        if !scratchVisible {
            hide(f)
            // Don't leave focus on a window that's now hidden.
            let set = spaces[m.display]
            let back = set?.lastFocused[set!.active].flatMap { $0 != f && windows[$0]?.workspace == set!.active ? $0 : nil }
                ?? set?.activeTree.windowIDs.first
            if let back { focus(back) } else { focused = nil; updateBorder() }
        }
        stateChanged()
        return "moved \(f) \(name(f)) to the scratchpad"
    }

    private func handleToggleStack() -> String {
        guard let f = focused, let m = windows[f], !m.floating,
              let d = displays.first(where: { $0.id == m.display }), let tree = trees[m.display],
              tree.toggleStack(f, in: d.visible, gap: config.innerGap) else { return "stack: nothing" }
        layout([m.display])
        focus(f)
        return tree.stack(of: f).map { "stacked \($0.count) windows" } ?? "unstacked"
    }

    private func handleJoin(_ dir: Direction) -> String {
        guard let f = focused, let m = windows[f], !m.floating, let target = neighbor(dir),
              let tm = windows[target], tm.display == m.display, !tm.floating,
              let d = displays.first(where: { $0.id == m.display }) else { return "join: nothing" }
        trees[m.display]?.join(f, into: target, in: d.visible, gap: config.innerGap)
        layout([m.display])
        focus(f)
        return "joined \(f) into \(target)'s stack"
    }

    private func handleUnjoin() -> String {
        guard let f = focused, let m = windows[f], let d = displays.first(where: { $0.id == m.display }),
              trees[m.display]?.stack(of: f) != nil else { return "unjoin: not stacked" }
        trees[m.display]?.unjoin(f, in: d.visible, gap: config.innerGap)
        layout([m.display])
        focus(f)
        return "unjoined \(f)"
    }

    private func handleExec(_ argv: [String]) -> String {
        var what = ""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); what = "exec \(argv.joined(separator: " "))" }
        catch { what = "exec failed: \(error.localizedDescription)" }
        return what
    }

    /// Reserves a tile for `bundleID`'s next window and lays out now, so
    /// neighbours make room while the app opens it.
    private func reserveSlot(for bundleID: String, timeout: Double) {
        let id = nextPlaceholder
        nextPlaceholder &+= 1
        let display = focused.flatMap { windows[$0]?.display } ?? displays.first?.id ?? 0
        guard let d = displays.first(where: { $0.id == display }) else { return }
        trees[display]?.insert(id, splitting: focused, in: d.visible, gap: config.innerGap)
        slots[bundleID, default: []].append(Slot(id: id, display: display))
        log("  reserved a slot for \(bundleID)")
        layout([display], instantFor: bundleID)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, let i = self.slots[bundleID]?.firstIndex(where: { $0.id == id }) else { return }
            self.slots[bundleID]?.remove(at: i)
            self.spaces[display]?.remove(id)
            self.log("  reserved slot for \(bundleID) expired")
            self.layout([display])
        }
    }

    private func takeSlot(_ bundleID: String) -> Slot? {
        guard var list = slots[bundleID], !list.isEmpty else { return nil }
        let slot = list.removeFirst()
        slots[bundleID] = list
        guard trees[slot.display]?.contains(slot.id) == true else {
            spaces[slot.display]?.remove(slot.id)   // workspace changed meanwhile: drop it
            return nil
        }
        return slot
    }

    // MARK: Workspaces

    /// Display commands act on: the focused window's, else the last focused one,
    /// else the pointer's.
    private func commandDisplay() -> CGDirectDisplayID? {
        if let f = focused, let d = windows[f]?.display { return d }
        if let d = focusedDisplay, displays.contains(where: { $0.id == d }) { return d }
        let p = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let ax = CGPoint(x: p.x, y: primaryHeight - p.y)
        return displays.first { contains($0.frame, ax) }?.id ?? displays.first?.id
    }

    /// Shows workspace `i` on display `d`: incoming windows return first, then
    /// outgoing ones are parked. Moves only, no animation.
    @discardableResult
    private func switchWorkspace(_ d: CGDirectDisplayID, to i: Int, focus target: WindowID? = nil, backAndForth: Bool? = nil) -> String {
        guard let set = spaces[d] else { return "workspace: no display" }
        focusedDisplay = d
        if let f = focused, windows[f]?.display == d, windows[f]?.workspace == set.active { set.lastFocused[set.active] = f }
        guard let old = set.activate(i, backAndForth: backAndForth ?? config.backAndForth) else { return "workspace \(i + 1): already showing" }
        let new = set.active
        suppressFollowUntil = nowNS() + 400_000_000
        if zoomed[d] != nil { zoomed[d] = nil }

        layout([d], animated: false)                                    // incoming tiled windows
        for (wid, m) in windows where m.display == d && m.workspace == new && m.floating {
            unpark(wid, m)                                              // incoming floating windows
        }
        let outgoing = windows.filter { $0.value.display == d && $0.value.workspace == old }.map(\.key)
        revealPending[d] = revealPending[d]?.filter { w in windows[w].map(isShowing) ?? false }
        revealReady[d] = revealReady[d]?.filter { w in windows[w].map(isShowing) ?? false }
        if hidesInSpace, !(revealPending[d] ?? []).isEmpty {
            // Incoming windows wait for their new frames: the outgoing ones stay until then (at
            // most 120 ms), so the screen goes from one workspace to the other, never to neither.
            heldHides[d, default: []].formUnion(outgoing)          // released by revealLanded
        } else {
            releaseHeld(d)
            for wid in outgoing { hide(wid) }
        }
        if hidesInSpace { flushSpaces() }          // hide and show now, not after what main has queued
        updateCovers()
        stateChanged()
        checkParkedExposure(outgoing)

        let remembered = set.lastFocused[new].flatMap { windows[$0]?.workspace == new ? $0 : nil }
        let floatingHere = windows.first { $0.value.display == d && $0.value.workspace == new && $0.value.floating }?.key
        if let next = target ?? remembered ?? set.activeTree.windowIDs.first ?? floatingHere {
            focus(next, afterFrames: true)
        } else {
            focused = nil
            focusDesktop()
        }
        return "workspace \(old + 1) → \(new + 1) on \(d)"
    }

    /// Move the focused window to workspace `j` of its display.
    private func moveFocused(to j: Int, follow: Bool) -> String {
        guard let f = focused, let m = windows[f], let set = spaces[m.display],
              (0..<set.count).contains(j), j != m.workspace,
              let d = displays.first(where: { $0.id == m.display }) else { return "move: nothing to move" }
        if m.floating {
            windows[f]?.workspace = j
        } else {
            set.move(f, to: j, in: d.visible, gap: config.innerGap)
            windows[f]?.workspace = j
            if zoomed[m.display] == f { zoomed[m.display] = nil }
        }
        if follow {
            switchWorkspace(m.display, to: j, focus: f)
        } else {
            set.lastFocused[j] = f
            hide(f)
            updateCovers()
            stateChanged()
            checkParkedExposure([f])
            layout([m.display])
            let next = set.lastFocused[set.active].flatMap { windows[$0]?.workspace == set.active ? $0 : nil }
                ?? set.activeTree.windowIDs.first
            if let next { focus(next) } else { focused = nil; focusDesktop() }
        }
        return "moved \(f) \(name(f)) to workspace \(j + 1)\(follow ? " and followed" : "")"
    }

    /// Parks a window off the display's bottom corner (a sliver stays; see ParkingCovers).
    private func hide(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil) {
        guard hidesInSpace, let m = windows[wid] else { park(wid, carry: carry); return }
        anims[wid] = nil
        lastFrames[wid] = nil
        actualFrames[wid] = nil
        overlapCache[m.display] = nil
        // Moved to another display while hidden: its frame follows (a write lands while hidden).
        if let carry, m.floating, let b = SkyLight.bounds(wid) {
            workers[m.pid]?.submit([(wid, carry(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)))], final: true)
        }
        hideInSpace(wid)
    }

    /// Parks a window off the display's bottom corner (a sliver stays; see ParkingCovers).
    private func park(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil) {
        guard let m = windows[wid], let d = displays.first(where: { $0.id == m.display }) else { return }
        anims[wid] = nil
        lastFrames[wid] = nil
        actualFrames[wid] = nil
        overlapCache[m.display] = nil
        if m.floating {
            let pid = m.pid
            workers[m.pid]?.park(wid, display: d.frame, others: displays.filter { $0.id != d.id }.map(\.frame), carry: carry) { [weak self] r in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.parkedFrames[wid] = .init(x: r.x, y: r.y, width: r.width, height: r.height, pid: pid)
                    self.save()                                      // now, not 0.5 s later
                }
            }
            return
        }
        let size = shown[wid] ?? openedAt[wid] ?? Rect(x: 0, y: 0, width: 800, height: 600)
        let rect = WindowManager.parkRect(display: d.frame, width: size.width, height: size.height,
                                          others: displays.filter { $0.id != d.id }.map(\.frame))
        shown[wid] = rect
        // Not `final`: macOS keeps the title bar on screen, so a parked window never lands
        // exactly where asked, and the landing re-check would re-send it after every switch.
        workers[m.pid]?.submit([(wid, rect)], final: false)
    }

    /// Bottom-right corner of `display`, or bottom-left if that overlaps other
    /// displays less.
    nonisolated static func parkRect(display: Rect, width: Double, height: Double, others: [Rect]) -> Rect {
        let candidates = [Rect(x: display.maxX - 1, y: display.maxY - 1, width: width, height: height),
                          Rect(x: display.x - width + 1, y: display.maxY - 1, width: width, height: height)]
        func overlap(_ r: Rect) -> Double {
            others.reduce(0) { acc, o in
                let w = max(0, min(r.maxX, o.maxX) - max(r.x, o.x)), h = max(0, min(r.maxY, o.maxY) - max(r.y, o.y))
                return acc + w * h
            }
        }
        return candidates.min { overlap($0) < overlap($1) } ?? candidates[0]
    }

    private func leftCorner(_ d: Display) -> Bool {
        let others = displays.filter { $0.id != d.id }.map(\.frame)
        return WindowManager.parkRect(display: d.frame, width: 800, height: 600, others: others).x < d.frame.x
    }

    /// Shows the sliver covers where windows are parked, after the command.
    private func updateCovers() {
        DispatchQueue.main.async { [weak self] in self?.applyCovers() }
    }

    private func applyCovers() {
        var parked = Set<CGDirectDisplayID>()
        for (wid, m) in windows where !spaceHidden.contains(wid) {
            if let set = spaces[m.display], m.workspace != set.active { parked.insert(m.display) }
        }
        covers.update(displays: displays, parked: parked) { [unowned self] d in self.leftCorner(d) }
    }

    /// Logs parked windows that show more than the cover hides.
    private func checkParkedExposure(_ wids: [WindowID]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            for wid in wids {
                guard let m = self.windows[wid], !self.spaceHidden.contains(wid), let set = self.spaces[m.display], m.workspace != set.active,
                      let d = self.displays.first(where: { $0.id == m.display }), let b = SkyLight.bounds(wid) else { continue }
                let w = max(0, min(b.maxX, d.frame.maxX) - max(b.minX, d.frame.x))
                if w > ParkingCovers.stripWidth {
                    self.log("  parked window \(wid) \(self.name(wid)) still shows \(Int(w)) px — more than the cover hides")
                }
            }
        }
    }

    /// Refresh the menu bar now and save state shortly, both off the hot path.
    private static let saveQueue = DispatchQueue(label: "miter.state", qos: .utility)
    /// Snapshot now, write in order off main.
    private func save() {
        guard trustedAt != nil else { return }      // nothing seen yet that the file doesn't know better
        let s = currentState(); WindowManager.saveQueue.async { s.save() }
    }

    private func stateChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.global, !self.workspaceMap().problems.isEmpty { self.fixWorkspaces() }   // a window arrived with an old place
            self.onBarChanged?(self.barState())
        }
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.savePending = false
            self.save()
        }
    }

    private func refreshBar() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onBarChanged?(self.barState())
        }
    }

    /// What the menu bar shows: each display's workspaces, left to right (shared workspaces and
    /// several displays), else the display in use's.
    func barState() -> StatusBar.State {
        let map = workspaceMap()
        let focusedD = commandDisplay()
        let persistent = min(config.menuBarPersistent, map.count)
        func group(_ d: CGDirectDisplayID, free: [Int]) -> StatusBar.Group {
            let occupied = map.occupied[d] ?? []
            let active = spaces[d]?.active ?? 0
            return .init(display: d, name: WindowManager.displayName(d) ?? "display \(d)",
                         workspaces: occupied.union(free).union([active]).sorted(), occupied: occupied,
                         active: active, focused: d == focusedD)
        }
        let byPlace = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }.map(\.id)
        if global, byPlace.count > 1, config.menuBarDisplays != .focused {
            let free = (0..<persistent).filter { map.home($0) == nil }
            return .init(groups: byPlace.map { d in group(d, free: free.filter { map.target($0, from: focusedD ?? d) == d }) },
                         style: config.menuBarDisplays, main: displays.first?.id ?? 0)
        }
        guard let d = focusedD else { return .init(groups: [], style: .focused, main: 0) }
        let free = global ? (0..<persistent).filter { map.home($0) == nil || map.home($0) == d } : Array(0..<persistent)
        return .init(groups: [group(d, free: free)], style: .focused, main: displays.first?.id ?? 0)
    }

    /// Restores the previous run's layouts before apps report their windows;
    /// windows that don't come back are pruned later.
    private func restoreLayouts() {
        // Window ids restart at login: trust only ids whose process still runs.
        let alive = { (wid: WindowID) -> Bool in
            guard let p = self.restored.windows[String(wid)] else { return false }
            return NSRunningApplication(processIdentifier: p.pid) != nil
        }
        var expected = Set<WindowID>()
        var stale = 0
        for (key, saved) in restored.layouts ?? [:] {
            guard let id = CGDirectDisplayID(key), let set = spaces[id] else { continue }
            for (i, w) in saved.enumerated() where i < set.count {
                set.trees[i].restore(w.tree)
                let keep = Set(set.trees[i].windowIDs.filter(alive))
                stale += set.trees[i].windowIDs.count - keep.count
                set.trees[i].prune(keeping: keep)
                set.modes[i] = w.mode
                set.masterRatio[i] = w.masterRatio
                expected.formUnion(set.trees[i].windowIDs)
            }
        }
        for (key, m) in restored.minSizes ?? [:] { if let wid = WindowID(key), alive(wid) { minSizes[wid] = m } }
        appMinSizes = restored.appMinSizes ?? [:]
        for (key, h) in restored.fullscreen ?? [:] where NSRunningApplication(processIdentifier: h.pid) != nil {
            if let wid = WindowID(key) { fullscreenHome[wid] = (h.display, h.workspace, h.spot, h.pid) }
        }
        for set in spaces.values { applyWorkspaceLayouts(set) }
        if stale > 0 { log("ignored \(stale) saved tile(s) of processes no longer running") }
        guard !expected.isEmpty else { return }
        log("restored the layout of \(expected.count) window(s)")
        pruneRestored(expected, tries: 8)
    }

    /// Drops restored tiles whose windows aren't on screen; rechecks the rest later.
    private func pruneRestored(_ expected: Set<WindowID>, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4 * WindowManager.graceScale) { [weak self] in
            guard let self else { return }
            // Not while the screen can't be trusted: nothing is listed then.
            if self.screenUnreliable || self.trustedAt == nil { self.pruneRestored(expected, tries: tries); return }
            // A display showing a fullscreen app's Space lists none of its desktop's windows: they wait.
            let unseen = expected.filter { self.windows[$0] == nil }
            let behind = unseen.filter { w in self.placeInTrees(w).map { self.awayOn($0.display.id) } ?? false }
            if !behind.isEmpty { self.pruneRestored(behind, tries: tries) }
            let missing = unseen.subtracting(behind).filter { self.placeInTrees($0) != nil }
            guard !missing.isEmpty else { return }
            let shown = WindowManager.onScreenWindowIDs()
            let gone = tries > 1 ? missing.filter { !shown.contains($0) } : missing
            for w in gone {
                for set in self.spaces.values { for tree in set.trees where tree.contains(w) { tree.remove(w) } }
                self.minSizes[w] = nil
            }
            if !gone.isEmpty {
                self.log("dropped \(gone.count) window(s) from the restored layout (closed meanwhile)")
                self.layoutAll()
                self.stateChanged()
            }
            let waiting = missing.subtracting(gone)
            if !waiting.isEmpty { self.pruneRestored(waiting, tries: tries - 1) }
        }
    }

    /// The display and workspace whose tree already holds `wid` (restored layout).
    private func placeInTrees(_ wid: WindowID) -> (display: Display, workspace: Int)? {
        for d in displays {
            if let set = spaces[d.id], let i = set.workspace(of: wid) { return (d, i) }
        }
        return nil
    }

    private func currentState() -> SavedState {
        var s = SavedState()
        // While starting, keep saved places of windows not reported yet.
        for (key, place) in restored.windows where stillRestoring(place.pid)
            && (workers[place.pid] != nil || NSRunningApplication(processIdentifier: place.pid) != nil) {
            var place = place                      // renumbered at start: saved as such, or the next start does it again
            if let to = startMoves[place.display]?[place.workspace] { place.display = to.display; place.workspace = to.workspace }
            s.windows[key] = place
        }
        for (wid, m) in windows {
            s.windows[String(wid)] = .init(display: m.display, workspace: m.workspace, pid: m.pid, floating: m.floating ? true : nil)
        }
        for (d, set) in spaces { s.active[String(d)] = set.active }
        if !fullscreenHome.isEmpty {
            s.fullscreen = Dictionary(uniqueKeysWithValues: fullscreenHome.map {
                (String($0.key), .init(display: $0.value.display, workspace: $0.value.workspace, pid: $0.value.pid, spot: $0.value.spot))
            })
        }
        var layouts: [String: [SavedState.SavedWorkspace]] = [:]
        for (d, set) in spaces {
            layouts[String(d)] = (0..<set.count).map {
                .init(tree: set.trees[$0].saved, mode: set.modes[$0], masterRatio: set.masterRatio[$0])
            }
        }
        s.layouts = layouts
        s.minSizes = Dictionary(uniqueKeysWithValues: minSizes.map { (String($0.key), $0.value) })
        s.appMinSizes = appMinSizes
        var parked = Dictionary(uniqueKeysWithValues: parkedFrames.map { (String($0.key), $0.value) })
        for (key, p) in restored.parked ?? [:] where parked[key] == nil && stillRestoring(p.pid)
            && NSRunningApplication(processIdentifier: p.pid) != nil {   // apps that haven't answered yet keep theirs
            parked[key] = p
        }
        s.parked = parked
        return s
    }

    private func focusDesktop() {
        // Nothing to focus: activate Finder so typing can't reach a parked window.
        // Async, since activation blocks briefly.
        DispatchQueue.main.async {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        }
    }

    private func isOffscreen(_ r: Rect) -> Bool {
        !displays.contains { d in
            let w = min(r.maxX, d.frame.maxX) - max(r.x, d.frame.x)
            let h = min(r.maxY, d.frame.maxY) - max(r.y, d.frame.y)
            return w > 60 && h > 60
        }
    }

    /// Back from parking; centred if where it was isn't known (and it's off screen).
    private func unpark(_ wid: WindowID, _ m: Managed, carry: (@Sendable (Rect) -> Rect)? = nil) {
        if revealFromSpace(wid) { stateChanged(); return }      // its frame is where it was (carried while hidden)
        workers[m.pid]?.unpark(wid, carry: carry) { [weak self] restored in
            DispatchQueue.main.async {
                guard let self else { return }
                self.parkedFrames[wid] = nil
                if !restored, let b = SkyLight.bounds(wid),
                   !self.displays.contains(where: { $0.visible.cg.intersection(b).width > b.width / 2 }) {
                    self.recenter(wid, pid: m.pid, frame: Rect(x: b.minX, y: b.minY, width: b.width, height: b.height))
                }
                self.stateChanged()
            }
        }
    }

    private func recenter(_ wid: WindowID, pid: pid_t, frame: Rect) {
        guard let d = displays.first else { return }
        let r = Rect(x: d.visible.midX - frame.width / 2, y: d.visible.midY - frame.height / 2,
                     width: min(frame.width, d.visible.width), height: min(frame.height, d.visible.height)).rounded
        workers[pid]?.submit([(wid, r)], final: true)
        log("  window \(wid) was off-screen; brought it back")
    }

    /// Brings every parked window back on screen, then exits.
    func restoreAndExit() -> Never {
        if trustedAt != nil {
            let state = currentState()
            WindowManager.saveQueue.sync { state.save() }
        }
        border?.show(around: nil)
        covers.hideAll()
        if hidesInSpace, !spaceHidden.isEmpty {
            // Everything hidden in our Space back on its display's desktop, then the Space goes.
            let hidden = spaceHidden
            for wid in hidden { revealFromSpace(wid) }
            flushSpaces()
            let end = Date().addingTimeInterval(0.6)
            while Date() < end, !Set(WindowManager.onScreenWindows().keys).isSuperset(of: hidden) { usleep(10_000) }
            // The Space isn't destroyed here (with a window still in it, untested): it goes with us.
        }
        let group = DispatchGroup()
        for (id, set) in spaces {
            guard let d = displays.first(where: { $0.id == id }) else { continue }
            for i in 0..<set.count where i != set.active {
                var perApp: [pid_t: [(WindowID, Rect)]] = [:]
                for (wid, r) in tileFrames(d, workspace: i) {
                    if let pid = windows[wid]?.pid { perApp[pid, default: []].append((wid, r)) }
                }
                for (pid, batch) in perApp {
                    group.enter()
                    workers[pid]?.submit(batch, final: true) { _, _ in group.leave() }
                }
            }
        }
        for (wid, m) in windows where m.floating && m.workspace != spaces[m.display]?.active {
            group.enter()
            workers[m.pid]?.unpark(wid, done: { _ in group.leave() })
        }
        let restored = group.wait(timeout: .now() + 1.5) == .success
        print(restored ? "restored all windows; bye" : "restored windows (some apps didn't answer in time); bye")
        exit(0)
    }

    private var resolvedApps: [String: (url: URL, bundleID: String)] = [:]

    /// `default_browser`, a bundle id or an app name. Cached until reload (the
    /// lookup is slow).
    private func resolveApp(_ spec: String) -> (url: URL, bundleID: String)? {
        guard !spec.contains("/"), !spec.contains("..") else { return nil }
        if let hit = resolvedApps[spec] { return hit }
        let ws = NSWorkspace.shared
        var url: URL?
        if spec == "default_browser" {
            url = ws.urlForApplication(toOpen: URL(string: "https://example.com")!)
        } else if let u = ws.urlForApplication(withBundleIdentifier: spec) {
            url = u
        } else if let running = ws.runningApplications.first(where: { $0.localizedName == spec }) {
            url = running.bundleURL
        } else {
            let candidate = URL(fileURLWithPath: "/Applications/\(spec).app")
            if FileManager.default.fileExists(atPath: candidate.path) { url = candidate }
        }
        guard let url, let bid = Bundle(url: url)?.bundleIdentifier else { return nil }
        let hit = (url, bid)
        resolvedApps[spec] = hit
        return hit
    }

    private func borderShows(_ f: WindowID) -> Bool {
        guard let m = windows[f], !isClosing(f) else { return false }
        return m.workspace == spaces[m.display]?.active || (m.workspace == WindowManager.scratchpad && scratchVisible)
    }

    /// Asks for the border to move to the focused window's frame: once per run-loop turn,
    /// or sooner when a command ends (`applyBorder`).
    /// Faded out while the window animates; tick calls this again when it lands.
    private func updateBorder() {
        guard border != nil, !borderPending else { return }
        borderPending = true
        DispatchQueue.main.async { [weak self] in self?.applyBorder() }
    }
    private var borderPending = false

    /// Does a requested border update now. Commands call it before they return: left to the
    /// main queue, it waits behind the events the command causes (see CLAUDE.md).
    private func applyBorder() {
        guard borderPending else { return }
        borderPending = false
        guard let border else { return }
        guard let f = focused, borderShows(f), !NSApp.isActive else {
            borderFadedFor = nil; border.show(around: nil); followBorder(nil, around: nil); updateInactiveBorders(); return
        }
        if borderDragHold == f, dragFollowed { updateInactiveBorders(); return }     // the follower has it
        // On its way back from our Space (a switch waiting for its frame): the ring stays around
        // the window still showing and moves when this one shows (revealLanded).
        if spaceHidden.contains(f) { return }
        if anims[f] != nil || borderDragHold == f {
            if borderFadedFor != f { border.fadeOut(); borderFadedFor = f }
            followBorder(nil, around: nil)
            updateInactiveBorders()
            return
        }
        let frame = restingFrame(f)?.cg
            ?? shown[f]?.cg
            ?? SkyLight.bounds(f)
        borderDrawnAt = frame
        // Cut with the order last read; recutBorder reads the new one off the main thread.
        let holes = frame.map { borderHoles(for: f, around: $0, order: lastOrder) } ?? []
        let corner = corner(of: f)
        if borderFadedFor == f, let frame {
            border.fadeIn(around: frame, holes: holes, corner: corner)   // its animation just landed
        } else {
            border.show(around: frame, holes: holes, corner: corner)
        }
        followBorder(f, around: frame)
        borderFadedFor = nil
        refreshBorderHoles()          // follow the order as the focus change lands
        updateInactiveBorders()
    }

    private func focus(_ target: WindowID, afterFrames: Bool = false) {
        focused = target
        updateBorder()
        if let m = windows[target] {
            // Tiles rarely overlap: no raise unless zoomed, stacked or overlapping.
            let stacked = trees[m.display]?.stack(of: target) != nil
            if stacked { trees[m.display]?.activate(target) }
            workers[m.pid]?.focus(target, raise: m.floating || stacked || zoomed[m.display] != nil || tilesOverlap(m.display),
                                  afterFrames: afterFrames)
        }
    }

    /// From a tile: raise this display's floating windows and focus the last used.
    /// From a floating window: back to the last tile.
    private func focusFloating() -> String {
        guard let d = focused.flatMap({ windows[$0]?.display }) ?? focusedDisplay else { return "focus floating: no display" }
        if let f = focused, windows[f]?.floating == true {
            let tiles = trees[d]?.windowIDs ?? []
            guard let back = lastTile.flatMap({ tiles.contains($0) ? $0 : nil }) ?? tiles.first else { return "focus tile: none" }
            focus(back)
            return "focus tile \(back)"
        }
        var floats = windows.filter { $0.value.floating && $0.value.display == d && isShowing($0.value) }.map(\.key)
        guard !floats.isEmpty else { return "focus floating: none showing" }
        // Front to back, last-used at the end (focused last, so on top).
        let order = WindowManager.onScreenOrder().order
        floats.sort { (order.firstIndex(of: $0) ?? .max) > (order.firstIndex(of: $1) ?? .max) }
        if let l = lastFloating, let i = floats.firstIndex(of: l) { floats.append(floats.remove(at: i)) }
        let target = floats.removeLast()
        func next(_ rest: ArraySlice<WindowID>) {
            guard let wid = rest.first, let m = windows[wid] else { focus(target); return }
            workers[m.pid]?.focus(wid, raise: true) { [weak self] in
                guard self != nil else { return }
                next(rest.dropFirst())
            }
        }
        next(floats[...])
        return "focus floating \(target)" + (floats.isEmpty ? "" : " (raised \(floats.count) more)")
    }

    /// The window being moved or resized with the mouse (border hidden until release).
    private var borderDragHold: WindowID?
    /// The frame the border was last drawn around (for spotting a drag early).
    private var borderDrawnAt: CGRect?

    /// Floating windows over the focused window's border and in front of it.
    private func borderHoles(for f: WindowID, around frame: CGRect, order: [WindowID]) -> [CGRect] {
        if WindowManager.bordersOrdered { return [] }     // the window order does it
        // Tiles count only when they overlap: beside each other, none is over another's ring.
        let tiles = windows[f].map { tilesCanCover($0.display) } ?? false
        return framesInFront(of: f, overlapping: frame.insetBy(dx: -20, dy: -20), floatingOnly: !tiles, order: order)
    }

    /// Is a floating window showing on `f`'s display? Only those can be in front of the
    /// border; without one, no window order is needed.
    private func floatingShowing(with f: WindowID) -> Bool {
        guard let d = windows[f]?.display else { return false }
        return windows.contains { $0.key != f && $0.value.floating && $0.value.display == d && isShowing($0.value) }
    }

    /// Front-to-back order as last read. Window lists are read on `listQueue`, never on the
    /// main thread in a hot path: the WindowServer answers after the frame it's drawing (see CLAUDE.md).
    private var lastOrder: [WindowID] = []
    private var orderReading = false, orderStale = false
    private static let listQueue = DispatchQueue(label: "miter.windowlist", qos: .userInteractive)
    nonisolated private static let landQueue = DispatchQueue(label: "miter.landing", qos: .userInteractive)

    struct Landing: Sendable { let wid: WindowID; let target: Rect; let rest: Rect?; let before: Rect? }

    /// Until the WindowServer has each window where it was sent: at its target, where it rested
    /// before, or (an app that rounds or holds a minimum) still for 12 ms after leaving where it
    /// was, 20 ms if it never moved (the WindowServer can lag the app's AX reply by ~13 ms).
    /// Read every 2 ms; at most `timeoutMS`.
    nonisolated private static func waitForFrames(_ targets: [Landing], timeoutMS: Double) {
        let end = nowNS() + UInt64(timeoutMS * 1e6)
        func near(_ b: CGRect, _ r: Rect) -> Bool {
            abs(b.minX - r.x) < 1.5 && abs(b.minY - r.y) < 1.5 && abs(b.width - r.width) < 1.5 && abs(b.height - r.height) < 1.5
        }
        var left = targets
        var since: [WindowID: (CGRect, UInt64)] = [:]       // the frame last read, and since when
        while !left.isEmpty, nowNS() < end {
            let now = nowNS()
            left = left.filter { t in
                guard let b = SkyLight.bounds(CGWindowID(t.wid)) else { return false }
                if near(b, t.target) || t.rest.map({ near(b, $0) }) == true { return false }
                let moved = t.before.map { !near(b, $0) } ?? false
                if let (f, at) = since[t.wid], f == b { return now - at < (moved ? 12_000_000 : 20_000_000) }
                since[t.wid] = (b, now)
                return true
            }
            if !left.isEmpty { usleep(2000) }
        }
    }

    /// A showing window's frame: its tile, or where the WindowServer shows it (floating).
    private func shownFrame(_ wid: WindowID, _ m: Managed) -> CGRect? {
        m.floating ? SkyLight.bounds(wid) : restingFrame(wid)?.cg
    }

    /// Frames of showing windows on `wid`'s display that are in front of it and overlap `area`.
    private func framesInFront(of wid: WindowID, overlapping area: CGRect, floatingOnly: Bool, order: [WindowID]) -> [CGRect] {
        guard let me = windows[wid], let mine = order.firstIndex(of: wid) else { return [] }
        return windows.compactMap { other, m in
            guard other != wid, m.display == me.display, isShowing(m), !floatingOnly || m.floating,
                  let r = shownFrame(other, m), r.intersects(area),
                  let i = order.firstIndex(of: other), i < mine else { return nil }
            return r
        }
    }

    /// Recuts the border now and 50 and 200 ms later: frames and order lag
    /// behind the events.
    private func refreshBorderHoles() {
        recutBorder()
        for w in holesSettle { w.cancel() }
        holesSettle = (WindowManager.bordersOrdered ? [0.025, 0.06, 0.2] : [0.05, 0.2]).map { delay in
            let work = DispatchWorkItem { [weak self] in self?.recutBorder() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }
    private var holesSettle: [DispatchWorkItem] = []

    private func recutBorder() {
        guard let border, let f = focused, borderFadedFor == nil, borderDrawnAt != nil else { return }
        // Cut-outs: only floating windows and overlapping tiles can be over the ring. Ordered:
        // always looked at (a window that's focused is raised over its border).
        guard WindowManager.bordersOrdered || floatingShowing(with: f) || (config.border && config.inactiveBorder)
                || (windows[f].map { tilesCanCover($0.display) } ?? false) else {
            border.setHoles([])
            return
        }
        // One read at a time; a request during it reads again after.
        if orderReading { orderStale = true; return }
        orderReading = true
        WindowManager.listQueue.async { [weak self] in
            let (order, owners) = WindowManager.onScreenOrder()
            DispatchQueue.main.async {
                guard let self else { return }
                self.orderReading = false
                self.lastOrder = order
                if self.orderStale { self.orderStale = false; self.recutBorder(); return }
                guard let f = self.focused, self.borderFadedFor == nil, let drawn = self.borderDrawnAt else { return }
                self.border?.setHoles(self.borderHoles(for: f, around: drawn, order: order))
                self.updateInactiveBorders(order: order)
                self.checkBorderOrder(order, owners: owners)
                self.watchHoles()
            }
        }
    }

    /// Borders not directly above their windows in `order` (as just read) are put there. That
    /// is how they get there at all: a window that's focused or raised jumps over its border,
    /// so the border follows once the order shows it (ordering it before would be undone).
    private func checkBorderOrder(_ order: [WindowID], owners: [WindowID: pid_t]) {
        guard WindowManager.bordersOrdered else { return }
        var all = inactiveBorders
        if let border, let f = focused { all[f] = border }
        var moved = false
        for (wid, b) in all where b.placedFrame != nil {
            switch borderPlace(b.windowID, over: wid, order: order, owners: owners) {
            case nil: continue
            case .above: orderedOver[wid] = nil; continue
            // Windows that stayed in between after an order are attached: as near as it gets.
            case .aboveAttached(let between) where orderedOver[wid] == between: continue
            case .aboveAttached(let between): orderedOver[wid] = between
            case .off: break
            }
            b.order(above: wid, level: level(of: wid))
            moved = true
        }
        orderedOver = orderedOver.filter { all[$0.key] != nil }
        guard moved else { borderOrderRun = 0; return }
        borderOrderRun += 1
        if borderOrderRun > 1 { borderReorders += 1 }      // the last one didn't take, or was undone
        if borderOrderRun <= 4 {       // see that it took
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.recutBorder() }
        }
    }
    private var borderReorders = 0, borderOrderRun = 0
    /// Per window: what was between it and its border when the border was last ordered.
    private var orderedOver: [WindowID: [WindowID]] = [:]
    /// Off: borders above all normal windows, with cut-outs (`--border-cutouts`, the way before).
    static let bordersOrdered = !CommandLine.arguments.contains("--border-cutouts")
    /// The border follows its window's moves on WindowServer events (BorderFollower); off with
    /// --border-no-follow (for comparisons).
    static let bordersFollow = bordersOrdered && !CommandLine.arguments.contains("--border-no-follow")
    /// A drag the border follows instead of fading out (a move: the follower keeps up).
    private var dragFollowed = false

    /// The follower takes the focused window's moves while its border shows; nothing otherwise.
    private func followBorder(_ f: WindowID?, around frame: CGRect?) {
        guard WindowManager.bordersFollow, let border else { return }
        if let f, let frame { BorderFollower.shared.follow(f, ring: border.windowID, inset: border.ringWidth, size: frame.size) }
        else { BorderFollower.shared.follow(0, ring: 0, inset: 0, size: .zero) }
    }

    /// The followed window changed size: a drag the border was following becomes one it fades out of.
    private func followedResized(_ wid: WindowID) {
        followBorder(nil, around: nil)
        guard wid == focused, borderDragHold == wid, let border else { return }
        dragFollowed = false
        if borderFadedFor != wid { border.fadeOut(); borderFadedFor = wid }
    }

    /// A drag of the focused window starts: followed if it's a move the follower has, else faded.
    private func borderDragStarts(_ wid: WindowID, now: CGRect?) {
        borderDragHold = wid
        guard wid == focused, let border else { return }
        if let now, let drawn = borderDrawnAt, abs(now.width - drawn.width) <= 1, abs(now.height - drawn.height) <= 1,
           BorderFollower.shared.isFollowing(wid) {
            dragFollowed = true
            return
        }
        dragFollowed = false
        if borderFadedFor != wid { border.fadeOut(); borderFadedFor = wid }
    }

    // MARK: Inactive borders

    /// Borders around the other showing windows (settings.border.inactive_enabled).
    private var inactiveBorders: [WindowID: Border] = [:]

    private func updateInactiveBorders(order known: [WindowID]? = nil) {
        let enabled = config.border && config.inactiveBorder
        // Hide while windows move, as the focused border does.
        if enabled, NSApp.isActive || !anims.isEmpty || borderDragHold != nil {
            for b in inactiveBorders.values { b.show(around: nil) }
            return
        }
        var frames: [WindowID: CGRect] = [:]
        if enabled {
            for (wid, m) in windows where wid != focused && isShowing(m) && !isClosing(wid) {
                if let r = shownFrame(wid, m) { frames[wid] = r }
            }
        }
        for (wid, b) in inactiveBorders where frames[wid] == nil {
            b.close()
            inactiveBorders[wid] = nil
        }
        guard !frames.isEmpty else { return }
        let order = known ?? lastOrder
        for (wid, frame) in frames {
            let band = frame.insetBy(dx: -config.borderWidth, dy: -config.borderWidth)
            let holes = WindowManager.bordersOrdered ? [] : framesInFront(of: wid, overlapping: band, floatingOnly: false, order: order)
            let b = inactiveBorders[wid] ?? Border(width: config.borderWidth, radius: config.borderRadius,
                                                     colors: config.inactiveColors, angle: config.borderAngle,
                                                     ordered: WindowManager.bordersOrdered)
            inactiveBorders[wid] = b
            b.show(around: frame, holes: holes, corner: corner(of: wid))
        }
    }

    /// A window's level (asked once per window): its border goes on the same one.
    private func level(of wid: WindowID) -> Int {
        if let l = levels[wid] { return l }
        let l = SkyLight.level(wid) ?? 0
        levels[wid] = l
        return l
    }
    private var levels: [WindowID: Int] = [:]

    /// A window's corner radius as the WindowServer draws it (asked once per window).
    private func corner(of wid: WindowID) -> CGFloat? {
        if let r = corners[wid] { return r }
        let r = SkyLight.cornerRadius(wid)
        corners[wid] = r
        return r
    }

    /// While a floating window is near the border, recheck the cut every 250 ms
    /// (some reorders send no event).
    private func watchHoles() {
        guard holesWatch == nil, let f = focused, let m = windows[f], let drawn = borderDrawnAt else { return }
        let reach = drawn.insetBy(dx: -20, dy: -20)
        let tiles = tilesCanCover(m.display)      // then a tile can come in front with no event, too
        let near = windows.contains { wid, w in
            guard wid != f, w.display == m.display, isShowing(w) else { return false }
            if w.floating { return SkyLight.bounds(wid)?.intersects(reach) ?? false }
            return tiles && (restingFrame(wid)?.cg.intersects(reach) ?? false)
        }
        // Inactive borders can be cut by any showing floating window.
        let inactiveNear = config.inactiveBorder && windows.contains { $0.value.floating && isShowing($0.value) }
        guard near || inactiveNear else { return }
        holesWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.holesWatch = nil
                self.recutBorder()
            }
        }
    }
    private var holesWatch: Timer?

    /// App windows on screen (see `appLayers`) and our borders, front to back.
    nonisolated static func onScreenOrder() -> (order: [WindowID], owners: [WindowID: pid_t]) {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [WindowID] = [], owners: [WindowID: pid_t] = [:]
        for w in list where appLayers.contains(w[kCGWindowLayer as String] as? Int ?? -1) {
            guard let wid = w[kCGWindowNumber as String] as? WindowID else { continue }
            order.append(wid)
            owners[wid] = w[kCGWindowOwnerPID as String] as? pid_t
        }
        return (order, owners)
    }

    /// Where a border is in the window order, relative to its window.
    private enum BorderPlace: Equatable {
        case above                    // directly
        case aboveAttached([WindowID]) // with the window's own sheets or child windows in between
        case off(String)              // behind it, or other windows in between
    }

    private func borderPlace(_ border: WindowID, over wid: WindowID, order: [WindowID], owners: [WindowID: pid_t]) -> BorderPlace? {
        guard let i = order.firstIndex(of: border), let j = order.firstIndex(of: wid) else { return nil }
        if i + 1 == j { return .above }
        if i > j { return .off("behind its window") }
        let between = Array(order[(i + 1)..<j])
        // A sheet or a child window stays directly above its parent: the border can't get between.
        if let pid = windows[wid]?.pid, between.allSatisfy({ windows[$0] == nil && owners[$0] == pid }) { return .aboveAttached(between) }
        return .off("\(between.count) window(s) between it and its window")
    }

    private func name(_ wid: WindowID) -> String { windows[wid].flatMap { workers[$0.pid]?.name } ?? "" }

    private func neighbor(_ dir: Direction) -> WindowID? {
        // Tiles plus the floating windows showing over them.
        let frames = frontFrames().merging(readFloating()) { tile, _ in tile }
        guard let f = focused, let current = frames[f] ?? lastFrames[f] else { return frames.keys.sorted().first }
        // Frames are global coordinates, so navigation crosses displays.
        var candidates = frames
        candidates[f] = current
        // Stack members behind the focused one are the same tile: skip them.
        for w in trees[windows[f]?.display ?? 0]?.stack(of: f) ?? [] where w != f { candidates[w] = nil }
        return Navigation.neighbor(of: f, in: candidates, direction: dir)
    }

    /// Showing floating windows at their current frames (cached briefly).
    private func visibleFloating() -> [WindowID: Rect] {
        let now = nowNS()
        if let c = floatingCache, now - c.at < 250_000_000 { return c.frames }
        let frames = readFloating()
        floatingCache = (now, frames)
        return frames
    }
    /// For focus follows mouse; cleared when miter acts or a window moves.
    private var floatingCache: (at: UInt64, frames: [WindowID: Rect])?

    private func readFloating() -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        for (wid, m) in windows where m.floating {
            let showing = m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
            guard showing, let b = SkyLight.bounds(wid) else { continue }
            out[wid] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
        }
        return out
    }

    /// Tile frames, counting each stack as its front window only.
    private func frontFrames() -> [WindowID: Rect] {
        var behind = Set<WindowID>()
        for d in displays { behind.formUnion(trees[d.id]?.stackedBehind ?? []) }
        return lastFrames.filter { !behind.contains($0.key) }
    }

    /// Health checks for `miter doctor`, each line "ok …" or "!! …" (what to do).
    func doctor() -> String {
        var out = WindowManager.doctorBasics(config: config)
        func ok(_ s: String) { out.append("ok  " + s) }
        func bad(_ s: String) { out.append("!!  " + s) }
        let stuck = workers.values.filter { axRetry[$0.pid] != nil }.map(\.name)
        if stuck.isEmpty { ok("\(windows.count) windows managed in \(workers.count) apps") }
        else { bad("not answering Accessibility (retrying): \(stuck.sorted().joined(separator: ", "))") }
        let saved = SavedState.load()
        let gone = (saved.parked ?? [:]).filter { windows[WindowID($0.key) ?? 0] == nil && !stillRestoring($0.value.pid) }
        if gone.isEmpty { ok("saved state \(SavedState.path)") }
        else { bad("saved state lists \(gone.count) parked window(s) not found: they'll be dropped at the next save") }
        return out.joined(separator: "\n")
    }

    /// The checks that don't need a running manager (also answered while waiting for permission).
    nonisolated static func doctorBasics(config: Config) -> [String] {
        var out: [String] = []
        func ok(_ s: String) { out.append("ok  " + s) }
        func bad(_ s: String) { out.append("!!  " + s) }
        let exe = realExecutablePath() ?? CommandLine.arguments[0]
        ok("Miter \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") running: \(exe)")
        if AXIsProcessTrusted() { ok("Accessibility allowed") }
        else {
            bad("Accessibility not allowed: System Settings › Privacy & Security › Accessibility › Miter")
            // A grant is tied to identity + signature: one left from another build shows as on but doesn't apply.
            bad("  already listed and on? It's an older build's: `tccutil reset Accessibility \(Bundle.main.bundleIdentifier ?? "dev.miter")`, then restart Miter and allow it")
        }
        if config.path == nil { bad("config \(config.file) unreadable: using built-in keys") }
        else if config.unsupported.isEmpty { ok("config \(config.file)") }
        else { for u in config.unsupported { bad("config \(config.file): ignored \(u)") } }
        switch Service.loginItemTarget() {
        case nil: bad("no login item: run `miter service install` to start Miter at login")
        case let t? where t == exe: ok("login item starts this Miter")
        case let t?: bad("login item starts \(t), not this Miter: run `miter service install`")
        }
        // macOS's own tiling moves windows when they're dragged to an edge (or Option is held):
        // it fights Miter's layout. A key that isn't there means on.
        let wm = UserDefaults(suiteName: "com.apple.WindowManager")
        let tiling = ["EnableTilingByEdgeDrag", "EnableTopTilingByEdgeDrag", "EnableTilingOptionAccelerator"]
            .filter { wm?.object(forKey: $0) == nil || wm?.bool(forKey: $0) == true }
        if tiling.isEmpty { ok("macOS's own window tiling is off") }
        else { bad("macOS's own window tiling is on (\(tiling.joined(separator: ", "))): it moves windows Miter tiles. System Settings › Desktop & Dock › Windows: turn off \"Drag windows to screen edges\" and \"Hold ⌥ key while dragging\"") }
        return out
    }

    /// The state, printed to the log and returned (`ctl dump` prints it in the terminal).
    @discardableResult
    func dump() -> String {
        var out: [String] = []
        func p(_ line: String) { print(line); out.append(line) }
        p("focused: \(focused.map(String.init) ?? "none")")
        if screenAsleep || locked { p("screen: \(locked ? "locked" : "asleep")\(trustedAt == nil ? " since start: the saved layout is held" : "")") }
        else if trustedAt == nil { p("screen: a fullscreen app's Space has been showing since start: the saved layout is held") }
        let c = config
        p("config: \(c.file)  focus follows mouse \(c.focusFollowsMouse), "
            + "animate \(c.animate) \(c.animationDuration) s, border \(c.border ? "\(c.borderWidth)/\(c.borderRadius.map { "\($0)" } ?? "auto")" : "off"), "
            + "gaps \(c.innerGap)/\(c.outerGap), stack offset \(c.stackOffset), workspaces \(c.workspaceCount), hot reload \(c.hotReload), "
            + "colors \(c.borderColors.map(\.hex).joined(separator: ",")) at \(c.borderAngle)°, curve \(c.animationCurveName), master \(c.masterRatio), "
            + "layouts \(c.workspaceLayouts.keys.sorted().map { "\($0 + 1):\(c.workspaceLayouts[$0]!)" }.joined(separator: ","))")
        if let border { p(border.debugSummary) }
        if let border, let f = focused, let line = borderCheck(border, around: f) { p(line) }
        if !inactiveBorders.isEmpty {
            p("inactive borders: " + inactiveBorders.keys.sorted().map { "\($0) \(inactiveBorders[$0]!.debugSummary.replacingOccurrences(of: "border: ", with: ""))" }.joined(separator: " | "))
        }
        p(Hotkeys.deliverySummary)
        if WindowManager.bordersFollow { p("border follower: \(BorderFollower.shared.summary)") }
        if let statusBar { p("menu bar: \(statusBar.summary)") }
        p("hiding: " + (hidesInSpace ? "in a Space of ours (\(spaceHidden.count) window(s) there)" : "parked at a display corner"))
        let problems = workspaceMap().problems
        p("workspaces: " + (global ? "shared across displays" : "each display its own")
          + (global && !problems.isEmpty ? " — " + problems.joined(separator: "; ") : "")
          + (config.globalWorkspaces && !global ? " (fewer workspaces than displays)" : ""))
        for d in displays {
            let set = spaces[d.id]
            p("display \(d.id) \(fmt(d.visible))  workspace \((set?.active ?? 0) + 1)\(zoomed[d.id].map { "  zoomed: \($0)" } ?? "")")
            for wid in trees[d.id]?.windowIDs ?? [] {
                p("  \(wid) \(name(wid)) \(lastFrames[wid].map(fmt) ?? "-")\(wid == focused ? "  ← focused" : "")")
            }
            if let set {
                for i in 0..<set.count where i != set.active && !set.isEmpty(i) {
                    p("  workspace \(i + 1) (hidden): " + set.trees[i].windowIDs.map { "\($0) \(name($0))" }.joined(separator: ", "))
                }
            }
        }
        let floating = windows.filter { $0.value.floating }
        if !floating.isEmpty {
            p("floating: " + floating.keys.sorted().map { w in
                let m = floating[w]!
                return "\(w) \(name(w)) (" + (m.workspace == WindowManager.scratchpad ? "scratchpad" : "workspace \(m.workspace + 1) on \(m.display)") + ")"
            }.joined(separator: ", "))
        }
        fflush(stdout)
        return out.joined(separator: "\n")
    }

    /// For `dump`: how far the border is from the focused window's real frame, how much of the
    /// ring is over windows in front of that window or under windows behind it (both must be
    /// 0), and where the ring is in the window order. All read from the WindowServer.
    private func borderCheck(_ border: Border, around f: WindowID) -> String? {
        guard let real = SkyLight.bounds(f), let placed = border.placedFrame else { return nil }
        let off = max(abs(real.minX - placed.minX), abs(real.minY - placed.minY), abs(real.maxX - placed.maxX), abs(real.maxY - placed.maxY))
        let (order, owners) = WindowManager.onScreenOrder()
        guard let mine = order.firstIndex(of: f) else { return nil }
        let ring = order.firstIndex(of: border.windowID)          // nil: above them all (cut-outs)
        let others = windows.compactMap { wid, m -> (at: Int, frame: CGRect)? in
            guard wid != f, isShowing(m), let i = order.firstIndex(of: wid), let r = SkyLight.bounds(wid) else { return nil }
            return (i, r.insetBy(dx: 16, dy: 16))                   // clear of its rounded corners
        }
        let drawn = border.drawnSamples
        let over = drawn.filter { p in others.contains { $0.at < mine && (ring ?? -1) < $0.at && $0.frame.contains(p) } }.count
        let under = drawn.filter { p in others.contains { o in o.at > mine && (ring.map { $0 > o.at } ?? false) && o.frame.contains(p) } }.count
        let place: String
        switch borderPlace(border.windowID, over: f, order: order, owners: owners) {
        case nil: place = "above all windows"
        case .above: place = "directly above its window"
        case .aboveAttached(let between): place = "above its window and the \(between.count) attached to it"
        case .off(let how): place = how
        }
        return "border check: \(Int(off.rounded())) px off the window's real frame; ring over windows in front: \(over) of \(drawn.count) samples; "
            + "under windows behind: \(under); in the window order: \(place) (order calls: \(Border.orderSummary); \(borderReorders) repeated)"
    }

    // MARK: AX observers

    private func installObserver(_ worker: AppWorker) {
        var obs: AXObserver?
        guard AXObserverCreate(worker.pid, axCallback, &obs) == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(worker).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                  kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowDeminiaturizedNotification,
                  kAXWindowMovedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(obs, worker.appElement, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        worker.observer = obs
    }

    /// An AX element's window id, remembered: asking can be a round trip to the app.
    private var elementIDs: [AXUIElement: WindowID] = [:]
    private func windowID(of element: AXUIElement) -> WindowID? {
        if let wid = elementIDs[element] { return wid }
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &wid) == .success, wid != 0 else { return nil }
        elementIDs[element] = wid
        return wid
    }

    /// Is this tile moving because we moved it? One being animated or placed in the last half
    /// second (its app is rescanned after the release), or one the pointer isn't on (a drag
    /// or an edge resize has the pointer on the window).
    private func movedByUs(_ wid: WindowID) -> Bool {
        if anims[wid] != nil || framedAt[wid].map({ nowNS() &- $0 < 500_000_000 }) == true {
            heldMoves.insert(wid)
            return true
        }
        guard let b = SkyLight.bounds(wid) else { return false }
        let p = NSEvent.mouseLocation
        return !b.insetBy(dx: -40, dy: -40).contains(CGPoint(x: p.x, y: (NSScreen.screens.first?.frame.height ?? 0) - p.y))
    }
    /// Tiles that moved with a button down while we were placing them.
    private var heldMoves = Set<WindowID>()

    /// A floating window that moved by itself (or that we moved): its border goes along. Its
    /// frame is read a little later (another process sees it about a frame after the app set
    /// it), off the main thread, once per burst of notifications.
    private func followFloating(_ wid: WindowID) {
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
    private var floatFollow: [WindowID: [DispatchWorkItem]] = [:]

    fileprivate func handle(_ notification: String, element: AXUIElement, worker: AppWorker) {
        switch notification {
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            floatingCache = nil
            // Our own writes fire these too; a held left button means a user drag.
            let pressed = NSEvent.pressedMouseButtons & 1 != 0
            // Only a floating window's move or a drag matters, and asking which window this is
            // can be a round trip to the app (every animation step lands here): skip it otherwise.
            guard pressed || windows.values.contains(where: \.floating) else { return }
            guard let wid = windowID(of: element) else { return }
            if windows[wid]?.floating == true, !pressed { followFloating(wid) }
            if windows[wid]?.floating == true, wid != focused { refreshBorderHoles() }
            guard pressed, let m = windows[wid] else { return }
            // A button that happens to be down while a layout moves tiles isn't a drag.
            if !m.floating, !dragging.contains(wid), movedByUs(wid) { return }
            // The border steps aside until mouse-up.
            if borderDragHold != wid { borderDragStarts(wid, now: wid == focused ? SkyLight.bounds(wid) : nil) }
            guard !m.floating, lastFrames[wid] != nil else { return }
            if dragging.insert(wid).inserted {
                anims[wid] = nil
                log("drag started: \(wid) \(name(wid))")
            }
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:   // a tab switch sends only MainWindowChanged
            // Whether the app is in front is asked on its queue: just after a focus change
            // the answer takes ~10 ms.
            worker.readFocused(andFront: true) { [weak self] wid, front in
                if front {
                    self?.focusChanged(pid: worker.pid, to: wid)
                } else if let wid, self?.windows[wid] == nil {
                    self?.scheduleRescan(worker.pid)   // a background app switched windows (a tab)
                }
            }
            // A sheet coming up raises its window over the border, with no other event.
            if let f = focused, windows[f]?.pid == worker.pid { refreshBorderHoles() }
            checkOnScreen()
        case kAXWindowCreatedNotification:
            if let bid = worker.bundleID, let slot = slots[bid]?.first,
               let d = displays.first(where: { $0.id == slot.display }),
               let rect = tileFrames(d)[slot.id] {
                // A window we asked for: put it in its slot now, then rescan.
                let t0 = nowNS()
                worker.placeCreated(element, at: rect) { [weak self] wid, ns in
                    self?.log(String(format: "  fast-placed window %@ in its slot: %.1f ms after the event (%.1f ms of AX)",
                                     wid.map(String.init) ?? "?", Double(nowNS() - t0) / 1e6, Double(ns) / 1e6))
                    self?.rescan(worker.pid)
                }
            } else {
                scheduleRescan(worker.pid)
            }
        case kAXUIElementDestroyedNotification:
            lastCloseAt = nowNS()          // closed from the app (Cmd+W, the red button)
            scheduleRescan(worker.pid)
        default:
            scheduleRescan(worker.pid)
        }
    }
}

private func fmt(_ r: Rect) -> String { "(\(Int(r.x)),\(Int(r.y)) \(Int(r.width))x\(Int(r.height)))" }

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

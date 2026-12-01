import AppKit
import ApplicationServices
import LayoutCore

enum Command {
    case focus(Direction)
    case swap(Direction)
    case toggleSplit
    case toggleFloat
    case zoom                     // fullscreen within gaps (Omarchy Super+Ctrl+F)
    case fullscreen               // native macOS fullscreen
    case close
    case resize(pixels: Double)
    case cycle(forward: Bool)
    case exec([String])
    case retile
    case reload
    case dump
    case quit

    /// Text form, for `macwm ctl …`.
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
        case "focus": guard let d = dir(1) else { return nil }; self = .focus(d)
        case "swap": guard let d = dir(1) else { return nil }; self = .swap(d)
        case "togglesplit": self = .toggleSplit
        case "float": self = .toggleFloat
        case "zoom": self = .zoom
        case "fullscreen": self = .fullscreen
        case "close": self = .close
        case "resize": self = .resize(pixels: p.count > 1 ? Double(p[1]) ?? 50 : 50)
        case "next": self = .cycle(forward: true)
        case "prev": self = .cycle(forward: false)
        case "exec": guard p.count > 1 else { return nil }; self = .exec(Array(p.dropFirst()))
        case "retile": self = .retile
        case "reload": self = .reload
        case "dump": self = .dump
        case "quit": self = .quit
        default: return nil
        }
    }
}

struct Display {
    let id: CGDirectDisplayID
    let visible: Rect   // AX global coordinates, menu bar and Dock excluded
}

struct Managed {
    let pid: pid_t
    var display: CGDirectDisplayID
    var floating: Bool
}

/// Owns the model. Main thread only. Never performs AX I/O itself — every
/// app call goes through that app's `AppWorker` queue — so a key press is
/// model mutation + frame math + enqueue, measured in microseconds.
final class WindowManager {
    private(set) var config: Config
    private(set) var workers: [pid_t: AppWorker] = [:]
    private(set) var windows: [WindowID: Managed] = [:]
    private var trees: [CGDirectDisplayID: Dwindle] = [:]
    private var zoomed: [CGDirectDisplayID: WindowID] = [:]
    private var displays: [Display] = []
    private var lastFrames: [WindowID: Rect] = [:]
    private var focused: WindowID?
    private var pendingRescan = Set<pid_t>()
    private var mouseRejected: (wid: WindowID, at: UInt64)?

    // Animation (main thread). `shown` is the frame each window was last sent
    // — a target or an in-between frame — so a new animation starts from
    // wherever the window visibly is, even mid-animation.
    private struct Anim { var from: Rect; var to: Rect; var start: UInt64; let pid: pid_t }
    private var anims: [WindowID: Anim] = [:]
    private var shown: [WindowID: Rect] = [:]
    private var openedAt: [WindowID: Rect] = [:]   // where a new window first appeared
    private var ticker: DispatchSourceTimer?
    private let curve = CubicBezier.easeOutQuint
    var onConfigReload: ((Config) -> Void)?
    let verbose: Bool

    init(config: Config, verbose: Bool) {
        self.config = config
        self.verbose = verbose
    }

    func log(_ s: @autoclosure () -> String) { if verbose { print(s()); fflush(stdout) } }

    // MARK: Startup

    func start() {
        displays = WindowManager.readDisplays()
        for d in displays { trees[d.id] = Dwindle() }
        log("displays: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))

        let nc = NSWorkspace.shared.notificationCenter
        func app(_ n: Notification) -> NSRunningApplication? {
            n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = app(n) { self?.addApp(a) }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = app(n) { self?.removeApp(a.processIdentifier) }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = app(n) { self?.refreshFocus(pid: a.processIdentifier) }
        }
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                if let a = app(n) { self?.scheduleRescan(a.processIdentifier) }
            }
        }
        // Native fullscreen and Space switches change which windows exist here.
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            for pid in self.workers.keys { self.scheduleRescan(pid) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysChanged()
        }

        for a in NSWorkspace.shared.runningApplications { addApp(a) }
    }

    // MARK: Apps & windows

    private func addApp(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard app.activationPolicy == .regular, pid != getpid(), workers[pid] == nil else { return }
        let worker = AppWorker(app: app)
        workers[pid] = worker
        installObserver(worker)
        rescan(pid)
    }

    private func removeApp(_ pid: pid_t) {
        guard let worker = workers.removeValue(forKey: pid) else { return }
        if let obs = worker.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        removeWindows(windows.filter { $0.value.pid == pid }.map(\.key))
    }

    func scheduleRescan(_ pid: pid_t) {
        // Coalesce bursts of created/destroyed notifications into one rescan.
        guard pendingRescan.insert(pid).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.pendingRescan.remove(pid)
            self?.rescan(pid)
        }
    }

    private func rescan(_ pid: pid_t) {
        guard let worker = workers[pid] else { return }
        let hidden = NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
        worker.discover { [weak self] found, appFocused in
            guard let self, self.workers[pid] != nil else { return }
            guard let found else {
                // App didn't answer: keep its windows as they are and try again.
                self.log("  \(worker.name) not responding; keeping its windows, retrying")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.rescan(pid) }
                return
            }
            self.sync(worker: worker, found: hidden ? [] : found)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let appFocused,
               self.windows[appFocused] != nil {
                self.focused = appFocused
            }
        }
    }

    private func sync(worker: AppWorker, found: [DiscoveredWindow]) {
        let pid = worker.pid
        let current = Set(windows.filter { $0.value.pid == pid }.map(\.key))
        var touched = Set<CGDirectDisplayID>()

        for w in found where !current.contains(w.wid) {
            let display = displayFor(w.frame)
            let ruled = config.floatRules.contains {
                $0.matches(bundleID: worker.bundleID, appName: worker.name, title: w.title)
            }
            let floating = !w.resizable || ruled
            windows[w.wid] = Managed(pid: pid, display: display.id, floating: floating)
            openedAt[w.wid] = w.frame
            if !floating {
                trees[display.id]?.insert(w.wid, splitting: focused, in: display.visible, gap: config.innerGap)
                touched.insert(display.id)
            }
            log("+ window \(w.wid) \(worker.name) “\(w.title)” \(floating ? (ruled ? "floating (rule)" : "floating") : "tiled")")
        }
        let gone = current.subtracting(found.map(\.wid))
        for wid in gone { if let d = windows[wid]?.display { touched.insert(d) } }
        removeWindows(Array(gone), relayout: false)
        layout(touched)
    }

    private func removeWindows(_ wids: [WindowID], relayout: Bool = true) {
        var touched = Set<CGDirectDisplayID>()
        for wid in wids {
            guard let m = windows.removeValue(forKey: wid) else { continue }
            trees[m.display]?.remove(wid)
            if zoomed[m.display] == wid { zoomed[m.display] = nil }
            lastFrames[wid] = nil
            anims[wid] = nil
            shown[wid] = nil
            openedAt[wid] = nil
            touched.insert(m.display)
            if focused == wid { focused = nil }
            log("- window \(wid)")
        }
        if relayout { layout(touched) }
    }

    private func refreshFocus(pid: pid_t) {
        workers[pid]?.readFocused { [weak self] wid in
            guard let self, let wid, self.windows[wid] != nil else { return }
            self.focused = wid
        }
    }

    // MARK: Layout

    private func layout(_ which: Set<CGDirectDisplayID>) {
        guard !which.isEmpty else { return }
        var perApp: [pid_t: [(WindowID, Rect)]] = [:]
        for d in displays where which.contains(d.id) {
            guard let tree = trees[d.id] else { continue }
            var frames = tree.frames(in: d.visible, gap: config.innerGap, outer: config.outerGap)
            if let z = zoomed[d.id], frames[z] != nil {
                frames[z] = d.visible.inset(by: config.outerGap).rounded
            }
            for (wid, rect) in frames {
                lastFrames[wid] = rect
                guard let pid = windows[wid]?.pid else { continue }
                if anims[wid]?.to == rect { continue }   // already heading there
                let from = shown[wid] ?? openedAt[wid]
                if config.animate, config.animationDuration > 0, let from, from != rect {
                    anims[wid] = Anim(from: from, to: rect, start: nowNS(), pid: pid)
                } else {
                    anims[wid] = nil
                    shown[wid] = rect
                    perApp[pid, default: []].append((wid, rect))
                }
                openedAt[wid] = nil
            }
        }
        for (pid, batch) in perApp {
            let name = workers[pid]?.name ?? "?"
            workers[pid]?.submit(batch, final: true) { [weak self] ns, _ in
                self?.log(String(format: "  applied %d frame(s) to %@ in %.1f ms", batch.count, name, Double(ns) / 1e6))
            }
        }
        if !anims.isEmpty { startTicker() }
        for d in displays where which.contains(d.id) {
            if let z = zoomed[d.id], let m = windows[z] { workers[m.pid]?.raise(z) }
        }
    }

    private func layoutAll() { layout(Set(displays.map(\.id))) }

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
        for (pid, batch) in landed {
            let name = workers[pid]?.name ?? "?"
            workers[pid]?.submit(batch, final: true) { [weak self] _, steps in
                self?.log("  animated \(batch.count) window(s) of \(name): \(steps) frame(s) applied")
            }
        }
        if anims.isEmpty {
            ticker?.cancel()
            ticker = nil
        }
    }

    // MARK: Displays

    static func readDisplays() -> [Display] {
        guard let primary = NSScreen.screens.first else { return [] }
        let primaryHeight = primary.frame.height
        return NSScreen.screens.map { s in
            let vf = s.visibleFrame
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return Display(id: id, visible: Rect(x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height))
        }
    }

    private func displayFor(_ frame: Rect) -> Display {
        let cx = frame.midX, cy = frame.midY
        return displays.first { cx >= $0.visible.x && cx < $0.visible.maxX && cy >= $0.visible.y - 40 && cy < $0.visible.maxY }
            ?? displays[0]
    }

    private func displaysChanged() {
        let new = WindowManager.readDisplays()
        let newIDs = Set(new.map(\.id))
        let primary = new.first?.id ?? 0
        for (id, tree) in trees where !newIDs.contains(id) {
            for wid in tree.windowIDs {
                windows[wid]?.display = primary
                trees[primary, default: Dwindle()].insert(wid, splitting: nil)
            }
            trees[id] = nil
            zoomed[id] = nil
        }
        for d in new where trees[d.id] == nil { trees[d.id] = Dwindle() }
        displays = new
        log("displays changed: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        layoutAll()
    }

    // MARK: Focus follows mouse

    /// Called for every mouse move (listen-only tap, so the pointer is never
    /// delayed). A dictionary hit test runs on each move; the WindowServer
    /// check only when the pointer enters a different tiled window.
    func mouseMoved(to p: CGPoint) {
        guard config.focusFollowsMouse, NSEvent.pressedMouseButtons == 0 else { return }
        var hit: WindowID?
        if let d = displays.first(where: { contains($0.visible, p) }), let z = zoomed[d.id],
           let r = lastFrames[z], contains(r, p) {
            hit = z
        } else {
            hit = lastFrames.first { contains($0.value, p) }?.key
        }
        guard let hit, hit != focused, let m = windows[hit], !m.floating else { return }
        if let r = mouseRejected, r.wid == hit, nowNS() - r.at < 150_000_000 { return }
        // Something else under the pointer (menu, popover, Dock, floating
        // window)? Then leave focus alone.
        guard topWindow(at: p) == hit else {
            mouseRejected = (hit, nowNS())
            return
        }
        focused = hit
        workers[m.pid]?.focus(hit, raise: zoomed[m.display] != nil)
        log("mouse → focus \(hit) \(workers[m.pid]?.name ?? "")")
    }

    private func contains(_ r: Rect, _ p: CGPoint) -> Bool {
        p.x >= r.x && p.x < r.maxX && p.y >= r.y && p.y < r.maxY
    }

    private func topWindow(at p: CGPoint) -> WindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary), rect.contains(p) else { continue }
            if (w[kCGWindowAlpha as String] as? Double ?? 1) < 0.01 { continue }
            guard (w[kCGWindowLayer as String] as? Int) == 0 else { return nil }
            return w[kCGWindowNumber as String] as? WindowID
        }
        return nil
    }

    // MARK: Commands

    func run(_ command: Command) {
        let t0 = nowNS()
        var what = ""
        switch command {
        case .focus(let dir):
            guard let target = neighbor(dir) else { what = "focus \(dir): nothing"; break }
            focus(target)
            what = "focus \(dir) → \(target) \(name(target))"

        case .swap(let dir):
            guard let f = focused, let fm = windows[f], !fm.floating,
                  let target = neighbor(dir), let tm = windows[target], !tm.floating else { what = "swap: nothing"; break }
            // Dwindle.swap rewrites whichever of the two leaves a tree holds,
            // so applying it to both trees also handles cross-display swaps.
            trees[fm.display]?.swap(f, target)
            if tm.display != fm.display { trees[tm.display]?.swap(f, target) }
            windows[f]?.display = tm.display
            windows[target]?.display = fm.display
            layout([fm.display, tm.display])
            what = "swap \(dir) \(f)↔\(target)"

        case .toggleSplit:
            guard let f = focused, let m = windows[f], !m.floating else { break }
            trees[m.display]?.toggleSplit(f)
            layout([m.display])
            what = "togglesplit \(f)"

        case .toggleFloat:
            guard let f = focused, let m = windows[f] else { break }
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
            what = "float \(f) → \(windows[f]?.floating == true ? "floating" : "tiled")"

        case .zoom:
            guard let f = focused, let m = windows[f], !m.floating else { break }
            zoomed[m.display] = zoomed[m.display] == f ? nil : f
            layout([m.display])
            what = "zoom \(f) \(zoomed[m.display] == f ? "on" : "off")"

        case .fullscreen:
            guard let f = focused, let m = windows[f] else { break }
            workers[m.pid]?.toggleFullscreen(f)
            what = "fullscreen \(f)"

        case .close:
            guard let f = focused, let m = windows[f] else { break }
            workers[m.pid]?.close(f)
            what = "close \(f)"

        case .resize(let px):
            guard let f = focused, let m = windows[f], !m.floating,
                  let d = displays.first(where: { $0.id == m.display }) else { break }
            trees[m.display]?.resize(f, by: px / d.visible.width)
            layout([m.display])
            what = "resize \(f) by \(Int(px))px"

        case .cycle(let forward):
            guard let f = focused, let m = windows[f], let ids = trees[m.display]?.windowIDs,
                  let i = ids.firstIndex(of: f), ids.count > 1 else { break }
            let target = ids[(i + (forward ? 1 : ids.count - 1)) % ids.count]
            focus(target)
            what = "\(forward ? "next" : "prev") window → \(target) \(name(target))"

        case .exec(let argv):
            let p = Process()
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run(); what = "exec \(argv.joined(separator: " "))" }
            catch { what = "exec failed: \(error.localizedDescription)" }

        case .retile:
            for (wid, m) in windows { workers[m.pid]?.invalidate(wid) }
            for pid in workers.keys { rescan(pid) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.layoutAll() }
            what = "retile"

        case .reload:
            config = Config.load(path: config.path ?? Config.defaultPath, fallbackMod: .maskCommand)
            onConfigReload?(config)
            layoutAll()
            what = "reloaded config: \(config.bindings.count) keys, gaps \(Int(config.innerGap))/\(Int(config.outerGap)), focus follows mouse \(config.focusFollowsMouse ? "on" : "off")"

        case .dump:
            dump()
            return

        case .quit:
            print("quit"); exit(0)
        }
        log(String(format: "%@  [%.0f µs hot path]", what, Double(nowNS() - t0) / 1e3))
    }

    private func focus(_ target: WindowID) {
        focused = target
        if let m = windows[target] {
            // Tiled windows don't overlap, so no raise needed — unless a
            // window on that display is zoomed over the others.
            workers[m.pid]?.focus(target, raise: m.floating || zoomed[m.display] != nil)
        }
    }

    private func name(_ wid: WindowID) -> String { windows[wid].flatMap { workers[$0.pid]?.name } ?? "" }

    private func neighbor(_ dir: Direction) -> WindowID? {
        guard let f = focused, lastFrames[f] != nil else { return lastFrames.keys.sorted().first }
        // Frames are global coordinates, so navigation crosses displays.
        return Navigation.neighbor(of: f, in: lastFrames, direction: dir)
    }

    private func dump() {
        print("focused: \(focused.map(String.init) ?? "none")")
        for d in displays {
            print("display \(d.id) \(fmt(d.visible))\(zoomed[d.id].map { "  zoomed: \($0)" } ?? "")")
            for wid in trees[d.id]?.windowIDs ?? [] {
                print("  \(wid) \(name(wid)) \(lastFrames[wid].map(fmt) ?? "-")\(wid == focused ? "  ← focused" : "")")
            }
        }
        let floating = windows.filter { $0.value.floating }
        if !floating.isEmpty {
            print("floating: " + floating.keys.map { "\($0) \(name($0))" }.joined(separator: ", "))
        }
        fflush(stdout)
    }

    // MARK: AX observers

    private func installObserver(_ worker: AppWorker) {
        var obs: AXObserver?
        guard AXObserverCreate(worker.pid, axCallback, &obs) == .success, let obs else { return }
        let ref = Unmanaged.passUnretained(worker).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                  kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowDeminiaturizedNotification] {
            AXObserverAddNotification(obs, worker.appElement, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        worker.observer = obs
    }

    fileprivate func handle(_ notification: String, worker: AppWorker) {
        switch notification {
        case kAXFocusedWindowChangedNotification:
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == worker.pid {
                refreshFocus(pid: worker.pid)
            }
        default:
            scheduleRescan(worker.pid)
        }
    }
}

private func fmt(_ r: Rect) -> String { "(\(Int(r.x)),\(Int(r.y)) \(Int(r.width))x\(Int(r.height)))" }

/// Global so the C callbacks can reach it.
var manager: WindowManager!

private let axCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let worker = Unmanaged<AppWorker>.fromOpaque(refcon).takeUnretainedValue()
    manager.handle(notification as String, worker: worker)
}

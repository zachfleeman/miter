import AppKit
import ApplicationServices
import LayoutCore

/// Commands — Omarchy's tiling bindings, minus workspaces for now.
enum Command {
    case focus(Direction)
    case swap(Direction)
    case toggleSplit
    case toggleFloat
    case close
    case resize(Double)
    case retile
    case dump
    case quit

    init?(_ text: String) {
        let p = text.lowercased().split(separator: " ").map(String.init)
        guard let head = p.first else { return nil }
        func dir(_ i: Int) -> Direction? {
            guard p.count > i else { return nil }
            switch p[i] {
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
        case "close": self = .close
        case "resize": self = .resize(p.count > 1 ? Double(p[1]) ?? 0.05 : 0.05)
        case "retile": self = .retile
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
    static let gap = 10.0  // Omarchy: gaps_in 5 (→10 between windows), gaps_out 10

    private(set) var workers: [pid_t: AppWorker] = [:]
    private(set) var windows: [WindowID: Managed] = [:]
    private var trees: [CGDirectDisplayID: Dwindle] = [:]
    private var displays: [Display] = []
    private var lastFrames: [WindowID: Rect] = [:]
    private var focused: WindowID?
    private var pendingRescan = Set<pid_t>()
    let verbose: Bool

    init(verbose: Bool) { self.verbose = verbose }

    func log(_ s: @autoclosure () -> String) { if verbose { print(s()); fflush(stdout) } }

    // MARK: Startup

    func start() {
        displays = WindowManager.readDisplays()
        for d in displays { trees[d.id] = Dwindle() }
        log("displays: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.addApp(app) }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.removeApp(app.processIdentifier) }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.refreshFocus(pid: app.processIdentifier) }
        }
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.scheduleRescan(app.processIdentifier) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysChanged()
        }

        for app in NSWorkspace.shared.runningApplications { addApp(app) }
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
        let gone = windows.filter { $0.value.pid == pid }.map(\.key)
        removeWindows(gone)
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
            self.sync(pid: pid, found: hidden ? [] : found)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let appFocused,
               self.windows[appFocused] != nil {
                self.focused = appFocused
            }
        }
    }

    private func sync(pid: pid_t, found: [DiscoveredWindow]) {
        let current = Set(windows.filter { $0.value.pid == pid }.map(\.key))
        let foundIDs = Set(found.map(\.wid))
        var touched = Set<CGDirectDisplayID>()

        for w in found where !current.contains(w.wid) {
            let display = displayFor(w.frame)
            windows[w.wid] = Managed(pid: pid, display: display.id, floating: !w.resizable)
            if w.resizable {
                trees[display.id]?.insert(w.wid, splitting: focused, in: display.visible, gap: WindowManager.gap)
                touched.insert(display.id)
            }
            log("+ window \(w.wid) \(workers[pid]?.name ?? "?") \(w.resizable ? "tiled" : "floating") on \(display.id)")
        }
        let gone = current.subtracting(foundIDs)
        for wid in gone { if let d = windows[wid]?.display { touched.insert(d) } }
        removeWindows(Array(gone), relayout: false)
        layout(touched)
    }

    private func removeWindows(_ wids: [WindowID], relayout: Bool = true) {
        var touched = Set<CGDirectDisplayID>()
        for wid in wids {
            guard let m = windows.removeValue(forKey: wid) else { continue }
            trees[m.display]?.remove(wid)
            lastFrames[wid] = nil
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
            for (wid, rect) in tree.frames(in: d.visible, gap: WindowManager.gap) {
                lastFrames[wid] = rect
                if let pid = windows[wid]?.pid { perApp[pid, default: []].append((wid, rect)) }
            }
        }
        for (pid, batch) in perApp {
            let name = workers[pid]?.name ?? "?"
            workers[pid]?.apply(batch) { [weak self] ns in
                self?.log(String(format: "  applied %d frame(s) to %@ in %.1f ms", batch.count, name, Double(ns) / 1e6))
            }
        }
    }

    private func layoutAll() { layout(Set(displays.map(\.id))) }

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
            // Display went away: move its windows onto the primary display.
            for wid in tree.windowIDs {
                windows[wid]?.display = primary
                trees[primary, default: Dwindle()].insert(wid, splitting: nil)
            }
            trees[id] = nil
        }
        for d in new where trees[d.id] == nil { trees[d.id] = Dwindle() }
        displays = new
        log("displays changed: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        layoutAll()
    }

    // MARK: Commands

    func run(_ command: Command) {
        let t0 = nowNS()
        var what = ""
        switch command {
        case .focus(let dir):
            guard let target = neighbor(dir) else { what = "focus \(dir): nothing"; break }
            focused = target
            if let m = windows[target] { workers[m.pid]?.focus(target, raise: m.floating) }
            what = "focus \(dir) → \(target) \(windows[target].flatMap { workers[$0.pid]?.name } ?? "")"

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
                trees[m.display]?.insert(f, splitting: nil, in: d.visible, gap: WindowManager.gap)
            } else {
                windows[f]?.floating = true
                trees[m.display]?.remove(f)
                lastFrames[f] = nil
            }
            workers[m.pid]?.invalidate(f)
            layout([m.display])
            what = "float \(f) → \(windows[f]?.floating == true ? "floating" : "tiled")"

        case .close:
            guard let f = focused, let m = windows[f] else { break }
            workers[m.pid]?.close(f)
            what = "close \(f)"

        case .resize(let delta):
            guard let f = focused, let m = windows[f], !m.floating else { break }
            trees[m.display]?.resize(f, by: delta)
            layout([m.display])
            what = "resize \(f) by \(delta)"

        case .retile:
            for (wid, m) in windows { workers[m.pid]?.invalidate(wid) }
            for pid in workers.keys { rescan(pid) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.layoutAll() }
            what = "retile"

        case .dump:
            dump()
            return

        case .quit:
            print("quit"); exit(0)
        }
        log(String(format: "%@  [%.0f µs hot path]", what, Double(nowNS() - t0) / 1e3))
    }

    private func neighbor(_ dir: Direction) -> WindowID? {
        guard let f = focused, lastFrames[f] != nil else {
            // Nothing tiled is focused: start from the first tiled window.
            return lastFrames.keys.sorted().first
        }
        // Frames are in global coordinates, so navigation crosses displays.
        return Navigation.neighbor(of: f, in: lastFrames, direction: dir)
    }

    private func dump() {
        print("focused: \(focused.map(String.init) ?? "none")")
        for d in displays {
            print("display \(d.id) \(fmt(d.visible))")
            for wid in trees[d.id]?.windowIDs ?? [] {
                let name = windows[wid].flatMap { workers[$0.pid]?.name } ?? "?"
                print("  \(wid) \(name) \(lastFrames[wid].map(fmt) ?? "-")\(wid == focused ? "  ← focused" : "")")
            }
        }
        let floating = windows.filter { $0.value.floating }
        if !floating.isEmpty { print("floating: " + floating.keys.map(String.init).joined(separator: ", ")) }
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

/// Global so the C callback can reach it.
var manager: WindowManager!

private let axCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let worker = Unmanaged<AppWorker>.fromOpaque(refcon).takeUnretainedValue()
    manager.handle(notification as String, worker: worker)
}

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LayoutCore
import ConfigText

enum Command: Sendable {
    case focus(Direction)
    case swap(Direction)
    case toggleSplit
    case toggleFloat
    case focusFloating            // toggle between tiles and floating windows
    case zoom                     // fill the display within gaps
    case fullscreen               // native macOS fullscreen
    case close
    case closeWindow(WindowID)
    case resize(pixels: Double, axis: Orientation?, window: WindowID?, isRepeat: Bool = false)
    case setFocusFollowsMouse(Bool)
    case setMouseFollowsFocus(Config.MouseFollowsFocus)
    case switchWorkspace(Int, display: String? = nil)       // 0-based
    case switchWorkspaceOnDisplay(CGDirectDisplayID, Int)   // menu bar click on a specific display
    case moveToWorkspace(Int, follow: Bool, display: String? = nil)
    case stepWorkspace(forward: Bool, skipEmpty: Bool, onDisplay: Bool = false)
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
    case swapWorkspacesWithDisplay(Direction?, forward: Bool, wrap: Bool)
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

    /// Text form, for `miter ctl …`. Supports NUL-delimited argv (preserves spaces) or plain space-split text.
    init?(_ text: String) {
        let p = text.contains("\0")
            ? text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            : text.split(separator: " ").map(String.init)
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
        case "swapws":      // swapws [left|right|up|down|next|prev] [wrap]
            if p.count <= 1 || p[1] == "next" { self = .swapWorkspacesWithDisplay(nil, forward: true, wrap: true) }
            else if p[1] == "prev" || p[1] == "previous" { self = .swapWorkspacesWithDisplay(nil, forward: false, wrap: true) }
            else { guard let d = dir(1) else { return nil }; self = .swapWorkspacesWithDisplay(d, forward: true, wrap: p.count > 2 && p[2] == "wrap") }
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
            guard px.isFinite else { return nil }
            let axis: Orientation? = p.count > 2 ? (p[2] == "height" ? .vertical : p[2] == "width" ? .horizontal : nil) : nil
            let wid = p.count > 3 ? WindowID(p[3]) : nil
            self = .resize(pixels: px, axis: axis, window: wid, isRepeat: false)
        case "ffm": self = .setFocusFollowsMouse(p.count > 1 && p[1] == "on")
        case "mff":
            switch p.count > 1 ? p[1].lowercased() : "" {
            case "on", "always", "true": self = .setMouseFollowsFocus(.always)
            case "monitors", "displays": self = .setMouseFollowsFocus(.monitors)
            default: self = .setMouseFollowsFocus(.off)
            }
        case "workspace":   // workspace <1-10> [display]
            guard p.count > 1, let n = Int(p[1]) else { return nil }
            self = .switchWorkspace(n - 1, display: p.count > 2 ? p[2] : nil)
        case "move":        // move <1-10> [nofollow] [display]
            guard p.count > 1, let n = Int(p[1]) else { return nil }
            let rest = Array(p.dropFirst(2))
            let follow = !rest.contains("nofollow")
            let disp = rest.first { $0 != "nofollow" }
            self = .moveToWorkspace(n - 1, follow: follow, display: disp)
        case "nextws":
            let flags = Set(p.dropFirst())
            self = .stepWorkspace(forward: true, skipEmpty: flags.contains("skip"), onDisplay: flags.contains("display"))
        case "prevws":
            let flags = Set(p.dropFirst())
            self = .stepWorkspace(forward: false, skipEmpty: flags.contains("skip"), onDisplay: flags.contains("display"))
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
        case "simulate-hang": guard p.count > 1, let s = Double(p[1]), s.isFinite, s >= 0 else { return nil }; self = .simulateHang(s)
        case "simulate-fault": guard p.count > 2, ["space-hide", "ax-batch"].contains(p[1]), ["on", "off"].contains(p[2]) else { return nil }
            self = .simulateFault(p[1], p[2] == "on")
        case "simulate-lock": self = .simulateLock(true)
        case "simulate-unlock": self = .simulateLock(false)
        case "quit": self = .quit
        default: return nil
        }
    }
}


extension WindowManager {
    // MARK: Commands

    func handleNewWindow(_ spec: String, _ menu: String, _ item: String) -> String {
        var what = ""
        // Ghostty is the default terminal; without it, Terminal.
        let fallbacks = ["com.mitchellh.ghostty": "com.apple.Terminal"]
        guard let target = resolveApp(spec) ?? fallbacks[spec].flatMap({ resolveApp($0) }) else {
            what = "new window: can't find app \(spec)"; return what
        }
        let runningWorker = workers.values.first { $0.bundleID == target.bundleID }
        let runningApp = runningWorker != nil ? NSRunningApplication(processIdentifier: runningWorker!.pid)
            : NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first
        let isRunning = runningApp != nil
        reserveSlot(for: target.bundleID, timeout: isRunning ? 1.5 : 6)
        if let running = runningApp {
            appSuppressFollowUntil[running.processIdentifier] = max(appSuppressFollowUntil[running.processIdentifier] ?? 0, nowNS() + 800_000_000)
        }
        if let running = runningApp, let worker = runningWorker ?? workers[running.processIdentifier] {
            let wasHidden = appHidden.contains(running.processIdentifier)
            let url = target.url
            let trigger: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if worker.hasKnownMissingMenuItem(menu: menu, item: item) {
                    self.log("  \(menu) › \(item) not in \(worker.name) (cached); opening the app")
                    NSWorkspace.shared.openApplication(at: url, configuration: .init())
                } else {
                    worker.pressMenuItem(menu: menu, item: item, afterFrames: wasHidden) { [weak self] ok, ns in
                        if ok {
                            self?.log(String(format: "  pressed %@ › %@ in %@ (%.1f ms)", menu, item, worker.name, Double(ns) / 1e6))
                        } else {
                            self?.log("  \(menu) › \(item) not found in \(worker.name); opening the app")
                            NSWorkspace.shared.openApplication(at: url, configuration: .init())
                        }
                    }
                }
            }
            if wasHidden {
                WindowManager.appSwitch.beginBatch()
                unhideApp(running.processIdentifier, parkHidden: true, onReady: trigger)
                WindowManager.appSwitch.commitBatch()
            } else {
                trigger()
            }
            what = "new window: \(worker.name)"
        } else {
            NSWorkspace.shared.openApplication(at: target.url, configuration: .init())
            what = "new window: launching \(target.url.lastPathComponent)"
        }
        return what
    }

    func handleFocusDisplay(_ dir: Direction) -> String {
        guard let current = commandDisplay(), let target = display(dir, from: current, wrap: false) else { return "focus display \(dir): none" }
        return "focus display \(target) " + focusDisplayContent(target)
    }

    func handleCycleDisplay(_ forward: Bool) -> String {
        let order = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
        guard order.count > 1, let current = commandDisplay(), let i = order.firstIndex(where: { $0.id == current }) else {
            return "focus display \(forward ? "next" : "previous"): none"
        }
        let target = order[(i + (forward ? 1 : order.count - 1)) % order.count].id
        return "focus display \(target) " + focusDisplayContent(target)
    }

    /// The nearest display in `dir` from `from`; with `wrap`, the farthest the other way if none.
    func display(_ dir: Direction, from id: CGDirectDisplayID, wrap: Bool) -> CGDirectDisplayID? {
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

    /// Focus goes to display `d`: when crossing directionally (`edgeFrom`), the window nearest the
    /// entry edge; otherwise its remembered window, or the display itself if empty (pointer warps
    /// there so commands and new windows go there).
    @discardableResult
    func focusDisplayContent(_ d: CGDirectDisplayID, prefer: WindowID? = nil, edgeFrom dir: Direction? = nil,
                             afterFrames: Bool = false, afterSwitch: Bool = false) -> String {
        guard let set = spaces[d], let disp = displays.first(where: { $0.id == d }) else { return "(gone)" }
        let here = { (w: WindowID) -> Bool in self.windows[w].map { $0.display == d && $0.workspace == set.active } ?? false }
        let floatingHere = windows.first { $0.value.display == d && $0.value.workspace == set.active && $0.value.floating }?.key
        var edgePick: WindowID? = nil
        if let dir, prefer == nil {
            let candidates = frontFrames().merging(visibleFloating()) { tile, _ in tile }.filter { here($0.key) }
            switch dir {
            case .right: edgePick = candidates.min { $0.value.midX < $1.value.midX }?.key
            case .left:  edgePick = candidates.max { $0.value.midX < $1.value.midX }?.key
            case .down:  edgePick = candidates.min { $0.value.midY < $1.value.midY }?.key
            case .up:    edgePick = candidates.max { $0.value.midY < $1.value.midY }?.key
            }
        }
        if let w = prefer.flatMap({ here($0) ? $0 : nil })
            ?? edgePick
            ?? set.lastFocused[set.active].flatMap({ here($0) ? $0 : nil })
            ?? set.activeTree.windowIDs.first ?? floatingHere {
            focus(w, afterFrames: afterFrames, afterSwitch: afterSwitch)
            return "→ \(w) \(name(w))"
        }
        focused = nil
        focusedDisplay = d
        suppressFollowUntil = nowNS() + 400_000_000
        WindowManager.warpCursor(to: CGPoint(x: disp.visible.midX, y: disp.visible.midY))
        focusDesktop()
        refreshBar()
        return "(empty)"
    }

    func handleFocus(_ dir: Direction) -> String {
        if focused == nil {
            guard let current = commandDisplay(),
                  let targetDisplay = display(dir, from: current, wrap: false) else { return "focus \(dir): nothing" }
            return "focus \(dir) → display \(targetDisplay) " + focusDisplayContent(targetDisplay, edgeFrom: dir)
        }
        if let target = neighbor(dir) {
            focus(target)
            return "focus \(dir) → \(target) \(name(target))"
        }
        guard let current = (focused.flatMap { windows[$0]?.display }) ?? commandDisplay(),
              let targetDisplay = display(dir, from: current, wrap: false) else { return "focus \(dir): nothing" }
        return "focus \(dir) → display \(targetDisplay) " + focusDisplayContent(targetDisplay, edgeFrom: dir)
    }

    /// Warps the pointer to the center of the newly focused window when `mouse_follows_focus`
    /// requests it (skipped on menu-bar clicks so clicking workspace buttons doesn't yank the cursor).
    func warpCursorIfNeeded(prevFocused: WindowID?, prevDisplay: CGDirectDisplayID?, source: String) {
        guard config.mouseFollowsFocus != .off, source != "menu bar" else { return }
        guard let f = focused else { return }     // empty displays already warped in `focusDisplayContent`
        let newDisplay = commandDisplay()
        let changedDisplay = newDisplay != nil && newDisplay != prevDisplay
        let changedWindow = f != prevFocused
        let shouldWarp = config.mouseFollowsFocus == .always
            ? (changedWindow || changedDisplay)
            : changedDisplay
        guard shouldWarp else { return }
        guard let r = liveBorderFrame(of: f).map({ Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }) else { return }
        suppressFollowUntil = max(suppressFollowUntil, nowNS() + 250_000_000)
        mouseRejected = nil
        WindowManager.warpCursor(to: CGPoint(x: r.midX, y: r.midY))
    }

    nonisolated private static let warpQueue = DispatchQueue(label: "miter.cursor-warp", qos: .userInteractive)
    nonisolated static func warpCursor(to point: CGPoint) {
        warpQueue.async {
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }


    func handleToggleScratchpad() -> String {
        var what = ""
        let scratch = windows.filter { $0.value.workspace == WindowManager.scratchpad }.map(\.key).sorted()
        guard !scratch.isEmpty, let d = displays.first(where: { $0.id == commandDisplay() }) ?? displays.first else {
            what = "scratchpad: empty"; return what
        }
        scratchVisible.toggle()
        let focusBack: () -> Void = {
            if let set = self.spaces[d.id] {
                let active = set.active
                let remembered = set.lastFocused[active].flatMap {
                    self.windows[$0].map { $0.display == d.id && $0.workspace == active } == true ? $0 : nil
                }
                let floatingHere = self.windows.first {
                    $0.value.display == d.id && $0.value.workspace == active && $0.value.floating
                }?.key
                if let back = remembered ?? set.activeTree.windowIDs.first ?? floatingHere {
                    if self.mayHideApps, let bm = self.windows[back] {
                        WindowManager.appSwitch.activate(pid: bm.pid, wid: CGWindowID(back))
                    }
                    self.focus(back)
                    return
                }
            }
            self.focused = nil
            self.focusDesktop()
        }
        if usesScratchpadAnimation {
            let wids = scratch.map { CGWindowID($0) }
            if scratchVisible {
                let now = nowNS()
                for (i, wid) in scratch.enumerated() {
                    guard let m = windows[wid] else { continue }
                    windows[wid]?.display = d.id
                    spaceHidden.remove(wid)
                    pendingHide.remove(wid)
                    spaceShownAt[wid] = now
                    let w = (d.visible.width * 0.7).rounded(), h = (d.visible.height * 0.7).rounded()
                    let r = Rect(x: d.visible.midX - w / 2 + Double(i) * 30, y: d.visible.midY - h / 2 + Double(i) * 30,
                                 width: w, height: h).rounded
                    if shown[wid] != r {
                        shown[wid] = r
                        workers[m.pid]?.invalidate(wid)
                        workers[m.pid]?.submit([(wid, r)], final: true)
                    }
                }
                SpaceHider.shared.assignToScratchSpace(wids, shown: true, borderSurface: border?.surface)
                if config.animate {
                    syncFastMoveTracks()
                    let startP = scratchAnim?.progress.value ?? 0.0
                    let startV = scratchAnim?.progress.velocity ?? 0.0
                    let center = CGPoint(x: d.visible.midX, y: d.visible.midY)
                    SpaceHider.shared.stepScratchpad(dy: CGFloat(-32.0 * (1.0 - startP)),
                                                     scale: CGFloat(0.96 + 0.04 * startP),
                                                     center: center, alpha: Float(startP))
                    scratchAnim = ScratchpadAnim(showing: true, center: center,
                                                 progress: SpringValue(value: startP, target: 1.0, velocity: startV))
                    ensureTickerRunning()
                } else {
                    scratchAnim = nil
                    SpaceHider.shared.finishScratchpad(visible: true)
                }
                if let last = scratch.last { focus(last) }
            } else {
                if config.animate {
                    syncFastMoveTracks()
                    SpaceHider.shared.assignToScratchSpace(wids, shown: true, borderSurface: border?.surface)
                    let startP = scratchAnim?.progress.value ?? 1.0
                    let startV = scratchAnim?.progress.velocity ?? 0.0
                    let center = CGPoint(x: d.visible.midX, y: d.visible.midY)
                    scratchAnim = ScratchpadAnim(showing: false, center: center,
                                                 progress: SpringValue(value: startP, target: 0.0, velocity: startV))
                    ensureTickerRunning()
                } else {
                    scratchAnim = nil
                    SpaceHider.shared.assignToScratchSpace(wids, shown: false, borderSurface: border?.surface)
                    SpaceHider.shared.finishScratchpad(visible: false)
                }
                focusBack()
            }
            syncCompositorSpaces()
            what = "scratchpad \(scratchVisible ? "shown" : "hidden")"
            return what
        }
        if scratchVisible {
            WindowManager.appSwitch.beginBatch()
            defer { WindowManager.appSwitch.commitBatch() }
            let now = nowNS()
            var unhidScratch = Set<pid_t>()
            for wid in scratch {
                if let m = windows[wid], appHidden.contains(m.pid) || appHideLate.contains(m.pid) {
                    unhideApp(m.pid, parkHidden: true)
                    unhidScratch.insert(m.pid)
                }
            }
            // Centred over the current workspace, cascading.
            for (i, wid) in scratch.enumerated() {
                guard let m = windows[wid] else { continue }
                windows[wid]?.display = d.id
                spaceShownAt[wid] = now
                let w = (d.visible.width * 0.7).rounded(), h = (d.visible.height * 0.7).rounded()
                let r = Rect(x: d.visible.midX - w / 2 + Double(i) * 30, y: d.visible.midY - h / 2 + Double(i) * 30,
                             width: w, height: h).rounded
                revealFromSpace(wid)
                shown[wid] = r
                landingSince[wid] = now
                BorderFollower.shared.seedFloatingFrame(wid, r.cg)
                workers[m.pid]?.invalidate(wid)
                workers[m.pid]?.submit([(wid, r)], final: true)
            }
            if hidesInSpace { flushSpaces() }
            if let last = scratch.last {
                let wasUnhid = windows[last].map { unhidScratch.contains($0.pid) } ?? false
                if mayHideApps, let lm = windows[last] {
                    WindowManager.appSwitch.activate(pid: lm.pid, wid: CGWindowID(last))
                }
                focus(last, afterFrames: true, afterSwitch: wasUnhid)
            }
        } else {
            WindowManager.appSwitch.beginBatch()
            focusBack()
            for wid in scratch { hide(wid) }
            if hidesInSpace { flushSpaces() }
            applyCovers(hideRemoved: false)
            let hidingApps = scratch.contains { wid in windows[wid].map { appHidden.contains($0.pid) } == true }
            if hidingApps {
                coverClearGen &+= 1
                let gen = coverClearGen
                WindowManager.appSwitch.afterSwitch { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.coverClearGen == gen else { return }
                        self.coverClearGen = 0
                        self.applyCovers(hideRemoved: true)
                    }
                }
            } else {
                updateCovers()
            }
            WindowManager.appSwitch.commitBatch()
        }
        syncCompositorSpaces()
        what = "scratchpad \(scratchVisible ? "shown" : "hidden")"
        return what
    }

    func handleReload() -> String {
        let old = config
        let oldEffDim = effectiveDimInactive
        let wasScratchAnim = usesScratchpadAnimation
        let wasFloatingOnTop = floatingOnTop
        let loaded = Config.load(path: config.file, fallbackMod: fallbackMod, createIfMissing: false)
        if loaded.path == nil && old.path != nil {
            configStamp = Config.stamp(config.file)
            log("reload skipped: \(loaded.file) is unreadable or invalid (keeping active config)")
            return "reload skipped: \(loaded.file) could not be read (keeping current config)"
        }
        config = loaded
        let newEffDim = effectiveDimInactive
        configStamp = Config.stamp(config.file)
        let keysChanged = old.rawKeys.count != config.rawKeys.count
            || zip(old.rawKeys, config.rawKeys).contains { $0.combo != $1.combo || $0.value != $1.value }
        if keysChanged {
            resolvedApps = [:]
            newWindowMenus = [:]
            hasUnresolvedNewWindowSpec = false
            warmResolvedApps()
        }
        if (old.border, old.borderWidth, old.borderRadius, old.borderAngle, old.borderGlowRadius, old.borderGlowOpacity)
            != (config.border, config.borderWidth, config.borderRadius, config.borderAngle, config.borderGlowRadius, config.borderGlowOpacity)
            || old.borderColors != config.borderColors || old.inactiveColors != config.inactiveColors || old.inactiveBorder != config.inactiveBorder {
            BorderFollower.shared.follow(0, surface: nil, size: .zero)
            borderDrawnAt = nil
            for b in inactiveBorders.values { b.close() }
            inactiveBorders = [:]
            for b in inactiveBorderPool { b.close() }
            inactiveBorderPool.removeAll()
            border?.close()                          // one border window, never two
            border = makeBorder()
            if border != nil { BorderFollower.shared.start() }
            updateBorder()
        }
        if abs(oldEffDim - newEffDim) > 0.001 || old.nativeDim != config.nativeDim {
            if !config.nativeDim || newEffDim <= 0.005 {
                NativeDimmer.shared.restoreAll()
            }
            overlayPoolGen &+= 1
            let dims = Array(dimOverlays.values) + dimPool
            dimOverlays = [:]
            dimPool.removeAll()
            if !dims.isEmpty { WindowManager.dimQueue.async { for d in dims { d.close() } } }
            updateDimOverlays()
        }
        // Migrate private Spaces if `workspace_spaces`, `workspace_transition`, `scratchpad_animation`, or `floating_on_top` changed.
        let desiredWS = (config.workspaceSpaces
            || config.workspaceTransition != .none
            || WindowManager.cliArg("--workspace-transition").flatMap(Config.WorkspaceTransition.init) != nil
            || CommandLine.arguments.contains("--workspace-spaces")
            || WindowManager.compositorEffects)
            && hidesInSpace && SpaceHider.shared.cachedCompositorAvailable
        let wsSpacesChanged = desiredWS != usesWorkspaceSpaces
        if wsSpacesChanged {
            for (_, t) in wsTransitions {
                SpaceHider.shared.finishWorkspaceTransition(outSid: t.outSid, inSid: t.inSid, hideOutgoing: true)
            }
            wsTransitions.removeAll()
            if desiredWS {
                usesWorkspaceSpaces = true
                for (wid, m) in windows where m.workspace != WindowManager.scratchpad
                    && !(floatingOnTop && m.floating) && !clippedTiles.contains(wid) {
                    spaceHidden.remove(wid); pendingHide.remove(wid)
                }
            } else {
                let fallback = displays.first.map { homeSpace($0.id) } ?? 0
                SpaceHider.shared.tearDownWorkspaceSpaces { w in
                    self.windows[WindowID(w)].map { self.homeSpace($0.display) } ?? fallback
                }
                usesWorkspaceSpaces = false
                for (wid, m) in windows where m.workspace != WindowManager.scratchpad && !isShowing(m) {
                    hide(wid)
                }
                if hidesInSpace { flushSpaces() }
            }
        }
        if wasScratchAnim != usesScratchpadAnimation {
            let scratchWids = windows.filter { $0.value.workspace == WindowManager.scratchpad }.map(\.key)
            if usesScratchpadAnimation {
                for wid in scratchWids { spaceHidden.remove(wid); pendingHide.remove(wid) }
                if !scratchWids.isEmpty {
                    SpaceHider.shared.assignToScratchSpace(scratchWids.map { CGWindowID($0) }, shown: scratchVisible, borderSurface: border?.surface)
                    SpaceHider.shared.finishScratchpad(visible: scratchVisible)
                }
            } else {
                scratchAnim = nil
                for wid in scratchWids {
                    if let m = windows[wid] {
                        SpaceHider.shared.removeFromScratchSpace(CGWindowID(wid), to: homeSpace(m.display))
                        if !scratchVisible { hide(wid) }
                    }
                }
                if hidesInSpace { flushSpaces() }
            }
        }
        if wasFloatingOnTop != floatingOnTop, usesWorkspaceSpaces {
            for (wid, m) in windows where m.floating && m.workspace != WindowManager.scratchpad && !isShowing(m) {
                if floatingOnTop { hideInSpace(wid) } else { spaceHidden.remove(wid); pendingHide.remove(wid) }
            }
            if hidesInSpace { flushSpaces() }
        }
        if !usesAppHiding, !appHidden.isEmpty || !appHideLate.isEmpty {
            let toUnhide = Array(appHidden.union(appHideLate)).filter { hidesInSpace || !unparkablePIDs.contains($0) }
            if !toUnhide.isEmpty {
                for pid in toUnhide { unhideApp(pid, parkHidden: true) }
                updateCovers()
            }
        }
        if old.trackpadGestures != config.trackpadGestures || old.trackpadGestureFingers != config.trackpadGestureFingers {
            syncTrackpadGestures()
        }
        if old.masterRatio != config.masterRatio {
            // Workspaces still at the old default master width follow the new one.
            for set in spaces.values { for i in 0..<set.count where abs(set.masterRatio[i] - old.masterRatio) < 0.001 { set.masterRatio[i] = config.masterRatio } }
        }
        onConfigReload?(config)
        // Preserve live `cycle_layout` state across unrelated reloads; only apply workspaces whose
        // configured `workspace_rules` layout actually changed.
        var workspaceLayoutsChanged = false
        for i in old.workspaceLayouts.keys where config.workspaceLayouts[i] == nil {
            workspaceLayoutsChanged = true
            for set in spaces.values where i < set.count { set.modes[i] = .dwindle }
        }
        for (i, mode) in config.workspaceLayouts where old.workspaceLayouts[i] != mode {
            workspaceLayoutsChanged = true
            for set in spaces.values where i < set.count { set.modes[i] = mode }
        }
        let barChanged = old.menuBarPersistent != config.menuBarPersistent
            || old.menuBarDisplays != config.menuBarDisplays
            || old.workspaceNames != config.workspaceNames
            || old.workspaceCount != config.workspaceCount
            || workspaceLayoutsChanged
        if barChanged { refreshBar() }
        let needsLayout = abs(old.innerGap - config.innerGap) > 0.001
            || abs(old.outerGap - config.outerGap) > 0.001
            || abs(old.stackOffset - config.stackOffset) > 0.001
            || abs(old.masterRatio - config.masterRatio) > 0.001
            || workspaceLayoutsChanged
            || wsSpacesChanged
            || wasFloatingOnTop != floatingOnTop
            || old.clipSelfResizing != config.clipSelfResizing
            || old.hideApps != config.hideApps
            || old.hideInSpace != config.hideInSpace
            || old.rawAppRules != config.rawAppRules
        if needsLayout { layoutAll() }
        return "reloaded config: \(config.bindings.count) keys, gaps \(Int(config.innerGap))/\(Int(config.outerGap)), focus follows mouse \(config.focusFollowsMouse ? "on" : "off")"
    }


    /// Runs a command; returns what it did (one line), as logged.
    @discardableResult
    func run(_ command: Command, from source: String = "") -> String {
        Workgroup.shared.beginBurst()
        floatingCache = nil
        recoverStuckDrag()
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
        resetHotMarks(at: t0)
        commandAt = t0
        let prevFocused = focused
        let prevDisplay = commandDisplay()
        var what = ""
        switch command {
        case .focus(let dir):
            what = handleFocus(dir)

        case .swap(let dir):
            what = handleSwap(dir)

        case .toggleSplit:
            guard let f = focused, let m = windows[f], !m.floating,
                  spaces[m.display].map({ $0.modes[$0.active] == .dwindle }) == true else { break }
            if zoomed[m.display] != nil { zoomed[m.display] = nil }
            trees[m.display]?.toggleSplit(f)
            layout([m.display])
            stateChanged()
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
            if NSApp.isActive && SettingsWindow.shared.isOpen {
                // ⌘W while Settings (or a Settings sheet) is key dismisses the sheet cleanly or closes Settings.
                if SettingsWindow.shared.dismissActiveSheet() {
                    what = "dismissed Settings sheet"
                } else {
                    SettingsWindow.shared.close()
                    what = "closed Settings window"
                }
                break
            }
            guard let f = focused, let m = windows[f] else { break }
            guard mayClose(f, m) else { what = "close \(f): refused (open before this test daemon started)"; break }
            askToClose(f, m)
            what = "close \(f)"

        case .closeWindow(let wid):
            guard let m = windows[wid] else { what = "close \(wid): not managed"; break }
            guard mayClose(wid, m) else { what = "close \(wid): refused (open before this test daemon started)"; break }
            askToClose(wid, m)
            what = "close \(wid)"

        case .resize(let px, let axis, let window, let isRepeat):
            what = handleResize(px, axis, window, isRepeat: isRepeat)

        case .setAnimate(let on):
            config.animate = on
            what = "animate \(on ? "on" : "off")"

        case .focusWindow(let wid):
            guard windows[wid] != nil else { what = "focus \(wid): not managed"; break }
            if windows[wid]?.workspace == WindowManager.scratchpad, !scratchVisible { run(.toggleScratchpad) }
            focus(wid)
            what = "focus → \(wid) \(name(wid))"

        case .switchWorkspace(let i, let displaySpec):
            if let displaySpec {
                guard let from = commandDisplay(), let target = resolveDisplay(displaySpec, from: from) else {
                    what = "workspace \(i + 1) on \(displaySpec): no display"; break
                }
                what = switchWorkspace(target, to: i)
                break
            }
            guard let d = commandDisplay() else { break }
            what = switchWorkspace(d, to: i)

        case .switchWorkspaceOnDisplay(let d, let i):
            what = switchWorkspace(d, to: i)

        case .moveToWorkspace(let j, let follow, let displaySpec):
            if let displaySpec {
                guard let f = focused, let m = windows[f],
                      let target = resolveDisplay(displaySpec, from: m.display) else {
                    what = "move to workspace \(j + 1) on \(displaySpec): none"; break
                }
                what = moveWindow(f, to: target, workspace: j, follow: follow)
                break
            }
            what = moveFocused(to: j, follow: follow)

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

        case .swapWorkspacesWithDisplay(let dir, let forward, let wrap):
            what = handleSwapWorkspacesWithDisplay(dir, forward: forward, wrap: wrap)

        case .simulateDisplay(let id, let on):
            if on { WindowManager.simulatedOff.remove(id) } else { WindowManager.simulatedOff.insert(id) }
            displaysChanged()
            what = "display \(id) \(on ? "back" : "taken away") (simulated)"

        case .stepWorkspace(let forward, let skipEmpty, _):
            guard let d = commandDisplay(), let set = spaces[d],
                  let i = set.step(forward: forward, skipEmpty: skipEmpty, wrap: config.wrapWorkspaces, isOccupied: { ws in
                      !set.isEmpty(ws) || self.windows.values.contains { $0.display == d && $0.workspace == ws }
                  }) else {
                what = "\(forward ? "next" : "previous") workspace: none"; break
            }
            what = switchWorkspace(d, to: i)

        case .lastWorkspace:
            guard let d = commandDisplay(), let p = spaces[d]?.previous else { what = "last workspace: none"; break }
            what = switchWorkspace(d, to: p)

        case .setFocusFollowsMouse(let on):
            config.focusFollowsMouse = on
            onFocusFollowsMouseChanged?(on)
            what = "focus follows mouse \(on ? "on" : "off")"

        case .setMouseFollowsFocus(let mode):
            config.mouseFollowsFocus = mode
            what = "mouse follows focus \(mode.rawValue)"

        case .cycle(let forward):
            guard let d = commandDisplay() else { break }
            var ids = trees[d]?.windowIDs ?? []
            let showingFloats = windows.filter {
                $0.value.floating && !isClosing($0.key)
                    && ($0.value.workspace == WindowManager.scratchpad ? scratchVisible : ($0.value.display == d && $0.value.workspace == spaces[d]?.active))
            }.keys.sorted()
            ids.append(contentsOf: showingFloats)
            guard !ids.isEmpty else { break }
            let target: WindowID
            if let f = focused, let i = ids.firstIndex(of: f) {
                guard ids.count > 1 else { break }
                target = ids[(i + (forward ? 1 : ids.count - 1)) % ids.count]
            } else {
                target = forward ? ids[0] : ids[ids.count - 1]
            }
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
            what = onKey?(args) ?? "key \(args.joined(separator: " "))"

        case .rule(let args):
            what = onRule?(args) ?? "rule \(args.joined(separator: " "))"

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
        warpCursorIfNeeded(prevFocused: prevFocused, prevDisplay: prevDisplay, source: source)
        hotMark("warp")
        applyBorder()          // with the key press, not behind the events the command causes
        hotMark("border")
        let totalNs = nowNS() - t0
        if verbose {
            let hotDetail = (source == "key" && totalNs > 1_500_000) ? "; hot: \(hotBreakdownText(totalNS: totalNs))" : ""
            log(String(format: "%@  [%@%.0f µs hot path%@]", what, source.isEmpty ? "" : source + ", ", Double(totalNs) / 1e3, hotDetail))
        }
        return what
    }

    func handleSwap(_ dir: Direction) -> String {
        guard let f = focused, let fm = windows[f], !fm.floating else { return "swap: nothing" }
        if let target = neighbor(dir, includeFloating: false), let tm = windows[target], !tm.floating {
            if zoomed[fm.display] != nil { zoomed[fm.display] = nil }
            if zoomed[tm.display] != nil { zoomed[tm.display] = nil }
            swapTiles(f, target)
            focusedDisplay = tm.display
            layout([fm.display, tm.display])
            return "swap \(dir) \(f)↔\(target)"
        }
        // Moving a window past the display edge into an empty adjacent display.
        if let t = display(dir, from: fm.display, wrap: false), trees[t]?.isEmpty == true {
            return handleMoveToDisplay(dir)
        }
        return "swap: nothing"
    }

    func handleToggleFloat() -> String {
        guard let f = focused, let m = windows[f],
              let d = displays.first(where: { $0.id == m.display }) ?? displays.first else { return "" }
        if let check = provisionalDMGChecks.removeValue(forKey: f), let sd = check.speculativeDisplay, sd != d.id {
            layout([sd], animated: false)
        }
        if m.floating {
            let wasScratch = m.workspace == WindowManager.scratchpad
            windows[f]?.floating = false
            if wasScratch {
                windows[f]?.workspace = spaces[d.id]?.active ?? 0
                SpaceHider.shared.removeFromScratchSpace(CGWindowID(f), to: homeSpace(d.id))
                if !windows.values.contains(where: { $0.workspace == WindowManager.scratchpad }) {
                    scratchVisible = false
                    scratchAnim = nil
                    SpaceHider.shared.finishScratchpad(visible: false)
                }
            }
            windows[f]?.display = d.id
            trees[d.id]?.insert(f, splitting: nil, in: d.visible, gap: config.innerGap)
        } else {
            syncFastMoveTracks()
            let wasComp = anims[f]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(f))
            anims[f] = nil
            if wasComp { finishCompositorTransform(f) }
            windows[f]?.floating = true
            trees[m.display]?.remove(f)
            if zoomed[m.display] == f { zoomed[m.display] = nil }
            lastFrames[f] = nil
            actualFrames[f] = nil
        }
        workers[m.pid]?.invalidate(f)
        layout([d.id])
        stateChanged()
        return "float \(f) → \(windows[f]?.floating == true ? "floating" : "tiled")"
    }

    func handleFullscreen() -> String {
        var what = ""
        let front = activeAppPID
        if let f = focused, let m = windows[f], m.workspace == WindowManager.scratchpad {
            return "fullscreen \(f): not supported for scratchpad windows"
        }
        if let f = focused, let m = windows[f], m.pid == front, m.workspace != WindowManager.scratchpad, !awayOn(m.display) {
            // Leaving native fullscreen makes a new window; this puts it back in place.
            // Move `f` out of any private Space back to desktop Space first so macOS enters fullscreen cleanly.
            let h = homeSpace(m.display)
            syncFastMoveTracks()
            let wasComp = anims[f]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(f))
            anims[f] = nil
            if wasComp { finishCompositorTransform(f) }
            stopTickerIfIdle()
            clippedTiles.remove(f)
            SpaceHider.shared.forget(CGWindowID(f), returningTo: h, borderSurface: border?.surface)
            fullscreenHome[f] = (m.display, m.workspace, trees[m.display]?.spot(of: f), m.pid)
            workers[m.pid]?.toggleFullscreen(f)
            what = "fullscreen \(f)"
        } else if let w = workers[front] {
            w.toggleFullscreen(nil)       // the app's window may be fullscreen (unmanaged)
            what = "fullscreen: \(w.name)'s focused window"
        }
        return what
    }

    func handleResize(_ px: Double, _ axis: Orientation?, _ window: WindowID?, isRepeat: Bool = false) -> String {
        guard px.isFinite, let f = window ?? focused, let m = windows[f], !m.floating,
              m.workspace == spaces[m.display]?.active,
              let d = displays.first(where: { $0.id == m.display }), let tree = trees[m.display] else { return "" }
        let animateResize = !isRepeat
        if zoomed[m.display] != nil { zoomed[m.display] = nil }
        if let set = spaces[m.display], set.modes[set.active] == .master {
            guard axis != .vertical else { return "master resize: vertical not supported" }
            guard tree.windowIDs.count > 1 else { return "master resize: need 2+ windows" }
            let grow = tree.windowIDs.first == f ? px : -px
            set.masterRatio[set.active] = min(0.9, max(0.1, set.masterRatio[set.active] + grow / d.visible.width))
            layout([m.display], animated: animateResize)
            stateChanged()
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
        layout([m.display], animated: animateResize)
        if done != nil { stateChanged() }
        return "resize \(f) \(done == .vertical ? "height" : "width") by \(Int(px))px\(done != nil ? "" : held ? " (held: a minimum size is in the way)" : " (no divider)")"
    }

    func handleMoveToScratchpad() -> String {
        guard let f = focused, let m = windows[f] else { return "" }
        if let check = provisionalDMGChecks.removeValue(forKey: f), let sd = check.speculativeDisplay {
            layout([sd], animated: false)
        }
        releaseSwitchStages([m.display], why: "scratchpad")
        syncFastMoveTracks()
        let wasComp = anims[f]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(f))
        anims[f] = nil
        if wasComp { finishCompositorTransform(f) }
        if !m.floating {
            spaces[m.display]?.remove(f)
            if zoomed[m.display] == f { zoomed[m.display] = nil }
            lastFrames[f] = nil
            actualFrames[f] = nil
            layout([m.display])
        } else {
            lastFrames[f] = nil
            actualFrames[f] = nil
        }
        windows[f]?.floating = true
        windows[f]?.workspace = WindowManager.scratchpad
        let focusRemaining: () -> Void = {
            if let set = self.spaces[m.display] {
                let active = set.active
                let remembered = set.lastFocused[active].flatMap {
                    $0 != f && self.windows[$0].map { $0.display == m.display && $0.workspace == active } == true ? $0 : nil
                }
                let floatingHere = self.windows.first {
                    $0.key != f && $0.value.display == m.display && $0.value.workspace == active && $0.value.floating
                }?.key
                if let back = remembered ?? set.activeTree.windowIDs.first ?? floatingHere {
                    if self.mayHideApps, let bm = self.windows[back] {
                        WindowManager.appSwitch.activate(pid: bm.pid, wid: CGWindowID(back))
                    }
                    self.focus(back)
                    return
                }
            }
            self.focused = nil
            self.updateBorder()
            self.focusDesktop()
        }
        if usesScratchpadAnimation {
            spaceHidden.remove(f); pendingHide.remove(f)
            SpaceHider.shared.assignToScratchSpace([CGWindowID(f)], shown: scratchVisible, borderSurface: border?.surface)
            if !scratchVisible { focusRemaining() }
        } else if !scratchVisible {
            focusRemaining()
            hide(f)
            updateCovers()
        }
        stateChanged()
        return "moved \(f) \(name(f)) to the scratchpad"
    }

    func handleToggleStack() -> String {
        guard let f = focused, let m = windows[f], !m.floating,
              spaces[m.display].map({ $0.modes[$0.active] == .dwindle }) == true,
              let d = displays.first(where: { $0.id == m.display }), let tree = trees[m.display],
              tree.toggleStack(f, in: d.visible, gap: config.innerGap) else { return "stack: nothing" }
        if zoomed[m.display] != nil { zoomed[m.display] = nil }
        layout([m.display])
        focus(f)
        stateChanged()
        return tree.stack(of: f).map { "stacked \($0.count) windows" } ?? "unstacked"
    }

    func handleJoin(_ dir: Direction) -> String {
        guard let f = focused, let m = windows[f], !m.floating,
              spaces[m.display].map({ $0.modes[$0.active] == .dwindle }) == true,
              let target = neighbor(dir, includeFloating: false),
              let tm = windows[target], tm.display == m.display, !tm.floating,
              let d = displays.first(where: { $0.id == m.display }) else { return "join: nothing" }
        if zoomed[m.display] != nil { zoomed[m.display] = nil }
        trees[m.display]?.join(f, into: target, in: d.visible, gap: config.innerGap)
        layout([m.display])
        focus(f)
        stateChanged()
        return "joined \(f) into \(target)'s stack"
    }

    func handleUnjoin() -> String {
        guard let f = focused, let m = windows[f],
              spaces[m.display].map({ $0.modes[$0.active] == .dwindle }) == true,
              let d = displays.first(where: { $0.id == m.display }),
              trees[m.display]?.stack(of: f) != nil else { return "unjoin: not stacked" }
        if zoomed[m.display] != nil { zoomed[m.display] = nil }
        trees[m.display]?.unjoin(f, in: d.visible, gap: config.innerGap)
        layout([m.display])
        focus(f)
        stateChanged()
        return "unjoined \(f)"
    }

    func handleExec(_ argv: [String]) -> String {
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

    /// Records pure intent metadata (`display`, `workspace`, `splitTarget`) for `bundleID`'s next
    /// window without prematurely shrinking existing tiles into an empty hole. When the window
    /// actually arrives, `adoptCreated` inserts it and resizes neighbors in the exact same turn.
    func reserveSlot(for bundleID: String, timeout: Double) {
        let id = nextPlaceholder
        nextPlaceholder &+= 1
        let display = commandDisplay() ?? displays.first?.id ?? 0
        guard let ws = spaces[display]?.active else { return }
        let splitTarget = focused.flatMap { windows[$0]?.display == display && windows[$0]?.workspace == ws && windows[$0]?.floating == false ? $0 : nil }
        slots[bundleID, default: []].append(Slot(id: id, display: display, workspace: ws, splitTarget: splitTarget, createdAt: nowNS()))
        log("  reserved a slot for \(bundleID)")
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, let i = self.slots[bundleID]?.firstIndex(where: { $0.id == id }) else { return }
            self.slots[bundleID]?.remove(at: i)
            self.log("  reserved slot for \(bundleID) expired")
        }
    }

    func takeSlot(_ bundleID: String) -> Slot? {
        guard var list = slots[bundleID], !list.isEmpty else { return nil }
        let slot = list.removeFirst()
        slots[bundleID] = list
        guard spaces[slot.display]?.active == slot.workspace else { return nil }
        return slot
    }



    /// `default_browser`, a bundle id or an app name. Cached until reload (the
    /// lookup is slow).
    /// Pre-warms LaunchServices resolution for all configured `new_window` keybindings off-main
    /// so the first press of any app-launch hotkey hits `resolvedApps` in 0 µs instead of stalling
    /// `@MainActor` for 7–10 ms.
    func warmResolvedApps() {
        var specs: [String: (menu: String, item: String)] = [:]
        for b in config.bindings {
            if case .newWindow(let spec, let menu, let item) = b.command,
               !spec.contains("/"), !spec.contains("..") {
                if spec.contains(".") {
                    newWindowMenus[spec] = (menu, item)
                }
                if let hit = resolvedApps[spec] {
                    newWindowMenus[hit.bundleID] = (menu, item)
                } else {
                    specs[spec] = (menu, item)
                }
            }
        }
        guard !specs.isEmpty else { hasUnresolvedNewWindowSpec = false; return }
        hasUnresolvedNewWindowSpec = specs.keys.contains { !$0.contains(".") }
        let list = Array(specs.keys)
        let menuBySpec = specs
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ws = NSWorkspace.shared
            var resolved: [String: (url: URL, bundleID: String)] = [:]
            for spec in list {
                var url: URL?
                if spec == "default_browser" {
                    url = ws.urlForApplication(toOpen: URL(string: "https://example.com")!)
                } else if let u = ws.urlForApplication(withBundleIdentifier: spec) {
                    url = u
                } else {
                    let candidate = URL(fileURLWithPath: "/Applications/\(spec).app")
                    if FileManager.default.fileExists(atPath: candidate.path) { url = candidate }
                }
                if let url, let bid = Bundle(url: url)?.bundleIdentifier {
                    resolved[spec] = (url, bid)
                }
            }
            let found = resolved
            DispatchQueue.main.async {
                guard let self else { return }
                self.hasUnresolvedNewWindowSpec = false
                for (k, v) in found {
                    if self.resolvedApps[k] == nil { self.resolvedApps[k] = v }
                    if let menu = menuBySpec[k] { self.newWindowMenus[v.bundleID] = menu }
                }
            }
        }
    }

    func resolveApp(_ spec: String) -> (url: URL, bundleID: String)? {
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


    /// Health checks for `miter doctor`, each line "ok …" or "!! …" (what to do).
    func doctor() -> String {
        var out = WindowManager.doctorBasics(config: config)
        func ok(_ s: String) { out.append("ok  " + s) }
        func bad(_ s: String) { out.append("!!  " + s) }
        let denied = workers.values.filter { $0.apiDenied.load() > 0 }.map(\.name)
        let stuck = workers.values.filter { axRetry[$0.pid] != nil && $0.apiDenied.load() == 0 }.map(\.name)
        if !denied.isEmpty {
            bad("Accessibility denied by app (macOS 27.3+ per-app grant): \(denied.sorted().joined(separator: ", "))")
        }
        if stuck.isEmpty && denied.isEmpty { ok("\(windows.count) windows managed in \(workers.count) apps") }
        else if !stuck.isEmpty { bad("not answering Accessibility (retrying): \(stuck.sorted().joined(separator: ", "))") }
        if IsSecureEventInputEnabled() {
            bad("Secure Keyboard Entry is active (a password field or terminal option is blocking global hotkeys)")
        }
        if spaceHideFallback {
            bad("private-Space hiding failed during this run and fell back to corner parking")
        }
        if let activeMouse = onCheckMouseTap?(), !activeMouse {
            bad("mouse event tap is inactive: focus follows mouse and drag handling are unavailable")
        }
        let saved = SavedState.load()
        if let decodeErr = SavedState.lastDecodeError {
            bad("saved state \(SavedState.path) could not be decoded: \(decodeErr)")
        } else {
            let gone = (saved.parked ?? [:]).filter { windows[WindowID($0.key) ?? 0] == nil && !stillRestoring($0.value.pid) }
            if gone.isEmpty { ok("saved state \(SavedState.path)") }
            else { bad("saved state lists \(gone.count) parked window(s) not found: they'll be dropped at the next save") }
        }
        return out.joined(separator: "\n")
    }

    /// The checks that don't need a running manager (also answered while waiting for permission).
    nonisolated static func doctorBasics(config: Config) -> [String] {
        var out: [String] = []
        func ok(_ s: String) { out.append("ok  " + s) }
        func bad(_ s: String) { out.append("!!  " + s) }
        let exe = realExecutablePath() ?? CommandLine.arguments[0]
        ok("Miter \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") running: \(exe)")
        if AXTrust.isTrustedForAllApps() { ok("Accessibility allowed (all applications)") }
        else if AXIsProcessTrusted() {
            bad("Accessibility is only allowed for some apps (macOS 27.3+): System Settings › Privacy & Security › Accessibility › Miter › allow all applications")
        } else {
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
        p("config: \(c.file)  focus follows mouse \(c.focusFollowsMouse), mouse follows focus \(c.mouseFollowsFocus.rawValue), "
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
        p("border follower: \(BorderFollower.shared.summary)")
        if let statusBar { p("menu bar: \(statusBar.summary)") }
        p("hiding: " + (hidesInSpace ? "in a Space of ours (\(spaceHidden.count) window(s) there)"
            : usesAppHiding ? "hiding off-workspace apps (\(appHidden.count) hidden) + corner parking for split apps"
            : appHidden.isEmpty ? "parked at a display corner"
            : "parked at a display corner (\(appHidden.count) unparkable app-hidden)")
          + "; floating_on_top=\(floatingOnTop) (\(SpaceHider.shared.pinnedFloatingIDs.count) pinned)"
          + "; clipped=\(SpaceHider.shared.clippedIDs)"
          + (usesWorkspaceSpaces ? "; workspace_spaces=true (\(workspaceTransition.rawValue))" : "")
          + (usesGPUTranslations ? "; gpu_translations=true" : "")
          + (usesScratchpadAnimation ? "; scratchpad_anim=true" : "")
          + (usesCloseAnimation ? "; close_anim=true" : "")
          + (effectiveSpring != nil ? "; spring=true" : "")
          + (effectiveDimInactive > 0 ? String(format: "; dim_inactive=%.2f", effectiveDimInactive) : "")
          + (effectiveBorderGlowRadius > 0 ? String(format: "; border_glow=%.0f", effectiveBorderGlowRadius) : ""))
        p("workspaces: each display its own")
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
    func borderCheck(_ border: Border, around f: WindowID) -> String? {
        guard let real = SkyLight.bounds(f), let placed = border.placedFrame else { return nil }
        let off = max(abs(real.minX - placed.minX), abs(real.minY - placed.minY), abs(real.maxX - placed.maxX), abs(real.maxY - placed.maxY))
        let (order, owners, _) = WindowManager.onScreenOrder()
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

}

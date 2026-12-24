import AppKit
import ApplicationServices
import LayoutCore
import ConfigText

extension WindowManager {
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

    func displayFor(_ frame: Rect) -> Display {
        let cx = frame.midX, cy = frame.midY
        return displays.first { cx >= $0.visible.x && cx < $0.visible.maxX && cy >= $0.visible.y - 40 && cy < $0.visible.maxY }
            ?? displays[0]
    }

    func syncDisplayCaches() {
        cachedPrimaryHeight = NSScreen.screens.first?.frame.height ?? 0
        cachedMaxScale = Double(NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
        AppWorker.setDisplayBounds(displays.map(\.frame.cg))
    }

    func displaysChanged() {
        WindowManager.nameCache = [:]
        SkyLight.invalidateSpacesCache(clearUUIDs: true)
        let new = WindowManager.readDisplays()
        guard !new.isEmpty else { return }
        for (_, t) in wsTransitions {
            SpaceHider.shared.finishWorkspaceTransition(outSid: t.outSid, inSid: t.inSid, hideOutgoing: true)
        }
        wsTransitions.removeAll()
        cancelAllCurtains()
        displayLink.rebindIfRunning()
        let before = snapshot(), old = displays
        var arrived: [CGDirectDisplayID] = []
        // Windows shuffle between displays briefly: don't treat missing ones as closed.
        settleUntil = nowNS() + 3_000_000_000
        WindowEventMonitor.shared.setScreenUnreliable(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            guard let self else { return }
            WindowEventMonitor.shared.setScreenUnreliable(self.screenUnreliable)
            guard !self.screenUnreliable else { return }
            self.desktopMayBeBack()
            for pid in self.workers.keys { self.scheduleRescan(pid) }
        }
        let newIDs = Set(new.map(\.id))
        let primary = new.first?.id ?? 0
        var departedActive: Int?
        for (id, set) in spaces where !newIDs.contains(id) {
            // Display gone: its windows join the primary display's matching workspaces.
            let target = spaces[primary] ?? newWorkspaceSet()
            spaces[primary] = target
            let hadActive = !set.isEmpty(set.active) || windows.values.contains { $0.display == id && $0.workspace == set.active }
            if hadActive { departedActive = min(set.active, target.count - 1) }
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
        // In per-display mode, if the surviving primary display's active workspace is empty while
        // the unplugged display had active windows, switch to that workspace so they stay in view.
        if !global, let depWs = departedActive, let primarySet = spaces[primary],
           primarySet.isEmpty(primarySet.active),
           !windows.values.contains(where: { $0.display == primary && $0.workspace == primarySet.active }) {
            primarySet.activate(depWs)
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
        syncDisplayCaches()
        if config.screenCaptureTransitions && !hidesInSpace {
            WorkspaceCurtain.shared.warmDisplays()
        }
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
        // Keep focus on a visible window if the focused window ended up hidden on another workspace.
        if let f = focused, let fm = windows[f], !isShowing(fm) {
            focusDisplayContent(primary)
        }
        updateCovers()
        stateChanged()
        layoutAll()
    }

    // MARK: Focus follows mouse

    /// Called on every mouse move. Hit-tests known frames; reads the window list
    /// only when the pointer enters a different window.
    func mouseMoved(to p: CGPoint) {
        recoverStuckDrag()
        guard config.focusFollowsMouse, NSEvent.pressedMouseButtons == 0 else { return }
        var hit: WindowID?
        if let d = displays.first(where: { contains($0.visible, p) }), let z = zoomed[d.id],
           let r = lastFrames[z], contains(r, p) {
            hit = z
        } else {
            // Floating windows sit above the tiles; prefer any non-focused match when overlapping.
            let floats = visibleFloating()
            let tiles = frontFrames()
            hit = floats.first { $0.key != focused && contains($0.value, p) }?.key
                ?? floats.first { contains($0.value, p) }?.key
                ?? tiles.first { $0.key != focused && contains($0.value, p) }?.key
                ?? tiles.first { contains($0.value, p) }?.key
        }
        guard let hit, hit != focused, windows[hit] != nil else {
            // Focus-follows-mouse onto an empty display's desktop.
            if hit == nil, displays.count > 1, nowNS() > suppressFollowUntil,
               let d = displays.first(where: { contains($0.visible, p) }),
               (focused != nil || focusedDisplay != d.id),
               !windows.values.contains(where: { $0.display == d.id && isShowing($0) }) {
                let top = topWindow(at: p)
                if top.wid == nil, top.blocker == "nothing under the pointer" || top.blocker?.hasPrefix("Finder ") == true {
                    focused = nil
                    focusedDisplay = d.id
                    updateBorder()
                    applyBorder()
                    refreshBar()
                }
            }
            return
        }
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

    /// Focused window moved/resized live on `cid2`: cancels any active border glide immediately
    /// and starts drag hold when the left mouse button is down (replaces 1000 Hz `SkyLight.bounds`
    /// polling inside `mouseDragged()` on `@MainActor`).
    func focusedMovedLive(_ wid: WindowID, rect: CGRect) {
        if borderGlide != nil { cancelBorderGlide() }
        guard wid == focused, borderDragHold == nil, !NSApp.isActive, border != nil,
              NSEvent.pressedMouseButtons & 1 != 0, borderShows(wid), anims[wid] == nil,
              let drawn = borderDrawnAt else { return }
        guard abs(rect.minX - drawn.minX) > 1 || abs(rect.minY - drawn.minY) > 1
                || abs(rect.width - drawn.width) > 1 || abs(rect.height - drawn.height) > 1 else { return }
        borderDragStarts(wid, now: rect)
    }

    func mouseDragged() {}

    /// Left button released: settle drags (resized → move dividers; moved → swap
    /// or move to an empty display, else snap back).
    func mouseUp(at p: CGPoint) {
        lastUserInputAt = nowNS()
        if dragging.isEmpty { refreshBorderOrder() }      // the click may have reordered windows
        // The border fades back in once the drop is handled.
        let released = borderDragHold != nil
        if let held = borderDragHold, windows[held]?.floating == true,
           let b = BorderFollower.shared.cachedFloatingFrame(held) ?? SkyLight.bounds(held) {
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
        // Any self-resize that fired while the mouse button was held down (not a real drag)
        // is checked immediately now that the button is released.
        let deferredSelf = pendingSelfCheck.subtracting(dragging)
        pendingSelfCheck.subtract(deferredSelf)
        mouseDeferredSelfCheck.subtract(deferredSelf)
        for wid in deferredSelf { noteSelfChange(wid) }
        guard !dragging.isEmpty else {
            // Clicking an empty display's desktop shifts display focus there (for new windows and workspace keys).
            if displays.count > 1,
               let d = displays.first(where: { contains($0.visible, p) }),
               (focused != nil || focusedDisplay != d.id),
               !windows.values.contains(where: { $0.display == d.id && isShowing($0) }) {
                let top = topWindow(at: p)
                if top.wid == nil, top.blocker == "nothing under the pointer" || top.blocker?.hasPrefix("Finder ") == true {
                    focused = nil
                    focusedDisplay = d.id
                    updateBorder()
                    applyBorder()
                    refreshBar()
                }
            }
            return
        }
        let dragged = dragging
        dragging.removeAll()
        for wid in dragged {
            guard let m = windows[wid], !m.floating else { continue }
            guard let tile = restingFrame(wid), let b = SkyLight.bounds(wid) else {
                workers[m.pid]?.invalidate(wid)
                continue
            }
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
            } else if let target = lastFrames.first(where: {
                $0.key != wid && windows[$0.key].map { !$0.floating && isShowing($0) } == true && contains($0.value, p)
            })?.key, let tm = windows[target] {
                swapTiles(wid, target)
                touched.insert(tm.display)
                what = "dropped \(wid) \(name(wid)) on \(target) \(name(target)) → swapped"
            } else if let d = displays.first(where: { contains($0.frame, p) }), d.id != m.display,
                      trees[d.id]?.isEmpty == true, let set = spaces[d.id] {
                spaces[m.display]?.remove(wid)
                if zoomed[m.display] == wid { zoomed[m.display] = nil }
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

    func contains(_ r: Rect, _ p: CGPoint) -> Bool {
        p.x >= r.x && p.x < r.maxX && p.y >= r.y && p.y < r.maxY
    }

    /// Topmost window under `p` that could take a click, or what blocks it.
    func topWindow(at p: CGPoint) -> (wid: WindowID?, blocker: String?) {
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
            if let wid = w[kCGWindowNumber as String] as? WindowID,
               layer == 0 || (WindowManager.appLayers.contains(layer) && windows[wid] != nil) {
                return (wid, nil)
            }
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            return (nil, "\(owner) layer \(layer) at \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))")
        }
        return (nil, "nothing under the pointer")
    }


    // MARK: Workspaces shared across displays

    /// Where each workspace is, for the rules in `WorkspaceMap`. `saved`: also the saved places
    /// of windows not back yet (at start: a floating window is in no tile).
    func workspaceMap(saved: Bool = false) -> WorkspaceMap {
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
    func pins() -> [Int: CGDirectDisplayID] {
        config.workspaceDisplays.compactMapValues { wanted in wanted.lazy.compactMap { self.display(named: $0) }.first }
    }

    /// Resolves a display selector (`next`, `prev`, direction, `builtin`, index, name, or UUID)
    /// relative to `from`.
    func resolveDisplay(_ selector: String, from current: CGDirectDisplayID) -> CGDirectDisplayID? {
        let lower = selector.lowercased()
        switch lower {
        case "next", "prev", "previous", "other":
            let order = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
            guard order.count > 1, let idx = order.firstIndex(where: { $0.id == current }) else { return nil }
            let step = (lower == "prev" || lower == "previous") ? order.count - 1 : 1
            return order[(idx + step) % order.count].id
        case "left": return display(.left, from: current, wrap: false)
        case "right": return display(.right, from: current, wrap: false)
        case "up": return display(.up, from: current, wrap: false)
        case "down": return display(.down, from: current, wrap: false)
        default:
            if let n = Int(lower) {
                let order = displays.prefix(1) + displays.dropFirst().sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
                return order.indices.contains(n) ? order[n].id : nil
            }
            return display(named: selector)
        }
    }

    /// A display by Rift's names: builtin, left, right, top, bottom, its name or its UUID.
    func display(named s: String) -> CGDirectDisplayID? {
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
    static var nameCache: [CGDirectDisplayID: String] = [:]

    static func displayUUID(_ id: CGDirectDisplayID) -> String? {
        SkyLight.displayUUIDString(id)
    }

    /// Makes every workspace live on one display and every display show one of its own.
    func fixWorkspaces(atStart: Bool = false) {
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

    func describe(_ c: WorkspaceMap.Change) -> String {
        switch c {
        case .renumber(let d, let i, let j): "display \(d)'s \(i + 1) is now \(j + 1)"
        case .transfer(let i, let a, let b): "\(i + 1) moved from display \(a) to \(b)"
        case .merge(let i, let a, let b): "\(i + 1) of display \(a) joined display \(b)'s"
        case .show(let d, let i): "display \(d) shows \(i + 1)"
        }
    }

    /// Carries out workspace changes in the model; `settle` then moves the windows.
    func apply(_ changes: [WorkspaceMap.Change], atStart: Bool = false) {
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
                if spaces[d]?.active != i { zoomed[d] = nil }
                spaces[d]?.activate(i)
            }
        }
    }

    /// Workspace `i`'s windows on display `a` now belong to display `b`.
    func carryWorkspace(_ i: Int, from a: CGDirectDisplayID, to b: CGDirectDisplayID) {
        for (wid, m) in windows where m.display == a && m.workspace == i {
            windows[wid]?.display = b
            if zoomed[a] == wid { zoomed[a] = nil }
        }
        for (wid, h) in fullscreenHome where h.display == a && h.workspace == i { fullscreenHome[wid]?.display = b }
    }

    typealias Placement = [WindowID: (display: CGDirectDisplayID, workspace: Int, showing: Bool)]
    func snapshot() -> Placement {
        windows.reduce(into: [:]) { $0[$1.key] = ($1.value.display, $1.value.workspace, isShowing($1.value)) }
    }

    /// After windows changed display or workspace: those now hidden park (at their display's
    /// corner), those now showing come back, floating ones keep their place relative to the
    /// display they moved to, and the displays involved are laid out again.
    func settle(_ before: Placement, old: [Display]) {
        WindowManager.appSwitch.beginBatch()
        defer { WindowManager.appSwitch.commitBatch() }
        var touched = Set<CGDirectDisplayID>()
        var outgoing: [(wid: WindowID, carry: (@Sendable (Rect) -> Rect)?)] = []
        var incomingPids = Set<pid_t>()
        let shownNow = nowNS()
        // Unhide any app-hidden apps whose windows just became visible (display replug,
        // move workspace to display, move window + follow, or fixWorkspaces).
        for (wid, m) in windows where m.workspace != WindowManager.scratchpad && isShowing(m) {
            if appHidden.contains(m.pid) || appHideLate.contains(m.pid) {
                incomingPids.insert(m.pid)
            }
            if let was = before[wid], !was.showing { spaceShownAt[wid] = shownNow }
        }
        for pid in incomingPids { unhideApp(pid, parkHidden: true) }

        for (wid, m) in windows where m.workspace != WindowManager.scratchpad {
            guard let was = before[wid] else { continue }
            let now = isShowing(m)
            guard was.display != m.display || was.workspace != m.workspace || was.showing != now else { continue }
            touched.formUnion([m.display, was.display])
            if !was.showing && now { spaceShownAt[wid] = shownNow }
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
                    if let carry, let b = BorderFollower.shared.cachedFloatingFrame(wid) ?? shown[wid]?.cg ?? SkyLight.bounds(wid) {
                        let r = carry(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height))
                        shown[wid] = r
                        BorderFollower.shared.seedFloatingFrame(wid, r.cg)
                        workers[m.pid]?.submit([(wid, r)], final: true)
                    }
                case (false, true):
                    if incomingPids.contains(m.pid), parkedFrames[wid] == nil {
                        stateChanged()
                    } else {
                        unpark(wid, m, carry: carry)
                    }
                default: outgoing.append((wid, carry))
                }
            } else if !now {
                outgoing.append((wid, nil))
            }
        }
        if usesAppHiding && !outgoing.isEmpty {
            let keepWin = focused.flatMap { w in windows[w].map(isShowing) == true ? w : nil }
                ?? windows.first { touched.contains($0.value.display) && isShowing($0.value) }?.key
                ?? windows.first { isShowing($0.value) }?.key
            if let nw = keepWin, let nm = windows[nw] {
                WindowManager.appSwitch.activate(pid: nm.pid, wid: CGWindowID(nw))
            } else {
                focusDesktop()
            }
        }
        for item in outgoing { hide(item.wid, carry: item.carry) }
        for d in touched {
            if let prev = wsTransitions.removeValue(forKey: d) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
            }
        }
        if hidesInSpace { flushSpaces() }
        layout(Set(touched.filter { id in displays.contains { $0.id == id } }), animated: false)
        updateCovers()
        stateChanged()
        let parkedOutgoing = outgoing.map(\.wid).filter { wid in
            windows[wid].map { !spaceHidden.contains(wid) && !appHidden.contains($0.pid) } == true
        }
        if !parkedOutgoing.isEmpty { checkParkedExposure(parkedOutgoing) }
    }

    /// `r` moved from area `a` to area `b`, at the same relative place, kept inside `b`.
    nonisolated static func carry(_ r: Rect, from a: Rect, to b: Rect) -> Rect {
        let w = min(r.width, b.width), h = min(r.height, b.height)
        let cx = b.x + (r.midX - a.x) / max(1, a.width) * b.width, cy = b.y + (r.midY - a.y) / max(1, a.height) * b.height
        return Rect(x: min(max(cx - w / 2, b.x), b.maxX - w), y: min(max(cy - h / 2, b.y), b.maxY - h), width: w, height: h).rounded
    }

    /// Workspace `i`, wherever it is: a hidden or free one shows on its display (a free one on
    /// the display in use, or the one it's pinned to), and focus goes there.
    func switchGlobal(to wanted: Int, focus target: WindowID? = nil) -> String {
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

    /// Next or previous workspace by number, restricted to the focused display.
    func stepOnDisplay(forward: Bool, skipEmpty: Bool) -> String {
        guard let d = commandDisplay(), let set = spaces[d] else { return "workspace: no display" }
        let map = workspaceMap()
        let current = set.active
        var i = current
        for _ in 0..<map.count {
            i += forward ? 1 : -1
            if i < 0 || i >= map.count {
                guard config.wrapWorkspaces else { break }
                i = (i + map.count) % map.count
            }
            if i == current { break }
            let home = map.home(i)
            if skipEmpty {
                if home == d && map.occupied[d]?.contains(i) == true { return switchGlobal(to: i) }
            } else {
                if home == d || (home == nil && map.target(i, from: d) == d) { return switchGlobal(to: i) }
            }
        }
        return "\(forward ? "next" : "previous") workspace on display: none"
    }

    /// Next or previous workspace by number, across displays.
    func stepGlobal(forward: Bool, skipEmpty: Bool) -> String {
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
    func moveFocusedGlobal(to j: Int, follow: Bool) -> String {
        guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad,
              (0..<(spaces[m.display]?.count ?? 0)).contains(j) else { return "move: nothing to move" }
        let to = workspaceMap().target(j, from: m.display)
        if to == m.display { return moveFocused(to: j, follow: follow) }
        return moveWindow(f, to: to, workspace: j, follow: follow)
    }

    /// Moves window `f` to workspace `j` of display `t` (showing it there if `follow`).
    func moveWindow(_ f: WindowID, to t: CGDirectDisplayID, workspace j: Int, follow: Bool) -> String {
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
            zoomed[t] = nil
            if let prev = wsTransitions.removeValue(forKey: t) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
            }
            dst.activate(j)
        }
        if follow, global, j != current { globalPrevious = current }
        settle(before, old: displays)
        if follow {
            focus(f, afterFrames: true)
        } else {
            suppressFollowUntil = nowNS() + 400_000_000
            focusDisplayContent(from)
        }
        return "moved \(f) \(name(f)) to workspace \(j + 1) on display \(t)\(follow ? " and followed" : "")"
    }

    /// The focused window goes to the workspace showing on the display in `dir`.
    func handleMoveToDisplay(_ dir: Direction) -> String {
        guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad,
              let t = display(dir, from: m.display, wrap: false), let set = spaces[t] else { return "move to display \(dir): none" }
        return moveWindow(f, to: t, workspace: set.active, follow: true)
    }

    /// Moves the focused workspace to the display in `dir` and shows it there.
    /// In global mode, the workspace number moves with its windows and the source display vacates
    /// to another workspace; in per-display mode, its windows move into an empty workspace on the
    /// target display (or swap active workspaces if none is empty).
    func handleMoveWorkspaceToDisplay(_ dir: Direction, wrap: Bool) -> String {
        guard let a = commandDisplay(), let sa = spaces[a], let b = display(dir, from: a, wrap: wrap), let sb = spaces[b] else {
            return "move workspace to display \(dir): none"
        }
        let i = sa.active
        let before = snapshot()
        if let f = focused, windows[f]?.display == a, windows[f]?.workspace == i { sa.lastFocused[i] = f }
        if !global {
            let bEmpty: (Int) -> Bool = { k in
                sb.isEmpty(k) && !self.windows.values.contains { $0.display == b && $0.workspace == k }
            }
            guard let dest = bEmpty(sb.active) ? sb.active : (0..<sb.count).first(where: bEmpty) else {
                return handleSwapWorkspacesWithDisplay(dir, forward: true, wrap: wrap)
            }
            sa.exchange(i, with: sb, dest)
            for (wid, m) in windows where m.display == a && m.workspace == i {
                windows[wid]?.display = b
                windows[wid]?.workspace = dest
                if zoomed[a] == wid { zoomed[a] = nil }
            }
            for (wid, h) in fullscreenHome where h.display == a && h.workspace == i {
                fullscreenHome[wid]?.display = b
                fullscreenHome[wid]?.workspace = dest
            }
            zoomed[a] = nil
            zoomed[b] = nil
            for d in [a, b] {
                if let prev = wsTransitions.removeValue(forKey: d) {
                    SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
                }
            }
            sb.activate(dest)
            settle(before, old: displays)
            return "workspace \(i + 1) moved to display \(b) (workspace \(dest + 1)) " + focusDisplayContent(b)
        }
        sa.exchange(i, with: sb, i)
        carryWorkspace(i, from: a, to: b)
        let leave = workspaceMap().vacate(a, previous: sa.previous)   // a still shows i: another of its own
        guard !leave.isEmpty else {
            sb.exchange(i, with: sa, i)
            carryWorkspace(i, from: b, to: a)
            return "move workspace to display: no other workspace for display \(a) to show"
        }
        zoomed[a] = nil
        zoomed[b] = nil
        for d in [a, b] {
            if let prev = wsTransitions.removeValue(forKey: d) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
            }
        }
        sb.activate(i)
        apply(leave)
        settle(before, old: displays)
        return "workspace \(i + 1) moved to display \(b) " + focusDisplayContent(b)
    }

    /// Swaps the active workspaces of the focused display and another display.
    func handleSwapWorkspacesWithDisplay(_ dir: Direction?, forward: Bool, wrap: Bool) -> String {
        guard let a = commandDisplay(), let sa = spaces[a] else { return "swap workspaces: no display" }
        let target: CGDirectDisplayID?
        if let dir {
            target = display(dir, from: a, wrap: wrap)
        } else {
            let order = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
            if order.count > 1, let idx = order.firstIndex(where: { $0.id == a }) {
                target = order[(idx + (forward ? 1 : order.count - 1)) % order.count].id
            } else {
                target = nil
            }
        }
        guard let b = target, b != a, let sb = spaces[b] else { return "swap workspaces: none" }
        let i = sa.active, j = sb.active
        let before = snapshot()
        if let f = focused, windows[f]?.display == a, windows[f]?.workspace == i { sa.lastFocused[i] = f }
        let aWids = windows.filter { $0.value.display == a && $0.value.workspace == i }.map(\.key)
        let bWids = windows.filter { $0.value.display == b && $0.value.workspace == j }.map(\.key)
        let aFS = fullscreenHome.filter { $0.value.display == a && $0.value.workspace == i }.map(\.key)
        let bFS = fullscreenHome.filter { $0.value.display == b && $0.value.workspace == j }.map(\.key)
        if global {
            // Exchange both workspace slots between `sa` and `sb` so `a` now shows `j` and `b` shows `i`.
            sa.exchange(i, with: sb, i)
            if j != i { sa.exchange(j, with: sb, j) }
            for wid in aWids { windows[wid]?.display = b }
            for wid in bWids { windows[wid]?.display = a }
            for wid in aFS { fullscreenHome[wid]?.display = b }
            for wid in bFS { fullscreenHome[wid]?.display = a }
            sa.activate(j)
            sb.activate(i)
        } else {
            // Per-display: swap the contents of `(a, i)` and `(b, j)` in place.
            sa.exchange(i, with: sb, j)
            for wid in aWids { windows[wid]?.display = b; windows[wid]?.workspace = j }
            for wid in bWids { windows[wid]?.display = a; windows[wid]?.workspace = i }
            for wid in aFS { fullscreenHome[wid]?.display = b; fullscreenHome[wid]?.workspace = j }
            for wid in bFS { fullscreenHome[wid]?.display = a; fullscreenHome[wid]?.workspace = i }
        }
        zoomed[a] = nil
        zoomed[b] = nil
        for d in [a, b] {
            if let prev = wsTransitions.removeValue(forKey: d) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
            }
        }
        settle(before, old: displays)
        return "swapped workspaces display \(a) ↔ \(b) " + focusDisplayContent(b)
    }


    // MARK: Workspaces

    /// Display commands act on: the focused window's, else the last focused one,
    /// else the pointer's.
    func commandDisplay() -> CGDirectDisplayID? {
        if let f = focused, let d = windows[f]?.display { return d }
        if let d = focusedDisplay, displays.contains(where: { $0.id == d }) { return d }
        let p = NSEvent.mouseLocation
        let primaryHeight = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : (NSScreen.screens.first?.frame.height ?? 0)
        let ax = CGPoint(x: p.x, y: primaryHeight - p.y)
        return displays.first { contains($0.frame, ax) }?.id ?? displays.first?.id
    }

    /// Shows workspace `i` on display `d`: incoming windows return first, then
    /// outgoing ones are parked. Moves only, no animation.
    @discardableResult
    func switchWorkspace(_ d: CGDirectDisplayID, to i: Int, focus target: WindowID? = nil, backAndForth: Bool? = nil) -> String {
        guard let set = spaces[d] else { return "workspace: no display" }
        focusedDisplay = d
        if let f = focused, windows[f]?.display == d, windows[f]?.workspace == set.active { set.lastFocused[set.active] = f }
        guard let old = set.activate(i, backAndForth: backAndForth ?? config.backAndForth) else { return "workspace \(i + 1): already showing" }
        let new = set.active
        suppressFollowUntil = nowNS() + 400_000_000
        cancelBorderGlide()
        if zoomed[d] != nil { zoomed[d] = nil }

        // Optional ScreenCaptureKit GPU curtain (strictly opt-in, off by default, macOS 27.3 fallback).
        if !usesWorkspaceSpaces && config.animate && config.screenCaptureTransitions && config.workspaceTransition != .none,
           let disp = displays.first(where: { $0.id == d }) {
            let dir: Double = new >= old ? 1.0 : -1.0
            let gen = (curtainGen[d] ?? 0) &+ 1
            curtainGen[d] = gen
            let hadOutgoing = windows.values.contains { $0.display == d && $0.workspace == old }
            if hadOutgoing {
                let clipRect = disp.visible.cg
                WorkspaceCurtain.shared.captureDisplay(d, visibleRect: clipRect, displayFrame: disp.frame.cg, timeoutMs: 25) { [weak self] surface in
                    DispatchQueue.main.async {
                        guard let self, let liveSet = self.spaces[d] else { surface?.close(); return }
                        if self.curtainGen[d] == gen, let surface {
                            self.beginCurtainOverlay(display: d, surface: surface, direction: dir,
                                                     style: self.config.workspaceTransition, clipRect: clipRect)
                        } else {
                            surface?.close()
                        }
                        self.performSwitchWorkspace(d, old: old, new: new, set: liveSet, focus: target)
                        if self.curtainGen[d] == gen, self.curtainAnims[d] != nil {
                            self.startCurtainPeel(display: d)
                        }
                    }
                }
                return "workspace \(old + 1) → \(new + 1) on \(d)"
            }
        }
        return performSwitchWorkspace(d, old: old, new: new, set: set, focus: target)
    }

    @discardableResult
    private func performSwitchWorkspace(_ d: CGDirectDisplayID, old: Int, new: Int, set: WorkspaceSet, focus target: WindowID?) -> String {
        WindowManager.appSwitch.beginBatch()
        defer { WindowManager.appSwitch.commitBatch() }

        var unhidIncoming = Set<pid_t>()
        if usesWorkspaceSpaces {
            var outgoing: [WindowID] = []
            for (wid, m) in windows where m.display == d && m.workspace == old {
                let wasComp = anims[wid]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(wid))
                anims[wid] = nil
                if wasComp { finishCompositorTransform(wid) }
                lastFrames[wid] = nil
                actualFrames[wid] = nil
                outgoing.append(wid)
            }
            let now = nowNS()
            for (wid, m) in windows where m.display == d && m.workspace == new {
                spaceShownAt[wid] = now
            }
            overlapCache[d] = nil
            // Always cancel any prior transition on `d`, even when switching with `style == .none`.
            var carryVel = 0.0
            if let prev = wsTransitions.removeValue(forKey: d) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
                carryVel = prev.progress.velocity * 0.35
            }
            let style = (config.animate && workspaceTransition != .none) ? workspaceTransition : .none
            if style != .none, let disp = displays.first(where: { $0.id == d }) {
                // Interruptible 120 Hz GPU workspace slide/fade (~45 µs/frame, display-clipped).
                let (outSid, inSid) = SpaceHider.shared.beginWorkspaceTransition(display: d, from: old, to: new)
                let dir: Double = new >= old ? 1.0 : -1.0
                if outSid != 0 || inSid != 0, outSid != inSid {
                    let clip = disp.visible.cg
                    let initOutAlpha: Float = 1.0
                    let initInAlpha: Float = (style == .slide) ? 1.0 : 0.0
                    let initInDx: CGFloat = (style == .fade) ? 0 : CGFloat(dir) * (style == .slide ? clip.width : clip.width * 0.15)
                    SpaceHider.shared.stepWorkspaceTransition(outSid: outSid, inSid: inSid,
                                                              outDx: 0, outAlpha: initOutAlpha,
                                                              inDx: initInDx, inAlpha: initInAlpha,
                                                              clipRect: clip)
                    wsTransitions[d] = WorkspaceTransitionAnim(
                        display: d, outSid: outSid, inSid: inSid, direction: dir,
                        style: style, clipRect: clip,
                        progress: SpringValue(value: 0.0, target: 1.0, velocity: carryVel))
                    ensureTickerRunning()
                }
            } else {
                // 0.33 ms atomic SLSTransactionHideSpace + ShowSpace switch!
                SpaceHider.shared.switchWorkspace(display: d, from: old, to: new)
            }
            // Hide outgoing floating-on-top & clipped tiles and reveal incoming floating windows
            // BEFORE `layout([d])` / `syncCompositorSpaces()` so neither flashes onto Desktop Space 1.
            for (wid, m) in windows where m.display == d && m.workspace == old
                && ((m.floating && floatingOnTop) || (!m.floating && clippedTiles.contains(wid))) {
                hide(wid)
            }
            for (wid, m) in windows where m.display == d && m.workspace == new && m.floating {
                unpark(wid, m)
            }
            if hidesInSpace { flushSpaces() }
            layout([d], animated: false)
            if hidesInSpace { flushSpaces() }
            syncCompositorSpaces()
            if style == .none { verifyHidden(outgoing) }
        } else {
            let incomingPids = Set(windows.values.filter { $0.display == d && $0.workspace == new }.map(\.pid))
            for pid in incomingPids where appHidden.contains(pid) || appHideLate.contains(pid) {
                let wasHidden = appHidden.contains(pid)
                unhideApp(pid, parkHidden: true)
                if wasHidden { unhidIncoming.insert(pid) }
            }
            layout([d], animated: false)                                    // incoming tiled windows
            for (wid, m) in windows where m.display == d && m.workspace == new && m.floating {
                if unhidIncoming.contains(m.pid), parkedFrames[wid] == nil {
                    stateChanged()
                } else {
                    unpark(wid, m)                                          // incoming floating windows
                }
            }
            let outgoing = windows.filter { $0.value.display == d && $0.value.workspace == old }.map(\.key)
            // Activate incoming app (or Finder on an empty workspace) BEFORE hiding outgoing apps
            // on the same serial `appSwitchQueue` so macOS never bounces focus when outgoing apps hide.
            if usesAppHiding {
                let rem = set.lastFocused[new].flatMap { windows[$0].map { $0.display == d && $0.workspace == new } == true ? $0 : nil }
                let flt = windows.first { $0.value.display == d && $0.value.workspace == new && $0.value.floating }?.key
                if let next = target ?? rem ?? set.activeTree.windowIDs.first ?? flt, let nm = windows[next] {
                    WindowManager.appSwitch.activate(pid: nm.pid, wid: CGWindowID(next))
                } else {
                    focusDesktop()
                }
            }
            for wid in outgoing { hide(wid) }
            if hidesInSpace { flushSpaces() }          // hide and show now, not after what main has queued
            syncCompositorSpaces()
            let parkedOutgoing = outgoing.filter { wid in
                windows[wid].map { !spaceHidden.contains(wid) && !appHidden.contains($0.pid) } == true
            }
            if !parkedOutgoing.isEmpty { checkParkedExposure(parkedOutgoing) }
            updateCovers()
        }
        stateChanged()

        let remembered = set.lastFocused[new].flatMap { windows[$0].map { $0.display == d && $0.workspace == new } == true ? $0 : nil }
        let floatingHere = windows.first { $0.value.display == d && $0.value.workspace == new && $0.value.floating }?.key
        if let next = target ?? remembered ?? set.activeTree.windowIDs.first ?? floatingHere {
            // When hiding in a private Space or unhiding an app-hidden app, incoming windows already
            // kept their exact tiles: focus immediately without waiting behind slow AX queues.
            let wasUnhid = unhidIncoming.contains(windows[next]?.pid ?? 0)
            let keptFrames = hidesInSpace || wasUnhid
            if wasUnhid {
                // Defer bright border reveal until `appSwitch` orders the unhidden window in
                // (<= 25 ms failsafe) so the border never flashes on empty wallpaper first.
                borderPendingUnhide = next
                let targetWid = next
                WindowManager.appSwitch.afterSwitch { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.borderPendingUnhide == targetWid else { return }
                        self.borderPendingUnhide = nil
                        if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    guard let self, self.borderPendingUnhide == targetWid else { return }
                    self.borderPendingUnhide = nil
                    if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                }
            } else {
                borderPendingUnhide = nil
            }
            focus(next, afterFrames: !keptFrames, afterSwitch: wasUnhid, glideBorder: false)
        } else {
            borderPendingUnhide = nil
            focused = nil
            if !usesAppHiding { focusDesktop() }
        }
        return "workspace \(old + 1) → \(new + 1) on \(d)"
    }

    /// Move the focused window to workspace `j` of its display.
    func moveFocused(to j: Int, follow: Bool) -> String {
        guard let f = focused, let m = windows[f], m.workspace != WindowManager.scratchpad,
              let set = spaces[m.display],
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
            if global, j != set.active { globalPrevious = set.active }
            switchWorkspace(m.display, to: j, focus: f, backAndForth: false)
        } else {
            // Suppress focus-driven workspace switches while `f` parks and `next` takes `AXMain`.
            suppressFollowUntil = nowNS() + 400_000_000
            set.lastFocused[j] = f
            let active = set.active
            let floatingHere = windows.first { $0.value.display == m.display && $0.value.workspace == active && $0.value.floating }?.key
            let next = set.lastFocused[active].flatMap { windows[$0].map { $0.display == m.display && $0.workspace == active } == true ? $0 : nil }
                ?? set.activeTree.windowIDs.first ?? floatingHere
            if usesAppHiding {
                if let next, let nm = windows[next] {
                    WindowManager.appSwitch.activate(pid: nm.pid, wid: CGWindowID(next))
                } else {
                    focusDesktop()
                }
            }
            hide(f)
            updateCovers()
            stateChanged()
            checkParkedExposure([f])
            layout([m.display])
            if let next { focus(next) } else { focused = nil; if !usesAppHiding { focusDesktop() } }
        }
        return "moved \(f) \(name(f)) to workspace \(j + 1)\(follow ? " and followed" : "")"
    }

    /// Hides a window via SpaceHider (macOS 26–27.2), `NSRunningApplication.hide()` when all of
    /// its app's windows are off-workspace (`hide_apps`), or corner parking (`park`).
    func hide(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil) {
        guard let m = windows[wid] else { return }
        guard hidesInSpace else {
            if carry == nil, hideAppIfEligible(m.pid) { return }
            park(wid, carry: carry)
            return
        }
        let wasComp = anims[wid]?.isCompositor == true || SpaceHider.shared.isTransforming(CGWindowID(wid))
        anims[wid] = nil
        if wasComp { finishCompositorTransform(wid) }
        lastFrames[wid] = nil
        actualFrames[wid] = nil
        overlapCache[m.display] = nil
        // Moved to another display while hidden: its frame follows (a write lands while hidden).
        if let carry, m.floating, let b = SkyLight.bounds(wid) {
            let r = carry(Rect(x: b.minX, y: b.minY, width: b.width, height: b.height))
            shown[wid] = r
            workers[m.pid]?.submit([(wid, r)], final: true)
        }
        // In workspace_spaces mode, non-scratchpad, non-pinned, non-clipped windows are hidden by
        // their target workspace's private Space (`syncCompositorSpaces`), not the general hidden Space.
        if usesWorkspaceSpaces, m.workspace != WindowManager.scratchpad,
           !(floatingOnTop && m.floating), !clippedTiles.contains(wid) {
            syncCompositorSpaces()
            return
        }
        hideInSpace(wid)
    }

    /// Parks a window off the display's bottom corner (a sliver stays; see ParkingCovers).
    func park(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil, done: (@Sendable () -> Void)? = nil) {
        guard let m = windows[wid], let d = displays.first(where: { $0.id == m.display }) else { done?(); return }
        anims[wid] = nil
        lastFrames[wid] = nil
        actualFrames[wid] = nil
        overlapCache[m.display] = nil
        if m.floating {
            let pid = m.pid
            workers[m.pid]?.park(wid, display: d.frame, others: displays.filter { $0.id != d.id }.map(\.frame), carry: carry, remembered: { [weak self] r in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.parkedFrames[wid] = .init(x: r.x, y: r.y, width: r.width, height: r.height, pid: pid)
                    self.save()                                      // now, not 0.5 s later
                }
            }, done: done)
            return
        }
        let size = shown[wid] ?? openedAt[wid] ?? Rect(x: 0, y: 0, width: 800, height: 600)
        let rect = WindowManager.parkRect(display: d.frame, width: size.width, height: size.height,
                                          others: displays.filter { $0.id != d.id }.map(\.frame))
        shown[wid] = rect
        // Move-only AX write (~0.36 ms) tagged `isPark: true` so `applyFrames` ALWAYS executes
        // incoming unparks before outgoing parks (eliminating split-app wallpaper flashes).
        if let done {
            workers[m.pid]?.submit([(wid, rect)], final: false, moveOnly: true, isPark: true) { _, _ in done() }
        } else {
            workers[m.pid]?.submit([(wid, rect)], final: false, moveOnly: true, isPark: true)
        }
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

    func leftCorner(_ d: Display) -> Bool {
        let others = displays.filter { $0.id != d.id }.map(\.frame)
        return WindowManager.parkRect(display: d.frame, width: 800, height: 600, others: others).x < d.frame.x
    }

    /// Shows the sliver covers where windows are parked, after the command.
    func updateCovers() {
        DispatchQueue.main.async { [weak self] in self?.applyCovers() }
    }

    func applyCovers() {
        var parked = Set<CGDirectDisplayID>()
        for (wid, m) in windows where !spaceHidden.contains(wid) && !appHidden.contains(m.pid) && !isShowing(m) {
            if usesScratchpadAnimation && m.workspace == WindowManager.scratchpad { continue }
            if usesWorkspaceSpaces, m.workspace != WindowManager.scratchpad,
               !(floatingOnTop && m.floating), !clippedTiles.contains(wid) { continue }
            parked.insert(m.display)
        }
        covers.update(displays: displays, parked: parked) { [unowned self] d in self.leftCorner(d) }
    }

    /// Logs parked windows that show more than the cover hides (bounds read off-main on `listQueue`).
    func checkParkedExposure(_ wids: [WindowID]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            let checks: [(WindowID, String, Rect)] = wids.compactMap { wid in
                guard let m = self.windows[wid], !self.spaceHidden.contains(wid), !self.appHidden.contains(m.pid),
                      let set = self.spaces[m.display], m.workspace != set.active,
                      let d = self.displays.first(where: { $0.id == m.display }) else { return nil }
                return (wid, self.name(wid), d.frame)
            }
            guard !checks.isEmpty else { return }
            WindowManager.listQueue.async { [weak self] in
                var msgs: [String] = []
                for (wid, appName, frame) in checks {
                    guard let b = SkyLight.bounds(wid) else { continue }
                    let w = max(0, min(b.maxX, frame.maxX) - max(b.minX, frame.x))
                    if w > ParkingCovers.stripWidth {
                        msgs.append("  parked window \(wid) \(appName) still shows \(Int(w)) px — more than the cover hides")
                    }
                }
                guard !msgs.isEmpty else { return }
                DispatchQueue.main.async {
                    for msg in msgs { self?.log(msg) }
                }
            }
        }
    }

    /// Refresh the menu bar now and save state shortly, both off the hot path.
    static let saveQueue = DispatchQueue(label: "miter.state", qos: .utility)
    /// Snapshot now, write in order off main.
    func save() {
        guard trustedAt != nil else { return }      // nothing seen yet that the file doesn't know better
        let s = currentState(); WindowManager.saveQueue.async { s.save() }
    }

    func stateChanged() {
        refreshBar(fixProblems: true)
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.savePending = false
            self.save()
        }
    }

    func refreshBar(fixProblems: Bool = false) {
        if fixProblems { barFixPending = true }
        guard !barPending else { return }
        barPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.barPending = false
            let shouldFix = self.barFixPending
            self.barFixPending = false
            if shouldFix, self.global, !self.workspaceMap().problems.isEmpty { self.fixWorkspaces() }
            self.onBarChanged?(self.barState())
        }
    }

    /// What the menu bar shows: each display's workspaces, left to right (shared workspaces and
    /// several displays), per-display overlays (independent workspaces per display, or explicit
    /// `multi_display = "per_display"`), else the display in use's.
    func barState() -> StatusBar.State {
        let map = workspaceMap()
        let focusedD = commandDisplay()
        let persistent = min(config.menuBarPersistent, map.count)
        let away = Set(displays.map(\.id).filter { awayOn($0) })
        func group(_ d: CGDirectDisplayID, free: [Int]) -> StatusBar.Group {
            let occupied = map.occupied[d] ?? []
            let active = spaces[d]?.active ?? 0
            return .init(display: d, name: WindowManager.displayName(d) ?? "display \(d)",
                         workspaces: occupied.union(free).union([active]).sorted(), occupied: occupied,
                         active: active, focused: d == focusedD)
        }
        let byPlace = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }.map(\.id)
        if byPlace.count > 1, (!global && config.menuBarDisplays != .focused) || config.menuBarDisplays == .perDisplay {
            let groups: [StatusBar.Group]
            if global {
                let free = (0..<persistent).filter { map.home($0) == nil }
                groups = byPlace.map { d in group(d, free: free.filter { map.target($0, from: focusedD ?? d) == d }) }
            } else {
                groups = byPlace.map { d in group(d, free: Array(0..<persistent)) }
            }
            return .init(groups: groups, style: .perDisplay, main: displays.first?.id ?? 0, perDisplay: true, away: away)
        }
        if global, byPlace.count > 1, config.menuBarDisplays != .focused {
            let free = (0..<persistent).filter { map.home($0) == nil }
            return .init(groups: byPlace.map { d in group(d, free: free.filter { map.target($0, from: focusedD ?? d) == d }) },
                         style: config.menuBarDisplays, main: displays.first?.id ?? 0, perDisplay: false, away: away)
        }
        guard let d = focusedD else { return .init(groups: [], style: .focused, main: 0, perDisplay: false, away: away) }
        let free = global ? (0..<persistent).filter { map.home($0) == nil || map.home($0) == d } : Array(0..<persistent)
        return .init(groups: [group(d, free: free)], style: .focused, main: displays.first?.id ?? 0, perDisplay: false, away: away)
    }

    /// Restores the previous run's layouts before apps report their windows;
    /// windows that don't come back are pruned later.
    func restoreLayouts() {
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
                let keep = Set(set.trees[i].windowIDs.filter { alive($0) && !expected.contains($0) })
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
    func pruneRestored(_ expected: Set<WindowID>, tries: Int) {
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
    func placeInTrees(_ wid: WindowID) -> (display: Display, workspace: Int)? {
        for d in displays {
            if let set = spaces[d.id], let i = set.workspace(of: wid) { return (d, i) }
        }
        return nil
    }

    func currentState() -> SavedState {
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
        s.parked = parked.isEmpty ? nil : parked
        s.hiddenApps = appHidden.isEmpty ? nil : Array(appHidden).sorted()
        return s
    }

    func focusDesktop() {
        // Nothing to focus: activate Finder off-main so typing can't reach a parked/hidden window.
        var finderPid = cachedFinderPID
        if finderPid == 0 || NSRunningApplication(processIdentifier: finderPid)?.isTerminated != false {
            finderPid = workers.values.first { $0.bundleID == "com.apple.finder" }?.pid
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
                ?? 0
            cachedFinderPID = finderPid
        }
        if finderPid != 0 {
            if activeAppPID != finderPid {
                WindowManager.appSwitch.activate(pid: finderPid, wid: 0)
            }
        } else {
            DispatchQueue.main.async {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
            }
        }
    }

    func isOffscreen(_ r: Rect) -> Bool {
        !displays.contains { d in
            let w = min(r.maxX, d.frame.maxX) - max(r.x, d.frame.x)
            let h = min(r.maxY, d.frame.maxY) - max(r.y, d.frame.y)
            return w > 60 && h > 60
        }
    }

    /// Back from parking; centred if where it was isn't known (and it's off screen).
    func unpark(_ wid: WindowID, _ m: Managed, carry: (@Sendable (Rect) -> Rect)? = nil) {
        if revealFromSpace(wid) { stateChanged(); return }      // its frame is where it was (carried while hidden)
        workers[m.pid]?.unpark(wid, carry: carry) { [weak self] restored in
            DispatchQueue.main.async {
                guard let self else { return }
                self.parkedFrames[wid] = nil
                if let restored {
                    self.shown[wid] = restored
                    BorderFollower.shared.seedFloatingFrame(wid, restored.cg)
                    self.stateChanged()
                    return
                }
                WindowManager.listQueue.async { [weak self] in
                    guard let b = SkyLight.bounds(wid) else { return }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        let r = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                        self.shown[wid] = r
                        BorderFollower.shared.seedFloatingFrame(wid, b)
                        if !self.displays.contains(where: { $0.visible.cg.intersection(b).width > b.width / 2 }) {
                            self.recenter(wid, pid: m.pid, frame: r)
                        }
                        self.stateChanged()
                    }
                }
            }
        }
    }

    func recenter(_ wid: WindowID, pid: pid_t, frame: Rect) {
        guard let d = displays.first else { return }
        let r = Rect(x: d.visible.midX - frame.width / 2, y: d.visible.midY - frame.height / 2,
                     width: min(frame.width, d.visible.width), height: min(frame.height, d.visible.height)).rounded
        shown[wid] = r
        workers[pid]?.submit([(wid, r)], final: true)
        log("  window \(wid) was off-screen; brought it back")
    }

    /// Brings every parked window back on screen, then exits.
    func restoreAndExit() -> Never {
        displayLink.stop()
        wsTransitions.removeAll()
        borderGlide = nil
        dimFades.removeAll()
        cancelAllCurtains()
        scratchAnim = nil
        closePopouts.removeAll()
        // Synchronously release any active `AXEnhancedUserInterface = false` lease before exiting.
        for worker in workers.values { worker.releaseQuietLeaseSync(timeout: 0.04) }
        if trustedAt != nil {
            let state = currentState()
            WindowManager.saveQueue.sync { state.save() }
        }
        BorderFollower.shared.follow(0, surface: nil, size: .zero)
        border?.show(around: nil)
        for b in inactiveBorders.values { b.close() }
        inactiveBorders = [:]
        let dimsToClose = Array(dimOverlays.values)
        dimOverlays = [:]
        if !dimsToClose.isEmpty {
            WindowManager.dimQueue.sync { for d in dimsToClose { d.close() } }
        }
        covers.hideAll()
        WindowManager.appSwitch.flushSync()
        if !appHidden.isEmpty || !appHideLate.isEmpty {
            let pids = Array(appHidden.union(appHideLate))
            appHidden.removeAll()
            appHideLate.removeAll()
            hiddenAppPIDs.set(appHidden)
            for pid in pids { _ = NSRunningApplication(processIdentifier: pid)?.unhide() }
        }
        if hidesInSpace || SpaceHider.shared.activeSpaceCount.load() > 0 {
            // Everything hidden, pinned, clipped, scratchpad, or in workspace Spaces back on its own display's desktop.
            let hidden = spaceHidden
            let allPrivate = hidden.union(SpaceHider.shared.privateWindowIDs.map { WindowID($0) }.filter { windows[$0] != nil })
            for wid in hidden { revealFromSpace(wid) }
            flushSpaces()
            let fallbackHome = displays.first.map { homeSpace($0.id) } ?? 1
            SpaceHider.shared.tearDown(returningTo: { w in
                self.windows[WindowID(w)].map { self.homeSpace($0.display) } ?? fallbackHome
            }, destroySpaces: false)
            let end = Date().addingTimeInterval(0.6)
            while Date() < end, !Set(WindowManager.onScreenWindows().keys).isSuperset(of: allPrivate) { usleep(10_000) }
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
}

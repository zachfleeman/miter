import AppKit
import ApplicationServices
import LayoutCore
import ConfigText

extension WindowManager {
    func borderShows(_ f: WindowID) -> Bool {
        guard let m = windows[f], !isClosing(f) else { return false }
        return m.workspace == spaces[m.display]?.active || (m.workspace == WindowManager.scratchpad && scratchVisible)
    }

    /// Asks for the border to move to the focused window's frame: once per run-loop turn,
    /// or sooner when a command ends (`applyBorder`).
    func updateBorder() {
        guard (border != nil || effectiveDimInactive > 0.005 || !dimOverlays.isEmpty), !borderPending else { return }
        borderPending = true
        DispatchQueue.main.async { [weak self] in self?.applyBorder() }
    }

    /// Clears stale drag state if the left mouse button is no longer down (e.g. missed mouse-up).
    func recoverStuckDrag() {
        guard (borderDragHold != nil || !dragging.isEmpty), NSEvent.pressedMouseButtons & 1 == 0 else { return }
        let held = dragging
        borderDragHold = nil
        dragFollowed = false
        dragging.removeAll()
        for wid in held {
            if let pid = windows[wid]?.pid { workers[pid]?.invalidate(wid) }
        }
    }

    /// Does a requested border update now. Commands call it before they return: left to the
    /// main queue, it waits behind the events the command causes (see CLAUDE.md).
    func applyBorder() {
        guard borderPending else { return }
        borderPending = false
        recoverStuckDrag()
        guard let border else {
            borderDrawnAt = nil
            followBorder(nil, around: nil)
            updateInactiveBorders()
            return
        }
        guard let f = focused, borderShows(f), !NSApp.isActive else {
            borderDrawnAt = nil
            border.show(around: nil); followBorder(nil, around: nil); updateInactiveBorders(); return
        }
        if borderDragHold == f, dragFollowed { updateInactiveBorders(); return }     // the follower has it
        if spaceHidden.contains(f) { return }
        if anims[f] != nil {
            let sp = borderSpace(for: f)
            if !BorderFollower.shared.isFollowing(f), let cur = SkyLight.bounds(f) {
                borderDrawnAt = cur
                followBorder(f, around: cur)
                border.show(around: cur, corner: corner(of: f), space: sp)
            } else if anims[f]?.isCompositor == false {
                BorderFollower.shared.updateSpace(sp)
            }
            updateInactiveBorders()
            return     // live single-window GPU follower keeps the border locked onto the animating window
        }
        if borderDragHold == f {
            borderDragStarts(f, now: SkyLight.bounds(f))
            if dragFollowed { updateInactiveBorders(); return }
            borderDrawnAt = nil
            border.show(around: nil)
            followBorder(nil, around: nil)
            updateInactiveBorders()
            return
        }
        // When `animate = false` (or an instant layout), the focused window's AX resize/move is
        // still in flight: jumping the border ahead here causes a ping-pong when BorderFollower
        // receives the intermediate 806/807 frames a few ms later. Let BorderFollower track the
        // live WindowServer frames, then `settled(f)` reconciles once landing finishes.
        if isLanding(f), borderDrawnAt != nil, BorderFollower.shared.isFollowing(f) {
            BorderFollower.shared.updateSpace(borderSpace(for: f))
            updateInactiveBorders()
            return
        }
        let frame = restingFrame(f)?.cg
            ?? shown[f]?.cg
            ?? SkyLight.bounds(f)
        if !clippedTiles.isEmpty { syncCompositorSpaces() }
        borderDrawnAt = frame
        followBorder(f, around: frame)
        border.show(around: frame, corner: corner(of: f), space: borderSpace(for: f))
        refreshBorderOrder()          // follow the order as the focus change lands
        updateInactiveBorders()
    }

    func focus(_ target: WindowID, afterFrames: Bool = false, afterSwitch: Bool = false) {
        focused = target
        updateBorder()
        if let m = windows[target] {
            // Tiles rarely overlap: no raise unless zoomed, stacked (in dwindle mode) or overlapping.
            let isDwindle = !m.floating && (spaces[m.display].map {
                $0.modes.indices.contains(m.workspace) && $0.modes[m.workspace] == .dwindle
            } ?? true)
            let stacked = isDwindle && (trees[m.display]?.stack(of: target) != nil)
            if stacked { trees[m.display]?.activate(target) }
            let raise = m.floating || stacked || zoomed[m.display] != nil || tilesOverlap(m.display)
            if let worker = workers[m.pid] {
                if afterSwitch {
                    let expected = target
                    WindowManager.appSwitch.afterSwitch { [weak self] in
                        DispatchQueue.main.async {
                            guard let self, self.focused == expected else { return }
                            worker.focus(expected, raise: raise, afterFrames: afterFrames)
                        }
                    }
                } else {
                    worker.focus(target, raise: raise, afterFrames: afterFrames)
                }
            }
        }
    }

    /// From a tile: raise this display's floating windows and focus the last used.
    /// From a floating window: back to the last tile.
    func focusFloating() -> String {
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


    /// Is a floating window showing on `f`'s display?
    func floatingShowing(with f: WindowID) -> Bool {
        guard let d = windows[f]?.display else { return false }
        return windows.contains { $0.key != f && $0.value.floating && $0.value.display == d && isShowing($0.value) }
    }

    /// Front-to-back order as last read. Window lists are read on `listQueue`, never on the
    /// main thread in a hot path: the WindowServer answers after the frame it's drawing (see CLAUDE.md).
    static let listQueue = DispatchQueue(label: "miter.windowlist", qos: .userInteractive)

    /// A showing window's frame: its tile, or where the WindowServer shows it (floating).
    func shownFrame(_ wid: WindowID, _ m: Managed) -> CGRect? {
        m.floating ? SkyLight.bounds(wid) : restingFrame(wid)?.cg
    }

    /// Rechecks border z-ordering now and after focus/window-order events settle.
    func refreshBorderOrder() {
        borderOrderRun = 0
        recheckBorderOrder()
        for w in orderSettle { w.cancel() }
        let needsExtra = focused.map { f in
            floatingShowing(with: f) || (config.border && config.inactiveBorder)
                || (windows[f].map { tilesCanCover($0.display) } ?? false)
        } ?? false
        let delays: [Double] = needsExtra ? [0.025, 0.06, 0.2] : [0.04]
        orderSettle = delays.map { delay in
            let work = DispatchWorkItem { [weak self] in self?.recheckBorderOrder() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    func recheckBorderOrder() {
        guard border != nil, focused != nil, borderDrawnAt != nil else { return }
        // One read at a time; a request during it reads again after.
        if orderReading { orderStale = true; return }
        orderReading = true
        WindowManager.listQueue.async { [weak self] in
            let (order, owners) = WindowManager.onScreenOrder()
            DispatchQueue.main.async {
                guard let self else { return }
                self.orderReading = false
                self.lastOrder = order
                if self.orderStale { self.orderStale = false; self.recheckBorderOrder(); return }
                guard self.focused != nil, self.borderDrawnAt != nil else { return }
                self.updateInactiveBorders()
                self.checkBorderOrder(order, owners: owners)
                self.watchBorderOrder()
            }
        }
    }

    /// Borders not directly above their windows in `order` (as just read) are put there. That
    /// is how they get there at all: a window that's focused or raised jumps over its border,
    /// so the border follows once the order shows it (ordering it before would be undone).
    func checkBorderOrder(_ order: [WindowID], owners: [WindowID: pid_t]) {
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
            b.order(above: wid, level: level(of: wid), space: borderSpace(for: wid))
            moved = true
        }
        orderedOver = orderedOver.filter { all[$0.key] != nil }
        guard moved else { borderOrderRun = 0; return }
        borderOrderRun += 1
        if borderOrderRun > 1 { borderReorders += 1 }      // the last one didn't take, or was undone
        if borderOrderRun <= 4 {       // see that it took
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.recheckBorderOrder() }
        }
    }

    /// The follower takes the focused window's moves and resizes while its border shows; nothing otherwise.
    func followBorder(_ f: WindowID?, around frame: CGRect?) {
        if let border, let f, let frame, let surf = border.surface {
            BorderFollower.shared.follow(f, surface: surf, size: frame.size, level: level(of: f), space: borderSpace(for: f))
        } else {
            BorderFollower.shared.follow(0, surface: nil, size: .zero)
        }
    }

    /// A tile moved or resized with no drag and no write of ours (Zoom widens its window as its
    /// chat opens, and narrows it as it closes), as the WindowServer tells (`BorderFollower`, every
    /// tiled window showing): once it has been still for 40 ms, its frame is read from the
    /// WindowServer, off main, and the tile put back (`putBackIfLeft`). Before, nothing happened
    /// until the app's next rescan (18 s later, once), the border left around the old place.
    func isLanding(_ wid: WindowID) -> Bool { landingSince[wid].map { nowNS() &- $0 < 1_000_000_000 } ?? false }
    func settled(_ wid: WindowID) {
        landingSince[wid] = nil
        if wid == focused { updateBorder() }
        if pendingSelfCheck.remove(wid) != nil { noteSelfChange(wid) }
    }

    func noteSelfChange(_ wid: WindowID) {
        guard let m = windows[wid], !m.floating, isShowing(m), anims[wid] == nil, !dragging.contains(wid) else { return }
        if NSEvent.pressedMouseButtons != 0 {
            // App resized while the user's mouse button was still down (e.g. clicking a Zoom chat):
            // defer until `mouseUp` instead of dropping the event.
            pendingSelfCheck.insert(wid)
            return
        }
        if isLanding(wid) {
            // Ours landing (an app can take its time: the last read-back is at 450 ms).
            if pendingSelfCheck.insert(wid).inserted {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    if self?.pendingSelfCheck.remove(wid) != nil { self?.noteSelfChange(wid) }
                }
            }
            return
        }
        let g = (selfChangeGen[wid] ?? 0) + 1
        selfChangeGen[wid] = g
        // 40 ms after the last event: apps resize in one step (Zoom), and every frame the wrong
        // size is a visible jump. (250 ms showed the wide window a third of a second each time.)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self, self.selfChangeGen[wid] == g, self.windows[wid] != nil else { return }
            self.selfChangeGen[wid] = nil
            if self.isLanding(wid) || NSEvent.pressedMouseButtons != 0 { self.noteSelfChange(wid); return }
            WindowManager.listQueue.async { [weak self] in
                let b = SkyLight.bounds(CGWindowID(wid))
                DispatchQueue.main.async { [weak self] in
                    guard let self, let b, let m = self.windows[wid] else { return }
                    if self.isLanding(wid) || NSEvent.pressedMouseButtons != 0 { self.noteSelfChange(wid); return }
                    let f = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                    if self.putBackIfLeft(wid, frame: f, name: self.workers[m.pid]?.name ?? "?", now: nowNS(), after: 0) {
                        self.layout([m.display])
                    }
                    if wid == self.focused { self.updateBorder() }   // the follower lets go at a resize: taken up again
                }
            }
        }
    }

    /// Tiled windows showing: the WindowServer tells the follower's connection when they move or resize.
    func updateWatched() {
        BorderFollower.shared.watch(Set(windows.compactMap { (wid, m) in !m.floating && isShowing(m) ? CGWindowID(wid) : nil }))
    }

    /// A tile that left its place with no write of ours (not animating, not dragged, our last write
    /// over a second ago): true if it's to be written back (the caller lays out). An app that keeps
    /// fighting our put-back unprompted (same off-tile size, 3 times within 1.2 s with no user
    /// click/key in between) is left there for 30 s, the border around where it is.
    /// `after`: how long since our last write before a different frame is the app's (a rescan can run
    /// ahead of a write: a second; the WindowServer's frame, read once our write's landing is over: 0).
    func putBackIfLeft(_ wid: WindowID, frame: Rect, name: String, now: UInt64, after: UInt64 = 1_000_000_000) -> Bool {
        guard let m = windows[wid], !m.floating, isShowing(m), let rest = restingFrame(wid),
              abs(frame.x - rest.x) > 4 || abs(frame.y - rest.y) > 4
                || abs(frame.width - rest.width) > 4 || abs(frame.height - rest.height) > 4 else { return false }
        // Not where we last put it: the next write isn't skipped as done, whatever happens here.
        // (Zoom narrowed itself, was let be, and moved to another workspace at the same tile size
        // it got no write at all: 1669 px wide, the border around 2040, 2026-12-19.)
        workers[m.pid]?.invalidate(wid)
        guard anims[wid] == nil, !dragging.contains(wid), let since = framedAt[wid], now &- since > after else { return false }
        if let until = putBackPaused[wid] {
            if now < until { actualFrames[wid] = frame; updateBorder(); return false }
            putBackPaused[wid] = nil
            actualFrames[wid] = nil
        }
        // A fight is an unprompted revert loop: the app snaps back to the same off-tile size
        // within 1.2 s of each put-back, 3 times running, with no user click/key in between.
        // User-triggered switches (e.g. clicking between Zoom chats every 0.7–1.0 s) reset the counter.
        let lastInput = max(lastUserInputAt, Hotkeys.lastUnboundKeyAt)
        let unprompted = lastPutBack[wid].map { prev in
            now &- prev < 1_200_000_000 && lastInput <= prev
        } ?? false
        let sameSize = lastSelfSize[wid].map { prev in
            abs(frame.width - prev.width) <= 4 && abs(frame.height - prev.height) <= 4
        } ?? false
        quickReturns[wid] = (unprompted && sameSize) ? (quickReturns[wid] ?? 0) + 1 : 0
        if (quickReturns[wid] ?? 0) >= 3 {
            putBackPaused[wid] = now + 30_000_000_000
            quickReturns[wid] = 0; lastPutBack[wid] = nil; lastSelfSize[wid] = nil
            clippedTiles.remove(wid)
            SpaceHider.shared.unclip(CGWindowID(wid), to: homeSpace(m.display))
            syncCompositorSpaces()
            log("  \(wid) \(name) keeps taking its window back from its tile (3 times within 1.2 s): left where it is for 30 s")
            actualFrames[wid] = frame; updateBorder()
            return false
        }
        lastPutBack[wid] = now
        lastSelfSize[wid] = (frame.width, frame.height)
        framedAt[wid] = now
        actualFrames[wid] = nil
        if clipsSelfResizing {
            clippedTiles.insert(wid)
            let pad: CGFloat = (config.border && (wid == focused || config.inactiveBorder)) ? CGFloat(config.borderWidth) : 0
            SpaceHider.shared.clip(CGWindowID(wid), to: rest.cg.insetBy(dx: -pad, dy: -pad), borderSurface: border?.surface)
        }
        log("  \(wid) \(name) left its tile by itself (\(Int(frame.x)),\(Int(frame.y)) \(Int(frame.width))x\(Int(frame.height))); putting it back")
        workers[m.pid]?.invalidate(wid)
        return true
    }


    /// A drag of the focused window starts: followed live (move AND resize!) by `BorderFollower`.
    func borderDragStarts(_ wid: WindowID, now: CGRect?) {
        borderDragHold = wid
        updateInactiveBorders()
        guard wid == focused, let border else { return }
        if !BorderFollower.shared.isFollowing(wid), let now {
            followBorder(wid, around: now)
            border.show(around: now, corner: corner(of: wid), space: borderSpace(for: wid))
        }
        if BorderFollower.shared.isFollowing(wid) {
            dragFollowed = true
            return
        }
        dragFollowed = false
        borderDrawnAt = nil
        border.show(around: nil)
    }

    // MARK: Inactive borders & pure-GPU inactive dimming (`dim_inactive`)

    static let dimQueue = DispatchQueue(label: "miter.dim", qos: .userInteractive)

    func updateDimOverlays() {
        let strength = effectiveDimInactive
        guard strength > 0.005 else {
            if !dimOverlays.isEmpty {
                for d in dimOverlays.values { WindowManager.dimQueue.async { d.close() } }
                dimOverlays = [:]
            }
            return
        }
        if NSApp.isActive || !anims.isEmpty || borderDragHold != nil || !wsTransitions.isEmpty {
            for d in dimOverlays.values { WindowManager.dimQueue.async { d.hide() } }
            return
        }
        var frames: [WindowID: CGRect] = [:]
        for (wid, m) in windows where wid != focused && !m.floating && isShowing(m) && !isClosing(wid) {
            if let r = shownFrame(wid, m) { frames[wid] = r }
        }
        for (wid, d) in dimOverlays where frames[wid] == nil {
            WindowManager.dimQueue.async { d.close() }
            dimOverlays[wid] = nil
        }
        guard !frames.isEmpty else { return }
        let scale = Double(NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
        for (wid, frame) in frames {
            let overlay: GPUDimSurface
            if let existing = dimOverlays[wid] {
                overlay = existing
            } else if let created = GPUDimSurface(strength: strength, scale: scale) {
                dimOverlays[wid] = created
                overlay = created
            } else {
                continue
            }
            let c = corner(of: wid) ?? 16
            let lvl = Int32(level(of: wid))
            let sp = borderSpace(for: wid)
            WindowManager.dimQueue.async {
                overlay.show(over: CGWindowID(wid), frame: frame, corner: c, level: lvl, space: sp)
            }
        }
    }

    func updateInactiveBorders() {
        updateDimOverlays()
        let enabled = config.border && config.inactiveBorder
        // Hide while windows move, as the focused border does.
        if enabled, NSApp.isActive || !anims.isEmpty || borderDragHold != nil || !wsTransitions.isEmpty {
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
        for (wid, frame) in frames {
            let b = inactiveBorders[wid] ?? Border(width: config.borderWidth, radius: config.borderRadius,
                                                     colors: config.inactiveColors, angle: config.borderAngle)
            inactiveBorders[wid] = b
            b.show(around: frame, corner: corner(of: wid), space: borderSpace(for: wid))
        }
    }

    /// A window's level (asked once per window): its border goes on the same one.
    func level(of wid: WindowID) -> Int {
        if let l = levels[wid] { return l }
        let l = SkyLight.level(wid) ?? 0
        levels[wid] = l
        return l
    }

    /// A window's corner radius as the WindowServer draws it (asked once per window).
    func corner(of wid: WindowID) -> CGFloat? {
        if let r = corners[wid] { return r }
        let r = SkyLight.cornerRadius(wid)
        corners[wid] = r
        return r
    }

    /// While a floating window or overlapping tile is near the border, recheck z-order every 250 ms
    /// (some app-initiated reorders send no event).
    func watchBorderOrder() {
        guard orderWatch == nil, let f = focused, let m = windows[f], let drawn = borderDrawnAt else { return }
        let reach = drawn.insetBy(dx: -20, dy: -20)
        let tiles = tilesCanCover(m.display)      // then a tile can come in front with no event, too
        let near = windows.contains { wid, w in
            guard wid != f, w.display == m.display, isShowing(w) else { return false }
            if w.floating { return SkyLight.bounds(wid)?.intersects(reach) ?? false }
            return tiles && (restingFrame(wid)?.cg.intersects(reach) ?? false)
        }
        let inactiveNear = config.inactiveBorder && windows.contains { $0.value.floating && isShowing($0.value) }
        guard near || inactiveNear else { return }
        orderWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.orderWatch = nil
                self.recheckBorderOrder()
            }
        }
    }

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
    enum BorderPlace: Equatable {
        case above                    // directly
        case aboveAttached([WindowID]) // with the window's own sheets or child windows in between
        case off(String)              // behind it, or other windows in between
    }

    func borderPlace(_ border: WindowID, over wid: WindowID, order: [WindowID], owners: [WindowID: pid_t]) -> BorderPlace? {
        guard let i = order.firstIndex(of: border), let j = order.firstIndex(of: wid) else { return nil }
        if i + 1 == j { return .above }
        if i > j { return .off("behind its window") }
        let between = Array(order[(i + 1)..<j])
        // A sheet or a child window stays directly above its parent: the border can't get between.
        if let pid = windows[wid]?.pid, between.allSatisfy({ windows[$0] == nil && owners[$0] == pid }) { return .aboveAttached(between) }
        return .off("\(between.count) window(s) between it and its window")
    }

    func name(_ wid: WindowID) -> String { windows[wid].flatMap { workers[$0.pid]?.name } ?? "" }

    func neighbor(_ dir: Direction) -> WindowID? {
        // Tiles plus the floating windows showing over them.
        let frames = frontFrames().merging(readFloating()) { tile, _ in tile }
        guard let f = focused, let current = frames[f] ?? lastFrames[f] else { return frames.keys.sorted().first }
        // Frames are global coordinates, so navigation crosses displays.
        var candidates = frames
        candidates[f] = current
        // Stack members behind the focused one are the same tile in dwindle mode: skip them.
        if let d = windows[f]?.display, let set = spaces[d], set.modes[set.active] == .dwindle {
            for w in trees[d]?.stack(of: f) ?? [] where w != f { candidates[w] = nil }
        }
        return Navigation.neighbor(of: f, in: candidates, direction: dir)
    }

    /// Showing floating windows at their current frames (cached briefly).
    func visibleFloating() -> [WindowID: Rect] {
        let now = nowNS()
        if let c = floatingCache, now - c.at < 250_000_000 { return c.frames }
        let frames = readFloating()
        floatingCache = (now, frames)
        return frames
    }

    func readFloating() -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        for (wid, m) in windows where m.floating {
            let showing = m.workspace == WindowManager.scratchpad ? scratchVisible : m.workspace == spaces[m.display]?.active
            guard showing, let b = SkyLight.bounds(wid) else { continue }
            out[wid] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
        }
        return out
    }

    /// Tile frames, counting each stack as its front window only (in dwindle mode).
    func frontFrames() -> [WindowID: Rect] {
        var behind = Set<WindowID>()
        for d in displays where spaces[d.id].map({ $0.modes[$0.active] == .dwindle }) == true {
            behind.formUnion(trees[d.id]?.stackedBehind ?? [])
        }
        return lastFrames.filter { !behind.contains($0.key) && windows[$0.key].map(isShowing) == true }
    }

}

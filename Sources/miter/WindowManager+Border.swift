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
        BorderFollower.shared.clearDragNotified()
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
        guard let f = focused, let fm = windows[f], borderShows(f), !NSApp.isActive,
              (activeAppPID == fm.pid || expectedFrontMatches(fm.pid)),
              !borderUntrackedFocus else {
            cancelBorderGlide()
            borderDrawnAt = nil
            border.show(around: nil); followBorder(nil, around: nil); updateInactiveBorders(); return
        }
        // Defer bright border reveal briefly while `unhide()`, Space reveal, or new-window placement
        // moves the focused window into its tile (prevents bright border flashing on empty wallpaper).
        if borderPendingUnhide == f || borderPendingLanding == f || pendingReveal.contains(f) {
            cancelBorderGlide()
            borderDrawnAt = nil
            border.show(around: nil)
            followBorder(nil, around: nil)
            updateInactiveBorders()
            return
        }
        if borderDragHold == f, dragFollowed { cancelBorderGlide(); updateInactiveBorders(); return }     // the follower has it
        if spaceHidden.contains(f) { cancelBorderGlide(); return }
        if anims[f] != nil {
            cancelBorderGlide()
            let sp = borderSpace(for: f)
            if !BorderFollower.shared.isFollowing(f), let cur = shown[f]?.cg ?? BorderFollower.shared.bounds(f) {
                borderDrawnAt = cur
                followBorder(f, around: cur)
                border.show(around: cur, corner: corner(of: f), space: sp, orderAbove: f, level: level(of: f))
            } else if anims[f]?.isCompositor == false {
                BorderFollower.shared.updateSpace(sp)
            }
            updateInactiveBorders()
            return     // live single-window GPU follower keeps the border locked onto the animating window
        }
        if borderDragHold == f {
            cancelBorderGlide()
            borderDragStarts(f, now: BorderFollower.shared.cachedFloatingFrame(f) ?? BorderFollower.shared.bounds(f))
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
            cancelBorderGlide()
            BorderFollower.shared.updateSpace(borderSpace(for: f))
            updateInactiveBorders()
            return
        }
        let frame = liveBorderFrame(of: f)
        // Guard against `kAXFocusedWindowChangedNotification` killing an in-flight pure-GPU focus glide
        // already gliding toward this exact target window and frame.
        if let bg = borderGlide, bg.target == f, let frame,
           abs(bg.rect.target.x - frame.minX) < 1, abs(bg.rect.target.y - frame.minY) < 1,
           abs(bg.rect.target.width - frame.width) < 1, abs(bg.rect.target.height - frame.height) < 1 {
            updateInactiveBorders()
            return
        }
        cancelBorderGlide()
        if !clippedTiles.isEmpty { syncCompositorSpaces() }
        borderDrawnAt = frame
        followBorder(f, around: frame)
        border.show(around: frame, corner: corner(of: f), space: borderSpace(for: f), orderAbove: f, level: level(of: f))
        refreshBorderOrder()          // follow the order as the focus change lands
        updateInactiveBorders()
    }

    /// Live frame of `wid` for border placement, focus glide, and pointer warp:
    /// tiles use `restingFrame` / `shown`; floating windows prefer `BorderFollower.bounds`
    /// (`cid2`, ~20 µs, always reflects external moves/resizes) unless the window is still
    /// landing from a corner-unpark / scratchpad move (avoids border/cursor corner flash).
    func liveBorderFrame(of wid: WindowID) -> CGRect? {
        if let rest = restingFrame(wid) { return rest.cg }
        if windows[wid]?.floating == true {
            if isLanding(wid), let s = shown[wid] { return s.cg }
            if let b = BorderFollower.shared.bounds(wid) {
                let parked = windows[wid].flatMap { m in displays.first(where: { $0.id == m.display }) }
                    .map { WindowManager.isCornerParked(b, on: $0, all: displays) } ?? false
                if !parked { return b }
            }
            return shown[wid]?.cg ?? BorderFollower.shared.cachedFloatingFrame(wid) ?? BorderFollower.shared.bounds(wid)
        }
        return shown[wid]?.cg ?? BorderFollower.shared.cachedFloatingFrame(wid) ?? BorderFollower.shared.bounds(wid)
    }

    /// Starts (or retargets) a one-commit render-server `CASpringAnimation` focus-border glide
    /// between two visible windows on the same display (~145 ms settle, native display Hz, 0 AX IPC,
    /// zero `CADisplayLink` wakeups).
    func startBorderGlideIfEligible(from prev: WindowID?, prevFrame: CGRect?, to target: WindowID) {
        guard config.animate, let border, border.surface != nil, !NSApp.isActive,
              let prev, prev != target, let initialFrom = prevFrame,
              let pm = windows[prev], let tm = windows[target],
              pm.display == tm.display, isShowing(pm), isShowing(tm),
              anims[target] == nil, borderDragHold == nil, wsTransitions[tm.display] == nil,
              borderPendingUnhide == nil, borderPendingLanding == nil, !isLanding(target),
              let to = liveBorderFrame(of: target) else { return }

        let now = nowNS()
        let from: CGRect
        let fromCorner: CGFloat
        var springRect: SpringRect
        let carryVel: GPUBorderSurface.GlideVelocity
        if var existing = borderGlide {
            existing.settleWork?.cancel()
            let elapsed = min(0.25, max(0.001, Double(now &- existing.startNS) / 1e9))
            _ = existing.rect.step(dt: elapsed, spring: .focusGlide, epsilon: 0.5, velocityEpsilon: 12.0)
            from = existing.rect.current.cg
            fromCorner = existing.corner
            carryVel = GPUBorderSurface.GlideVelocity(
                vx: existing.rect.x.velocity, vy: existing.rect.y.velocity,
                vw: existing.rect.width.velocity, vh: existing.rect.height.velocity)
            existing.rect.retarget(to: Rect(x: to.minX, y: to.minY, width: to.width, height: to.height))
            springRect = existing.rect
        } else {
            from = initialFrom
            fromCorner = corner(of: prev) ?? 16
            carryVel = .zero
            springRect = SpringRect(
                from: Rect(x: from.minX, y: from.minY, width: from.width, height: from.height),
                to: Rect(x: to.minX, y: to.minY, width: to.width, height: to.height))
        }

        guard abs(from.minX - to.minX) > 2 || abs(from.minY - to.minY) > 2
                || abs(from.width - to.width) > 2 || abs(from.height - to.height) > 2 else { return }

        if let disp = displays.first(where: { $0.id == tm.display }) {
            let union = from.union(to)
            guard union.width <= disp.frame.width + 64 && union.height <= disp.frame.height + 64 else { return }
        }

        let sp = borderSpace(for: target)
        let c = corner(of: target) ?? 16
        borderGlideGen &+= 1
        let gen = borderGlideGen

        let settleDelay = GPUBorderSurface.focusGlideSettlingDuration + 0.02
        let settleWork = DispatchWorkItem { [weak self] in
            guard let self, let bg = self.borderGlide, bg.gen == gen else { return }
            self.borderGlide = nil
            BorderFollower.shared.setGlideActive(false)
            let finalRect = bg.rect.target.cg
            self.borderDrawnAt = finalRect
            self.followBorder(bg.target, around: finalRect)
            self.border?.show(around: finalRect, corner: bg.corner, space: bg.space)
            self.refreshBorderOrder()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: settleWork)

        borderGlide = BorderGlideAnim(display: tm.display, target: target, corner: c, space: sp,
                                      rect: springRect, startNS: now, gen: gen, settleWork: settleWork)
        borderDrawnAt = to
        // Keep `BorderFollower` aware of `target` + `glideActive = true` so if `target` moves or
        // resizes mid-glide, `cid2` cancels the glide immediately and takes over at 0.17 ms!
        followBorder(target, around: to)
        BorderFollower.shared.setGlideActive(true)
        let since = commandAt
        let isVerbose = verbose
        let timingCB: (@Sendable (UInt64, UInt64, UInt64) -> Void)?
        if isVerbose {
            timingCB = { [weak self] q, s, c in
                let qMs = Double(Int64(bitPattern: q &- since)) / 1e6
                let sMs = Double(Int64(bitPattern: s &- since)) / 1e6
                let cMs = Double(Int64(bitPattern: c &- since)) / 1e6
                let durMs = Double(c &- s) / 1e6
                DispatchQueue.main.async {
                    self?.log(String(format: "  glide %u: queued +%.2f ms, start +%.2f ms, commit +%.2f ms (%.2f ms)",
                                     target, qMs, sMs, cMs, durMs))
                }
            }
        } else {
            timingCB = nil
        }
        border.orderAndGlideServer(above: target, level: level(of: target),
                                   from: from, fromCorner: fromCorner, to: to, toCorner: c,
                                   velocity: carryVel, space: sp, displayID: tm.display,
                                   onTiming: timingCB)
    }

    func cancelBorderGlide() {
        guard let bg = borderGlide else { return }
        // Cancel a queued/animating server glide via placeToken only when a glide is actually active:
        // bumping placeToken unconditionally kills pending `place`/`setAlpha(expectedToken:)` placements.
        border?.surface?.invalidateGlide()
        BorderFollower.shared.setGlideActive(false)
        bg.settleWork?.cancel()
        borderGlide = nil
    }

    func focus(_ target: WindowID, afterFrames: Bool = false, afterSwitch: Bool = false,
               glideBorder: Bool = true, deferWorkerTo stage: SwitchStage? = nil) {
        let prev = focused
        let prevFrame = borderGlide?.rect.current.cg ?? border?.placedFrame ?? borderDrawnAt
        if borderPendingUnhide != nil && borderPendingUnhide != target { borderPendingUnhide = nil }
        desktopFocusedDisplay = nil
        let epoch = WindowManager.appSwitch.nextFocusEpoch()
        focused = target
        borderUntrackedFocus = false
        // Dispatch focus BEFORE border glide/XPC so `_SLPSSetFrontProcessWithOptions` + `AXMain`
        // enter WindowServer ahead of `SLSWMBridgedWindow` ordering and border commits.
        if let m = windows[target] {
            if m.pid != activeAppPID { setExpectedFront(m.pid) }
            // Tiles rarely overlap: no raise unless zoomed, stacked (in dwindle mode) or overlapping.
            let isDwindle = !m.floating && (spaces[m.display].map {
                $0.modes.indices.contains(m.workspace) && $0.modes[m.workspace] == .dwindle
            } ?? true)
            let stacked = isDwindle && (trees[m.display]?.stack(of: target) != nil)
            if stacked { trees[m.display]?.activate(target) }
            let raise = m.floating || stacked || zoomed[m.display] != nil || tilesOverlap(m.display)
            let prevPid = prev.flatMap { windows[$0]?.pid } ?? activeAppPID
            let crossApp = prevPid != m.pid
            let hasFullscreenOnApp = fullscreenHome.values.contains { $0.pid == m.pid }
            let singleWindow = !hasFullscreenOnApp && windows.values.reduce(0) { $0 + ($1.pid == m.pid ? 1 : 0) } <= 1
            if let worker = workers[m.pid] {
                if let stage {
                    let waitFrames = stage.isWave
                    stage.afterRelease { why, _, _ in
                        guard why != "superseded" && why != "exit" else { return }
                        worker.focus(target, raise: raise, afterFrames: waitFrames, frontFirst: crossApp,
                                     dontUnhide: crossApp, singleWindow: singleWindow, epoch: epoch)
                    }
                } else if afterSwitch {
                    // Direct off-main handoff inside `AppSwitchMailbox` (zero `@MainActor` hop).
                    WindowManager.appSwitch.scheduleFocus(epoch: epoch, worker: worker, wid: target, raise: raise, afterFrames: afterFrames)
                } else {
                    worker.focus(target, raise: raise, afterFrames: afterFrames, frontFirst: crossApp,
                                 dontUnhide: crossApp && !appHidden.contains(m.pid),
                                 singleWindow: singleWindow, epoch: epoch)
                }
            }
        }
        if glideBorder {
            startBorderGlideIfEligible(from: prev, prevFrame: prevFrame, to: target)
        } else {
            cancelBorderGlide()
        }
        updateBorder()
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
        // Front to back using last cached window order (zero main-thread CGWindowList stall).
        let order = lastOrder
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

    /// A showing window's frame: its tile, or where `BorderFollower` / `shown` has it (zero main-thread bounds IPC).
    func shownFrame(_ wid: WindowID, _ m: Managed) -> CGRect? {
        if m.floating {
            return BorderFollower.shared.cachedFloatingFrame(wid) ?? shown[wid]?.cg ?? BorderFollower.shared.bounds(wid)
        }
        return restingFrame(wid)?.cg
    }

    /// Rechecks border z-ordering now and after focus/window-order events settle (coalesced within 15 ms).
    func refreshBorderOrder() {
        let now = nowNS()
        if now &- lastBorderOrderAt < 15_000_000 && !orderSettle.isEmpty { return }
        lastBorderOrderAt = now
        borderOrderRun = 0
        borderOrderWaitRun = 0
        orderWatchTicks = 0
        recheckBorderOrder()
        for w in orderSettle { w.cancel() }
        let needsExtra = focused.map { f in
            floatingShowing(with: f) || (config.border && config.inactiveBorder)
                || (windows[f].map { tilesCanCover($0.display) } ?? false)
        } ?? false
        let delays: [Double] = needsExtra ? [0.025, 0.06, 0.2] : [0.04, 0.16]
        orderSettle = delays.map { delay in
            let work = DispatchWorkItem { [weak self] in self?.recheckBorderOrder() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    func recheckBorderOrder() {
        guard !screenAsleep, !locked, border != nil, focused != nil, borderDrawnAt != nil else { return }
        // One read at a time; a request during it reads again after.
        if orderReading { orderStale = true; return }
        orderReading = true
        WindowManager.listQueue.async { [weak self] in
            let (order, owners, layers) = WindowManager.onScreenOrder()
            DispatchQueue.main.async {
                guard let self else { return }
                self.orderReading = false
                guard !self.screenAsleep, !self.locked else { return }
                self.lastOrder = order
                if self.orderStale { self.orderStale = false; self.recheckBorderOrder(); return }
                guard self.focused != nil, self.borderDrawnAt != nil else { return }
                self.checkBorderOrder(order, owners: owners, layers: layers)
                self.watchBorderOrder()
            }
        }
    }

    /// Borders not directly above their windows in `order` (as just read) are put there. That
    /// is how they get there at all: a window that's focused or raised jumps over its border,
    /// so the border follows once the order shows it (ordering it before would be undone).
    func checkBorderOrder(_ order: [WindowID], owners: [WindowID: pid_t], layers: [WindowID: Int]) {
        guard !screenAsleep, !locked else { return }
        var all = inactiveBorders
        if let border, let f = focused { all[f] = border }
        var moved = false
        var waitingFocused = false
        for (wid, b) in all where b.placedFrame != nil {
            var levelChanged = false
            if let liveLayer = layers[wid], levels[wid] != liveLayer {
                levels[wid] = liveLayer
                levelChanged = true
                if wid == focused { BorderFollower.shared.updateLevel(liveLayer) }
            }
            if !levelChanged {
                switch borderPlace(b.windowID, over: wid, order: order, owners: owners) {
                case nil:
                    if wid == focused && !order.contains(wid) { waitingFocused = true }
                    continue
                case .above: orderedOver[wid] = nil; continue
                // Windows that stayed in between after an order are attached: as near as it gets.
                case .aboveAttached(let between) where orderedOver[wid] == between: continue
                case .aboveAttached(let between): orderedOver[wid] = between
                case .off: break
                }
            }
            b.order(above: wid, level: level(of: wid), space: borderSpace(for: wid))
            moved = true
        }
        orderedOver = orderedOver.filter { all[$0.key] != nil }
        if moved {
            borderOrderRun += 1
            if borderOrderRun > 1 { borderReorders += 1 }      // the last one didn't take, or was undone
            if borderOrderRun <= 4 {       // see that it took
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.recheckBorderOrder() }
            }
            return
        }
        borderOrderRun = 0
        // Slow-unhiding apps (Weather, Font Book, Bambu) may not have ordered their window in yet
        // during the first 40–160 ms: keep checking until it actually enters `onScreenOrder()`.
        if waitingFocused, borderOrderWaitRun < 12 {
            borderOrderWaitRun += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in self?.recheckBorderOrder() }
        } else {
            borderOrderWaitRun = 0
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
    func isLanding(_ wid: WindowID) -> Bool { landingSince[wid].map { nowNS() &- $0 < 550_000_000 } ?? false }
    func settled(_ wid: WindowID, verifiedAt: UInt64? = nil) {
        landingSince[wid] = nil
        if borderPendingLanding == wid { borderPendingLanding = nil }
        if wid == focused { updateBorder(); refreshBorderOrder() }
        if pendingSelfCheck.remove(wid) != nil {
            // Skip redundant +40 ms `noteSelfChange` ONLY when `AppWorker` actually verified bounds
            // AND no WindowServer move/resize arrived after that verification AND no mouse-held
            // self-resize queued this check independently.
            let skip = verifiedAt.map { at in
                NSEvent.pressedMouseButtons == 0
                    && !mouseDeferredSelfCheck.contains(wid)
                    && BorderFollower.shared.lastEventTimestamp(for: wid) <= at
            } ?? false
            mouseDeferredSelfCheck.remove(wid)
            if !skip { noteSelfChange(wid) }
        } else {
            mouseDeferredSelfCheck.remove(wid)
        }
    }

    func noteSelfChange(_ wid: WindowID) {
        guard let m = windows[wid], !m.floating, isShowing(m), anims[wid] == nil, !dragging.contains(wid) else { return }
        if NSEvent.pressedMouseButtons != 0 {
            // App resized while the user's mouse button was still down (e.g. clicking a Zoom chat):
            // defer until `mouseUp` instead of dropping the event.
            pendingSelfCheck.insert(wid)
            mouseDeferredSelfCheck.insert(wid)
            return
        }
        if isLanding(wid) {
            // Ours landing (the final read-back is at 450 ms; `settled(wid)` triggers immediately).
            if pendingSelfCheck.insert(wid).inserted {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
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

    /// Tiled windows showing (for self-resize watch), floating windows showing (for off-main bounds
    /// cache), and permanent `cid2` subscription for all managed windows so `806` arrives instantly
    /// on workspace unparks with zero async `rerequest` race.
    func updateWatched() {
        var tiled = Set<CGWindowID>()
        var floats = Set<CGWindowID>()
        var all = Set<CGWindowID>()
        var hasHiddenParked = false
        for (wid, m) in windows {
            all.insert(CGWindowID(wid))
            if isShowing(m) {
                if m.floating { floats.insert(CGWindowID(wid)) } else { tiled.insert(CGWindowID(wid)) }
            } else if !appHidden.contains(m.pid) {
                hasHiddenParked = true
            }
        }
        BorderFollower.shared.watch(tiled)
        BorderFollower.shared.watchFloating(floats)
        BorderFollower.shared.watchAllManaged(all)
        Hotkeys.setPrewarmEnabled(!hidesInSpace && !screenUnreliable && hasHiddenParked)
    }

    /// A tile that left its place with no write of ours (not animating, not dragged, our last write
    /// over a second ago): true if it's to be written back (the caller lays out). An app that keeps
    /// fighting our put-back unprompted (same off-tile size, 3 times within 1.2 s with no user
    /// click/key in between) is left there for 30 s, the border around where it is.
    /// `after`: how long since our last write before a different frame is the app's (a rescan can run
    /// ahead of a write: a second; the WindowServer's frame, read once our write's landing is over: 0).
    func putBackIfLeft(_ wid: WindowID, frame: Rect, name: String, now: UInt64, after: UInt64 = 1_000_000_000) -> Bool {
        guard !screenAsleep, !locked, let m = windows[wid], !m.floating, isShowing(m) else { return false }
        // Clear expired backoff/pause BEFORE computing `restingFrame(wid)` so `actualFrames[wid]`
        // doesn't mask a displaced tile permanently after its 20 s / 30 s cooldown ends.
        var expiredPause = false
        if let until = putBackCooldownPID[m.pid], now >= until {
            putBackCooldownPID[m.pid] = nil
            actualFrames[wid] = nil
            expiredPause = true
        }
        if let until = putBackPaused[wid], now >= until {
            putBackPaused[wid] = nil
            actualFrames[wid] = nil
            expiredPause = true
        }
        let restRef = expiredPause ? lastFrames[wid] : restingFrame(wid)
        guard let rest = restRef,
              abs(frame.x - rest.x) > 4 || abs(frame.y - rest.y) > 4
                || abs(frame.width - rest.width) > 4 || abs(frame.height - rest.height) > 4 else { return false }
        // Never yank a window back while the user still holds the mouse button (mid drag/resize).
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        // Not where we last put it: ALWAYS invalidate `lastApplied` even during cooldown/pause so
        // the next layout or workspace move never drops an equal-size AX write.
        workers[m.pid]?.invalidate(wid)
        if let until = putBackCooldownPID[m.pid], now < until {
            putBackPaused[wid] = max(putBackPaused[wid] ?? 0, until)
            actualFrames[wid] = frame; updateBorder(); return false
        }
        guard anims[wid] == nil, !dragging.contains(wid), let since = framedAt[wid], now &- since > after else { return false }
        if let until = putBackPaused[wid], now < until {
            actualFrames[wid] = frame; updateBorder(); return false
        }
        // A fight is an unprompted revert loop: the app snaps back to the same off-tile size
        // within 1.2 s of each put-back, 3 times running, with no user click/key in between.
        // User-triggered switches (e.g. clicking between Zoom chats every 0.7–1.0 s) reset the counter.
        let lastInput = max(lastUserInputAt, Hotkeys.lastUnboundKeyAt)
        // Unprompted-only: user clicks/keys (`lastInput > prev`) never increment — protects Zoom chat switches.
        // ±20 px tolerates app size wobble (e.g. DMG scripts nudging ±10 px); 2.5 s covers ~1 s script steps.
        let unprompted = lastPutBack[wid].map { prev in
            now &- prev < 2_500_000_000 && lastInput <= prev
        } ?? false
        let sameSize = lastSelfSize[wid].map { prev in
            abs(frame.width - prev.width) <= 20 && abs(frame.height - prev.height) <= 20
        } ?? false
        quickReturns[wid] = (unprompted && sameSize) ? (quickReturns[wid] ?? 0) + 1 : 0
        if (quickReturns[wid] ?? 0) >= 3 {
            putBackPaused[wid] = now + 30_000_000_000
            quickReturns[wid] = 0; lastPutBack[wid] = nil; lastSelfSize[wid] = nil
            clippedTiles.remove(wid)
            SpaceHider.shared.unclip(CGWindowID(wid), to: homeSpace(m.display))
            syncCompositorSpaces()
            log("  \(wid) \(name) keeps taking its window back from its tile (unprompted wobble): left where it is for 30 s")
            actualFrames[wid] = frame; updateBorder()
            return false
        }
        // Per-app unprompted burst backoff: catches cross-window/tab-promotion fights without
        // shadowing `quickReturns >= 3` on same-window fights (`probes/selfresizecheck.py`).
        // 1.5 s per-step gap catches rapid ~1 s scripts without accumulating across spaced checks.
        if let prevBurst = putBackBurst[m.pid] {
            if now &- prevBurst.at > 1_500_000_000 || lastInput > prevBurst.at {
                putBackBurst[m.pid] = (n: 1, at: now)
            } else if now &- prevBurst.at > 150_000_000 {
                let n = prevBurst.n + 1
                if n >= 4 {
                    putBackCooldownPID[m.pid] = now + 20_000_000_000
                    putBackBurst[m.pid] = nil
                    putBackPaused[wid] = now + 20_000_000_000
                    if clippedTiles.contains(wid) {
                        clippedTiles.remove(wid)
                        SpaceHider.shared.unclip(CGWindowID(wid), to: homeSpace(m.display))
                        syncCompositorSpaces()
                    }
                    actualFrames[wid] = frame; updateBorder()
                    log("  \(name) put back \(n)x rapidly (<= 1.5 s apart, unprompted fight): backing off put-backs for 20 s")
                    return false
                }
                putBackBurst[m.pid] = (n: n, at: now)
            }
        } else {
            putBackBurst[m.pid] = (n: 1, at: now)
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

    static let dimQueue = Workgroup.shared.makeWorkloop(label: "miter.dim")

    func drainOverlayPools() {
        for d in dimPool { WindowManager.dimQueue.async { d.close() } }
        dimPool.removeAll()
        for b in inactiveBorderPool { b.close() }
        inactiveBorderPool.removeAll()
    }

    func updateDimOverlays() {
        let strength = effectiveDimInactive
        guard strength > 0.005 else {
            if NativeDimmer.shared.hasDimmedWindows { NativeDimmer.shared.restoreAll() }
            if !dimOverlays.isEmpty || !dimPool.isEmpty {
                for d in dimOverlays.values { WindowManager.dimQueue.async { d.close() } }
                dimOverlays = [:]
                for d in dimPool { WindowManager.dimQueue.async { d.close() } }
                dimPool.removeAll()
            }
            return
        }
        if NSApp.isActive {
            if NativeDimmer.shared.hasDimmedWindows { NativeDimmer.shared.restoreAll() }
            for d in dimOverlays.values { WindowManager.dimQueue.async { d.hide() } }
            return
        }
        var frames: [WindowID: CGRect] = [:]
        for (wid, m) in windows where wid != focused && !m.floating && isShowing(m) && !isClosing(wid) {
            if let r = shownFrame(wid, m) { frames[wid] = r }
        }
        // `window_brightness` lives on the window's own CA group so it moves WITH the window (zero
        // overlay lag), and setting it != 0 forces WindowServer flattening. Toggling `restoreAll`
        // on every animation used to unflatten + reflatten every unfocused window twice per motion
        // and flash them undimmed->dimmed. Keep native dim steady while animating/dragging/switching.
        if config.nativeDim {
            if !dimOverlays.isEmpty || !dimPool.isEmpty {
                for d in dimOverlays.values { WindowManager.dimQueue.async { d.close() } }
                dimOverlays = [:]
                for d in dimPool { WindowManager.dimQueue.async { d.close() } }
                dimPool.removeAll()
            }
            NativeDimmer.shared.sync(targets: Set(frames.keys.map { CGWindowID($0) }), strength: strength)
            return
        }
        if NativeDimmer.shared.hasDimmedWindows { NativeDimmer.shared.restoreAll() }
        if !anims.isEmpty || borderDragHold != nil || !wsTransitions.isEmpty || !pendingReveal.isEmpty {
            for d in dimOverlays.values { WindowManager.dimQueue.async { d.hide() } }
            return
        }

        let smoothFade = config.animate
        let dimQ = WindowManager.dimQueue
        let poolGen = overlayPoolGen
        // Recycle up to 6 hidden dim overlays into `dimPool` instead of destroying/recreating on main.
        for (wid, d) in dimOverlays where frames[wid] == nil {
            dimOverlays[wid] = nil
            if smoothFade && windows[wid].map(isShowing) == true && wid == focused {
                let range = windows[wid].map { DisplayLinkTicker.frameRateRange(for: $0.display) }
                dimQ.async { [weak self] in
                    d.fadeOut(duration: 0.14, frameRateRange: range, close: false, queue: dimQ) {
                        DispatchQueue.main.async {
                            guard let self, self.overlayPoolGen == poolGen, self.dimPool.count < 6 else {
                                dimQ.async { d.close() }
                                return
                            }
                            self.dimPool.append(d)
                        }
                    }
                }
            } else if dimPool.count < 6 {
                dimPool.append(d)
                dimQ.async { d.hide() }
            } else {
                dimQ.async { d.close() }
            }
        }
        let scale = cachedMaxScale > 0 ? cachedMaxScale : Double(NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
        for (wid, frame) in frames {
            let overlay: GPUDimSurface
            let isNew: Bool
            if let existing = dimOverlays[wid] {
                overlay = existing
                isNew = false
            } else if let pooled = dimPool.popLast() {
                dimOverlays[wid] = pooled
                overlay = pooled
                isNew = true
            } else if let created = GPUDimSurface(strength: strength, scale: scale) {
                dimOverlays[wid] = created
                overlay = created
                isNew = true
            } else {
                continue
            }
            let c = corner(of: wid) ?? 16
            let lvl = Int32(level(of: wid))
            let sp = borderSpace(for: wid)
            let range = windows[wid].map { DisplayLinkTicker.frameRateRange(for: $0.display) }
            let fadeDur: CFTimeInterval = (smoothFade && isNew) ? 0.14 : 0
            WindowManager.dimQueue.async {
                overlay.show(over: CGWindowID(wid), frame: frame, corner: c, level: lvl, space: sp,
                             fadeDuration: fadeDur, frameRateRange: range)
            }
        }
    }

    func updateInactiveBorders() {
        updateDimOverlays()
        let enabled = config.border && config.inactiveBorder
        // Hide while windows move or Space-reveal windows are arriving, as the focused border does.
        if enabled, NSApp.isActive || !anims.isEmpty || borderDragHold != nil || !wsTransitions.isEmpty || !pendingReveal.isEmpty {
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
            inactiveBorders[wid] = nil
            if enabled && inactiveBorderPool.count < 6 {
                b.show(around: nil)
                inactiveBorderPool.append(b)
            } else {
                b.close()
            }
        }
        if !enabled && !inactiveBorderPool.isEmpty {
            for b in inactiveBorderPool { b.close() }
            inactiveBorderPool.removeAll()
        }
        guard !frames.isEmpty else { return }
        for (wid, frame) in frames {
            let b: Border
            if let existing = inactiveBorders[wid] {
                b = existing
            } else if let pooled = inactiveBorderPool.popLast() {
                b = pooled
                inactiveBorders[wid] = b
            } else {
                b = Border(width: config.borderWidth, radius: config.borderRadius,
                           colors: config.inactiveColors, angle: config.borderAngle)
                inactiveBorders[wid] = b
            }
            b.show(around: frame, corner: corner(of: wid), space: borderSpace(for: wid),
                   orderAbove: wid, level: level(of: wid))
        }
    }

    /// Off-main deduplicated fetch of WindowServer metadata (`minSize`, `cornerRadius`, `level`).
    /// Never called synchronously on `@MainActor` (`SLSWindowQueryWindows` can stall 8–16 ms on a
    /// freshly mapped Metal surface).
    func fetchWindowMetaAsync(_ wid: WindowID) {
        guard pendingMetaFetch.insert(wid).inserted else { return }
        let needMeta = corners[wid] == nil || (windows[wid].map { !$0.floating && minSizes[wid] == nil } ?? false)
        let needLevel = levels[wid] == nil
        guard needMeta || needLevel else {
            pendingMetaFetch.remove(wid)
            return
        }
        WindowManager.listQueue.async { [weak self] in
            let meta = needMeta ? SkyLight.windowMetadata(wid) : nil
            let lvl = needLevel ? (SkyLight.level(wid) ?? 0) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingMetaFetch.remove(wid)
                guard let m = self.windows[wid] else { return }
                var borderChanged = false
                if let lvl, self.levels[wid] != lvl {
                    self.levels[wid] = lvl
                    if wid == self.focused { borderChanged = true }
                }
                if let r = meta?.corner, self.corners[wid] != r {
                    self.corners[wid] = r
                    if wid == self.focused { borderChanged = true }
                }
                if !m.floating, self.minSizes[wid] == nil, let ms = meta?.min, ms.width > 1 || ms.height > 1,
                   let d = self.displays.first(where: { $0.id == m.display }) {
                    let room = d.visible.inset(by: self.config.outerGap)
                    let clamped = MinSize(width: min(ms.width, room.width), height: min(ms.height, room.height))
                    self.minSizes[wid] = clamped
                    self.unchecked.insert(wid)
                    if ms.width > 300 || ms.height > 300 {
                        self.log("  window \(wid): its app says at least \(Int(ms.width))×\(Int(ms.height))")
                    }
                    if self.isShowing(m),
                       let cur = self.restingFrame(wid),
                       clamped.width > cur.width + 1 || clamped.height > cur.height + 1 {
                        self.layout([m.display])
                    }
                }
                if borderChanged { self.updateBorder() }
            }
        }
    }

    /// A window's level (cached; never blocks `@MainActor` on WindowServer IPC).
    func level(of wid: WindowID) -> Int {
        if let l = levels[wid] { return l }
        fetchWindowMetaAsync(wid)
        return 0
    }

    /// A window's corner radius (cached; never blocks `@MainActor` on `SLSWindowQueryWindows`).
    func corner(of wid: WindowID) -> CGFloat? {
        if let r = corners[wid] { return r }
        fetchWindowMetaAsync(wid)
        return nil
    }

    /// Bounded post-change z-order settle (max 3 ticks): `BorderFollower` (`808`) now forwards
    /// reorders for every showing managed window, eliminating the infinite idle 4 Hz poll.
    func watchBorderOrder() {
        guard !screenAsleep, !locked, orderWatch == nil, orderWatchTicks < 3,
              let f = focused, let m = windows[f], let drawn = borderDrawnAt else { return }
        let reach = drawn.insetBy(dx: -20, dy: -20)
        let tiles = tilesCanCover(m.display)      // then a tile can come in front with no event, too
        let near = windows.contains { wid, w in
            guard wid != f, w.display == m.display, isShowing(w) else { return false }
            if w.floating { return (BorderFollower.shared.cachedFloatingFrame(wid) ?? shown[wid]?.cg)?.intersects(reach) ?? false }
            return tiles && (restingFrame(wid)?.cg.intersects(reach) ?? false)
        }
        let inactiveNear = config.inactiveBorder && windows.contains { $0.value.floating && isShowing($0.value) }
        guard near || inactiveNear else { return }
        orderWatchTicks += 1
        orderWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.orderWatch = nil
                self.recheckBorderOrder()
            }
        }
    }

    /// App windows on screen (see `appLayers`) and our borders, front to back, plus live layers.
    /// Also populates `onScreenCache` so concurrent `discover`/`checkOnScreen` calls reuse it.
    nonisolated static func onScreenOrder() -> (order: [WindowID], owners: [WindowID: pid_t], layers: [WindowID: Int]) {
        var order: [WindowID] = [], owners: [WindowID: pid_t] = [:], layers: [WindowID: Int] = [:]
        var appMap: [WindowID: pid_t] = [:]
        let me = getpid()
        for item in SkyLight.onScreenWindowList(layers: appLayers) {
            let wid = WindowID(item.wid)
            order.append(wid)
            owners[wid] = item.pid
            layers[wid] = item.layer
            if item.pid != me { appMap[wid] = item.pid }
        }
        WindowManager.seedOnScreenCache(appMap)
        return (order, owners, layers)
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

    func neighbor(_ dir: Direction, includeFloating: Bool = true) -> WindowID? {
        // Tiles (and optionally floating windows showing over them); 0 µs cached frames.
        let frames = includeFloating
            ? frontFrames().merging(visibleFloating()) { tile, _ in tile }
            : frontFrames()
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

    /// Showing floating windows at their current frames (maintained off-main by `BorderFollower`).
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
            guard showing else { continue }
            if let b = BorderFollower.shared.cachedFloatingFrame(wid) {
                out[wid] = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
            } else if let s = shown[wid] {
                out[wid] = s
            } else if let b = SkyLight.bounds(wid) {
                let r = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                shown[wid] = r
                BorderFollower.shared.seedFloatingFrame(wid, b)
                out[wid] = r
            }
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

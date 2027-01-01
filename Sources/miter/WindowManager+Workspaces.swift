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
        DisplayLinkTicker.invalidateScreenCache()
        AppWorker.setDisplayBounds(displays.map { ($0.id, $0.frame.cg) })
    }

    /// Snapshots persistent display UUIDs (`CGDisplayCreateUUIDFromDisplayID`) for currently connected
    /// displays so workspace restoration survives port swaps and dock wake re-enumeration even when
    /// macOS assigns a new `CGDirectDisplayID`.
    func refreshDisplayKeys(for list: [Display]) {
        var raw: [CGDirectDisplayID: String] = [:]
        for d in list {
            if let uuid = WindowManager.displayUUID(d.id) { raw[d.id] = uuid }
        }
        let counts = Dictionary(grouping: raw.values, by: { $0 }).mapValues(\.count)
        var fresh: [CGDirectDisplayID: String] = [:]
        for d in list {
            if let uuid = raw[d.id] {
                fresh[d.id] = (counts[uuid] ?? 0) > 1 ? "\(uuid)#\(d.id)" : uuid
            } else {
                fresh[d.id] = String(d.id)
            }
        }
        displayKeys = fresh
    }

    func displayKey(_ id: CGDirectDisplayID) -> String {
        displayKeys[id] ?? WindowManager.displayUUID(id) ?? String(id)
    }

    /// Resolves a `CGDirectDisplayID` saved in `state.json` to the matching live display ID,
    /// preferring its saved physical UUID when available.
    func resolveRestoredDisplay(_ savedID: CGDirectDisplayID) -> CGDirectDisplayID? {
        if let savedUUID = restored.displayUUIDs?[String(savedID)] {
            if let live = displays.first(where: { displayKeys[$0.id] == savedUUID })?.id { return live }
            // Only fall back to the numeric ID if that live display has no conflicting UUID.
            if spaces[savedID] != nil, displayKeys[savedID] == String(savedID) { return savedID }
            return nil
        }
        return spaces[savedID] != nil ? savedID : nil
    }

    func displaysChanged() {
        // Capture current display keys before clearing `uuidCache` (an unplugged display's UUID
        // can no longer be queried from CoreGraphics once detached).
        var oldKeys = displayKeys
        for d in displays where oldKeys[d.id] == nil {
            oldKeys[d.id] = WindowManager.displayUUID(d.id) ?? String(d.id)
        }
        WindowManager.nameCache = [:]
        SkyLight.invalidateSpacesCache(clearUUIDs: true)
        // Display topology is changing: invalidate focus epochs and supersede pending switch stages so
        // wave unparks/focuses queued before migration don't fire and flash before settle re-places windows.
        _ = WindowManager.appSwitch.nextFocusEpoch()
        releaseSwitchStages(why: "superseded")
        parkedStripHeight.removeAll()
        let new = WindowManager.readDisplays()
        guard !new.isEmpty else { return }
        refreshDisplayKeys(for: new)
        for (_, t) in wsTransitions {
            SpaceHider.shared.finishWorkspaceTransition(outSid: t.outSid, inSid: t.inSid, hideOutgoing: true)
        }
        wsTransitions.removeAll()
        syncFastMoveTracks()
        displayLink.rebindIfRunning()
        if hasActiveAnimations { installFastMoveTracksIfEligible() }
        let before = snapshot(), old = displays
        // Windows shuffle between displays briefly: don't treat missing ones as closed.
        parkCheckGen &+= 1
        // Keep learned unparkable PIDs for still-running apps so they stay consistent with `appHidden`.
        unparkablePIDs = unparkablePIDs.filter { workers[$0] != nil }
        preParkOrigin = preParkOrigin.filter { windows[$0.key] != nil }
        settleUntil = nowNS() + 3_000_000_000
        WindowEventMonitor.shared.setScreenUnreliable(true)
        scheduleDisplaySettle(logRescan: false)
        let newIDs = Set(new.map(\.id))
        let primary = new.first?.id ?? 0
        // If macOS reassigned a live physical monitor's `CGDirectDisplayID` in a single notification
        // (same persistent UUID), transfer its workspaces and windows directly in place.
        let oldIDByKey = Dictionary(oldKeys.compactMap { id, key in
            spaces[id] != nil && !newIDs.contains(id) ? (key, id) : nil
        }, uniquingKeysWith: { first, _ in first })
        for d in new where spaces[d.id] == nil {
            guard let oldID = oldIDByKey[displayKey(d.id)], let set = spaces.removeValue(forKey: oldID) else { continue }
            spaces[d.id] = set
            if let z = zoomed.removeValue(forKey: oldID) { zoomed[d.id] = z }
            if let h = homeSpaceOf.removeValue(forKey: oldID) { homeSpaceOf[d.id] = h }
            adoptHome(d.id)
            for (wid, m) in windows where m.display == oldID { windows[wid]?.display = d.id }
            for (wid, h) in fullscreenHome where h.display == oldID { fullscreenHome[wid]?.display = d.id }
            for (wid, ex) in exiled where ex.host == oldID {
                exiled[wid] = (ex.displayKey, ex.workspace, d.id, ex.hostWorkspace)
            }
            if focusedDisplay == oldID { focusedDisplay = d.id }
            log("display \(oldID) re-enumerated as \(d.id): kept its workspaces in place")
        }
        // Restore returning displays BEFORE migrating departing displays so a display swap in one
        // callback (e.g. phantom display 6 → returning display 1) reclaims display 1's own windows
        // first instead of overwriting `spaces[1]` with a blank workspace set.
        for d in new where spaces[d.id] == nil {
            adoptHome(d.id)
            let key = displayKey(d.id)
            guard let back = departed.removeValue(forKey: key) else { spaces[d.id] = newWorkspaceSet(); continue }
            // It came back: its windows return, unless they've been moved since.
            let set = back.set
            spaces[d.id] = set
            set.activate(back.active)
            var returned = 0
            for (wid, home) in exiled where home.displayKey == key {
                exiled[wid] = nil
                guard let m = windows[wid], m.display == home.host,
                      m.workspace == home.hostWorkspace else {
                    set.remove(wid); continue                       // closed or moved meanwhile
                }
                spaces[home.host]?.remove(wid)
                windows[wid]?.display = d.id
                windows[wid]?.workspace = home.workspace
                if m.floating {
                    // Floated while exiled: never leave a floating window inside a tile tree.
                    set.remove(wid)
                } else if !set.trees[home.workspace].contains(wid) {
                    // Unfloated while exiled: insert into the restored workspace's tile tree.
                    set.trees[home.workspace].insert(wid, splitting: set.lastFocused[home.workspace],
                                                     in: d.visible, gap: config.innerGap)
                }
                returned += 1
            }
            for wid in set.allWindows where windows[wid]?.display != d.id || windows[wid]?.floating == true { set.remove(wid) }
            log("display \(d.id) came back: \(returned) window(s) returned to it")
        }
        var departedActive: Int?
        var movedHiddenScratch: [WindowID] = []
        for (id, set) in spaces where !newIDs.contains(id) {
            // Display gone: reconcile each occupied workspace onto the surviving primary display.
            // Keep the same workspace index when empty on `primary`; otherwise move the whole
            // workspace (preserving its split tree & ratios) into the lowest empty workspace on
            // `primary` so workspaces never vanish or collide.
            let depKey = oldKeys[id] ?? String(id)
            let target = spaces[primary] ?? newWorkspaceSet()
            spaces[primary] = target
            let targetHasWindows: (Int) -> Bool = { k in
                !target.isEmpty(k) || self.windows.values.contains { $0.display == primary && $0.workspace == k }
            }
            var moves: [String] = []
            var remappedWS: [Int: Int] = [:]
            for i in 0..<set.count {
                let tiledWids = set.trees[i].windowIDs
                let floatWids = windows.filter { $0.value.display == id && $0.value.floating && $0.value.workspace == i }.map(\.key)
                guard !tiledWids.isEmpty || !floatWids.isEmpty else { continue }
                let j: Int
                if i < target.count && !targetHasWindows(i) {
                    j = i
                } else if let free = (0..<target.count).first(where: { !targetHasWindows($0) }) {
                    j = free
                } else {
                    j = min(i, target.count - 1)
                }
                remappedWS[i] = j
                let destWasEmpty = !targetHasWindows(j)
                if destWasEmpty { target.lastFocused[j] = set.lastFocused[i] }
                let recordExile: (WindowID) -> Void = { wid in
                    // Preserve original physical display UUID across chained disconnects (e.g.
                    // Display 5 → phantom 6 → Display 1) so windows still return when it wakes.
                    if let prev = self.exiled[wid], prev.host == id, prev.hostWorkspace == i {
                        self.exiled[wid] = (prev.displayKey, prev.workspace, primary, j)
                    } else {
                        self.exiled[wid] = (depKey, i, primary, j)
                    }
                    self.windows[wid]?.display = primary
                    self.windows[wid]?.workspace = j
                }
                if !tiledWids.isEmpty {
                    if destWasEmpty {
                        target.trees[j].restore(set.trees[i].saved)
                        target.modes[j] = set.modes[i]
                        target.masterRatio[j] = set.masterRatio[i]
                        for wid in tiledWids { recordExile(wid) }
                    } else {
                        for wid in tiledWids {
                            recordExile(wid)
                            target.trees[j].insert(wid, splitting: nil)
                        }
                    }
                }
                for wid in floatWids { recordExile(wid) }
                if i == set.active { departedActive = j }
                moves.append(i == j ? "ws \(i + 1)" : "ws \(i + 1)→\(j + 1)")
            }
            for (wid, m) in windows where m.display == id {
                windows[wid]?.display = primary
                if m.workspace == WindowManager.scratchpad && !scratchVisible && !hidesInSpace {
                    movedHiddenScratch.append(wid)
                }
            }
            for (wid, h) in fullscreenHome where h.display == id {
                fullscreenHome[wid]?.display = primary
                if let j = remappedWS[h.workspace] { fullscreenHome[wid]?.workspace = j }
            }
            // Strip windows belonging to an earlier departed display so a transient host never claims them.
            for wid in set.allWindows where exiled[wid]?.displayKey != depKey { set.remove(wid) }
            departed[depKey] = (set, set.active)
            spaces[id] = nil
            zoomed[id] = nil
            let detail = moves.isEmpty ? "" : " (\(moves.joined(separator: ", ")))"
            log("display \(id) went away: its windows moved to display \(primary)\(detail) for now")
        }
        // If the surviving primary display's active workspace is empty while the unplugged
        // display had active windows, switch to that workspace so they stay in view.
        if let depWs = departedActive, let primarySet = spaces[primary],
           primarySet.isEmpty(primarySet.active),
           !windows.values.contains(where: { $0.display == primary && $0.workspace == primarySet.active }) {
            primarySet.activate(depWs)
        }
        displays = new
        syncDisplayCaches()
        log("displays changed: " + displays.map { "\($0.id) \(fmt($0.visible))" }.joined(separator: ", "))
        settle(before, old: old)
        // Windows on workspaces that aren't showing stay parked (including hidden scratchpad windows
        // migrated from an unplugged display when corner-parking).
        for (wid, m) in windows where m.workspace != (spaces[m.display]?.active ?? 0) && m.workspace != WindowManager.scratchpad {
            hide(wid)
        }
        for wid in movedHiddenScratch where windows[wid]?.workspace == WindowManager.scratchpad && !scratchVisible {
            park(wid)
        }
        // Keep focus on a visible window if the focused window ended up hidden on another workspace.
        if let f = focused, let fm = windows[f], !isShowing(fm) {
            focusDisplayContent(primary, afterFrames: true)
        }
        SpaceHider.shared.pruneOfflineWorkspaceSpaces(validDisplays: Set(new.map(\.id)), homeFor: { w in
            self.windows[WindowID(w)].map { self.homeSpace($0.display) } ?? 0
        })
        updateCovers()
        stateChanged()
        layoutAll()
        // Quick +0.5 s post-display-change bounds verification: catches apps/macOS rescaling
        // windows 100-400 ms after clamshell lid-open or monitor hotplug without waiting 3.2 s.
        let settleGen = displaySettleGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.displaySettleGen == settleGen, !self.screenAsleep, !self.locked else { return }
            self.retileShowingIfOffTarget()
        }
    }

    /// Re-tiles any showing tiled window whose live WindowServer frame is off its expected tile
    /// (e.g., scaled to a departing display after clamshell wake or monitor unplug).
    func retileShowingIfOffTarget(forceAll: Bool = false) {
        if forceAll {
            putBackCooldownPID.removeAll()
            putBackBurst.removeAll()
        }
        var dirtyDisplays = Set<CGDirectDisplayID>()
        for (wid, m) in windows where !m.floating && isShowing(m) && m.workspace != WindowManager.scratchpad && !dragging.contains(wid) {
            if forceAll {
                actualFrames[wid] = nil
                putBackPaused[wid] = nil
                workers[m.pid]?.invalidate(wid)
                dirtyDisplays.insert(m.display)
            } else if let target = restingFrame(wid), let b = BorderFollower.shared.bounds(wid),
                      abs(b.minX - target.x) > 4 || abs(b.minY - target.y) > 4
                        || abs(b.width - target.width) > 4 || abs(b.height - target.height) > 4 {
                // Compare against restingFrame (respects intentional cell-snap/min-size clamps) and never
                // wipe anti-fight `putBackPaused` or learned `actualFrames` on a non-forced retile.
                workers[m.pid]?.invalidate(wid)
                dirtyDisplays.insert(m.display)
            }
        }
        if !dirtyDisplays.isEmpty {
            layout(dirtyDisplays, animated: false)
        }
    }

    // MARK: Focus follows mouse

    /// Called on every mouse move. Hit-tests known frames first with ZERO IPC while the pointer
    /// stays inside the focused window; queries menu tracking and WindowServer hit-test only on exit.
    func mouseMoved(to p: CGPoint) {
        recoverStuckDrag()
        guard !NSApp.isActive, config.focusFollowsMouse, NSEvent.pressedMouseButtons == 0 else { return }
        let now = nowNS()
        guard now > suppressFollowUntil else { return }

        // Floating windows sit above zoomed and tiled windows; check them first.
        let floats = visibleFloating()
        var hit: WindowID? = floats.first { $0.key != focused && contains($0.value, p) }?.key
            ?? floats.first { contains($0.value, p) }?.key
        if hit == nil, let d = displays.first(where: { contains($0.visible, p) }), let z = zoomed[d.id],
           let r = lastFrames[z], contains(r, p) {
            hit = z
        }
        if hit == nil {
            let tiles = frontFrames()
            hit = tiles.first { $0.key != focused && contains($0.value, p) }?.key
                ?? tiles.first { contains($0.value, p) }?.key
        }
        // Check peeking non-front stack members so hovering an exposed cascade strip raises it.
        if hit == nil || hit == focused {
            for (wid, rect) in lastFrames where wid != focused && contains(rect, p) {
                guard let m = windows[wid], !m.floating, isShowing(m),
                      let set = spaces[m.display], set.modes[set.active] == .dwindle,
                      trees[m.display]?.stackedBehind.contains(wid) == true else { continue }
                if let f = focused, let fr = lastFrames[f], contains(fr, p) { continue }
                hit = wid
                break
            }
        }

        // Fast zero-IPC exit when pointer remains inside the currently focused window.
        if let hit, hit == focused { return }

        // Empty-display hover (or leaving all managed windows):
        if hit == nil {
            guard displays.count > 1,
                  let d = displays.first(where: { contains($0.visible, p) }),
                  (focused != nil || focusedDisplay != d.id),
                  desktopFocusedDisplay != d.id || focused != nil,
                  !windows.values.contains(where: { $0.display == d.id && isShowing($0) }) else { return }
            guard !menuTrackingActive else { return }
            let top = topWindow(at: p)
            if top.wid == nil, top.blocker == "nothing under the pointer" || top.blocker?.hasPrefix("Finder ") == true {
                desktopFocusedDisplay = d.id
                desktopFocusAt = now
                suppressFollowUntil = max(suppressFollowUntil, now &+ 300_000_000)
                focused = nil
                focusedDisplay = d.id
                updateBorder()
                applyBorder()
                refreshBar()
                focusDesktop()   // move key window to Finder so typing can't reach the prior display's window
            }
            return
        }

        guard let hit, windows[hit] != nil else { return }
        if let r = mouseRejected, r.wid == hit, now &- r.at < 150_000_000 { return }
        // Only check menu-bar tracking once the pointer actually entered a DIFFERENT window.
        guard !menuTrackingActive else { return }
        let top = topWindow(at: p)
        guard let target = top.wid, target != focused, let m = windows[target] else {
            mouseRejected = (hit, now)
            if let blocker = top.blocker, blocker != lastBlocker || now &- lastBlockerLogged > 2_000_000_000 {
                log("mouse focus blocked by \(blocker)")
                lastBlocker = blocker
                lastBlockerLogged = now
            }
            return
        }
        // Route through unified `focus()` for parallel dual-pipe SetFront+AXMain, epoch cancellation,
        // `expectedFrontPID` border lease, `Dwindle.activate`, and `borderUntrackedFocus` reset.
        focus(target, glideBorder: true)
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
        if dragging.isEmpty && !NSApp.isActive { refreshBorderOrder() }      // the click may have reordered windows
        // The border fades back in once the drop is handled.
        let released = borderDragHold != nil
        if let held = borderDragHold, windows[held]?.floating == true,
           let b = BorderFollower.shared.cachedFloatingFrame(held) ?? SkyLight.bounds(held) {
            let dropped = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)   // where it was dropped
            shown[held] = dropped
            // A floating window dragged onto another display adopts that display so isShowing(),
            // homeSpace and floating_on_top follow the display it actually sits on.
            var bestD: Display?
            var bestArea = 0.0
            for d in displays {
                let ox = max(0, min(dropped.maxX, d.frame.maxX) - max(dropped.x, d.frame.x))
                let oy = max(0, min(dropped.maxY, d.frame.maxY) - max(dropped.y, d.frame.y))
                if ox * oy > bestArea { bestArea = ox * oy; bestD = d }
            }
            if bestD == nil {
                bestD = displays.first(where: { p.x >= $0.frame.x && p.x <= $0.frame.maxX && p.y >= $0.frame.y && p.y <= $0.frame.maxY })
            }
            if let target = bestD, windows[held]?.display != target.id {
                windows[held]?.display = target.id
                if windows[held]?.workspace != WindowManager.scratchpad {
                    windows[held]?.workspace = spaces[target.id]?.active ?? 0
                }
                focusedDisplay = target.id
                syncCompositorSpaces()
                updateWatched()
                refreshBorderOrder()
                stateChanged()
            }
        }
        borderDragHold = nil
        dragFollowed = false
        BorderFollower.shared.clearDragNotified()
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
            if !NSApp.isActive, !menuTrackingActive, displays.count > 1,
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
                    focusDesktop()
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
                // Resized by an edge: shift the nearest divider on each axis (or masterRatio in master mode).
                if let d = displays.first(where: { $0.id == m.display }), let set = spaces[m.display], let tree = trees[m.display] {
                    if set.modes[set.active] == .master {
                        if abs(dw) > 4 && tree.windowIDs.count > 1 {
                            let grow = tree.windowIDs.first == wid ? dw : -dw
                            set.masterRatio[set.active] = min(0.9, max(0.1, set.masterRatio[set.active] + grow / max(1, d.visible.width)))
                            stateChanged()
                        }
                    } else {
                        if abs(dw) > 4 { tree.resize(wid, by: dw, axis: .horizontal, in: d.visible, gap: config.innerGap, outer: config.outerGap) }
                        if abs(dh) > 4 { tree.resize(wid, by: dh, axis: .vertical, in: d.visible, gap: config.innerGap, outer: config.outerGap) }
                        stateChanged()
                    }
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

    /// True while any relevant connection (focused app, frontmost app, or Miter's own menu) tracks a menu.
    var menuTrackingActive: Bool {
        let fpid = focused.flatMap { windows[$0]?.pid } ?? 0
        if fpid != 0, SkyLight.isMenuBarTracking(pid: fpid) { return true }
        if activeAppPID != 0, activeAppPID != fpid, SkyLight.isMenuBarTracking(pid: activeAppPID) { return true }
        return SkyLight.isSelfMenuBarTracking()
    }

    /// Topmost window under `p` that could take a click, or what blocks it.
    /// Fast path uses `SLSCopyWindowRoutingRecordsForScreenLocation` (~37 µs, click-through-aware)
    /// before falling back to `CGWindowListCopyWindowInfo` (2–26 ms).
    func topWindow(at p: CGPoint) -> (wid: WindowID?, blocker: String?) {
        let routed = SkyLight.hitTestWindowID(at: p)
        if let r = routed, r != 0 {
            if let sn = SettingsWindow.shared.windowNumber, Int(r) == sn {
                return (nil, "Miter Settings window")
            }
            if let m = windows[r], isShowing(m) {
                return (r, nil)
            }
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return (nil, "no window list") }
        let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))
        for w in list {
            guard let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary), rect.contains(p) else { continue }
            if (w[kCGWindowAlpha as String] as? Double ?? 1) < 0.01 { continue }
            if (w[kCGWindowOwnerPID as String] as? Int32) == getpid() {
                // Skip Miter's borders, covers and overlays, but never report an app underneath Settings.
                if let sn = SettingsWindow.shared.windowNumber,
                   (w[kCGWindowNumber as String] as? Int) == sn {
                    return (nil, "Miter Settings window")
                }
                continue
            }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            // The software cursor is a window too; it never takes clicks.
            if layer >= cursorLevel { continue }
            if layer != 0,
               displays.contains(where: { rect.width >= $0.frame.width * 0.9 && rect.height >= $0.frame.height * 0.9 }) {
                let widNum = w[kCGWindowNumber as String] as? WindowID
                if let routed, let widNum {
                    if routed != 0 && routed != widNum { continue }
                } else if let owner = w[kCGWindowOwnerName as String] as? String,
                          WindowManager.screenWideOverlayOwners.contains(owner) {
                    continue
                }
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


    // MARK: Multi-display resolution & cross-display moves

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

    /// A display by name: builtin, left, right, top, bottom, localized name, or UUID.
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
        // move workspace to display, or move window + follow).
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
            if now { preParkOrigin[wid] = nil }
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
        parkCheckGen &+= 1
        releaseSwitchStages(touched, why: "settle")
        let willAppHide = mayHideApps && outgoing.contains { item in
            item.carry == nil && windows[item.wid].map { canAppHide($0.pid) } == true
        }
        if willAppHide {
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
        applyCovers(hideRemoved: false)
        let hidingApps = outgoing.contains { item in windows[item.wid].map { appHidden.contains($0.pid) } == true }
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

    /// Moves window `f` to workspace `j` of display `t` (showing it there if `follow`).
    func moveWindow(_ f: WindowID, to t: CGDirectDisplayID, workspace j: Int, follow: Bool) -> String {
        guard let m = windows[f], m.workspace != WindowManager.scratchpad, let src = spaces[m.display],
              let dst = spaces[t], m.workspace >= 0, m.workspace < src.count,
              let td = displays.first(where: { $0.id == t }), (0..<dst.count).contains(j) else { return "move: nothing to move" }
        let before = snapshot(), from = m.display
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

    /// Moves the focused workspace to an empty workspace on the display in `dir` (or swaps active
    /// workspaces if none is empty) and focuses it there.
    func handleMoveWorkspaceToDisplay(_ dir: Direction, wrap: Bool) -> String {
        guard let a = commandDisplay(), let sa = spaces[a], let b = display(dir, from: a, wrap: wrap), let sb = spaces[b] else {
            return "move workspace to display \(dir): none"
        }
        let i = sa.active
        let before = snapshot()
        if let f = focused, windows[f]?.display == a, windows[f]?.workspace == i { sa.lastFocused[i] = f }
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
        return "workspace \(i + 1) moved to display \(b) (workspace \(dest + 1)) " + focusDisplayContent(b, afterFrames: true)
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
        sa.exchange(i, with: sb, j)
        for wid in aWids { windows[wid]?.display = b; windows[wid]?.workspace = j }
        for wid in bWids { windows[wid]?.display = a; windows[wid]?.workspace = i }
        for wid in aFS { fullscreenHome[wid]?.display = b; fullscreenHome[wid]?.workspace = j }
        for wid in bFS { fullscreenHome[wid]?.display = a; fullscreenHome[wid]?.workspace = i }
        zoomed[a] = nil
        zoomed[b] = nil
        for d in [a, b] {
            if let prev = wsTransitions.removeValue(forKey: d) {
                SpaceHider.shared.finishWorkspaceTransition(outSid: prev.outSid, inSid: prev.inSid, hideOutgoing: true)
            }
        }
        settle(before, old: displays)
        return "swapped workspaces display \(a) ↔ \(b) " + focusDisplayContent(b, afterFrames: true)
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
        let prevDisplay = focused.flatMap { windows[$0]?.display } ?? focusedDisplay
        focusedDisplay = d
        if let f = focused, windows[f]?.display == d, windows[f]?.workspace == set.active { set.lastFocused[set.active] = f }
        guard let old = set.activate(i, backAndForth: backAndForth ?? config.backAndForth) else {
            // If the user switched to an already-showing workspace on a DIFFERENT display, move keyboard
            // focus there too so `focused` and `focusedDisplay` never split across monitors.
            if prevDisplay != d {
                _ = focusDisplayContent(d, prefer: target)
            }
            return "workspace \(i + 1): already showing"
        }
        let new = set.active
        suppressFollowUntil = nowNS() + 400_000_000
        cancelBorderGlide()
        if zoomed[d] != nil { zoomed[d] = nil }
        if hidesInSpace, !usesWorkspaceSpaces {
            let hiddenIncoming = windows.filter {
                $0.value.display == d && $0.value.workspace == new && spaceHidden.contains($0.key)
            }.map(\.key)
            if !hiddenIncoming.isEmpty { armSpaceRevealHold(for: hiddenIncoming) } else { clearSpaceRevealHold() }
        } else {
            clearSpaceRevealHold()
        }
        return performSwitchWorkspace(d, old: old, new: new, set: set, focus: target)
    }

    /// Releases pending 2-stage corner-park switch barriers on `which` (default: all displays),
    /// skipping parks for any window IDs in `dropping` (e.g. returning to WS1 on rapid `1→2→1`).
    func releaseSwitchStages(_ which: Set<CGDirectDisplayID>? = nil, why: String = "release", dropping: Set<WindowID> = []) {
        let targets = which ?? Set(switchStages.keys)
        guard !targets.isEmpty else { return }
        var drop = dropping
        for (wid, m) in windows where isShowing(m) { drop.insert(wid) }
        for id in targets {
            if let st = switchStages.removeValue(forKey: id) {
                st.release(why, dropping: drop)
            }
        }
    }

    @discardableResult
    private func performSwitchWorkspace(_ d: CGDirectDisplayID, old: Int, new: Int, set: WorkspaceSet, focus target: WindowID?) -> String {
        WindowManager.appSwitch.beginBatch()
        defer { WindowManager.appSwitch.commitBatch() }
        parkCheckGen &+= 1
        hotMark("swEnter")

        var unhidIncoming = Set<pid_t>()
        var activatedDesktop = false
        syncFastMoveTracks()
        hotMark("syncTracks")
        var activeStage: SwitchStage? = nil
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
            hotMark("wsFlush1")
            layout([d], animated: false)
            hotMark("wsLayout")
            if hidesInSpace { flushSpaces() }
            hotMark("wsFlush2")
            syncCompositorSpaces()
            hotMark("wsSyncComp")
            if style == .none { verifyHidden(outgoing) }
        } else {
            // Detach live border tracking BEFORE parking outgoing windows so BorderFollower never
            // chases the outgoing focused window into the corner (and never contends with applyBorder).
            if let f = focused, windows[f]?.display == d && windows[f]?.workspace == old {
                BorderFollower.shared.follow(0, surface: nil, size: .zero)
            }
            let incomingEntries = windows.filter { $0.value.display == d && $0.value.workspace == new }
            let incomingWids = Set(incomingEntries.keys)
            // Invalidate any prior focus epoch BEFORE releasing superseded switch stages so a
            // concurrent or superseded stage callback can never focus the workspace we just left.
            _ = WindowManager.appSwitch.nextFocusEpoch()
            // Release any in-flight switch stage on `d`, dropping `incomingWids` so rapid `1→2→1`
            // never sends a stale park for windows returning to view.
            releaseSwitchStages([d], why: "superseded", dropping: incomingWids)

            let incomingPids = Set(incomingEntries.values.map(\.pid))
            for pid in incomingPids where appHidden.contains(pid) || appHideLate.contains(pid) {
                let wasHidden = appHidden.contains(pid)
                let wasLate = appHideLate.contains(pid)
                unhideApp(pid, parkHidden: true)
                if wasHidden || wasLate { unhidIncoming.insert(pid) }
            }
            let outgoing = windows.filter { $0.value.display == d && $0.value.workspace == old }.map(\.key)
            // When `hide_apps = true`, avoid mixing ~2 ms corner parking with ~15-30 ms AppKit
            // `hide()` on the same workspace (which leaves floating windows like System Settings
            // flashing above tiles): if any outgoing window will be corner-parked, corner-park
            // outgoing floating windows too. A workspace with ONLY app-hidable windows (e.g. a
            // lone floating window) still app-hides cleanly.
            let outgoingHasParked = outgoing.contains { wid in
                guard let m = windows[wid] else { return false }
                return !hidesInSpace && !canAppHide(m.pid)
            }
            var forceParkPids = Set<pid_t>()
            if outgoingHasParked {
                for wid in outgoing {
                    if let m = windows[wid], m.floating, !unparkablePIDs.contains(m.pid) {
                        forceParkPids.insert(m.pid)
                    }
                }
            }
            let willAppHide = mayHideApps && outgoing.contains { wid in
                guard let m = windows[wid] else { return false }
                return !forceParkPids.contains(m.pid) && canAppHide(m.pid)
            }
            // Stage corner-park switches:
            // - Warm `moveOnly` fast path: if every incoming window needs zero `AXSize` and every
            //   incoming worker is warm (EUI lease valid, responsive), release all incoming unparks
            //   AND outgoing parks simultaneously inside the post-vblank golden runway (`[vbl+2.4..5.5ms]`)
            //   so every window latches in ONE single refresh (~10–14 ms, 0 wallpaper / 0 partial / 0 both).
            // - Cold / resizing path: 806-driven `SwitchStage` holds outgoing parks until `cid2 806`
            //   confirms incoming arrival (or 25 ms cap), then releases outgoing parks vblank-aligned.
            let useStage = !hidesInSpace && !incomingWids.isEmpty && outgoingHasParked && !willAppHide && unhidIncoming.isEmpty
            if useStage {
                let canSingleWave: Bool = {
                    // Single-app switches have zero partial-reveal risk under 806-driven 2-stage
                    // `SwitchStage` (0/25 wallpaper guaranteed); use Single-Wave for multi-app warm
                    // switches to land all incoming unparks & outgoing parks in one vblank.
                    guard incomingEntries.count >= 2,
                          let disp = displays.first(where: { $0.id == d }),
                          SkyLight.remainingToVBLNS(displayID: d) != nil else { return false }
                    var expectedTiles = tileFrames(disp, workspace: new)
                    if let z = zoomed[d], expectedTiles[z] != nil {
                        expectedTiles[z] = disp.visible.inset(by: config.outerGap).rounded
                    }
                    // Exclude same-app incoming-tiled + outgoing-floating (floating `park` queues
                    // on `priority` ahead of tiled `submit` on `pending`).
                    let outgoingFloatPids = Set(outgoing.compactMap { wid -> pid_t? in
                        guard let m = windows[wid], m.floating else { return nil }
                        return m.pid
                    })
                    for (wid, m) in incomingEntries {
                        guard let worker = workers[m.pid], worker.isWarmForSingleWave,
                              !SkyLight.isAppUnresponsive(pid: m.pid) else { return false }
                        if m.floating {
                            guard parkedFrames[wid] != nil else { return false }
                        } else {
                            if outgoingFloatPids.contains(m.pid) { return false }
                            guard let cur = shown[wid], let tgt = expectedTiles[wid] else { return false }
                            let exp = expectedRest(wid, asked: tgt) ?? tgt
                            guard abs(cur.width - exp.width) <= 1.0,
                                  abs(cur.height - exp.height) <= 1.0 else { return false }
                            // Confirm live WindowServer size matches `exp` (~20 µs via `cid2`) so
                            // externally resized or invalidated windows never skip `setSize`.
                            if let b = BorderFollower.shared.bounds(wid),
                               abs(b.width - exp.width) > 1.5 || abs(b.height - exp.height) > 1.5 {
                                return false
                            }
                        }
                    }
                    return true
                }()
                let st = SwitchStage(startedAt: commandAt > 0 ? commandAt : nowNS(), displayID: d, isWave: canSingleWave)
                switchStages[d] = st
                activeStage = st
                if verbose {
                    st.afterRelease { [weak self] why, count, ms in
                        DispatchQueue.main.async {
                            self?.log(String(format: "  switch stage %u: released (%@, %d park(s), +%.1f ms)", d, why, count, ms))
                        }
                    }
                }
                if !unhidIncoming.isEmpty {
                    st.expect()
                    WindowManager.appSwitch.afterSwitch { st.arrived() }
                }
            }

            hotMark("swPrep")
            layout([d], animated: false, stage: activeStage)                 // incoming tiled windows
            hotMark("layout")
            for (wid, m) in incomingEntries {
                preParkOrigin[wid] = nil
                if m.floating {
                    if unhidIncoming.contains(m.pid), parkedFrames[wid] == nil {
                        stateChanged()
                    } else {
                        unpark(wid, m, stage: activeStage)                   // incoming floating windows
                    }
                }
            }
            // Activate incoming app (or Finder on an empty workspace) BEFORE hiding outgoing apps
            // on the same serial `appSwitchQueue` so macOS never bounces focus when outgoing apps hide.
            if willAppHide || !unhidIncoming.isEmpty {
                let rem = set.lastFocused[new].flatMap { windows[$0].map { $0.display == d && $0.workspace == new } == true ? $0 : nil }
                let flt = windows.first { $0.value.display == d && $0.value.workspace == new && $0.value.floating }?.key
                if let next = target ?? rem ?? set.activeTree.windowIDs.first ?? flt, let nm = windows[next] {
                    WindowManager.appSwitch.activate(pid: nm.pid, wid: CGWindowID(next))
                } else if willAppHide {
                    focusDesktop()
                    activatedDesktop = true
                }
            }
            hotMark("inFloatAct")
            for wid in outgoing {
                let forcePark = windows[wid].map { forceParkPids.contains($0.pid) } ?? false
                hide(wid, forcePark: forcePark, stage: activeStage)
            }
            hotMark("hideOut")
            if hidesInSpace { flushSpaces() }          // hide and show now, not after what main has queued
            hotMark("flush")
            syncCompositorSpaces()
            hotMark("syncComp")
            let parkedOutgoing = outgoing.filter { wid in
                windows[wid].map { !spaceHidden.contains(wid) && !appHidden.contains($0.pid) } == true
            }
            if !parkedOutgoing.isEmpty { checkParkedExposure(parkedOutgoing) }
            // Turn newly needed covers ON synchronously before `commitBatch()` unhides incoming apps,
            // and wait for `afterSwitch` before fading outgoing covers OFF so parked slivers never flash
            // during the 10-20 ms show-before-hide wait.
            applyCovers(hideRemoved: false)
            let hidingApps = outgoing.contains { wid in windows[wid].map { appHidden.contains($0.pid) } == true }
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
        }
        stateChanged()
        hotMark("coversState")

        let remembered = set.lastFocused[new].flatMap { windows[$0].map { $0.display == d && $0.workspace == new } == true ? $0 : nil }
        let floatingHere = windows.first { $0.value.display == d && $0.value.workspace == new && $0.value.floating }?.key
        if let next = target ?? remembered ?? set.activeTree.windowIDs.first ?? floatingHere {
            // When hiding in a private Space or unhiding an app-hidden app, incoming windows already
            // kept their exact tiles: focus immediately without waiting behind slow AX queues.
            let nextPid = windows[next]?.pid ?? 0
            let wasUnhid = unhidIncoming.contains(nextPid)
            let keptFrames = hidesInSpace || wasUnhid
            if wasUnhid {
                // Defer bright border reveal until `appSwitch` orders the unhidden window in.
                borderPendingUnhide = next
                borderPendingUnhideGen &+= 1
                let targetWid = next
                let gen = borderPendingUnhideGen
                WindowManager.appSwitch.afterSwitch { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.borderPendingUnhide == targetWid, self.borderPendingUnhideGen == gen else { return }
                        self.borderPendingUnhide = nil
                        if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    guard let self, self.borderPendingUnhide == targetWid, self.borderPendingUnhideGen == gen else { return }
                    self.borderPendingUnhide = nil
                    if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                }
                focus(next, afterFrames: false, afterSwitch: true, glideBorder: false)
            } else if let st = activeStage {
                // Defer border reveal & focus activation until incoming unparks finish so one fast
                // incoming window doesn't raise over outgoing tiles while slower siblings arrive.
                borderPendingUnhide = next
                borderPendingUnhideGen &+= 1
                let targetWid = next
                let gen = borderPendingUnhideGen
                st.afterRelease { [weak self] _, _, _ in
                    DispatchQueue.main.async {
                        guard let self, self.borderPendingUnhide == targetWid, self.borderPendingUnhideGen == gen else { return }
                        self.borderPendingUnhide = nil
                        if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.030) { [weak self] in
                    guard let self, self.borderPendingUnhide == targetWid, self.borderPendingUnhideGen == gen else { return }
                    self.borderPendingUnhide = nil
                    if self.focused == targetWid { self.updateBorder(); self.applyBorder() }
                }
                focus(next, afterFrames: false, afterSwitch: false, glideBorder: false, deferWorkerTo: st)
            } else {
                borderPendingUnhide = nil
                focus(next, afterFrames: !keptFrames, afterSwitch: false, glideBorder: false)
            }
        } else {
            _ = WindowManager.appSwitch.nextFocusEpoch()
            borderPendingUnhide = nil
            focused = nil
            if !activatedDesktop { focusDesktop() }
        }
        if let st = activeStage {
            // Bounded 25 ms failsafe in case an incoming app is frozen; then drop main's hold.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                st.release("timeout")
                if self?.switchStages[d] === st { self?.switchStages[d] = nil }
            }
            st.afterRelease { [weak self] _, _, _ in
                DispatchQueue.main.async {
                    if self?.switchStages[d] === st { self?.switchStages[d] = nil }
                }
            }
            if st.isWave {
                st.armWave()
            } else {
                st.arrived()
            }
        }
        hotMark("focusStage")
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
            if usesWorkspaceSpaces, !(floatingOnTop && m.floating), !clippedTiles.contains(f) {
                SpaceHider.shared.assignToWorkspace([CGWindowID(f)], display: m.display, workspace: j, shown: false, borderSurface: border?.surface)
            }
            switchWorkspace(m.display, to: j, focus: f, backAndForth: false)
        } else {
            releaseSwitchStages([m.display], why: "moveFocused")
            WindowManager.appSwitch.beginBatch()
            parkCheckGen &+= 1
            // Suppress focus-driven workspace switches while `f` parks and `next` takes `AXMain`.
            suppressFollowUntil = nowNS() + 400_000_000
            set.lastFocused[j] = f
            let active = set.active
            let floatingHere = windows.first { $0.value.display == m.display && $0.value.workspace == active && $0.value.floating }?.key
            let next = set.lastFocused[active].flatMap { windows[$0].map { $0.display == m.display && $0.workspace == active } == true ? $0 : nil }
                ?? set.activeTree.windowIDs.first ?? floatingHere
            let willAppHide = mayHideApps && canAppHide(m.pid)
            if willAppHide {
                if let next, let nm = windows[next] {
                    WindowManager.appSwitch.activate(pid: nm.pid, wid: CGWindowID(next))
                } else {
                    focusDesktop()
                }
            }
            hide(f)
            if appHidden.contains(m.pid) {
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
            stateChanged()
            checkParkedExposure([f])
            layout([m.display])
            if let next { focus(next) } else { focused = nil; if !willAppHide { focusDesktop() } }
        }
        return "moved \(f) \(name(f)) to workspace \(j + 1)\(follow ? " and followed" : "")"
    }

    /// Hides a window via SpaceHider (macOS 26–27.2), `NSRunningApplication.hide()` when eligible
    /// (`hide_apps = true` or automatic unparkable-app fallback), or corner parking (`park`).
    func hide(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil, forcePark: Bool = false, stage: SwitchStage? = nil) {
        syncFastMoveTracks()
        guard let m = windows[wid] else { return }
        guard hidesInSpace else {
            if !forcePark, carry == nil, hideAppIfEligible(m.pid) { return }
            park(wid, carry: carry, stage: stage)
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
    func park(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil, urgentFirst: Bool = false,
              stage: SwitchStage? = nil, done: (@Sendable () -> Void)? = nil) {
        guard let m = windows[wid], let d = displays.first(where: { $0.id == m.display }) else { done?(); return }
        // Avoid synchronous `@MainActor` `BorderFollower.bounds` IPC when frame is already cached.
        let cachedRect: Rect? = m.floating
            ? (BorderFollower.shared.cachedFloatingFrame(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) } ?? shown[wid])
            : (actualFrames[wid] ?? lastFrames[wid] ?? shown[wid])
        if preParkOrigin[wid] == nil {
            preParkOrigin[wid] = cachedRect?.cg.origin ?? BorderFollower.shared.bounds(wid)?.origin
        }
        syncFastMoveTracks()
        anims[wid] = nil
        lastFrames[wid] = nil
        actualFrames[wid] = nil
        overlapCache[m.display] = nil
        if m.floating {
            let pid = m.pid
            let others = displays.filter { $0.id != d.id }.map(\.frame)
            let dispFrame = d.frame
            guard let worker = workers[pid] else { done?(); return }
            let sendFloat: @Sendable () -> Void = { [weak self] in
                worker.park(wid, display: dispFrame, others: others,
                            carry: carry, urgentFirst: urgentFirst, remembered: { [weak self] r in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.parkedFrames[wid] = .init(x: r.x, y: r.y, width: r.width, height: r.height, pid: pid)
                        self.save()                                      // now, not 0.5 s later
                    }
                }, done: done)
            }
            if let stage { stage.addPark(wid, sendFloat) } else { sendFloat() }
            return
        }
        let size = cachedRect ?? BorderFollower.shared.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
            ?? openedAt[wid] ?? Rect(x: 0, y: 0, width: 800, height: 600)
        let rect = WindowManager.parkRect(display: d.frame, width: size.width, height: size.height,
                                          others: displays.filter { $0.id != d.id }.map(\.frame))
        shown[wid] = rect
        guard let worker = workers[m.pid] else { done?(); return }
        let dispID = d.id
        let isVerbose = verbose
        let since = commandAt
        let appName = worker.name
        // Move-only AX write (~0.36 ms) tagged `isPark: true` so `applyFrames` ALWAYS executes
        // incoming unparks before outgoing parks (eliminating split-app wallpaper flashes).
        let sendTile: @Sendable () -> Void = { [weak self] in
            if done != nil || isVerbose {
                worker.submit([(wid, rect)], final: false, moveOnly: true, isPark: true, parkDisplay: dispID) { ns, _ in
                    done?()
                    if isVerbose {
                        let end = nowNS()
                        DispatchQueue.main.async {
                            let ms = { (t: UInt64) in Double(Int64(bitPattern: t &- since)) / 1e6 }
                            self?.log(String(format: "  parked %u %@ in %.1f ms (AX +%.1f..+%.1f ms)",
                                             wid, appName, Double(ns) / 1e6, ms(end &- ns), ms(end)))
                        }
                    }
                }
            } else {
                worker.submit([(wid, rect)], final: false, moveOnly: true, isPark: true, parkDisplay: dispID)
            }
        }
        if let stage { stage.addPark(wid, sendTile) } else { sendTile() }
    }

    /// Bottom-right corner of `display`, or bottom-left if that overlaps other
    /// displays less (breaking vertical ties by preferring the outer edge so parked
    /// windows never hang underneath an adjacent display's X span).
    nonisolated static func parkRect(display: Rect, width: Double, height: Double, others: [Rect]) -> Rect {
        let candidates = [Rect(x: display.maxX - 1, y: display.maxY - 1, width: width, height: height),
                          Rect(x: display.x - width + 1, y: display.maxY - 1, width: width, height: height)]
        func overlap(_ r: Rect) -> Double {
            others.reduce(0) { acc, o in
                let w = max(0, min(r.maxX, o.maxX) - max(r.x, o.x)), h = max(0, min(r.maxY, o.maxY) - max(r.y, o.y))
                return acc + w * h
            }
        }
        func horizOverlap(_ r: Rect) -> Double {
            others.reduce(0) { acc, o in acc + max(0, min(r.maxX, o.maxX) - max(r.x, o.x)) }
        }
        return candidates.min {
            let a = overlap($0), b = overlap($1)
            return a != b ? a < b : horizOverlap($0) < horizOverlap($1)
        } ?? candidates[0]
    }

    func leftCorner(_ d: Display) -> Bool {
        let others = displays.filter { $0.id != d.id }.map(\.frame)
        return WindowManager.parkRect(display: d.frame, width: 800, height: 600, others: others).x < d.frame.x
    }

    /// True only when `b` is tucked at the bottom corner of `d` AND leaves at most
    /// `ParkingCovers.stripWidth` horizontally visible on EVERY connected display (preventing
    /// windows relocated onto another display after wake/replug from being treated as parked).
    nonisolated static func isCornerParked(_ b: CGRect, on d: Display, all displays: [Display]) -> Bool {
        guard b.minY >= d.frame.maxY - ParkingCovers.maxStripHeight, b.minY <= d.frame.maxY + 2 else { return false }
        let ownVisW = max(0, min(b.maxX, d.frame.maxX) - max(b.minX, d.frame.x))
        guard ownVisW > 0 && ownVisW <= ParkingCovers.stripWidth else { return false }
        for other in displays where other.id != d.id {
            let visH = min(b.maxY, other.frame.maxY) - max(b.minY, other.frame.y)
            guard visH > 0 else { continue }
            let visW = max(0, min(b.maxX, other.frame.maxX) - max(b.minX, other.frame.x))
            if visW > ParkingCovers.stripWidth { return false }
        }
        return true
    }

    /// Shows the sliver covers where windows are parked, after the command.
    func updateCovers() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.applyCovers(hideRemoved: self.coverClearGen == 0)
        }
    }

    func applyCovers(hideRemoved: Bool = true) {
        let allDisplays = displays
        var parked: [CGDirectDisplayID: Double] = [:]
        for (wid, m) in windows where !spaceHidden.contains(wid) && !appHidden.contains(m.pid) && !isShowing(m) {
            if usesScratchpadAnimation && m.workspace == WindowManager.scratchpad { continue }
            if usesWorkspaceSpaces, m.workspace != WindowManager.scratchpad,
               !(floatingOnTop && m.floating), !clippedTiles.contains(wid) { continue }
            let needed = max(ParkingCovers.stripHeight, parkedStripHeight[m.display] ?? ParkingCovers.stripHeight)
            parked[m.display] = max(parked[m.display] ?? 0, needed)
        }
        covers.update(displays: allDisplays, parked: parked, hideRemoved: hideRemoved) { [unowned self] d in self.leftCorner(d) }
    }

    /// Re-parks corner-parked windows that macOS pushed back into view (e.g. during lock-screen wake).
    func reparkExposed(_ wids: [WindowID]) {
        let allDisplays = displays
        let checks: [(WindowID, Display)] = wids.compactMap { wid in
            guard let m = windows[wid], !spaceHidden.contains(wid), !appHidden.contains(m.pid),
                  !isShowing(m), let d = allDisplays.first(where: { $0.id == m.display }) else { return nil }
            return (wid, d)
        }
        guard !checks.isEmpty else { return }
        WindowManager.listQueue.async { [weak self] in
            var exposed: [WindowID] = []
            var stripUpdates: [CGDirectDisplayID: Double] = [:]
            for (wid, d) in checks {
                guard let b = SkyLight.bounds(wid) else { continue }
                if WindowManager.isCornerParked(b, on: d, all: allDisplays) {
                    let clampedH = d.frame.maxY - b.minY
                    if clampedH > 0 && clampedH <= ParkingCovers.maxStripHeight {
                        stripUpdates[d.id] = max(stripUpdates[d.id] ?? 0, clampedH + 4)
                    }
                } else {
                    exposed.append(wid)
                }
            }
            guard !exposed.isEmpty || !stripUpdates.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                var stripGrew = false
                for (did, h) in stripUpdates where h > (self.parkedStripHeight[did] ?? ParkingCovers.stripHeight) {
                    self.parkedStripHeight[did] = h
                    stripGrew = true
                }
                var reparked = false
                for wid in exposed {
                    guard let m = self.windows[wid], !self.spaceHidden.contains(wid),
                          !self.appHidden.contains(m.pid), !self.isShowing(m) else { continue }
                    self.park(wid)
                    reparked = true
                }
                if reparked || stripGrew { self.updateCovers() }
            }
        }
    }

    /// Shared post-wake / post-display-change settle pass: reschedules if another display event
    /// extended `settleUntil`, then rescans workers and re-parks any exposed corner-parked windows.
    func scheduleDisplaySettle(logRescan: Bool) {
        displaySettleGen &+= 1
        let gen = displaySettleGen
        let now = nowNS()
        let remainingSec = settleUntil > now ? Double(settleUntil &- now) / 1e9 : 0
        let delay = max(0.2, remainingSec + 0.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.displaySettleGen == gen else { return }
            WindowEventMonitor.shared.setScreenUnreliable(self.screenUnreliable)
            if self.screenUnreliable {
                if !self.screenAsleep && !self.locked && nowNS() < self.settleUntil {
                    self.scheduleDisplaySettle(logRescan: logRescan)
                }
                return
            }
            self.desktopMayBeBack()
            self.syncTrackpadGestures()
            if logRescan { self.log("screen back: rescanning all apps") }
            for pid in self.workers.keys { self.scheduleRescan(pid) }
            // Re-apply tiles to showing windows after display churn / unlock: AX writes sent while
            // locked or mid-clamshell wake are often ignored by apps while stamping `lastApplied`,
            // leaving windows scaled to a departing display until the user leaves and returns.
            self.retileShowingIfOffTarget(forceAll: true)
            let parkedWids = self.windows.filter {
                !self.spaceHidden.contains($0.key) && !self.appHidden.contains($0.value.pid)
                    && !self.isShowing($0.value) && $0.value.workspace != WindowManager.scratchpad
            }.map(\.key)
            if !parkedWids.isEmpty { self.reparkExposed(parkedWids) }
            self.refreshBorderOrder()   // lock/sleep cancelled order timers: always re-establish border z-order
        }
    }

    /// Checks newly parked windows for exposure (`attempt == 1` re-parks exposed windows even if a
    /// newer switch happened; `attempt == 2` falls back to app hiding ONLY when the window moved
    /// from its pre-park origin, repeatedly clamped to the same exposed bounds on its own display
    /// across both checks on the same switch generation while responsive and settled, leaving busy/
    /// frozen apps and multi-monitor spill layouts untouched). Also updates dynamic cover heights.
    func checkParkedExposure(_ wids: [WindowID], attempt: Int = 1, gen: UInt64? = nil,
                             firstBounds: [WindowID: CGRect] = [:], settleRetries: Int = 0) {
        let checkGen = gen ?? parkCheckGen
        let delay = attempt == 1 ? 0.30 : 0.35
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // `screenUnreliable` includes `settleUntil`: never drop exposure checks on settle — reschedule below.
            guard !self.screenAsleep, !self.locked else { return }
            guard nowNS() > self.settleUntil else {
                self.applyCovers(hideRemoved: self.coverClearGen == 0)
                if settleRetries < 20 {
                    self.checkParkedExposure(wids, attempt: attempt, gen: checkGen,
                                             firstBounds: firstBounds, settleRetries: settleRetries + 1)
                }
                return
            }
            let allDisplays = self.displays
            let checks: [(WindowID, pid_t, String, Display, CGPoint?, CGRect?)] = wids.compactMap { wid in
                guard let m = self.windows[wid], !self.spaceHidden.contains(wid), !self.appHidden.contains(m.pid),
                      !self.isShowing(m),
                      let d = allDisplays.first(where: { $0.id == m.display }) else { return nil }
                return (wid, m.pid, self.name(wid), d, self.preParkOrigin[wid], firstBounds[wid])
            }
            guard !checks.isEmpty else {
                self.applyCovers(hideRemoved: self.coverClearGen == 0)
                return
            }
            WindowManager.listQueue.async { [weak self] in
                var exposed: [(wid: WindowID, pid: pid_t, appName: String, visW: Int, bounds: CGRect, clampedOnOwn: Bool)] = []
                var stripUpdates: [CGDirectDisplayID: Double] = [:]
                for (wid, pid, appName, d, preOrigin, prevBounds) in checks {
                    guard let b = SkyLight.bounds(wid) else { continue }
                    if WindowManager.isCornerParked(b, on: d, all: allDisplays) {
                        let clampedH = d.frame.maxY - b.minY
                        if clampedH > 0 && clampedH <= ParkingCovers.maxStripHeight {
                            stripUpdates[d.id] = max(stripUpdates[d.id] ?? 0, clampedH + 4)
                        }
                    } else {
                        let ownVisW = max(0, min(b.maxX, d.frame.maxX) - max(b.minX, d.frame.x))
                        let responsive = !SkyLight.isAppUnresponsive(pid: pid)
                        let movedFromTile = preOrigin.map { hypot(b.minX - $0.x, b.minY - $0.y) > 20 } ?? false
                        let repeatedClamp = prevBounds.map { abs(b.minX - $0.minX) <= 2 && abs(b.minY - $0.minY) <= 2 } ?? false
                        let clampedOnOwn = responsive && ownVisW > ParkingCovers.stripWidth && movedFromTile && repeatedClamp
                        exposed.append((wid, pid, appName, Int(ownVisW), b, clampedOnOwn))
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    for (did, h) in stripUpdates where h > (self.parkedStripHeight[did] ?? ParkingCovers.stripHeight) {
                        self.parkedStripHeight[did] = h
                    }
                    guard !self.screenAsleep, !self.locked else {
                        self.applyCovers(hideRemoved: self.coverClearGen == 0)
                        return
                    }
                    guard nowNS() > self.settleUntil else {
                        self.applyCovers(hideRemoved: self.coverClearGen == 0)
                        if settleRetries < 20 {
                            self.checkParkedExposure(wids, attempt: attempt, gen: checkGen,
                                                     firstBounds: firstBounds, settleRetries: settleRetries + 1)
                        }
                        return
                    }
                    let live = exposed.filter { item in
                        guard let m = self.windows[item.wid], m.pid == item.pid else { return false }
                        return !self.spaceHidden.contains(item.wid) && !self.appHidden.contains(item.pid) && !self.isShowing(m)
                    }
                    if live.isEmpty {
                        self.applyCovers(hideRemoved: self.coverClearGen == 0)
                        return
                    }
                    let sameGen = (self.parkCheckGen == checkGen)
                    if attempt == 1 || !sameGen {
                        var retryWids: [WindowID] = []
                        var nextBounds: [WindowID: CGRect] = [:]
                        for item in live {
                            self.park(item.wid)
                            retryWids.append(item.wid)
                            nextBounds[item.wid] = item.bounds
                        }
                        self.applyCovers(hideRemoved: self.coverClearGen == 0)
                        // If a newer switch bumped `parkCheckGen`, restart verification at attempt 1
                        // under the new generation so rapid 1→2→3 switches still re-park without falsely marking.
                        if sameGen {
                            self.checkParkedExposure(retryWids, attempt: 2, gen: checkGen, firstBounds: nextBounds)
                        } else {
                            self.checkParkedExposure(retryWids, attempt: 1, gen: self.parkCheckGen)
                        }
                        return
                    }
                    var hidAny = false
                    var triedFallback = Set<pid_t>()
                    for item in live {
                        if item.clampedOnOwn && !self.hidesInSpace {
                            self.unparkablePIDs.insert(item.pid)
                            if triedFallback.insert(item.pid).inserted {
                                if self.canAppHide(item.pid) {
                                    WindowManager.appSwitch.beginBatch()
                                    if self.activeAppPID == item.pid || SkyLight.isFrontProcess(item.pid) {
                                        if let f = self.focused, let fm = self.windows[f], fm.pid != item.pid {
                                            WindowManager.appSwitch.activate(pid: fm.pid, wid: CGWindowID(f))
                                        } else if self.focused == nil {
                                            self.focusDesktop()
                                        }
                                    }
                                    let hid = self.hideAppIfEligible(item.pid)
                                    WindowManager.appSwitch.commitBatch()
                                    if hid {
                                        hidAny = true
                                        self.log("  parked window \(item.wid) \(item.appName) clamped to \(item.visW) px — falling back to app hiding")
                                    } else {
                                        self.log("  parked window \(item.wid) \(item.appName) still shows \(item.visW) px — more than the cover hides")
                                    }
                                } else {
                                    self.log("  parked window \(item.wid) \(item.appName) still shows \(item.visW) px — more than the cover hides")
                                }
                            }
                        } else {
                            self.log("  parked window \(item.wid) \(item.appName) still shows \(item.visW) px — retrying park")
                            self.park(item.wid)
                        }
                    }
                    if hidAny {
                        self.coverClearGen &+= 1
                        let cgen = self.coverClearGen
                        WindowManager.appSwitch.afterSwitch { [weak self] in
                            DispatchQueue.main.async {
                                guard let self, self.coverClearGen == cgen else { return }
                                self.coverClearGen = 0
                                self.applyCovers(hideRemoved: true)
                            }
                        }
                    } else {
                        self.applyCovers(hideRemoved: self.coverClearGen == 0)
                    }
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
        refreshBar()
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.savePending = false
            self.save()
        }
    }

    func refreshBar() {
        guard !barPending else { return }
        barPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.barPending = false
            self.onBarChanged?(self.barState())
        }
    }

    /// What the menu bar shows: each display's own workspaces via native menu bar replicants
    /// (`multi_display = "per_display"`, default), or only the display in use (`"focused"`).
    func barState() -> StatusBar.State {
        let focusedD = commandDisplay()
        let wsCount = spaces.values.map(\.count).min() ?? config.workspaceCount
        let persistent = min(config.menuBarPersistent, wsCount)
        let free = Array(0..<persistent)
        let away = Set(displays.map(\.id).filter { awayOn($0) })
        func group(_ d: CGDirectDisplayID) -> StatusBar.Group {
            var occupied = Set<Int>()
            if let set = spaces[d] {
                for i in 0..<set.count where !set.isEmpty(i) { occupied.insert(i) }
            }
            for m in windows.values where m.workspace >= 0 && m.display == d { occupied.insert(m.workspace) }
            let active = spaces[d]?.active ?? 0
            return .init(display: d, name: WindowManager.displayName(d) ?? "display \(d)",
                         workspaces: occupied.union(free).union([active]).sorted(), occupied: occupied,
                         active: active, focused: d == focusedD)
        }
        let byPlace = displays.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }.map(\.id)
        if byPlace.count > 1, config.menuBarDisplays == .perDisplay {
            return .init(groups: byPlace.map(group), perDisplay: true, away: away)
        }
        guard let d = focusedD else { return .init(groups: [], perDisplay: false, away: away) }
        return .init(groups: [group(d)], perDisplay: false, away: away)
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
        var restoredModeSpaces: [CGDirectDisplayID: Set<Int>] = [:]
        for (key, saved) in restored.layouts ?? [:] {
            guard let savedID = CGDirectDisplayID(key),
                  let id = resolveRestoredDisplay(savedID), let set = spaces[id] else { continue }
            for (i, w) in saved.enumerated() where i < set.count {
                set.trees[i].restore(w.tree)
                let keep = Set(set.trees[i].windowIDs.filter { alive($0) && !expected.contains($0) })
                stale += set.trees[i].windowIDs.count - keep.count
                set.trees[i].prune(keeping: keep)
                set.modes[i] = w.mode
                set.masterRatio[i] = w.masterRatio
                restoredModeSpaces[id, default: []].insert(i)
                expected.formUnion(set.trees[i].windowIDs)
            }
        }
        for (key, m) in restored.minSizes ?? [:] { if let wid = WindowID(key), alive(wid) { minSizes[wid] = m } }
        appMinSizes = restored.appMinSizes ?? [:]
        for (key, h) in restored.fullscreen ?? [:] where NSRunningApplication(processIdentifier: h.pid) != nil {
            if let wid = WindowID(key) {
                let d = resolveRestoredDisplay(h.display) ?? h.display
                fullscreenHome[wid] = (d, h.workspace, h.spot, h.pid)
            }
        }
        for (id, set) in spaces {
            let restoredSet = restoredModeSpaces[id] ?? []
            for (i, mode) in config.workspaceLayouts where i < set.count && !restoredSet.contains(i) {
                set.modes[i] = mode
            }
        }
        if stale > 0 { log("ignored \(stale) saved tile(s) of processes no longer running") }
        guard !expected.isEmpty else { return }
        log("restored the layout of \(expected.count) window(s)")
        pruneRestored(expected, tries: 8)
    }

    /// Drops restored tiles whose windows no longer exist on the WindowServer; checks off-main
    /// using `existingWindowIDs()` so off-workspace / slow-restoring windows survive until `restoreGrace`.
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
            WindowManager.listQueue.async { [weak self] in
                let existing = WindowManager.existingWindowIDs()
                DispatchQueue.main.async {
                    guard let self else { return }
                    let liveMissing = missing.filter { self.windows[$0] == nil && self.placeInTrees($0) != nil }
                    guard !liveMissing.isEmpty else { return }
                    let gone = tries > 1 ? liveMissing.filter { !existing.contains($0) } : liveMissing
                    for w in gone {
                        for set in self.spaces.values { for tree in set.trees where tree.contains(w) { tree.remove(w) } }
                        self.minSizes[w] = nil
                    }
                    if !gone.isEmpty {
                        self.log("dropped \(gone.count) window(s) from the restored layout (closed meanwhile)")
                        self.layoutAll()
                        self.stateChanged()
                    }
                    let waiting = liveMissing.subtracting(gone)
                    if !waiting.isEmpty { self.pruneRestored(waiting, tries: tries - 1) }
                }
            }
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
            s.windows[key] = place
        }
        for (wid, m) in windows {
            s.windows[String(wid)] = .init(display: m.display, workspace: m.workspace, pid: m.pid, floating: m.floating ? true : nil)
        }
        for (d, set) in spaces { s.active[String(d)] = set.active }
        var uuids: [String: String] = starting ? (restored.displayUUIDs ?? [:]) : [:]
        for d in displays { uuids[String(d.id)] = displayKey(d.id) }
        s.displayUUIDs = uuids.isEmpty ? nil : uuids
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
        _ = WindowManager.appSwitch.nextFocusEpoch()
        clearExpectedFront()
        // Nothing to focus: activate Finder off-main so typing can't reach a parked/hidden window.
        var finderPid = cachedFinderPID
        if finderPid == 0 || (workers[finderPid] == nil && NSRunningApplication(processIdentifier: finderPid)?.isTerminated != false) {
            finderPid = workers.values.first { $0.bundleID == "com.apple.finder" }?.pid
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
                ?? 0
            cachedFinderPID = finderPid
        }
        if finderPid != 0 {
            // Always enqueue Finder activation on `appSwitch` (don't skip based on `activeAppPID`,
            // which can still be stale `finderPid` during a rapid `empty → app → empty` switch).
            WindowManager.appSwitch.activate(pid: finderPid, wid: 0)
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
    func unpark(_ wid: WindowID, _ m: Managed, carry: (@Sendable (Rect) -> Rect)? = nil, stage: SwitchStage? = nil) {
        preParkOrigin[wid] = nil
        if revealFromSpace(wid) { stateChanged(); return }      // its frame is where it was (carried while hidden)
        if let pf = parkedFrames[wid] {
            let expected = carry?(Rect(x: pf.x, y: pf.y, width: pf.width, height: pf.height))
                ?? Rect(x: pf.x, y: pf.y, width: pf.width, height: pf.height)
            shown[wid] = expected
            BorderFollower.shared.seedFloatingFrame(wid, expected.cg)
            landingSince[wid] = nowNS()
        }
        guard let worker = workers[m.pid] else { return }
        let sendUnpark: @Sendable () -> Void = { [weak self] in
            worker.unpark(wid, carry: carry) { [weak self] restored in
                if let stage, !stage.isWave {
                    if let restored {
                        WindowManager.confirmStageArrival([(wid, restored)], stage: stage)
                    } else {
                        stage.arrived()
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.parkedFrames[wid] = nil
                    self.landingSince[wid] = nil
                    if let restored {
                        self.shown[wid] = restored
                        BorderFollower.shared.seedFloatingFrame(wid, restored.cg)
                        if self.focused == wid { self.updateBorder(); self.applyBorder() }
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
                            if self.focused == wid { self.updateBorder(); self.applyBorder() }
                            self.stateChanged()
                        }
                    }
                }
            }
        }
        if let stage, stage.isWave {
            stage.addUnpark(sendUnpark)
        } else {
            stage?.expect()
            sendUnpark()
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
    func restoreAndExit(exitCode: Int32 = 0) -> Never {
        displayLink.stop()
        releaseSwitchStages(why: "exit", dropping: Set(windows.keys))
        wsTransitions.removeAll()
        cancelBorderGlide()
        TrackpadGestures.shared.stop()
        NativeDimmer.shared.restoreAll(sync: true)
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
        let dimsToClose = Array(dimOverlays.values) + dimPool
        dimOverlays = [:]
        dimPool.removeAll()
        for b in inactiveBorderPool { b.close() }
        inactiveBorderPool.removeAll()
        if !dimsToClose.isEmpty {
            Workgroup.syncWorkloop(WindowManager.dimQueue) { for d in dimsToClose { d.close() } }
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
            }, borderSurface: border?.surface, destroySpaces: false)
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
        exit(exitCode)
    }
}

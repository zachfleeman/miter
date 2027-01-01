import AppKit
import ApplicationServices
import LayoutCore
import ConfigText

extension WindowManager {
    // MARK: Layout

    /// `instantFor`: this app's windows skip animation, keeping its main thread
    /// free for the new window it's opening. `stage`: optional 2-stage switch barrier tracking
    /// incoming arrivals before outgoing corner parks are released.
    func layout(_ which: Set<CGDirectDisplayID>, instantFor instantApp: String? = nil, animated: Bool = true, stage: SwitchStage? = nil) {
        syncFastMoveTracks()
        if stage == nil { releaseSwitchStages(which, why: "layout") }
        floatingCache = nil
        overlapCache.removeAll()
        guard !which.isEmpty else { return }
        if hidesInSpace, !spaceHidden.isEmpty {
            for wid in spaceHidden where windows[wid].map({ which.contains($0.display) && isShowing($0) }) == true {
                revealFromSpace(wid)
            }
        }
        var perApp: [pid_t: [(WindowID, Rect)]] = [:]
        // Count how many windows per app will resize in this layout so multi-window same-app
        // serialization (`N * resizeCostEMA`) is factored into the live-Hz slow-resize threshold.
        var resizingPerApp: [pid_t: Int] = [:]
        var displayFrames: [(Display, [WindowID: Rect])] = []
        for d in displays where which.contains(d.id) {
            guard trees[d.id] != nil else { continue }
            var frames = tileFrames(d)
            if let z = zoomed[d.id], frames[z] != nil {
                frames[z] = d.visible.inset(by: config.outerGap).rounded
            }
            displayFrames.append((d, frames))
            for (wid, rect) in frames {
                guard let pid = windows[wid]?.pid, let from = shown[wid],
                      abs(from.width - rect.width) > 0.5 || abs(from.height - rect.height) > 0.5 else { continue }
                resizingPerApp[pid, default: 0] += 1
            }
        }
        let layoutNow = nowNS()
        // Capture pre-layout frames BEFORE mutating `lastFrames` so grower-first `areaDelta` is live.
        let prevFrames = lastFrames
        let animDisp = displayFrames.first?.0.id ?? activeAnimationDisplayID()
        let (present0, intervalNS) = nextPresent(for: animDisp)
        let animOriginNS = present0 > intervalNS ? (present0 &- intervalNS) : layoutNow
        let slowThresholdMs = min(14.0, max(5.0, (Double(intervalNS) / 1e6) * 0.85))
        for (disp, frames) in displayFrames {
            for (wid, rect) in frames {
                guard let pid = windows[wid]?.pid else { continue }   // placeholder slot
                if lastFrames[wid] != rect {
                    actualFrames[wid] = expectedRest(wid, asked: rect)   // the worker reports where it lands
                    framedAt[wid] = layoutNow
                }
                if dragging.contains(wid) { lastFrames[wid] = rect; continue }   // don't fight the user
                lastFrames[wid] = rect
                if anims[wid]?.to == rect { continue }   // already heading there
                // New windows go straight into their tile.
                let isNew = openedAt[wid] != nil
                let instant = instantApp != nil && workers[pid]?.bundleID == instantApp
                let inAnimSpace = SpaceHider.shared.isTransforming(CGWindowID(wid))
                if animated, config.animate, config.animationDuration > 0, !isNew, !instant, var from = shown[wid], from != rect {
                    let resizing = abs(from.width - rect.width) > 0.5 || abs(from.height - rect.height) > 0.5
                    let existing = anims[wid]
                    let landingInFlight = existing == nil && inAnimSpace
                    let makeSpring: (Rect, Rect) -> SpringRect? = { f, t in
                        guard self.effectiveSpring != nil else { return nil }
                        if var sp = existing?.spring { sp.retarget(to: t); return sp }
                        return SpringRect(from: f, to: t)
                    }
                    // Preserve an already-running spring's `lastStepNS` so mid-flight `layout()` doesn't double-step.
                    let stepAnchorNS = existing?.spring != nil ? (existing?.lastStepNS ?? animOriginNS) : animOriginNS
                    if usesGPUTranslations, !resizing, !landingInFlight, !clippedTiles.contains(wid), windows[wid]?.floating == false {
                        // Pure GPU translation (sx = sy = 1, zero text stretch) with focused border
                        // placed inside the same Space for 0.000 ms hardware lockstep!
                        let bWid: UInt32 = (wid == focused) ? (border?.windowID ?? 0) : 0
                        let bFrom: UInt64 = (bWid != 0) ? (border?.surface?.trackedSpace ?? borderSpace(for: wid)) : 0
                        let sid = SpaceHider.shared.beginTransform(CGWindowID(wid), level: 0, includeBorder: bWid, borderFromSpace: bFrom)
                        if sid != 0 {
                            if bWid != 0 { border?.surface?.syncSpace(sid); BorderFollower.shared.setPaused(true) }
                            let orig = existing?.realFrom ?? SkyLight.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) } ?? from
                            anims[wid] = Anim(from: from, to: rect, start: animOriginNS, lastStepNS: stepAnchorNS, pid: pid,
                                              mode: .gpuTranslate, realFrom: orig, spring: makeSpring(from, rect), borderInSpace: bWid != 0)
                        } else {
                            anims[wid] = Anim(from: from, to: rect, start: animOriginNS, lastStepNS: stepAnchorNS, pid: pid,
                                              spring: makeSpring(from, rect), moveOnly: true)
                        }
                    } else {
                        let ema = workers[pid]?.resizeCostMs ?? 0
                        let batchCost = Double(max(1, resizingPerApp[pid] ?? 1)) * (ema > 0 ? ema : 4.0)
                        if resizing, !config.animateResizes || batchCost > slowThresholdMs {
                            // Slow resizer (or animate_resizes = false): resize once; animate only the position.
                            // Clamp `from`'s origin into the display's visible area so unequal swaps never clamp.
                            let rightFixed = abs((from.x + from.width) - (rect.x + rect.width)) < 1
                            let bottomFixed = abs((from.y + from.height) - (rect.y + rect.height)) < 1
                            var fx = rightFixed ? rect.x : from.x
                            var fy = bottomFixed ? rect.y : from.y
                            let vis = disp.visible
                            fx = min(max(fx, vis.x), max(vis.x, vis.maxX - rect.width))
                            fy = min(max(fy, vis.y), max(vis.y, vis.maxY - rect.height))
                            from = Rect(x: fx, y: fy, width: rect.width, height: rect.height)
                        }
                        if from == rect {
                            anims[wid] = nil
                            if existing?.isCompositor == true || inAnimSpace { finishCompositorTransform(wid) }
                            shown[wid] = rect
                            perApp[pid, default: []].append((wid, rect))
                        } else if usesGPUTranslations, !landingInFlight, resizing, abs(from.width - rect.width) <= 0.5, abs(from.height - rect.height) <= 0.5,
                                  !clippedTiles.contains(wid), windows[wid]?.floating == false {
                            // Slow resizer's single up-front resize + 120 Hz GPU translation slide!
                            shown[wid] = from
                            workers[pid]?.submit([(wid, from)], final: false)
                            let bWid: UInt32 = (wid == focused) ? (border?.windowID ?? 0) : 0
                            let bFrom: UInt64 = (bWid != 0) ? (border?.surface?.trackedSpace ?? borderSpace(for: wid)) : 0
                            let sid = SpaceHider.shared.beginTransform(CGWindowID(wid), level: 0, includeBorder: bWid, borderFromSpace: bFrom)
                            if sid != 0 {
                                if bWid != 0 { border?.surface?.syncSpace(sid); BorderFollower.shared.setPaused(true) }
                                anims[wid] = Anim(from: from, to: rect, start: animOriginNS, lastStepNS: stepAnchorNS, pid: pid,
                                                  mode: .gpuTranslate, realFrom: from, spring: makeSpring(from, rect), borderInSpace: bWid != 0)
                            } else {
                                anims[wid] = Anim(from: from, to: rect, start: animOriginNS, lastStepNS: stepAnchorNS, pid: pid,
                                                  spring: makeSpring(from, rect), moveOnly: true)
                            }
                        } else {
                            // Crisp 1:1 native AX reflow (zero text stretch) + CAFenceHandle-fenced GPU border!
                            let pureMove = abs(from.width - rect.width) <= 0.5 && abs(from.height - rect.height) <= 0.5
                            anims[wid] = Anim(from: from, to: rect, start: animOriginNS, lastStepNS: stepAnchorNS, pid: pid,
                                              spring: makeSpring(from, rect), moveOnly: pureMove)
                            if existing?.isCompositor == true || inAnimSpace { finishCompositorTransform(wid) }
                            if resizing, pureMove {
                                shown[wid] = from
                                workers[pid]?.submit([(wid, from)], final: false)   // the one resize, now
                            }
                        }
                    }
                } else {
                    let wasComp = anims[wid]?.isCompositor == true || inAnimSpace
                    anims[wid] = nil
                    if wasComp { finishCompositorTransform(wid) }
                    shown[wid] = rect
                    perApp[pid, default: []].append((wid, rect))
                }
                openedAt[wid] = nil
            }
        }
        BorderFollower.shared.setAnimating(Set(anims.keys))
        updateWatched()
        // Slow-first cross-app dispatch (landprobe B: 20% → 52% same-refresh landings, spread
        // 7.31 → 4.28 ms), tie-breaking growers before shrinkers so brief gaps overlap rather than
        // exposing wallpaper.
        let orderedApps = perApp.sorted { a, b in
            let costA = (workers[a.key]?.resizeCostMs ?? 4.0) * Double(max(1, resizingPerApp[a.key] ?? 1))
            let costB = (workers[b.key]?.resizeCostMs ?? 4.0) * Double(max(1, resizingPerApp[b.key] ?? 1))
            if abs(costA - costB) > 1.0 { return costA > costB }
            func areaDelta(_ batch: [(WindowID, Rect)]) -> Double {
                batch.reduce(0.0) { acc, item in
                    let prev = prevFrames[item.0].map { $0.width * $0.height } ?? 0
                    return acc + (item.1.width * item.1.height - prev)
                }
            }
            return areaDelta(a.value) > areaDelta(b.value)
        }
        for (pid, batch) in orderedApps {
            guard let worker = workers[pid] else { continue }
            let name = worker.name
            let count = batch.count
            for (wid, _) in batch { landingSince[wid] = layoutNow }
            let since = commandAt
            let pendingBorderItem = borderPendingLanding.flatMap { pw in batch.first { $0.0 == pw } }
            if let waveStage = stage, waveStage.isWave {
                let isVerbose = verbose
                let expectedBatch = batch
                waveStage.addUnpark { [weak self] in
                    if isVerbose || pendingBorderItem != nil {
                        worker.submit(expectedBatch, final: true, moveOnly: true) { ns, _ in
                            let end = nowNS()
                            let borderReady: Bool = {
                                guard let (pw, target) = pendingBorderItem else { return false }
                                guard let b = SkyLight.bounds(pw) else { return true }
                                return abs(b.minX - target.x) <= 6 && abs(b.minY - target.y) <= 6
                                    && abs(b.width - target.width) <= 24 && abs(b.height - target.height) <= 24
                            }()
                            DispatchQueue.main.async {
                                guard let self else { return }
                                if isVerbose {
                                    let ms = { (t: UInt64) in Double(Int64(bitPattern: t &- since)) / 1e6 }
                                    self.log(String(format: "  applied %d frame(s) to %@ in %.1f ms (wave AX +%.1f..+%.1f ms)",
                                                     count, name, Double(ns) / 1e6, ms(end - ns), ms(end)))
                                }
                                if borderReady, let (pw, _) = pendingBorderItem, self.borderPendingLanding == pw {
                                    self.borderPendingLanding = nil
                                    self.updateBorder()
                                    self.applyBorder()
                                }
                            }
                        }
                    } else {
                        worker.submit(expectedBatch, final: true, moveOnly: true)
                    }
                }
                continue
            }
            stage?.expect()
            if verbose || pendingBorderItem != nil || stage != nil {
                let isVerbose = verbose
                let activeStage = stage
                let expectedTargets = activeStage != nil ? batch : []
                worker.submit(batch, final: true) { [weak self] ns, _ in
                    if let activeStage {
                        WindowManager.confirmStageArrival(expectedTargets, stage: activeStage)
                    }
                    guard isVerbose || pendingBorderItem != nil else { return }
                    let end = nowNS()
                    // Verify WindowServer bounds off-main (~12 µs) before revealing a new-window border:
                    // if Electron ignored/overwrote pre-show `prePlace` (e.g. Signal), wait for `settled`
                    // (or the 220 ms failsafe) instead of flashing an empty border over wallpaper.
                    let borderReady: Bool = {
                        guard let (pw, target) = pendingBorderItem else { return false }
                        guard let b = SkyLight.bounds(pw) else { return true }
                        return abs(b.minX - target.x) <= 6 && abs(b.minY - target.y) <= 6
                            && abs(b.width - target.width) <= 24 && abs(b.height - target.height) <= 24
                    }()
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if isVerbose {
                            let ms = { (t: UInt64) in Double(Int64(bitPattern: t &- since)) / 1e6 }
                            self.log(String(format: "  applied %d frame(s) to %@ in %.1f ms (AX from +%.1f to +%.1f ms, logged +%.1f, after the command)",
                                             count, name, Double(ns) / 1e6, ms(end - ns), ms(end), ms(nowNS())))
                        }
                        if borderReady, let (pw, _) = pendingBorderItem, self.borderPendingLanding == pw {
                            self.borderPendingLanding = nil
                            self.updateBorder()
                            self.applyBorder()
                        }
                    }
                }
            } else {
                worker.submit(batch, final: true)
            }
        }
        syncCompositorSpaces()
        updateBorder()
        if !anims.isEmpty {
            let intervalMs = Double(intervalNS) / 1e6
            Workgroup.shared.beginBurst(deadlineMs: max(2.0, intervalMs * 0.5), tailMs: intervalMs + 5.0)
            tickWindowAnims(presentNS: present0)   // first frame evaluated at next presentation vblank
            if hasActiveAnimations {
                ensureTickerRunning(initialPresentNS: present0)
                installFastMoveTracksIfEligible()
            }
        }
        for d in displays where which.contains(d.id) {
            if let z = zoomed[d.id], let m = windows[z] { workers[m.pid]?.raise(z) }
            checkMinimums(d)
        }
    }

    func layoutAll() { layout(Set(displays.map(\.id))) }

    /// Swaps two tiles, across displays too.
    func swapTiles(_ a: WindowID, _ b: WindowID) {
        guard let ma = windows[a], let mb = windows[b],
              ma.workspace == spaces[ma.display]?.active,
              mb.workspace == spaces[mb.display]?.active else { return }
        trees[ma.display]?.swap(a, b)
        if mb.display != ma.display {
            trees[mb.display]?.swap(a, b)
            if zoomed[ma.display] == a { zoomed[ma.display] = nil }
            if zoomed[mb.display] == b { zoomed[mb.display] = nil }
        }
        windows[a]?.display = mb.display; windows[a]?.workspace = mb.workspace
        windows[b]?.display = ma.display; windows[b]?.workspace = ma.workspace
        stateChanged()
    }

    // MARK: Minimum sizes

    /// Minimum tile size, so a neighbour's minimum can't squeeze a tile away.
    static let tileFloor = MinSize(width: 150, height: 100)

    var minSizeLookup: (WindowID) -> MinSize? {
        { [weak self] wid in
            MainActor.assumeIsolated {   // layout runs on main
                let learned = self?.minSizes[wid] ?? .zero
                return MinSize(width: max(learned.width, WindowManager.tileFloor.width),
                               height: max(learned.height, WindowManager.tileFloor.height))
            }
        }
    }

    func newWorkspaceSet() -> WorkspaceSet {
        let set = WorkspaceSet(count: config.workspaceCount, masterRatio: config.masterRatio)
        for tree in set.trees { tree.minSize = minSizeLookup }
        applyWorkspaceLayouts(set)
        return set
    }

    /// Applies workspace_rules' layouts (at start and on reload).
    func applyWorkspaceLayouts(_ set: WorkspaceSet) {
        for (i, mode) in config.workspaceLayouts where i < set.count { set.modes[i] = mode }
    }

    /// A tile stayed bigger than its slot: lay out again giving it at least that
    /// size (capped at its display).
    func learnMinSize(_ wid: WindowID, width: Double?, height: Double?) {
        guard !screenUnreliable,
              let m = windows[wid], !m.floating, !dragging.contains(wid),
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

    /// Asks each unchecked window whose minimum shapes the layout for the size it would
    /// have without it (`AppWorker.askForLess`): a real minimum shows nothing.
    func checkMinimums(_ d: Display) {
        guard !unchecked.isEmpty, zoomed[d.id] == nil else { return }
        let frames = tileFrames(d)
        let now = nowNS()
        let held = heldResize.flatMap { now &- $0.at < 1_000_000_000 && windows[$0.wid]?.display == d.id ? $0 : nil }
        for wid in unchecked where frames[wid] != nil && anims[wid] == nil && !dragging.contains(wid) {
            guard let m = windows[wid], let rect = frames[wid], let supposed = minSizes[wid] else { unchecked.remove(wid); continue }
            minSizes[wid] = nil
            let free = tileFrames(d)[wid] ?? rect
            minSizes[wid] = supposed
            var width = free.width < rect.width - 1 ? free.width : nil
            var height = free.height < rect.height - 1 ? free.height : nil
            // A held resize on an already-balanced split (e.g. 50/50) leaves `free == rect`:
            // still probe along the held axis so stale minimums can clear.
            if width == nil && height == nil, let held {
                let delta = max(24.0, abs(held.px))
                if (held.axis == nil || held.axis == .horizontal), supposed.width > 1, rect.width - delta > 50 {
                    width = rect.width - delta
                }
                if (held.axis == nil || held.axis == .vertical), supposed.height > 1, rect.height - delta > 50 {
                    height = rect.height - delta
                }
            }
            guard width != nil || height != nil else { continue }       // not in the way yet
            unchecked.remove(wid)
            // Not on every repeat of a held key: each question is a resize request to the app.
            if let last = askedAt[wid], now - last < 1_000_000_000 { continue }
            askedAt[wid] = now
            log("  asking \(wid) \(name(wid)) whether it still won't go below \(Int(supposed.width))×\(Int(supposed.height))")
            landingSince[wid] = now
            let askW = width, askH = height
            workers[m.pid]?.askForLess(wid, width: askW, height: askH) { [weak self] got in
                DispatchQueue.main.async { self?.settled(wid, verifiedAt: nil); self?.minimumChecked(wid, askedWidth: askW, askedHeight: askH, got: got) }
            }
        }
    }

    func minimumChecked(_ wid: WindowID, askedWidth: Double?, askedHeight: Double?, got: Rect?) {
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
        if let h = heldResize, nowNS() - h.at < 1_000_000_000,
           let hm = windows[h.wid], hm.display == m.display, !hm.floating {
            heldResize = nil
            log("  " + handleResize(h.px, h.axis, h.wid))          // the resize it was holding
        } else {
            layout([m.display])
        }
        stateChanged()
    }

    /// A tile came to rest at `actual` after `asked` was sent (or back on it).
    func landed(_ wid: WindowID, asked: Rect, actual: Rect) {
        guard let m = windows[wid], !m.floating, lastFrames[wid] == asked else { return }
        let off = actual != asked ? actual : nil
        restedAs[wid] = off.map { (asked, $0) }
        guard actualFrames[wid] != off else { return }
        actualFrames[wid] = off
        overlapCache[m.display] = nil
        if wid == focused { updateBorder() } else { refreshBorderOrder() }
    }

    /// Where a tile rests: in its tile, unless its app wouldn't take that frame.
    func restingFrame(_ wid: WindowID) -> Rect? { actualFrames[wid] ?? lastFrames[wid] }

    /// Where `wid` will rest if asked for `rect`, when that's known not to be `rect`: it
    /// rested off a frame of this size before (so the border is right on its first paint).
    func expectedRest(_ wid: WindowID, asked rect: Rect) -> Rect? {
        guard let r = restedAs[wid], r.asked.width == rect.width, r.asked.height == rect.height else { return nil }
        return Rect(x: rect.x + r.actual.x - r.asked.x, y: rect.y + r.actual.y - r.asked.y, width: r.actual.width, height: r.actual.height)
    }

    /// Whether tiles on `d` overlap as they rest (minimums that don't fit, or a window that
    /// didn't take its tile's size): then one can be in front of another's border, and focus raises.
    func tilesOverlap(_ d: CGDirectDisplayID) -> Bool {
        if let known = overlapCache[d] { return known }
        let tree = trees[d]
        let isDwindle = spaces[d].map { $0.modes[$0.active] == .dwindle } ?? true
        let tiles = (tree?.windowIDs ?? []).filter { $0 != zoomed[d] }.compactMap { w in restingFrame(w).map { (w, $0.cg.insetBy(dx: 0.5, dy: 0.5)) } }
        var found = false
        outer: for (i, a) in tiles.enumerated() {
            for b in tiles[(i + 1)...] where a.1.intersects(b.1) && !(isDwindle && tree?.stack(of: a.0)?.contains(b.0) == true) {
                found = true
                break outer
            }
        }
        overlapCache[d] = found
        return found
    }

    /// Whether a tile on `d` can be over another tile's border: overlapping tiles, or a
    /// gap narrower than the border.
    func tilesCanCover(_ d: CGDirectDisplayID) -> Bool {
        tilesOverlap(d) || (config.border && config.innerGap < config.borderWidth)
    }

    /// Tile frames for workspace `ws` (default: the showing one) of display `d`.
    func tileFrames(_ d: Display, workspace ws: Int? = nil) -> [WindowID: Rect] {
        guard let set = spaces[d.id] else { return [:] }
        let i = ws ?? set.active
        let tree = set.trees[i]
        if set.modes[i] == .master {
            return MasterStack.frames(tree.windowIDs, in: d.visible, gap: config.innerGap,
                                      outer: config.outerGap, ratio: set.masterRatio[i], minSize: minSizeLookup)
        }
        return tree.frames(in: d.visible, gap: config.innerGap, outer: config.outerGap, stackOffset: config.stackOffset)
    }

    // MARK: Animation (display-synced CADisplayLink + interruptible springs)

    func activeAnimationDisplayID() -> CGDirectDisplayID? {
        if let f = focused, anims[f] != nil, let d = windows[f]?.display { return d }
        if let first = anims.keys.first, let d = windows[first]?.display { return d }
        if let d = wsTransitions.keys.first { return d }
        if let f = focused, let d = windows[f]?.display { return d }
        return focusedDisplay
    }

    nonisolated static let stagePollQueue = Workgroup.shared.makeWorkloop(label: "miter.stage.poll")

    /// Confirms WindowServer has moved every window in `targets` near its tile before releasing
    /// outgoing corner parks: uses instant `cid2 806` arrival callbacks (~0.17 ms) with tokenized
    /// cleanup (so an older stage can never wipe a newer stage's waiters) and a bounded 5 ms cap.
    nonisolated static func confirmStageArrival(_ targets: [(WindowID, Rect)], stage: SwitchStage) {
        @Sendable func atTile(_ wid: WindowID, _ rect: Rect) -> Bool {
            guard let b = BorderFollower.shared.bounds(wid) else { return true }
            return abs(b.minX - rect.x) <= 32 && abs(b.minY - rect.y) <= 32
        }
        let unconfirmed = targets.filter { !atTile($0.0, $0.1) }
        if unconfirmed.isEmpty || stage.isOver {
            stage.arrived()
            return
        }
        let lock = NSLock()
        nonisolated(unsafe) var remaining = Set(unconfirmed.map(\.0))
        nonisolated(unsafe) var tokens: [(UInt32, UInt64)] = []
        nonisolated(unsafe) var finished = false
        @Sendable func finish(notifyStage: Bool) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let toClear = tokens
            tokens = []
            lock.unlock()
            BorderFollower.shared.clearStageWaiters(toClear)
            if notifyStage { stage.arrived() }
        }
        stage.afterRelease { _, _, _ in
            finish(notifyStage: false)
        }
        for (wid, rect) in unconfirmed {
            lock.lock()
            let alreadyDone = finished
            lock.unlock()
            if alreadyDone { return }
            let tok = BorderFollower.shared.armStageWaiter(CGWindowID(wid), targetX: rect.x, targetY: rect.y) {
                lock.lock()
                remaining.remove(wid)
                let done = remaining.isEmpty
                lock.unlock()
                if done { finish(notifyStage: true) }
            }
            lock.lock()
            if finished {
                lock.unlock()
                BorderFollower.shared.clearStageWaiters([(CGWindowID(wid), tok)])
                return
            }
            tokens.append((CGWindowID(wid), tok))
            lock.unlock()
            // Close the race window if `806` fired right before `armStageWaiter`.
            if atTile(wid, rect) {
                lock.lock()
                remaining.remove(wid)
                let done = remaining.isEmpty
                lock.unlock()
                if done { finish(notifyStage: true); return }
            }
        }
        stagePollQueue.asyncAfter(deadline: .now() + .milliseconds(5)) { finish(notifyStage: true) }
    }

    /// Merges in-flight RT-paced `moveOnly` positions/springs back into `@MainActor` state
    /// before retargeting, canceling, dragging, or closing animated windows.
    func applyFastMoveSync(_ synced: [FastMoveSyncState]) {
        for s in synced where !s.landed {
            guard windows[s.wid] != nil, var a = anims[s.wid] else { continue }
            shown[s.wid] = s.shown
            a.spring = s.spring
            a.lastStepNS = s.lastStepNS
            anims[s.wid] = a
        }
    }

    /// Finalizes tracks that landed on the RT pacer through the shared landing completion path
    /// (sending `final: true`, clearing `anims`, updating borders/minimums) and resumes remaining tracks.
    private func finishFastMoveLanding(_ synced: [FastMoveSyncState]) {
        var stillMoving: [FastMoveSyncState] = []
        var landedPosOnly: [pid_t: [(WindowID, Rect)]] = [:]
        var removedLanded = false
        for s in synced {
            if s.landed {
                removedLanded = true
                if let a = anims[s.wid], windows[s.wid] != nil {
                    shown[s.wid] = a.to
                    landedPosOnly[a.pid, default: []].append((s.wid, a.to))
                }
                anims[s.wid] = nil
            } else {
                stillMoving.append(s)
            }
        }
        applyFastMoveSync(stillMoving)
        finishLandings(landedPosOnly: landedPosOnly, landedResize: [:], compLanded: [],
                       movingPosOnly: [:], movingResize: [:])
        if removedLanded, landedPosOnly.isEmpty {
            BorderFollower.shared.setAnimating(Set(anims.keys))
        }
        if hasActiveAnimations {
            installFastMoveTracksIfEligible()
        }
        stopTickerIfIdle()
    }

    func syncFastMoveTracks() {
        let synced = displayLink.syncFastMoveTracks()
        if !synced.isEmpty { applyFastMoveSync(synced) }
    }

    /// Hands pure `moveOnly` AX tracks to the RT (`THREAD_TIME_CONSTRAINT_POLICY`) pacing thread
    /// so intermediate frames run completely off `@MainActor` with `~5 µs` jitter.
    func installFastMoveTracksIfEligible() {
        guard !anims.isEmpty, wsTransitions.isEmpty, scratchAnim == nil, closePopouts.isEmpty else { return }
        let activeSpring = effectiveSpring
        let overshooting = activeSpring.map { $0.dampingRatio < 0.999 } ?? (curve.y1 > 1.0 || curve.y2 > 1.0)
        var tracks: [FastMoveTrack] = []
        tracks.reserveCapacity(anims.count)
        for (wid, a) in anims {
            guard a.mode == .ax, a.moveOnly, let worker = workers[a.pid], let curShown = shown[wid] else { return }
            tracks.append(FastMoveTrack(wid: wid, pid: a.pid, worker: worker,
                                        from: a.from, to: a.to, startNS: a.start,
                                        lastStepNS: a.lastStepNS, shown: curShown, spring: a.spring))
        }
        let cfg = FastMoveConfig(spring: activeSpring, curve: curve,
                                 durationNS: max(1e-6, config.animationDuration) * 1e9,
                                 overshooting: overshooting)
        displayLink.installFastMoveTracks(tracks, config: cfg)
    }

    /// Next reachable presentation timestamp on `displayID` (2 ms lead) and live refresh interval.
    func nextPresent(for displayID: CGDirectDisplayID?) -> (presentNS: UInt64, intervalNS: UInt64) {
        if let displayID, let next = SkyLight.nextPresentNS(displayID: displayID, leadNS: 2_000_000) {
            return next
        }
        let interval = DisplayLinkTicker.refreshIntervalNS(for: displayID)
        return (nowNS() &+ interval, interval)
    }

    func ensureTickerRunning(initialPresentNS: UInt64? = nil) {
        displayLink.onFastLandedSync = { [weak self] _, synced in
            guard let self else { return }
            self.finishFastMoveLanding(synced)
        }
        displayLink.onTimingFallbackSync = { [weak self] synced in
            self?.applyFastMoveSync(synced)
        }
        displayLink.start(for: activeAnimationDisplayID(), initialPresentNS: initialPresentNS) { [weak self] presentNS, dt in
            self?.tickAll(presentNS: presentNS, dt: dt)
        }
    }

    func stopTickerIfIdle() {
        if !hasActiveAnimations { displayLink.stop() }
    }

    func tickAll(presentNS: UInt64, dt: Double) {
        if !anims.isEmpty { tickWindowAnims(presentNS: presentNS) }
        if !wsTransitions.isEmpty { tickWorkspaceTransitions(dt: dt) }
        if scratchAnim != nil { tickScratchpad(dt: dt) }
        if !closePopouts.isEmpty { tickClosePopouts() }
        stopTickerIfIdle()
    }

    func finishCompositorTransform(_ wid: WindowID) {
        let returnSpace: UInt64
        let isPriv: Bool
        let wsTarget: (CGDirectDisplayID, Int)?
        if let m = windows[wid] {
            if usesWorkspaceSpaces, m.workspace != WindowManager.scratchpad, !(floatingOnTop && m.floating), !clippedTiles.contains(wid) {
                returnSpace = SpaceHider.shared.ensureWorkspaceSpace(display: m.display, workspace: m.workspace, shown: isShowing(m))
                isPriv = returnSpace != 0
                wsTarget = returnSpace != 0 ? (m.display, m.workspace) : nil
            } else {
                returnSpace = homeSpace(m.display)
                isPriv = false
                wsTarget = nil
            }
        } else {
            returnSpace = 0; isPriv = false; wsTarget = nil
        }
        let restoreBorder: UInt32 = (wid == focused) ? (border?.windowID ?? 0) : 0
        SpaceHider.shared.endTransform(CGWindowID(wid), returningTo: returnSpace, isPrivateTarget: isPriv,
                                       workspace: wsTarget, restoreBorder: restoreBorder, borderSurface: border?.surface)
        if restoreBorder != 0, returnSpace != 0 { border?.surface?.syncSpace(returnSpace) }
        if !SpaceHider.shared.hasAnyAnimBorder && !anims.values.contains(where: \.borderInSpace) {
            BorderFollower.shared.setPaused(false)
        }
    }

    func tickWindowAnims(presentNS: UInt64) {
        let duration = max(1e-6, config.animationDuration) * 1e9
        var movingResize: [pid_t: [(WindowID, Rect)]] = [:]
        var movingPosOnly: [pid_t: [(WindowID, Rect)]] = [:]
        var landedPosOnly: [pid_t: [(WindowID, Rect)]] = [:]
        var landedResize: [pid_t: [(WindowID, Rect)]] = [:]
        var compLanded: [WindowID] = []
        let activeSpring = effectiveSpring
        let overshooting = activeSpring.map { $0.dampingRatio < 0.999 } ?? (curve.y1 > 1.0 || curve.y2 > 1.0)

        for wid in Array(anims.keys) {
            guard var a = anims[wid] else { continue }
            // Compare unsigned timestamps before subtracting so a mid-flight retarget never underflows.
            guard presentNS > a.lastStepNS &+ 1_000_000 else { continue }
            let stepDt = min(0.05, Double(presentNS &- a.lastStepNS) / 1e9)
            a.lastStepNS = presentNS
            let done: Bool
            let cur: Rect
            if var sp = a.spring, let spring = activeSpring {
                done = sp.step(dt: stepDt, spring: spring)
                a.spring = sp
                anims[wid] = a
                cur = done ? a.to : sp.current
            } else {
                let elapsed = presentNS > a.start ? Double(presentNS &- a.start) : 0
                let progress = min(1, elapsed / duration)
                let eased = progress >= 1 ? a.to : a.from.lerp(to: a.to, curve(progress))
                let nearTarget = abs(eased.x - a.to.x) < 0.5 && abs(eased.y - a.to.y) < 0.5
                    && abs(eased.width - a.to.width) < 0.5 && abs(eased.height - a.to.height) < 0.5
                done = progress >= 1 || nearTarget
                anims[wid] = a
                cur = done ? a.to : eased
            }

            switch a.mode {
            case .gpuTranslate:
                let orig = a.realFrom ?? a.from
                if done {
                    SpaceHider.shared.stepTranslation(CGWindowID(wid), dx: a.to.x - orig.x, dy: a.to.y - orig.y)
                    SpaceHider.shared.armTransformLanding(CGWindowID(wid), from: orig.cg, target: a.to.cg)
                    shown[wid] = a.to
                    if a.moveOnly {
                        landedPosOnly[a.pid, default: []].append((wid, a.to))
                    } else {
                        landedResize[a.pid, default: []].append((wid, a.to))
                    }
                    compLanded.append(wid)
                    anims[wid] = nil
                } else {
                    shown[wid] = cur
                    SpaceHider.shared.stepTranslation(CGWindowID(wid), dx: cur.x - orig.x, dy: cur.y - orig.y)
                }
            case .ax:
                if done {
                    shown[wid] = a.to
                    if a.moveOnly {
                        landedPosOnly[a.pid, default: []].append((wid, a.to))
                    } else {
                        landedResize[a.pid, default: []].append((wid, a.to))
                    }
                    anims[wid] = nil
                } else if a.moveOnly && !overshooting, let prevShown = shown[wid] {
                    let q = Rect.quantizeMoveOnly(raw: cur, shown: prevShown, target: a.to)
                    if q.done {
                        shown[wid] = a.to
                        landedPosOnly[a.pid, default: []].append((wid, a.to))
                        anims[wid] = nil
                    } else if q.rect != prevShown {
                        shown[wid] = q.rect
                        movingPosOnly[a.pid, default: []].append((wid, q.rect))
                    }
                } else {
                    let r = cur.rounded
                    guard r != shown[wid] else { continue }   // skip no-op rounded-pixel ticks
                    shown[wid] = r
                    if a.moveOnly {
                        movingPosOnly[a.pid, default: []].append((wid, r))
                    } else {
                        movingResize[a.pid, default: []].append((wid, r))
                    }
                }
            }
        }
        finishLandings(landedPosOnly: landedPosOnly, landedResize: landedResize, compLanded: compLanded,
                       movingPosOnly: movingPosOnly, movingResize: movingResize)
    }

    private func finishLandings(landedPosOnly: [pid_t: [(WindowID, Rect)]],
                                landedResize: [pid_t: [(WindowID, Rect)]],
                                compLanded: [WindowID],
                                movingPosOnly: [pid_t: [(WindowID, Rect)]],
                                movingResize: [pid_t: [(WindowID, Rect)]]) {
        let now = nowNS()
        let anyLanded = !landedPosOnly.isEmpty || !landedResize.isEmpty
        if anyLanded { BorderFollower.shared.setAnimating(Set(anims.keys)) }
        for (pid, batch) in movingPosOnly { workers[pid]?.submit(batch, final: false, moveOnly: true) }
        for (pid, batch) in movingResize { workers[pid]?.submit(batch, final: false) }
        defer { if anyLanded, anims.isEmpty, !unchecked.isEmpty { for d in displays { checkMinimums(d) } } }
        let compSet = Set(compLanded)
        if anyLanded, anims.isEmpty {
            updateInactiveBorders()   // the others' borders and dim overlays come back
        }
        func submitLanded(_ map: [pid_t: [(WindowID, Rect)]], moveOnly: Bool) {
            for (pid, batch) in map {
                let name = workers[pid]?.name ?? "?"
                let count = batch.count
                let focLanded = focused.map { f in batch.contains { $0.0 == f } } ?? false
                let batchComp = batch.map(\.0).filter { compSet.contains($0) }
                for (wid, _) in batch { landingSince[wid] = now }
                guard let worker = workers[pid] else {
                    for w in batchComp where anims[w] == nil && closePopouts[w] == nil { finishCompositorTransform(w) }
                    continue
                }
                if verbose || !batchComp.isEmpty || focLanded {
                    worker.submit(batch, final: true, moveOnly: moveOnly) { [weak self] _, steps in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.log("  animated \(count) window(s) of \(name): \(steps) frame(s) applied")
                            if !batchComp.isEmpty {
                                // Allow 806/807 zero-snap handoff to clear the Space transform, then return to home/workspace Space.
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                                    guard let self else { return }
                                    for w in batchComp where self.anims[w] == nil && self.closePopouts[w] == nil {
                                        self.finishCompositorTransform(w)
                                    }
                                    self.updateBorder()
                                }
                            } else if focLanded {
                                // Sync border metadata AFTER the final frame lands so the border never
                                // jumps ahead of the window (`border-moved-before-window = 0`).
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in self?.updateBorder() }
                            }
                        }
                    }
                } else {
                    worker.submit(batch, final: true, moveOnly: moveOnly)
                }
            }
        }
        submitLanded(landedPosOnly, moveOnly: true)
        submitLanded(landedResize, moveOnly: false)
    }

    func tickWorkspaceTransitions(dt: Double) {
        let spring = effectiveSpring ?? .snappy
        for d in Array(wsTransitions.keys) {
            guard var t = wsTransitions[d] else { continue }
            let settled = t.progress.step(dt: dt, spring: spring, epsilon: 0.002, velocityEpsilon: 0.02)
            let p = t.progress.value
            let clamped = max(0.0, min(1.0, p))
            if settled {
                wsTransitions[d] = nil
                SpaceHider.shared.finishWorkspaceTransition(outSid: t.outSid, inSid: t.inSid, hideOutgoing: true)
                if let active = spaces[d]?.active {
                    SpaceHider.shared.syncActiveWorkspace(display: d, active: active)
                }
                updateInactiveBorders()
            } else {
                wsTransitions[d] = t
                let outDx: CGFloat, inDx: CGFloat, outAlpha: Float, inAlpha: Float
                switch t.style {
                case .slidefade:
                    let travel = t.clipRect.width * 0.15
                    outDx = -CGFloat(t.direction * p) * travel
                    inDx = CGFloat(t.direction * (1.0 - p)) * travel
                    outAlpha = Float(1.0 - clamped)
                    inAlpha = Float(clamped)
                case .slide:
                    let travel = t.clipRect.width
                    outDx = -CGFloat(t.direction * p) * travel
                    inDx = CGFloat(t.direction * (1.0 - p)) * travel
                    outAlpha = 1.0
                    inAlpha = 1.0
                case .fade:
                    outDx = 0; inDx = 0
                    outAlpha = Float(1.0 - clamped)
                    inAlpha = Float(clamped)
                case .none:
                    outDx = 0; inDx = 0; outAlpha = 0; inAlpha = 1
                }
                SpaceHider.shared.stepWorkspaceTransition(
                    outSid: t.outSid, inSid: t.inSid,
                    outDx: outDx, outAlpha: outAlpha,
                    inDx: inDx, inAlpha: inAlpha,
                    clipRect: t.clipRect)
            }
        }
    }

    func tickScratchpad(dt: Double) {
        guard var sa = scratchAnim else { return }
        let settled = sa.progress.step(dt: dt, spring: .quick, epsilon: 0.003, velocityEpsilon: 0.02)
        let p = max(0.0, min(1.0, sa.progress.value))
        if settled {
            scratchAnim = nil
            SpaceHider.shared.finishScratchpad(visible: sa.showing)
            updateBorder()
        } else {
            scratchAnim = sa
            let dy = CGFloat(-32.0 * (1.0 - p))
            let scale = CGFloat(0.96 + 0.04 * p)
            SpaceHider.shared.stepScratchpad(dy: dy, scale: scale, center: sa.center, alpha: Float(p))
        }
    }

    func tickClosePopouts() {
        let now = nowNS()
        for wid in Array(closePopouts.keys) {
            guard let cp = closePopouts[wid] else { continue }
            let t = min(1.0, Double(now &- cp.start) / (cp.duration * 1e9))
            let eased = CubicBezier.easeOutQuint(t)
            let scale = CGFloat(1.0 - 0.06 * eased)
            let alpha = Float(1.0 - eased)
            SpaceHider.shared.stepPopout(CGWindowID(wid), center: cp.center, scale: scale, alpha: alpha)
            if t >= 1.0 {
                closePopouts[wid] = nil
                workers[cp.pid]?.close(wid)
            }
        }
    }

}

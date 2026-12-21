import AppKit
@preconcurrency import ApplicationServices
import LayoutCore

/// A window as discovered on an app's AX thread.
struct DiscoveredWindow: Sendable {
    let wid: WindowID
    let frame: Rect          // AX global coordinates (top-left origin)
    let resizable: Bool
    let title: String
    var dialog = false       // managed, always floating
    /// The minimum size the app gives the WindowServer (NSWindow minSize and the like), read once.
    var minSize: CGSize? = nil
}

/// Dialog subroles: managed as floating windows, never tiled.
let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog"]
/// File pickers claim to be standard windows; AXIdentifier tells them apart.
let dialogIdentifiers: Set<String> = ["open-panel", "save-panel"]

/// One per app. All of its AX calls run on a private serial queue, so a hung
/// app blocks only itself, never the main thread.
final class AppWorker: @unchecked Sendable {   // guarded by `queue` and `lock`
    let pid: pid_t
    let name: String
    let bundleID: String?
    private let queue: DispatchQueue
    private let axApp: AXUIElement

    // Queue-owned state.
    private var elements: [WindowID: AXUIElement] = [:]
    private var lastApplied: [WindowID: Rect] = [:]
    private var generation: [WindowID: Int] = [:]
    private var landedGen: [WindowID: Int] = [:]

    // Main-thread-owned.
    var observer: AXObserver?
    /// Non-zero when the app explicitly denied AX access (`kAXErrorAPIDisabled`, e.g. macOS 27.3 per-app grant).
    let apiDenied = AtomicCount()

    /// Per-call AX timeout for this app.
    static let messagingTimeout: Float = 0.25

    init(app: NSRunningApplication) {
        pid = app.processIdentifier
        name = app.localizedName ?? "pid \(app.processIdentifier)"
        bundleID = app.bundleIdentifier
        queue = DispatchQueue(label: "ax.\(name)", qos: .userInteractive)
        axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, AppWorker.messagingTimeout)
        // Electron apps (VS Code, Slack…) build their AX tree only when asked to; others ignore this.
        let app = axApp
        queue.async { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
    }

    var appElement: AXUIElement { axApp }

    // MARK: Discovery

    /// Enumerate the app's windows and deliver them on main: the manageable ones (nil if the
    /// app didn't answer), its focused window, skipped windows with reasons, `stuck` ones whose
    /// attributes timed out, and the off-main on-screen window map (avoids main-thread CGWindowList calls).
    func discover(_ done: @escaping @MainActor ([DiscoveredWindow]?, WindowID?, [WindowID: String], Set<WindowID>, [WindowID: pid_t]) -> Void) {
        urgent { [self] in
            var found: [DiscoveredWindow] = []
            var skipped: [WindowID: String] = [:]
            var stuck = Set<WindowID>()
            var seen = Set<WindowID>()
            var wins: [AXUIElement] = []
            var hierRoot: NSDictionary?
            var hierFocused: WindowID?
            var haveFocused = false
            var usedHierarchy = false

            // Single-IPC hierarchy fetch (6-10x faster than per-window attribute calls).
            if AppWorker.failBatch.load() == 0, let copyHierarchy = HIServices.copyHierarchy {
                var hRaw: CFTypeRef?
                let opts: CFDictionary = ["AXCHAA": [kAXWindowsAttribute], "AXCHMD": 1, "AXCHRE": true] as CFDictionary
                let hErr = copyHierarchy(axApp, AppWorker.hierarchyAttrs as CFArray, opts, &hRaw)
                if hErr == .apiDisabled || hErr == .cannotComplete {
                    apiDenied.set(hErr == .apiDisabled ? 1 : 0)
                    let onScreenMap = WindowManager.onScreenWindows()
                    DispatchQueue.main.async { done(nil, nil, [:], [], onScreenMap) }
                    return
                }
                if hErr == .success, let dict = hRaw as? NSDictionary,
                   let appEntry = dict.object(forKey: axApp) as? NSDictionary,
                   let winEntry = appEntry.object(forKey: kAXWindowsAttribute) as? NSDictionary {
                    if let wErr = AppWorker.hierarchyError(winEntry),
                       wErr != .noValue && wErr != .attributeUnsupported {
                        apiDenied.set(wErr == .apiDisabled ? 1 : 0)
                        let onScreenMap = WindowManager.onScreenWindows()
                        DispatchQueue.main.async { done(nil, nil, [:], [], onScreenMap) }
                        return
                    }
                    apiDenied.set(0)
                    wins = winEntry.object(forKey: "value") as? [AXUIElement] ?? []
                    if let fEntry = appEntry.object(forKey: kAXFocusedWindowAttribute) as? NSDictionary,
                       let fVal = fEntry.object(forKey: "value"),
                       CFGetTypeID(fVal as CFTypeRef) == AXUIElementGetTypeID() {
                        var fw: CGWindowID = 0
                        if _AXUIElementGetWindow(fVal as! AXUIElement, &fw) == .success { hierFocused = fw }
                    }
                    haveFocused = true
                    hierRoot = dict
                    usedHierarchy = true
                }
            }

            if !usedHierarchy {
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
                if err != .success && err != .noValue && err != .attributeUnsupported {
                    apiDenied.set(err == .apiDisabled ? 1 : 0)
                    let onScreenMap = WindowManager.onScreenWindows()
                    DispatchQueue.main.async { done(nil, nil, [:], [], onScreenMap) }
                    return
                }
                apiDenied.set(0)
                if err == .success, let w = value as? [AXUIElement] { wins = w }
            }

            for w in wins {
                var wid: CGWindowID = 0
                // May fail transiently; a later rescan picks it up.
                guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
                var batch: [AnyObject?]?
                if let winDict = hierRoot?.object(forKey: w) as? NSDictionary {
                    var timedOut = false
                    var vals: [AnyObject?] = []
                    vals.reserveCapacity(AppWorker.discoverAttrs.count)
                    for name in AppWorker.discoverAttrs {
                        let attrEntry = winDict.object(forKey: name) as? NSDictionary
                        if AppWorker.hierarchyError(attrEntry) == .cannotComplete {
                            timedOut = true
                            break
                        }
                        vals.append(attrEntry?.object(forKey: "value") as AnyObject?)
                    }
                    if timedOut {
                        stuck.insert(wid); seen.insert(wid)   // didn't answer: ask again later
                        continue
                    }
                    batch = vals
                }
                if batch == nil {
                    // Everything about the window in one round trip (one call per attribute was ~10).
                    var axErr = AXError.success
                    batch = AppWorker.failBatch.load() > 0 ? nil : attributes(w, AppWorker.discoverAttrs, error: &axErr)
                    if batch == nil, AppWorker.failBatch.load() > 0 { axErr = .failure }
                    if batch == nil, axErr == .cannotComplete {
                        stuck.insert(wid); seen.insert(wid)   // didn't answer: ask again later
                        continue
                    }
                    // The batched call refused for another reason: one attribute at a time, as before.
                    if batch == nil { batch = AppWorker.discoverAttrs.map { name -> AnyObject? in
                        var v: CFTypeRef?
                        return AXUIElementCopyAttributeValue(w, name as CFString, &v) == .success ? v : nil
                    } }
                }
                guard let a = batch else { continue }
                let role = a[0] as? String, subrole = a[1] as? String ?? ""
                let minimized = (a[3] as? NSNumber)?.boolValue == true, fullscreen = (a[4] as? NSNumber)?.boolValue == true
                let dialog = dialogSubroles.contains(subrole) || dialogIdentifiers.contains(a[2] as? String ?? "")
                guard role == (kAXWindowRole as String),
                      subrole == (kAXStandardWindowSubrole as String) || dialog,
                      !minimized, !fullscreen,
                      let frame = AppWorker.rect(a[5], a[6]) else {
                    skipped[wid] = "\(role ?? "?")/\(a[1] as? String ?? "?")" + (minimized ? " minimised" : "") + (fullscreen ? " fullscreen" : "")
                    continue
                }
                let resizable: Bool
                if resizableCache[wid] == true {
                    resizable = true
                } else {
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &settable)
                    resizable = settable.boolValue
                    if resizable { resizableCache[wid] = true }
                }
                AXUIElementSetMessagingTimeout(w, AppWorker.messagingTimeout)
                // Carried on every scan once read. An app that sets it as it shows the window gets it
                // to the WindowServer ~250 ms later: read again on the window's first few scans.
                if limits[wid] == nil, limitReads[wid, default: 0] < 6 {
                    limitReads[wid, default: 0] += 1
                    limits[wid] = SkyLight.sizeLimits(wid)?.min
                }
                elements[wid] = w
                lastSeen[wid] = frame
                seen.insert(wid)
                found.append(DiscoveredWindow(wid: wid, frame: frame, resizable: resizable,
                                              title: a[7] as? String ?? "", dialog: dialog,
                                              minSize: limits[wid]))
            }
            for gone in Set(elements.keys).subtracting(seen) {
                // An invalid handle means the window really closed, not an AX glitch.
                var closed = false
                if let el = elements[gone] {
                    var role: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                        skipped[gone] = "closed"
                        closed = true
                    }
                }
                // Keep `elements[gone]` when the element is still valid and not explicitly skipped
                // (e.g. hidden workspace / transient AX glitch) so `rescan`'s `keep` preserves AX handles.
                guard closed || skipped[gone] != nil else { continue }
                elements[gone] = nil
                lastApplied[gone] = nil
                generation[gone] = nil
                landedGen[gone] = nil
                offTarget.remove(gone)
                lastSeen[gone] = nil
                unverified.remove(gone)
                limits[gone] = nil
                limitReads[gone] = nil
                resizableCache[gone] = nil
                if closed { parkedFrom[gone] = nil }
            }
            let focused = haveFocused ? hierFocused : focusedWindowID()
            let onScreenMap = WindowManager.onScreenWindows()
            DispatchQueue.main.async { done(found, focused, skipped, stuck, onScreenMap) }
        }
    }

    /// The app's focused window and, with `andFront`, whether the app is the one in front.
    func readFocused(andFront: Bool = false, _ done: @escaping @MainActor (WindowID?, Bool) -> Void) {
        urgent { [self] in
            let f = focusedWindowID()
            let front = andFront && SkyLight.isFrontProcess(pid)
            DispatchQueue.main.async { done(f, front) }
        }
    }

    private func focusedWindowID() -> WindowID? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var wid: CGWindowID = 0
        return _AXUIElementGetWindow(v as! AXUIElement, &wid) == .success ? wid : nil
    }

    // MARK: Applying frames

    // Mailbox: callers overwrite each window's desired frame; the queue applies the newest,
    // so a slow app gets fewer, larger steps and the final frame always lands.
    private let lock = NSLock()
    private var pending: [WindowID: (rect: Rect, final: Bool, moveOnly: Bool)] = [:]
    private var pendingDone: [@Sendable (UInt64, Int) -> Void] = []
    private var drainScheduled = false
    private var priority: [() -> Void] = []   // lock-guarded; runs before animation frames
    private var deferred: [() -> Void] = []     // lock-guarded; runs after the next frames
    private var stepsSinceFinal = 0   // queue-owned
    private var enhancedUI: Bool?     // queue-owned; AXEnhancedUserInterface
    /// Called on this queue with the width and/or height a window won't shrink below.
    var onMinSize: (@Sendable (WindowID, Double?, Double?) -> Void)?
    /// Called on this queue when a window rests somewhere other than the frame asked for
    /// (wid, asked, actual), and once more when it is back where asked.
    var onLanded: (@Sendable (WindowID, Rect, Rect) -> Void)?
    /// The landing check of the latest resting frame sent for a window is over (it landed, or the
    /// last read-back, at 450 ms, is in): a change after this isn't ours.
    var onSettled: (@Sendable (WindowID) -> Void)?
    /// Above a terminal's cell snapping (the 4 px slack below). A window this little over
    /// is asked for less before it counts as a minimum.
    static let minSizeSlack = 24.0
    private var offTarget: Set<WindowID> = []   // queue-owned: reported as resting off their frame
    private var lastSeen: [WindowID: Rect] = [:]   // queue-owned: each window's frame as last read
    private var unverified: Set<WindowID> = []     // queue-owned: last written as an animation step
    private var snapsToSteps = false            // queue-owned: this app rounds sizes (terminal cells)
    private var resizeCostEMA: Double = 0   // ms; guarded by `lock`

    /// Moving average of this app's resize time (ms).
    var resizeCostMs: Double {
        lock.lock(); defer { lock.unlock() }
        return resizeCostEMA
    }

    private func timedSetSize(_ el: AXUIElement, _ r: Rect) {
        let t0 = nowNS()
        setSize(el, r)
        let ms = Double(nowNS() - t0) / 1e6
        lock.lock()
        resizeCostEMA = resizeCostEMA == 0 ? ms : resizeCostEMA * 0.7 + ms * 0.3
        lock.unlock()
    }

    /// Whether a frame at this origin and size lies within one display.
    static func fitsOnScreen(x: Double, y: Double, width: Double, height: Double) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return true }
        let r = CGRect(x: x, y: y, width: width, height: height).insetBy(dx: 1, dy: 1)
        return ids.prefix(Int(count)).contains { CGDisplayBounds($0).contains(r) }
    }

    /// Request frames. Only `final` (resting) frames are verified and retried.
    /// `onDone(ns, steps)` runs on this queue after the drain that applies them.
    func submit(_ batch: [(WindowID, Rect)], final: Bool, moveOnly: Bool = false, onDone: (@Sendable (UInt64, Int) -> Void)? = nil) {
        guard !batch.isEmpty else { return }
        lock.lock()
        for (wid, rect) in batch { pending[wid] = (rect, final, moveOnly) }
        if let onDone { pendingDone.append(onDone) }
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Queue only. Clears `drainScheduled` only once nothing is left, so no work is stranded.
    private func drain() {
        while true {
            lock.lock()
            let urgent = priority
            let batch = pending
            let dones = pendingDone
            let after = deferred
            priority = []
            pending = [:]
            pendingDone = []
            deferred = []
            if urgent.isEmpty && batch.isEmpty && dones.isEmpty && after.isEmpty {
                drainScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()
            for w in urgent { w() }
            applyFrames(batch, dones)
            for w in after { w() }
        }
    }

    private func applyFrames(_ batch: [WindowID: (rect: Rect, final: Bool, moveOnly: Bool)], _ dones: [@Sendable (UInt64, Int) -> Void]) {
        let t0 = nowNS()
        var finals: [(WindowID, Rect, AXUIElement, Int, Rect?)] = []   // …, its frame before
        // Moves first: they're cheap, and shouldn't wait behind another window's resize.
        let work = batch.compactMap { (wid, req) -> (WindowID, Rect, AXUIElement, Bool, Bool, Int)? in
            guard let el = elements[wid] else {
                if req.final { onSettled?(wid) }
                return nil
            }
            if !req.moveOnly, lastApplied[wid] == req.rect {
                // An animation's last steps round to its target: nothing to write, but the
                // frame is a resting one now, and is checked as one.
                if req.final {
                    if unverified.remove(wid) != nil {
                        finals.append((wid, req.rect, el, generation[wid] ?? 0, lastSeen[wid]))
                    } else {
                        onSettled?(wid)
                    }
                }
                return nil
            }
            return (wid, req.rect, el, req.final, req.moveOnly, generation[wid] ?? 0)
        }.sorted { a, b in
            func moveOnly(_ w: (WindowID, Rect, AXUIElement, Bool, Bool, Int)) -> Bool {
                w.4 || (lastApplied[w.0].map { $0.width == w.1.width && $0.height == w.1.height } ?? false)
            }
            return moveOnly(a) && !moveOnly(b)
        }
        if !work.isEmpty {
            // Move only when the size is unchanged. AXEnhancedUserInterface is read once per app
            // and toggled once per drain.
            quietly { for (wid, rect, el, final, moveOnly, startGen) in work {
                runPriority()
                // Skip if urgent work (`park`/`unpark`/`close`/`forget`/`discover`) mutated or removed `wid`.
                guard elements[wid] != nil, (generation[wid] ?? 0) == startGen else { continue }
                let previous = lastApplied[wid]
                if moveOnly {
                    setPosition(el, rect)
                    lastApplied[wid] = Rect(x: rect.x, y: rect.y,
                                            width: previous?.width ?? rect.width,
                                            height: previous?.height ?? rect.height)
                    generation[wid] = (generation[wid] ?? 0) + 1
                    unverified.remove(wid)
                    continue
                }
                let cur = previous ?? SkyLight.bounds(wid).map { Rect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
                if previous == nil, let cur, !AppWorker.differ(cur, rect, by: 0.5) {
                    // Already resting at the exact target frame (e.g. first switch after restart or app unhide).
                    lastApplied[wid] = rect
                    let g = (generation[wid] ?? 0) + 1
                    generation[wid] = g
                    lastSeen[wid] = cur
                    if final { landedGen[wid] = g; noteLanding(wid, rect, cur); onSettled?(wid); unverified.remove(wid) }
                    continue
                }
                let sizeChanged = cur.map { abs($0.width - rect.width) > 0.5 || abs($0.height - rect.height) > 0.5 } ?? true
                let posChanged = cur.map { abs($0.x - rect.x) > 0.5 || abs($0.y - rect.y) > 0.5 } ?? true
                if !sizeChanged {
                    if posChanged { setPosition(el, rect) }
                } else {
                    let shrinking = cur.map { rect.width <= $0.width && rect.height <= $0.height } ?? false
                    let growingFits = cur.map { (rect.width > $0.width || rect.height > $0.height)
                        && AppWorker.fitsOnScreen(x: $0.x, y: $0.y, width: rect.width, height: rect.height) } ?? false
                    if shrinking || growingFits {
                        // Shrink before move so moving right/down never clamps against the display
                        // edge (e.g. Zoom 0,47 2056 → 8,47 2040); or grow first when it fits here.
                        timedSetSize(el, rect)
                        if posChanged { setPosition(el, rect) }
                    } else {
                        // Otherwise position first (if it changes), then size.
                        if posChanged { setPosition(el, rect) }
                        timedSetSize(el, rect)
                    }
                }
                lastApplied[wid] = rect
                let g = (generation[wid] ?? 0) + 1
                generation[wid] = g
                if final { finals.append((wid, rect, el, g, lastSeen[wid])); unverified.remove(wid) } else { unverified.insert(wid) }
            } }
            stepsSinceFinal += 1
        }
        let steps = stepsSinceFinal
        if batch.values.contains(where: \.final) { stepsSinceFinal = 0 }
        let elapsed = nowNS() - t0
        for done in dones { done(elapsed, steps) }

        guard !finals.isEmpty else { return }
        // Where they came to rest, read a few frames later, and again a moment after that
        // if it isn't where asked (`settle`).
        let settled = finals
        queue.asyncAfter(deadline: .now() + 0.025) { [self] in
            var off: [(WindowID, Rect, AXUIElement, Int, Rect?, Rect)] = []
            for (wid, rect, el, g, before) in settled where generation[wid] == g {
                // Fast path: WindowServer bounds (~12 µs, zero app IPC) confirm exact landing.
                if let b = SkyLight.bounds(wid) {
                    let sl = Rect(x: b.minX, y: b.minY, width: b.width, height: b.height)
                    if !AppWorker.differ(sl, rect, by: 1) {
                        lastSeen[wid] = sl
                        landedGen[wid] = g
                        noteLanding(wid, rect, sl)
                        onSettled?(wid)
                        continue
                    }
                }
                guard let actual = frame(of: el) else { continue }
                lastSeen[wid] = actual
                if AppWorker.differ(actual, rect, by: 1) {
                    off.append((wid, rect, el, g, before, actual))
                } else {
                    landedGen[wid] = g
                    noteLanding(wid, rect, actual)
                    onSettled?(wid)
                }
            }
            guard !off.isEmpty else { return }
            let held = off
            queue.asyncAfter(deadline: .now() + 0.03) { [self] in
                for (wid, rect, el, g, before, first) in held where generation[wid] == g { settle(wid, rect, el, g, before, first) }
            }
        }
        // Re-apply resting frames that didn't land at +25 ms.
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g, _) in settled where generation[wid] == g && landedGen[wid] != g {
                guard let actual = frame(of: el) else { continue }
                lastSeen[wid] = actual
                // 4 px slack: terminals snap to whole cells.
                guard AppWorker.differ(actual, rect, by: 4) else { noteLanding(wid, rect, actual); onSettled?(wid); continue }
                quietly {
                    if rect.width <= actual.width && rect.height <= actual.height {
                        setSize(el, rect)
                        setPosition(el, rect)
                    } else {
                        setPosition(el, rect)
                        setSize(el, rect)
                    }
                }
                let wider = actual.width > rect.width + AppWorker.minSizeSlack
                let taller = actual.height > rect.height + AppWorker.minSizeSlack
                queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                    guard generation[wid] == g, let now = frame(of: el) else { return }
                    lastSeen[wid] = now
                    noteLanding(wid, rect, now)
                    // Still bigger after the second try: that's its minimum.
                    let w = wider && now.width > rect.width + AppWorker.minSizeSlack ? now.width : nil
                    let h = taller && now.height > rect.height + AppWorker.minSizeSlack ? now.height : nil
                    if w != nil || h != nil { onMinSize?(wid, w, h) }
                    onSettled?(wid)
                }
            }
        }
    }

    private static func differ(_ a: Rect, _ b: Rect, by px: Double) -> Bool {
        abs(a.x - b.x) > px || abs(a.y - b.y) > px || abs(a.width - b.width) > px || abs(a.height - b.height) > px
    }

    /// Tells main when a window rests off the frame asked for, and when it's back on it.
    private func noteLanding(_ wid: WindowID, _ asked: Rect, _ actual: Rect) {
        if AppWorker.differ(actual, asked, by: 0.5) { offTarget.insert(wid) } else if offTarget.remove(wid) == nil { return }
        onLanded?(wid, asked, actual)
    }

    /// `first` was read shortly after asking for `rect`, `before` is the frame it had. Not
    /// where asked, unchanged since `first`, and a size other than before: the app took the
    /// request at once and holds the window there. Report it; if it's bigger than asked,
    /// that's its minimum. A size still as before says nothing (at its limit already, or an
    /// app that hasn't started resizing), and one still changing is an app animating its
    /// own frame: both are left to the later check.
    private func settle(_ wid: WindowID, _ rect: Rect, _ el: AXUIElement, _ g: Int, _ before: Rect?, _ first: Rect) {
        guard let now = frame(of: el) else { return }
        lastSeen[wid] = now
        guard AppWorker.differ(now, rect, by: 1) else {
            landedGen[wid] = g
            noteLanding(wid, rect, now)
            onSettled?(wid)
            return
        }
        guard !AppWorker.differ(now, first, by: 0.5) else { return }
        // A cell-snapping app (e.g. Terminal / Ghostty) often settles at the exact requested origin
        // a few pixels smaller than `rect` (up to one character cell). Accept it immediately so the
        // +150 ms retry doesn't re-apply the same AX write and cause a visible second hitch.
        if abs(now.x - rect.x) <= 2 && abs(now.y - rect.y) <= 2
            && now.width <= rect.width + 1 && now.height <= rect.height + 1
            && rect.width - now.width <= AppWorker.minSizeSlack
            && rect.height - now.height <= AppWorker.minSizeSlack {
            landedGen[wid] = g
            noteLanding(wid, rect, now)
            onSettled?(wid)
            return
        }
        guard let before,
              abs(now.width - before.width) > 0.5 || abs(now.height - before.height) > 0.5 else { return }
        noteLanding(wid, rect, now)
        guard onMinSize != nil else { return }
        var w = now.width > rect.width + 4 ? now.width : nil
        var h = now.height > rect.height + 4 ? now.height : nil
        guard w != nil || h != nil else { return }
        // A few pixels over may be a terminal rounding to whole cells, not a minimum:
        // ask for less and see whether it can.
        let slightW = w != nil && now.width <= rect.width + AppWorker.minSizeSlack
        let slightH = h != nil && now.height <= rect.height + AppWorker.minSizeSlack
        if slightW || slightH {
            if !snapsToSteps {
                let less = Rect(x: now.x, y: now.y,
                                width: slightW ? max(50, now.width - 2 * AppWorker.minSizeSlack) : now.width,
                                height: slightH ? max(50, now.height - 2 * AppWorker.minSizeSlack) : now.height)
                quietly { setSize(el, less) }
                if let got = frame(of: el),
                   (slightW && got.width < now.width - 4) || (slightH && got.height < now.height - 4) {
                    snapsToSteps = true
                }
                quietly { setPosition(el, rect); setSize(el, rect) }
            }
            if snapsToSteps {
                if slightW { w = nil }
                if slightH { h = nil }
            }
        }
        if w != nil || h != nil {
            onMinSize?(wid, w, h)
        } else if snapsToSteps && abs(now.x - rect.x) <= 2 && abs(now.y - rect.y) <= 2 {
            landedGen[wid] = g
            onSettled?(wid)
        }
    }

    /// Run AX writes with AXEnhancedUserInterface off (it makes apps animate their own frames).
    private func quietly(_ writes: () -> Void) {
        if enhancedUI == nil {
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, &v)
            if err == .success { enhancedUI = (v as? NSNumber)?.boolValue == true }
            else if err == .attributeUnsupported || err == .noValue { enhancedUI = false }
        }
        let eui = enhancedUI == true
        if eui { AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        writes()
        if eui { AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }

    /// Checks a minimum that's only supposed (another window's, or one a resize ran into): asks
    /// `wid` for less, after the frames already queued, and reports the frame it took (nil if
    /// that can't be told). A real minimum shows nothing; a window that shrank stays so, for
    /// the caller to lay out again.
    func askForLess(_ wid: WindowID, width: Double?, height: Double?, done: @escaping @Sendable (Rect?) -> Void) {
        afterFrames { [self] in
            guard let el = elements[wid], let was = frame(of: el) else { return done(nil) }
            // Cancel any pending +150 ms retry for the larger frame so it can't overwrite this probe.
            let g = (generation[wid] ?? 0) + 1
            generation[wid] = g
            let less = Rect(x: was.x, y: was.y, width: width ?? was.width, height: height ?? was.height)
            quietly { setSize(el, less) }
            if let got = frame(of: el), got.width < was.width - 1 || got.height < was.height - 1 {
                return done(tookLess(wid, was, got))
            }
            // No change at once: an app that resizes late may still take it.
            queue.asyncAfter(deadline: .now() + 0.25) { [self] in
                done(generation[wid] == g ? tookLess(wid, was, frame(of: el)) : nil)
            }
        }
    }

    /// `askForLess`'s answer: a window that shrank is written again by the next layout.
    private func tookLess(_ wid: WindowID, _ was: Rect, _ got: Rect?) -> Rect? {
        guard let got else { return nil }
        lastSeen[wid] = got
        if got.width < was.width - 1 || got.height < was.height - 1 {
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1
        }
        return got
    }

    /// Run `work` on this app's queue after the frames already queued.
    private func afterFrames(_ work: @escaping () -> Void) {
        lock.lock()
        deferred.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Place a just-created window into its reserved slot, ahead of the full rescan.
    func placeCreated(_ el: AXUIElement, at rect: Rect, done: @escaping @MainActor (WindowID?, UInt64) -> Void) {
        let work = { [self] in
            let t0 = nowNS()
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0,
                  string(el, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String),
                  !dialogIdentifiers.contains(string(el, "AXIdentifier") ?? "") else {
                DispatchQueue.main.async { done(nil, nowNS() - t0) }
                return
            }
            AXUIElementSetMessagingTimeout(el, AppWorker.messagingTimeout)
            elements[wid] = el
            quietly {
                setPosition(el, rect)
                setSize(el, rect)
            }
            lastApplied[wid] = rect
            generation[wid] = (generation[wid] ?? 0) + 1
            unverified.insert(wid)
            let ns = nowNS() - t0
            DispatchQueue.main.async { done(wid, ns) }
        }
        urgent(work)
    }

    /// Run `work` on this app's queue ahead of animation frames.
    func urgent(_ work: @escaping () -> Void) {
        lock.lock()
        priority.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Run any urgent work (queue only).
    private func runPriority() {
        lock.lock()
        let urgent = priority
        priority = []
        lock.unlock()
        for w in urgent { w() }
    }

    /// Forget what we last applied, so the next layout pass rewrites the window.
    func invalidate(_ wid: WindowID) {
        urgent { [self] in lastApplied[wid] = nil }
    }

    /// Purge cached AX state once WindowManager removes `wid` (e.g. `orderOut`-hidden windows).
    func forget(_ wid: WindowID) {
        urgent { [self] in
            elements[wid] = nil
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1
            landedGen[wid] = nil
            offTarget.remove(wid)
            lastSeen[wid] = nil
            unverified.remove(wid)
            limits[wid] = nil
            limitReads[wid] = nil
            resizableCache[wid] = nil
            parkedFrom[wid] = nil
        }
    }

    // MARK: Focus / actions

    /// Make `wid` key (AXMain, then make-key; see CLAUDE.md). `afterFrames`: run
    /// after the frames already queued, else ahead of them.
    func focus(_ wid: WindowID, raise: Bool, afterFrames: Bool = false, done: (@MainActor @Sendable () -> Void)? = nil) {
        let work = { [self] in
            // AXMain first: make-key alone doesn't switch between one app's windows.
            if let el = elements[wid] { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
            SkyLight.makeKeyWindow(pid: pid, wid: wid)
            if raise, let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
            if let done { DispatchQueue.main.async { done() } }
        }
        if afterFrames { self.afterFrames(work) } else { urgent(work) }
    }

    /// A tab replaced `old` at the same frame: `rect` counts as applied, so nothing is written
    /// (discover has already dropped `old`'s state).
    func adopt(_ old: WindowID, as new: WindowID, at rect: Rect?) {
        urgent { [self] in
            lastApplied[new] = rect
            if let r = parkedFrom.removeValue(forKey: old) { parkedFrom[new] = r }
        }
    }

    func raise(_ wid: WindowID) {
        urgent { [self] in
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        }
    }

    private var menuItems: [String: AXUIElement] = [:]   // queue-owned

    /// Press `menu` › `item` in the menu bar (e.g. File › New Window). Elements are cached.
    func pressMenuItem(menu: String, item: String, done: @escaping @MainActor (Bool, UInt64) -> Void) {
        urgent { [self] in
            let t0 = nowNS()
            let key = menu + "\u{1f}" + item
            var ok = false
            if let cached = menuItems[key] {
                ok = AXUIElementPerformAction(cached, kAXPressAction as CFString) == .success
            }
            if !ok, let el = findMenuItem(menu: menu, item: item) {
                menuItems[key] = el
                ok = AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            }
            let ns = nowNS() - t0
            DispatchQueue.main.async { done(ok, ns) }
        }
    }

    private func findMenuItem(menu: String, item: String) -> AXUIElement? {
        func children(_ el: AXUIElement) -> [AXUIElement] {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
            return v as? [AXUIElement] ?? []
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        guard let barItem = children(bar as! AXUIElement).first(where: { string($0, kAXTitleAttribute) == menu }),
              let menuEl = children(barItem).first else { return nil }
        return children(menuEl).first { string($0, kAXTitleAttribute) == item }
    }

    private var parkedFrom: [WindowID: Rect] = [:]   // queue-owned: frames before parking
    private var limits: [WindowID: CGSize] = [:]     // queue-owned: each window's published minimum
    private var limitReads: [WindowID: Int] = [:]
    private var resizableCache: [WindowID: Bool] = [:]
    /// Tests (`simulate-fault ax-batch`): the batched read of a window's attributes is refused.
    nonisolated static let failBatch = AtomicCount()

    private static let hierarchyAttrs: [String] = [kAXWindowsAttribute, kAXFocusedWindowAttribute] + discoverAttrs

    private static func hierarchyError(_ entry: NSDictionary?) -> AXError? {
        guard let raw = entry?.object(forKey: "error"),
              CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID(),
              AXValueGetType(raw as! AXValue) == .axError else { return nil }
        var err = AXError.success
        return AXValueGetValue(raw as! AXValue, .axError, &err) ? err : nil
    }

    /// Park a floating window off-screen, remembering where it was.
    /// `remembered` gets the frame it will come back to (for the parking journal).
    /// `carry` maps the frame it comes back to (its workspace moved to another display).
    func park(_ wid: WindowID, display: Rect, others: [Rect], carry: (@Sendable (Rect) -> Rect)? = nil,
              remembered: (@Sendable (Rect) -> Void)? = nil) {
        urgent { [self] in
            guard let el = elements[wid], let f = frame(of: el) else { return }
            if parkedFrom[wid] == nil { parkedFrom[wid] = f }
            if let carry, let r = parkedFrom[wid] { parkedFrom[wid] = carry(r) }
            if let r = parkedFrom[wid] { remembered?(r) }
            let r = WindowManager.parkRect(display: display, width: f.width, height: f.height, others: others)
            setPosition(el, r)
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1   // a pending recheck mustn't bring it back
        }
    }

    /// Put a parked floating window back where it was; `done(false)` if that isn't known.
    func unpark(_ wid: WindowID, carry: (@Sendable (Rect) -> Rect)? = nil, done: (@Sendable (Bool) -> Void)? = nil) {
        urgent { [self] in
            var restored = false
            if let el = elements[wid], let f = parkedFrom.removeValue(forKey: wid) {
                setPosition(el, carry?(f) ?? f)
                generation[wid] = (generation[wid] ?? 0) + 1
                restored = true
            }
            done?(restored)
        }
    }

    /// Where a window parked before a restart came from (from the parking journal).
    func seedParked(_ wid: WindowID, _ frame: Rect) {
        urgent { [self] in if parkedFrom[wid] == nil { parkedFrom[wid] = frame } }
    }

    /// Toggle native fullscreen: take the app's fullscreen window out, else put `wid` in.
    func toggleFullscreen(_ wid: WindowID?) {
        urgent { [self] in
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
               let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() {
                let el = v as! AXUIElement
                if bool(el, "AXFullScreen") == true {
                    AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, kCFBooleanFalse)
                    return
                }
            }
            guard let wid, let el = elements[wid] else { return }
            AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, kCFBooleanTrue)
        }
    }

    func close(_ wid: WindowID) {
        urgent { [self] in
            generation[wid] = (generation[wid] ?? 0) + 1
            guard let el = elements[wid] else { return }
            var button: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXCloseButtonAttribute as CFString, &button) == .success,
               let b = button, CFGetTypeID(b) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
            }
        }
    }

    // MARK: AX helpers (queue only)

    private func setPosition(_ el: AXUIElement, _ r: Rect) {
        var p = CGPoint(x: r.x, y: r.y)
        if let v = AXValueCreate(.cgPoint, &p) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
    }

    private func setSize(_ el: AXUIElement, _ r: Rect) {
        var s = CGSize(width: r.width, height: r.height)
        if let v = AXValueCreate(.cgSize, &s) {
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
        }
    }

    private func frame(of el: AXUIElement) -> Rect? {
        guard let a = attributes(el, [kAXPositionAttribute as String, kAXSizeAttribute as String]) else { return nil }
        return AppWorker.rect(a[0], a[1])
    }

    static let discoverAttrs = [kAXRoleAttribute, kAXSubroleAttribute, "AXIdentifier", kAXMinimizedAttribute, "AXFullScreen",
                                kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute] as [String]

    /// Several attributes in one round trip; an attribute that errs is nil. Nil if the app
    /// didn't answer.
    private func attributes(_ el: AXUIElement, _ names: [String], error: UnsafeMutablePointer<AXError>? = nil) -> [AnyObject?]? {
        var raw: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        error?.pointee = err
        guard err == .success, let values = raw as? [AnyObject], values.count == names.count else { return nil }
        return values.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }

    private static func rect(_ pos: AnyObject?, _ size: AnyObject?) -> Rect? {
        guard let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return Rect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    private func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func bool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue
    }
}

import AppKit
@preconcurrency import ApplicationServices
import LayoutCore

/// A window as discovered on an app's AX thread.
struct DiscoveredWindow: Sendable {
    let wid: WindowID
    let frame: Rect          // AX global coordinates (top-left origin)
    let resizable: Bool
    let title: String
    var dialog = false       // AXDialog/AXSystemDialog: managed, always floating
}

/// Dialogs (file pickers, alerts) are managed as floating windows, as in
/// Hyprland (and rift's `ax_subrole = "AXDialog", floating = true` rules):
/// kept in front of the tiles, focusable, never tiled.
let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog"]
/// File pickers report themselves as standard (resizable) windows, but say
/// what they are in AXIdentifier.
let dialogIdentifiers: Set<String> = ["open-panel", "save-panel"]

/// One per application. Every AX call for that app runs on its private serial
/// queue, so a slow or hung app only ever blocks itself — never the main
/// thread that owns the model and reacts to keys.
final class AppWorker: @unchecked Sendable {   // state is guarded by `queue` and `lock`
    let pid: pid_t
    let name: String
    let bundleID: String?
    private let queue: DispatchQueue
    private let axApp: AXUIElement

    // Queue-owned state.
    private var elements: [WindowID: AXUIElement] = [:]
    private var lastApplied: [WindowID: Rect] = [:]
    private var generation: [WindowID: Int] = [:]

    // Main-thread-owned.
    var observer: AXObserver?

    /// A frozen app costs its own queue at most this long per AX call.
    static let messagingTimeout: Float = 0.25

    init(app: NSRunningApplication) {
        pid = app.processIdentifier
        name = app.localizedName ?? "pid \(app.processIdentifier)"
        bundleID = app.bundleIdentifier
        queue = DispatchQueue(label: "ax.\(name)", qos: .userInteractive)
        axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, AppWorker.messagingTimeout)
    }

    var appElement: AXUIElement { axApp }

    // MARK: Discovery

    /// Enumerate this app's tileable windows and deliver them on main. Delivers
    /// `nil` when the app didn't answer: that means "unknown", not "no windows".
    /// The app's manageable windows, its focused window, and the windows it
    /// listed that aren't manageable (fullscreen, minimised, not standard), so
    /// a window missing from both was left out by AX, not on purpose.
    /// `stuck`: windows whose attributes timed out (left as they are, rather
    /// than giving up on the whole app).
    /// `skipped` maps each listed-but-unmanageable window to why.
    func discover(_ done: @escaping @MainActor ([DiscoveredWindow]?, WindowID?, [WindowID: String], Set<WindowID>) -> Void) {
        urgent { [self] in
            var found: [DiscoveredWindow] = []
            var skipped: [WindowID: String] = [:]
            var stuck = Set<WindowID>()
            var seen = Set<WindowID>()
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
            if err == .cannotComplete {
                DispatchQueue.main.async { done(nil, nil, [:], []) }
                return
            }
            if err == .success, let wins = value as? [AXUIElement] {
                for w in wins {
                    var wid: CGWindowID = 0
                    // Can fail transiently; a later rescan picks the window up.
                    guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
                    if roleTimedOut(w) {
                        stuck.insert(wid); seen.insert(wid)   // keep its element; ask again later
                        continue
                    }
                    let subrole = string(w, kAXSubroleAttribute) ?? ""
                    let dialog = dialogSubroles.contains(subrole)
                        || dialogIdentifiers.contains(string(w, "AXIdentifier") ?? "")
                    guard string(w, kAXRoleAttribute) == (kAXWindowRole as String),
                          subrole == (kAXStandardWindowSubrole as String) || dialog,
                          bool(w, kAXMinimizedAttribute) != true,
                          bool(w, "AXFullScreen") != true,
                          let frame = frame(of: w) else {
                        skipped[wid] = "\(string(w, kAXRoleAttribute) ?? "?")/\(string(w, kAXSubroleAttribute) ?? "?")"
                            + (bool(w, kAXMinimizedAttribute) == true ? " minimised" : "")
                            + (bool(w, "AXFullScreen") == true ? " fullscreen" : "")
                        continue
                    }
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &settable)
                    AXUIElementSetMessagingTimeout(w, AppWorker.messagingTimeout)
                    elements[wid] = w
                    seen.insert(wid)
                    found.append(DiscoveredWindow(wid: wid, frame: frame, resizable: settable.boolValue,
                                                  title: string(w, kAXTitleAttribute) ?? "", dialog: dialog))
                }
            }
            for gone in Set(elements.keys).subtracting(seen) {
                // A handle that's invalid means the window really closed (still
                // fading out on screen, perhaps): don't mistake it for an AX glitch.
                if let el = elements[gone] {
                    var role: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                        skipped[gone] = "closed"
                    }
                }
                elements[gone] = nil
                lastApplied[gone] = nil
                generation[gone] = nil
            }
            let focused = focusedWindowID()
            DispatchQueue.main.async { done(found, focused, skipped, stuck) }
        }
    }

    /// The app's focused window id, read on the worker queue.
    func readFocused(_ done: @escaping @MainActor (WindowID?) -> Void) {
        urgent { [self] in
            let f = focusedWindowID()
            DispatchQueue.main.async { done(f) }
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

    // Mailbox: callers overwrite the desired frame per window and the queue
    // applies whatever is newest when it gets there, so a slow app gets fewer,
    // larger steps instead of falling behind, and the final frame always lands.
    private let lock = NSLock()
    private var pending: [WindowID: (rect: Rect, final: Bool)] = [:]
    private var pendingDone: [@Sendable (UInt64, Int) -> Void] = []
    private var drainScheduled = false
    private var priority: [() -> Void] = []   // lock-guarded; runs before animation frames
    private var deferred: [() -> Void] = []     // lock-guarded; runs after the next frames
    private var stepsSinceFinal = 0   // queue-owned
    private var enhancedUI: Bool?     // queue-owned; the app's AXEnhancedUserInterface
    /// Called (on this queue) when a window stays larger than its resting frame
    /// after a second try: the width and/or height it won't go below. Set once
    /// at creation.
    var onMinSize: (@Sendable (WindowID, Double?, Double?) -> Void)?
    /// More than a terminal's cell snapping (the 4 px slack below).
    static let minSizeSlack = 24.0
    private var resizeCostEMA: Double = 0   // ms; guarded by `lock`

    /// How long this app takes to apply a size change (moving average, ms).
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

    /// Request frames. `final` marks the resting frame (end of an animation or
    /// an unanimated layout): only finals get the delayed verify-and-retry.
    /// `onDone(ns, steps)` fires on this app's queue after the drain that
    /// applies this request; `steps` = frames applied since the last final.
    func submit(_ batch: [(WindowID, Rect)], final: Bool, onDone: (@Sendable (UInt64, Int) -> Void)? = nil) {
        guard !batch.isEmpty else { return }
        lock.lock()
        for (wid, rect) in batch { pending[wid] = (rect, final) }
        if let onDone { pendingDone.append(onDone) }
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Queue only. Loops until it finds nothing left under the lock, and only
    /// then clears `drainScheduled`: work added while a job runs must not be
    /// stranded waiting for some later event to schedule another drain.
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

    private func applyFrames(_ batch: [WindowID: (rect: Rect, final: Bool)], _ dones: [@Sendable (UInt64, Int) -> Void]) {
        let t0 = nowNS()
        var finals: [(WindowID, Rect, AXUIElement, Int)] = []
        let work = batch.compactMap { (wid, req) -> (WindowID, Rect, AXUIElement, Bool)? in
            guard let el = elements[wid] else { return nil }
            if lastApplied[wid] == req.rect {
                return nil
            }
            return (wid, req.rect, el, req.final)
        }
        if !work.isEmpty {
            // Position-only when the size is unchanged (a resize makes the app
            // re-lay-out; a move doesn't). One EnhancedUserInterface toggle per drain.
            // Read once per app: asking on every batch costs a round trip
            // into the app's (often busy) main thread before every move.
            if enhancedUI == nil { enhancedUI = bool(axApp, "AXEnhancedUserInterface") == true }
            let eui = enhancedUI == true
            if eui { AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
            for (wid, rect, el, final) in work {
                runPriority()
                let previous = lastApplied[wid]
                let sizeChanged = previous == nil || previous!.width != rect.width || previous!.height != rect.height
                if !sizeChanged {
                    setPosition(el, rect)
                } else if let p = previous, rect.width > p.width || rect.height > p.height,
                          AppWorker.fitsOnScreen(x: p.x, y: p.y, width: rect.width, height: rect.height) {
                    // Growing, and the new size fits at the current origin: size
                    // first, so the in-between frame overlaps instead of gapping.
                    // macOS caps a size set to what fits on screen at the current
                    // origin, so when it doesn't fit we must move first.
                    timedSetSize(el, rect)
                    setPosition(el, rect)
                } else {
                    // Shrinking, growing toward a screen edge, or first
                    // placement: position first, then size.
                    setPosition(el, rect)
                    timedSetSize(el, rect)
                }
                lastApplied[wid] = rect
                let g = (generation[wid] ?? 0) + 1
                generation[wid] = g
                if final { finals.append((wid, rect, el, g)) }
            }
            if eui { AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
            stepsSinceFinal += 1
        }
        let steps = stepsSinceFinal
        if batch.values.contains(where: \.final) { stepsSinceFinal = 0 }
        let elapsed = nowNS() - t0
        for done in dones { done(elapsed, steps) }

        // Re-apply resting frames that didn't land (an app clamped or ignored a set).
        guard !finals.isEmpty else { return }
        let settled = finals
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g) in settled where generation[wid] == g {
                guard let actual = frame(of: el) else { continue }
                // 4 px slack: terminals snap their size to whole cells, and
                // fighting that makes the window wiggle.
                if abs(actual.width - rect.width) > 4 || abs(actual.height - rect.height) > 4
                    || abs(actual.x - rect.x) > 4 || abs(actual.y - rect.y) > 4 {
                    setPosition(el, rect)
                    setSize(el, rect)
                    let wider = actual.width > rect.width + AppWorker.minSizeSlack
                    let taller = actual.height > rect.height + AppWorker.minSizeSlack
                    guard wider || taller, onMinSize != nil else { continue }
                    // Still bigger after the second try (not just slow): that's its minimum.
                    queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                        guard generation[wid] == g, let now = frame(of: el) else { return }
                        let w = now.width > rect.width + AppWorker.minSizeSlack ? now.width : nil
                        let h = now.height > rect.height + AppWorker.minSizeSlack ? now.height : nil
                        if w != nil || h != nil { onMinSize?(wid, w, h) }
                    }
                }
            }
        }
    }

    /// Place a window the daemon asked for straight from its "window created"
    /// event into the reserved slot, ahead of the full rescan.
    func placeCreated(_ el: AXUIElement, at rect: Rect, done: @escaping @MainActor (WindowID?, UInt64) -> Void) {
        let work = { [self] in
            let t0 = nowNS()
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0,
                  string(el, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String) else {
                DispatchQueue.main.async { done(nil, nowNS() - t0) }
                return
            }
            AXUIElementSetMessagingTimeout(el, AppWorker.messagingTimeout)
            elements[wid] = el
            setPosition(el, rect)
            setSize(el, rect)
            lastApplied[wid] = rect
            let ns = nowNS() - t0
            DispatchQueue.main.async { done(wid, ns) }
        }
        urgent(work)
    }

    /// Run `work` on this app's queue ahead of queued animation frames.
    /// Everything except animation frames goes through here.
    func urgent(_ work: @escaping () -> Void) {
        lock.lock()
        priority.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Run any urgent work (queue only). Called before and between frame writes.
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

    // MARK: Focus / actions

    /// `afterFrames`: run once the frames already queued for this app are
    /// applied (a workspace switch shouldn't hold its windows back for the
    /// ~17 ms make-key call); otherwise ahead of them.
    /// `keepOrder`: make it key without bringing any window forward (so a
    /// floating window of another app stays in front of it), unless it has
    /// to become its app's main window first, which raises it anyway.
    /// `from`: the app's currently focused window, when focus moves between
    /// two windows of this app; then the switch is announced to the app as a
    /// key-window change (no AXMain, so nothing is raised). Measured with test
    /// windows: the keyboard lands in the target every time with a 5–10 ms gap
    /// between the two events, and a window of another app over it stays in front.
    func focus(_ wid: WindowID, raise: Bool, afterFrames: Bool = false, keepOrder: Bool = false,
               from: WindowID? = nil, done: (@MainActor @Sendable () -> Void)? = nil) {
        let work = { [self] in
            if let from, from != wid {
                SkyLight.postKeyChange(pid: pid, wid: from, becameKey: false)
                usleep(8_000)                  // apps get confused if both arrive at once (yabai)
                SkyLight.postKeyChange(pid: pid, wid: wid, becameKey: true)
                SkyLight.makeKeyWindow(pid: pid, wid: wid, raising: !keepOrder)
                if raise, let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
                if let done { DispatchQueue.main.async { done() } }
                return
            }
            // AXMain first: the make-key call brings the app forward but doesn't
            // switch between two windows of the same app on its own.
            var noRaise = keepOrder && !raise
            if let el = elements[wid] {
                if !noRaise || bool(el, kAXMainAttribute) != true {
                    AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
                    noRaise = false                 // becoming main raised it
                }
            }
            SkyLight.makeKeyWindow(pid: pid, wid: wid, raising: !noRaise)
            if raise, let el = elements[wid] {
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
            if let done { DispatchQueue.main.async { done() } }
        }
        guard afterFrames else { return urgent(work) }
        lock.lock()
        deferred.append(work)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Bring `wid` in front (by focusing it: macOS has no other way to put a
    /// window above another app's), then call `done` on main.
    /// Calls `done` as soon as `wid` is in front of `over` (polled every
    /// 1 ms, up to 150 ms), so the tile's app gets the keyboard back as early
    /// as possible: measured, this app is frontmost ~20 ms instead of ~110.
    /// (Activation alone, or the make-key records without AXMain and AXRaise,
    /// don't bring the window forward.)
    func bringForward(_ wid: WindowID, over: WindowID, done: @escaping @MainActor @Sendable () -> Void) {
        urgent { [self] in
            if let el = elements[wid] { AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue) }
            SkyLight.makeKeyWindow(pid: pid, wid: wid)
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
            let t0 = nowNS()
            while !WindowManager.isInFront(wid, of: over), nowNS() - t0 < 150_000_000 { usleep(1000) }
            DispatchQueue.main.async { done() }
        }
    }

    /// Give `wid` the keyboard again without bringing any of this app's
    /// windows forward.
    /// (No AXMain here: making a window main makes AppKit raise it. It's
    /// still the app's main window from being focused just before.)
    func refocusWithoutRaising(_ wid: WindowID) {
        urgent { [self] in SkyLight.makeKeyWindow(pid: pid, wid: wid, raising: false) }
    }

    func raise(_ wid: WindowID) {
        urgent { [self] in
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        }
    }

    private var menuItems: [String: AXUIElement] = [:]   // queue-owned cache

    /// Press `menu` › `item` in this app's menu bar (e.g. File › New Window).
    /// The element is cached; a stale one is looked up again once.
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

    private var parkedFrom: [WindowID: Rect] = [:]   // queue-owned: floating windows' frames before parking

    /// Park a floating window off-screen, remembering where it was.
    func park(_ wid: WindowID, display: Rect, others: [Rect]) {
        urgent { [self] in
            guard let el = elements[wid], let f = frame(of: el) else { return }
            if parkedFrom[wid] == nil { parkedFrom[wid] = f }
            let r = WindowManager.parkRect(display: display, width: f.width, height: f.height, others: others)
            setPosition(el, r)
            lastApplied[wid] = nil
            generation[wid] = (generation[wid] ?? 0) + 1   // a pending recheck mustn't bring it back
        }
    }

    /// Put a parked floating window back where it was.
    func unpark(_ wid: WindowID, done: (@Sendable () -> Void)? = nil) {
        urgent { [self] in
            if let el = elements[wid], let f = parkedFrom.removeValue(forKey: wid) {
                setPosition(el, f)
            }
            done?()
        }
    }

    /// Native macOS fullscreen (the window moves to its own Space).
    /// If this app's focused window is in native fullscreen, take it out (it
    /// isn't managed while fullscreen, so it's found through the app). Otherwise
    /// put `wid` into fullscreen.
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
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return Rect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    private func roleTimedOut(_ el: AXUIElement) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v) == .cannotComplete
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

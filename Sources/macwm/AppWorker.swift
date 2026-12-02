import AppKit
import ApplicationServices
import LayoutCore

/// A window as discovered on an app's AX thread.
struct DiscoveredWindow {
    let wid: WindowID
    let frame: Rect          // AX global coordinates (top-left origin)
    let resizable: Bool
    let title: String
}

/// One per application. Every AX call for that app runs on its private serial
/// queue, so a slow or hung app only ever blocks itself — never the main
/// thread that owns the model and reacts to keys.
final class AppWorker {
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

    /// Short timeout: a frozen app gives up after 0.25 s (measured exact).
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

    /// Enumerate this app's tileable windows on the worker queue; deliver the
    /// result on main. Element handles are cached (first contact costs 20–40 ms).
    /// Delivers `nil` when the app didn't answer (timeout / hung): that means
    /// "unknown", and must not be mistaken for "all windows closed".
    func discover(_ done: @escaping ([DiscoveredWindow]?, WindowID?) -> Void) {
        urgent { [self] in
            var found: [DiscoveredWindow] = []
            var seen = Set<WindowID>()
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
            if err == .cannotComplete {
                DispatchQueue.main.async { done(nil, nil) }
                return
            }
            if err == .success, let wins = value as? [AXUIElement] {
                for w in wins {
                    var wid: CGWindowID = 0
                    // Lookup can fail transiently (seen after focus storms): skip, a later rescan picks it up.
                    guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
                    if roleTimedOut(w) {
                        DispatchQueue.main.async { done(nil, nil) }
                        return
                    }
                    guard string(w, kAXRoleAttribute) == (kAXWindowRole as String),
                          string(w, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String),
                          bool(w, kAXMinimizedAttribute) != true,
                          bool(w, "AXFullScreen") != true,
                          let frame = frame(of: w) else { continue }
                    var settable: DarwinBoolean = false
                    AXUIElementIsAttributeSettable(w, kAXSizeAttribute as CFString, &settable)
                    AXUIElementSetMessagingTimeout(w, AppWorker.messagingTimeout)
                    elements[wid] = w
                    seen.insert(wid)
                    found.append(DiscoveredWindow(wid: wid, frame: frame, resizable: settable.boolValue,
                                                  title: string(w, kAXTitleAttribute) ?? ""))
                }
            }
            for gone in Set(elements.keys).subtracting(seen) {
                elements[gone] = nil
                lastApplied[gone] = nil
                generation[gone] = nil
            }
            let focused = focusedWindowID()
            DispatchQueue.main.async { done(found, focused) }
        }
    }

    /// The app's focused window id, read on the worker queue.
    func readFocused(_ done: @escaping (WindowID?) -> Void) {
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

    // Mailbox: callers (main thread, animation ticks) overwrite the desired
    // frame per window; the queue drains whatever is newest when it gets to
    // it. A fast app sees every animation frame; a slow resizer (15–20 ms per
    // size set) sees fewer, larger steps instead of falling behind — and the
    // final frame always lands.
    private let lock = NSLock()
    private var pending: [WindowID: (rect: Rect, final: Bool)] = [:]
    private var pendingDone: [(UInt64, Int) -> Void] = []
    private var drainScheduled = false
    private var priority: [() -> Void] = []   // lock-guarded; runs before animation frames
    private var stepsSinceFinal = 0   // queue-owned
    private var resizeCostEMA: Double = 0   // ms; guarded by `lock`

    /// How long this app takes to apply a size change (moving average, ms).
    /// Real apps range from ~10 ms (Ghostty) to ~100 ms (Music).
    var resizeCostMs: Double {
        lock.lock(); defer { lock.unlock() }
        return resizeCostEMA
    }

    private func timedSetSize(_ el: AXUIElement, _ r: Rect) {
        let t0 = nowNS()
        setSize(el, r)
        recordResizeCost(Double(nowNS() - t0) / 1e6)
    }

    private func recordResizeCost(_ ms: Double) {
        lock.lock()
        resizeCostEMA = resizeCostEMA == 0 ? ms : resizeCostEMA * 0.7 + ms * 0.3
        lock.unlock()
    }

    /// Whether a frame at this origin and size lies within one display's
    /// bounds (global, top-left origin; same space as AX).
    static func fitsOnScreen(x: Double, y: Double, width: Double, height: Double) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return true }
        let r = CGRect(x: x, y: y, width: width, height: height).insetBy(dx: 1, dy: 1)
        return ids.prefix(Int(count)).contains { CGDisplayBounds($0).contains(r) }
    }

    /// Request frames. `final` marks the resting frame (end of an animation or
    /// an unanimated layout): only finals get the delayed verify-and-retry.
    /// `onDone(ns, steps)` fires after the drain that applies this request;
    /// `steps` = drains (animation frames actually applied) since the last final.
    func submit(_ batch: [(WindowID, Rect)], final: Bool, onDone: ((UInt64, Int) -> Void)? = nil) {
        guard !batch.isEmpty else { return }
        lock.lock()
        for (wid, rect) in batch { pending[wid] = (rect, final) }
        if let onDone { pendingDone.append(onDone) }
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    /// Queue only. Keeps going until it finds nothing left under the lock, and
    /// only then clears `drainScheduled` — so work added while a job is running
    /// (urgent placement during a slow focus read, say) is never stranded until
    /// some later event happens to schedule another drain.
    private func drain() {
        while true {
            lock.lock()
            let urgent = priority
            let batch = pending
            let dones = pendingDone
            priority = []
            pending = [:]
            pendingDone = []
            if urgent.isEmpty && batch.isEmpty && dones.isEmpty {
                drainScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()
            for w in urgent { w() }
            applyFrames(batch, dones)
        }
    }

    private func applyFrames(_ batch: [WindowID: (rect: Rect, final: Bool)], _ dones: [(UInt64, Int) -> Void]) {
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
            // Position-only when the size didn't change (resize ≈ 100× a move),
            // one EnhancedUserInterface toggle per drain.
            let eui = bool(axApp, "AXEnhancedUserInterface") == true
            if eui { AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
            for (wid, rect, el, final) in work {
                runPriority()
                let previous = lastApplied[wid]
                let sizeChanged = previous == nil || previous!.width != rect.width || previous!.height != rect.height
                if !sizeChanged {
                    setPosition(el, rect)
                } else if let p = previous, rect.width > p.width || rect.height > p.height,
                          AppWorker.fitsOnScreen(x: p.x, y: p.y, width: rect.width, height: rect.height) {
                    // Growing and the new size fits at the current origin: size
                    // first, so the in-between frame overlaps instead of gapping.
                    // (macOS caps a size set to what fits on screen at the
                    // current origin — e.g. a window against the right edge can
                    // only grow by the outer gap — so when it doesn't fit we
                    // must move first.)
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

        // Safety net: check resting frames once things settle and re-apply if
        // the window isn't where we put it (an app clamped or ignored a set).
        guard !finals.isEmpty else { return }
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g) in finals where generation[wid] == g {
                guard let actual = frame(of: el) else { continue }
                // 4 px slack: terminals snap their size to whole cells (Ghostty
                // lands on 1670x920 for 1668x918), and fighting that wiggles.
                if abs(actual.width - rect.width) > 4 || abs(actual.height - rect.height) > 4
                    || abs(actual.x - rect.x) > 4 || abs(actual.y - rect.y) > 4 {
                    setPosition(el, rect)
                    setSize(el, rect)
                }
            }
        }
    }

    /// Fast path for a window the daemon asked for: place the element from the
    /// "window created" event straight into its reserved slot, before the full
    /// rescan — so it lands while the app is still showing it invisibly.
    func placeCreated(_ el: AXUIElement, at rect: Rect, done: @escaping (WindowID?, UInt64) -> Void) {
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

    /// Run `work` on this app's queue ahead of any queued animation frames.
    /// Everything except animation frames goes through here, so a focus,
    /// close, lookup or placement never waits behind a resize animation.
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

    /// Forget what we last applied (e.g. the user dragged the window), so the
    /// next layout pass rewrites it.
    func invalidate(_ wid: WindowID) {
        urgent { [self] in lastApplied[wid] = nil }
    }

    // MARK: Focus / actions

    func focus(_ wid: WindowID, raise: Bool, delivered: (() -> Void)? = nil) {
        urgent { [self] in
            if let delivered { DispatchQueue.main.async(execute: delivered) }
            // Mark it the app's main window first: the private make-key call
            // brings the app forward but doesn't switch between two windows of
            // the same app on its own (verified with two Ghostty windows).
            if let el = elements[wid] {
                AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            SkyLight.makeKeyWindow(pid: pid, wid: wid)
            if raise, let el = elements[wid] {
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
        }
    }

    func raise(_ wid: WindowID) {
        urgent { [self] in
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        }
    }

    private var menuItems: [String: AXUIElement] = [:]   // queue-owned cache

    /// Press `menu` › `item` in this app's menu bar (e.g. File › New Window)
    /// directly over AX — no osascript/System Events round-trip. The element
    /// is cached; a stale one is looked up again once.
    func pressMenuItem(menu: String, item: String, done: @escaping (Bool, UInt64) -> Void) {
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
        }
    }

    /// Put a parked floating window back where it was.
    func unpark(_ wid: WindowID, done: (() -> Void)? = nil) {
        urgent { [self] in
            if let el = elements[wid], let f = parkedFrom.removeValue(forKey: wid) {
                setPosition(el, f)
            }
            done?()
        }
    }

    /// Native macOS fullscreen (the window moves to its own Space).
    func toggleFullscreen(_ wid: WindowID) {
        urgent { [self] in
            guard let el = elements[wid] else { return }
            let on = bool(el, "AXFullScreen") == true
            AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, (on ? kCFBooleanFalse : kCFBooleanTrue)!)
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

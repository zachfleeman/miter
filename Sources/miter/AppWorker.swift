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
}

/// Dialog subroles: managed as floating windows, never tiled (as in Hyprland).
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

    // Main-thread-owned.
    var observer: AXObserver?

    /// Per-call AX timeout for this app.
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

    /// Enumerate the app's windows and deliver them on main: the manageable ones (nil if the
    /// app didn't answer), its focused window, skipped windows with reasons, and `stuck` ones
    /// whose attributes timed out.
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
                    // May fail transiently; a later rescan picks it up.
                    guard _AXUIElementGetWindow(w, &wid) == .success, wid != 0 else { continue }
                    if roleTimedOut(w) {
                        stuck.insert(wid); seen.insert(wid)   // ask again later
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
                // An invalid handle means the window really closed, not an AX glitch.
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

    // Mailbox: callers overwrite each window's desired frame; the queue applies the newest,
    // so a slow app gets fewer, larger steps and the final frame always lands.
    private let lock = NSLock()
    private var pending: [WindowID: (rect: Rect, final: Bool)] = [:]
    private var pendingDone: [@Sendable (UInt64, Int) -> Void] = []
    private var drainScheduled = false
    private var priority: [() -> Void] = []   // lock-guarded; runs before animation frames
    private var deferred: [() -> Void] = []     // lock-guarded; runs after the next frames
    private var stepsSinceFinal = 0   // queue-owned
    private var enhancedUI: Bool?     // queue-owned; AXEnhancedUserInterface
    /// Called on this queue with the width and/or height a window won't shrink below.
    var onMinSize: (@Sendable (WindowID, Double?, Double?) -> Void)?
    /// Above a terminal's cell snapping (the 4 px slack below).
    static let minSizeSlack = 24.0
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
            // Move only when the size is unchanged. AXEnhancedUserInterface is read once per app
            // and toggled once per drain.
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
                    // Growing and fits at the current origin: size first (macOS clamps size to fit there).
                    timedSetSize(el, rect)
                    setPosition(el, rect)
                } else {
                    // Otherwise position first, then size.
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

        // Re-apply resting frames that didn't land.
        guard !finals.isEmpty else { return }
        let settled = finals
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g) in settled where generation[wid] == g {
                guard let actual = frame(of: el) else { continue }
                // 4 px slack: terminals snap to whole cells.
                if abs(actual.width - rect.width) > 4 || abs(actual.height - rect.height) > 4
                    || abs(actual.x - rect.x) > 4 || abs(actual.y - rect.y) > 4 {
                    setPosition(el, rect)
                    setSize(el, rect)
                    let wider = actual.width > rect.width + AppWorker.minSizeSlack
                    let taller = actual.height > rect.height + AppWorker.minSizeSlack
                    guard wider || taller, onMinSize != nil else { continue }
                    // Still bigger after the second try: that's its minimum.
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

    /// Place a just-created window into its reserved slot, ahead of the full rescan.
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

    // MARK: Focus / actions

    /// `afterFrames`: run after the frames already queued, else ahead of them.
    /// `keepOrder`: make key without raising, unless it must become main first.
    /// `from`: the app's focused window; switch key between the two without AXMain (no raise).
    func focus(_ wid: WindowID, raise: Bool, afterFrames: Bool = false, keepOrder: Bool = false,
               from: WindowID? = nil, done: (@MainActor @Sendable () -> Void)? = nil) {
        let work = { [self] in
            if let from, from != wid {
                SkyLight.postKeyChange(pid: pid, wid: from, becameKey: false)
                usleep(8_000)                  // apps get confused if both arrive at once
                SkyLight.postKeyChange(pid: pid, wid: wid, becameKey: true)
                SkyLight.makeKeyWindow(pid: pid, wid: wid, raising: !keepOrder)
                if raise, let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
                if let done { DispatchQueue.main.async { done() } }
                return
            }
            // AXMain first: make-key alone doesn't switch between one app's windows.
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

    /// Bring `wid` in front by focusing it, then call `done` on main as soon as it's
    /// in front of `over` (polled, up to 150 ms).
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

    /// Give `wid` the keyboard again without raising (no AXMain: that raises).
    func refocusWithoutRaising(_ wid: WindowID) {
        urgent { [self] in SkyLight.makeKeyWindow(pid: pid, wid: wid, raising: false) }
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

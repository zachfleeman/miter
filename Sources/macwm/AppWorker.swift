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
        queue.async { [self] in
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
        queue.async { [self] in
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
    private var stepsSinceFinal = 0   // queue-owned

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

    private func drain() {
        lock.lock()
        let batch = pending
        let dones = pendingDone
        pending = [:]
        pendingDone = []
        drainScheduled = false
        lock.unlock()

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
                let previous = lastApplied[wid]
                setPosition(el, rect)
                if previous == nil || previous!.width != rect.width || previous!.height != rect.height {
                    setSize(el, rect)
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

        // Chromium silently drops rapid resizes: check resting frames once
        // things settle and re-apply if the app ignored us.
        guard !finals.isEmpty else { return }
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            for (wid, rect, el, g) in finals where generation[wid] == g {
                guard let actual = frame(of: el) else { continue }
                if abs(actual.width - rect.width) > 1 || abs(actual.height - rect.height) > 1
                    || abs(actual.x - rect.x) > 1 || abs(actual.y - rect.y) > 1 {
                    setPosition(el, rect)
                    setSize(el, rect)
                }
            }
        }
    }

    /// Forget what we last applied (e.g. the user dragged the window), so the
    /// next layout pass rewrites it.
    func invalidate(_ wid: WindowID) {
        queue.async { [self] in lastApplied[wid] = nil }
    }

    // MARK: Focus / actions

    func focus(_ wid: WindowID, raise: Bool) {
        queue.async { [self] in
            SkyLight.makeKeyWindow(pid: pid, wid: wid)
            if raise, let el = elements[wid] {
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
            }
        }
    }

    func raise(_ wid: WindowID) {
        queue.async { [self] in
            if let el = elements[wid] { AXUIElementPerformAction(el, kAXRaiseAction as CFString) }
        }
    }

    /// Native macOS fullscreen (the window moves to its own Space).
    func toggleFullscreen(_ wid: WindowID) {
        queue.async { [self] in
            guard let el = elements[wid] else { return }
            let on = bool(el, "AXFullScreen") == true
            AXUIElementSetAttributeValue(el, "AXFullScreen" as CFString, (on ? kCFBooleanFalse : kCFBooleanTrue)!)
        }
    }

    func close(_ wid: WindowID) {
        queue.async { [self] in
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

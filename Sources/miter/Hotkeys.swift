import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

/// Event taps: an active key tap on a dedicated `.userInteractive` thread (so main-thread
/// AppKit/WindowServer work never stalls key delivery or typing), and a listen-only mouse
/// tap on the main run loop for focus-follows-mouse.
@MainActor
final class Hotkeys {
    private struct KeyState: Sendable {
        var bindings: [KeyBinding]
        var prewarmMods: Set<UInt64> = []
        var hasPrewarmTargets = false
        var lastFlags: UInt64 = 0
        var lastPrewarmAt: UInt64 = 0
        var paused = false
        var appActive = false
        var lastUnboundKeyAt: UInt64 = 0
        var deliveryHardware: [Double] = []
        var deliveryPosted: [Double] = []
    }

    /// Holds the active key tap port for re-enabling on timeout from the tap thread.
    fileprivate final class KeyTapContext: @unchecked Sendable {
        var tap: CFMachPort?
    }

    private nonisolated static let state = OSAllocatedUnfairLock(initialState: KeyState(bindings: []))
    private var keyTap: CFMachPort?
    private var keyContext: KeyTapContext?
    private var keyThread: Thread?
    private var mouseTap: CFMachPort?
    private var mouseTapSource: CFRunLoopSource?
    private var mouseTapIncludesMove = false
    var isMouseTapActive: Bool { mouseTap != nil }
    private var activeObservers: [NSObjectProtocol] = []
    private nonisolated static let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// Always available, whatever the config says.
    nonisolated static let emergencyQuit = KeyBinding(
        key: Int64(kVK_Escape), mods: [.maskCommand, .maskAlternate, .maskControl, .maskShift],
        command: .quit, repeats: false, label: "Cmd+Alt+Ctrl+Shift+Escape")

    private nonisolated static func computePrewarmMods(_ bindings: [KeyBinding]) -> Set<UInt64> {
        var out = Set<UInt64>()
        let bareShift = CGEventFlags.maskShift.rawValue
        for b in bindings {
            let m = b.mods.intersection(relevant).rawValue
            guard m != 0, m != bareShift else { continue }
            switch b.command {
            case .switchWorkspace, .stepWorkspace, .lastWorkspace, .moveToWorkspace, .toggleScratchpad:
                out.insert(m)
            default:
                break
            }
        }
        return out
    }

    nonisolated static func setPrewarmEnabled(_ enabled: Bool) {
        state.withLock { $0.hasPrewarmTargets = enabled }
    }

    init(bindings: [KeyBinding]) {
        Hotkeys.state.withLock {
            $0.bindings = bindings
            $0.prewarmMods = Hotkeys.computePrewarmMods(bindings)
        }
    }

    func update(_ bindings: [KeyBinding]) {
        Hotkeys.state.withLock {
            $0.bindings = bindings
            $0.prewarmMods = Hotkeys.computePrewarmMods(bindings)
        }
    }

    /// While Settings records a shortcut, keys go to it (emergency quit still works).
    nonisolated static var paused: Bool {
        get { state.withLock { $0.paused } }
        set { state.withLock { $0.paused = newValue } }
    }

    /// Timestamp of the last unbound keypress (updated off-main without waking the main thread).
    nonisolated static var lastUnboundKeyAt: UInt64 {
        state.withLock { $0.lastUnboundKeyAt }
    }

    func start() -> Bool {
        let active = NSApp.isActive
        Hotkeys.state.withLock { $0.appActive = active }
        let nc = NotificationCenter.default
        activeObservers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Hotkeys.state.withLock { $0.appActive = true }
        })
        activeObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            Hotkeys.state.withLock { $0.appActive = false }
        })

        let ctx = KeyTapContext()
        let keyMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let keyTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: keyMask,
            callback: keyCallback, userInfo: Unmanaged.passUnretained(ctx).toOpaque()) else { return false }
        ctx.tap = keyTap
        self.keyContext = ctx
        self.keyTap = keyTap

        // Attach the key tap to a dedicated `.userInteractive` run loop so main-thread AppKit
        // stalls never delay key swallowing or normal typing.
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let tapPort = keyTap
        let thread = Thread {
            let wgToken = Workgroup.shared.joinCurrentThread()
            defer { if let wgToken { Workgroup.shared.leaveCurrentThread(wgToken) } }
            let source = CFMachPortCreateRunLoopSource(nil, tapPort, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tapPort, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "miter.hotkeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        self.keyThread = thread

        installMouseTap(includeMouseMoved: manager.config.focusFollowsMouse)
        return true
    }

    /// Installs (or recreates) the listen-only mouse tap. Excludes `mouseMoved` when
    /// `focus_follows_mouse` is off so pointer movement never wakes `@MainActor`.
    func setFocusFollowsMouse(_ enabled: Bool) {
        guard mouseTap == nil || mouseTapIncludesMove != enabled else { return }
        installMouseTap(includeMouseMoved: enabled)
    }

    private func installMouseTap(includeMouseMoved: Bool) {
        if let src = mouseTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            mouseTapSource = nil
        }
        if let old = mouseTap {
            CGEvent.tapEnable(tap: old, enable: false)
            CFMachPortInvalidate(old)
            mouseTap = nil
        }
        mouseTapIncludesMove = includeMouseMoved
        var mask = CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        if includeMouseMoved {
            mask |= CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: mouseCallback, userInfo: me) {
            let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
            self.mouseTap = tap
            self.mouseTapSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        } else {
            print("couldn't create the mouse event tap: focus follows mouse and drag handling are off")
        }
    }

    private nonisolated static func recordDeliveryLocked(_ s: inout KeyState, _ stamp: CGEventTimestamp, posted: Bool) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now >= stamp else { return }
        let ms = Double(now - stamp) / 1e6
        guard ms < 1000 else { return }
        if posted { s.deliveryPosted = Array((s.deliveryPosted + [ms]).suffix(200)) }
        else { s.deliveryHardware = Array((s.deliveryHardware + [ms]).suffix(200)) }
    }

    static var deliverySummary: String {
        let (hw, posted) = state.withLock { ($0.deliveryHardware, $0.deliveryPosted) }
        func stats(_ xs: [Double]) -> String {
            guard !xs.isEmpty else { return "none yet" }
            let s = xs.sorted()
            return String(format: "median %.1f ms, p90 %.1f ms (n=%d)", s[s.count / 2], s[min(s.count - 1, s.count * 9 / 10)], s.count)
        }
        return "key delivery to the tap: hardware \(stats(hw)); posted \(stats(posted))"
    }

    /// Clears cached modifier bits when Secure Text Input may have swallowed `.flagsChanged` releases.
    func clearModifierFlags() {
        Hotkeys.state.withLock { $0.lastFlags = 0 }
    }

    fileprivate nonisolated static func handleKeyOffMain(_ type: CGEventType, _ event: CGEvent, ctx: KeyTapContext) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = ctx.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .flagsChanged {
            let mods = event.flags.intersection(Hotkeys.relevant).rawValue
            let shouldPrewarm: Bool = state.withLock { s in
                let prev = s.lastFlags
                s.lastFlags = mods
                // Rising press edge only (`mods & ~prev != 0`), and only when hidden corner-parked
                // targets actually exist so normal Cmd+C/Alt+Arrow never wakes `@MainActor` idly.
                guard s.hasPrewarmTargets, mods != 0, (mods & ~prev) != 0,
                      !(s.paused && s.appActive), s.prewarmMods.contains(mods) else { return false }
                let now = nowNS()
                guard now &- s.lastPrewarmAt >= 400_000_000 else { return false }
                s.lastPrewarmAt = now
                return true
            }
            if shouldPrewarm {
                // Short workgroup burst ensures the main-queue dispatch and worker prewarm run on P-cores;
                // `prewarmHiddenWorkers()` extends it when candidates exist or calls `finishIfIdle()`.
                Workgroup.shared.beginBurst(deadlineMs: 4.0, tailMs: 8.0)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { if manager != nil { manager.prewarmHiddenWorkers() } }
                }
            }
            return false
        }
        guard type == .keyDown else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection(Hotkeys.relevant)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        // Emergency quit always wins — never shadowed by user `[keys]` or `Hotkeys.paused`.
        if key == Hotkeys.emergencyQuit.key && mods == Hotkeys.emergencyQuit.mods {
            if !isRepeat {
                Workgroup.shared.beginBurst()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { _ = manager.run(Hotkeys.emergencyQuit.command, from: "key") }
                }
            }
            return true
        }
        let stamp = event.timestamp
        let posted = event.getIntegerValueField(.eventSourceUnixProcessID) != 0
        let match: KeyBinding? = state.withLock { s in
            if s.paused && s.appActive { return nil }
            guard let b = s.bindings.last(where: { $0.key == key && $0.mods == mods }) else {
                s.lastUnboundKeyAt = nowNS()
                return nil
            }
            if !isRepeat { recordDeliveryLocked(&s, stamp, posted: posted) }
            return b
        }
        guard let b = match else { return false }
        if !isRepeat || b.repeats {
            let cmd: Command
            if isRepeat, case .resize(let px, let axis, let window, _) = b.command {
                cmd = .resize(pixels: px, axis: axis, window: window, isRepeat: true)
            } else {
                cmd = b.command
            }
            Workgroup.shared.beginBurst()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { _ = manager.run(cmd, from: "key") }
            }
        }
        return true
    }

    fileprivate func handleMouse(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
            return
        }
        switch type {
        case .leftMouseUp: manager.mouseUp(at: event.location)
        case .leftMouseDragged: manager.mouseDragged()
        default: manager.mouseMoved(to: event.location)
        }
    }
}

// Key tap runs on its dedicated `.userInteractive` thread (never touches @MainActor directly).
private let keyCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let ctx = Unmanaged<Hotkeys.KeyTapContext>.fromOpaque(userInfo).takeUnretainedValue()
    return Hotkeys.handleKeyOffMain(type, event, ctx: ctx) ? nil : Unmanaged.passUnretained(event)
}

// Mouse tap is listen-only on the main run loop.
private let mouseCallback: CGEventTapCallBack = { _, type, event, userInfo in
    if let userInfo {
        nonisolated(unsafe) let ev = event, info = userInfo
        MainActor.assumeIsolated { Unmanaged<Hotkeys>.fromOpaque(info).takeUnretainedValue().handleMouse(type, ev) }
    }
    return Unmanaged.passUnretained(event)
}

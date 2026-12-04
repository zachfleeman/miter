import ApplicationServices
import Carbon.HIToolbox

/// Two event taps on the main run loop:
/// - keys: an active tap. Table lookup, run the command synchronously
///   (microseconds), swallow only keys we bind.
/// - mouse: listen-only, so focus-follows-mouse can never delay the pointer.
@MainActor
final class Hotkeys {
    private var bindings: [KeyBinding]
    private var keyTap: CFMachPort?
    private var mouseTap: CFMachPort?
    private static let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// Always available, whatever the config says.
    static let emergencyQuit = KeyBinding(
        key: Int64(kVK_Escape), mods: [.maskCommand, .maskAlternate, .maskControl, .maskShift],
        command: .quit, repeats: false, label: "Cmd+Alt+Ctrl+Shift+Escape")

    init(bindings: [KeyBinding]) { self.bindings = bindings + [Hotkeys.emergencyQuit] }

    func update(_ bindings: [KeyBinding]) { self.bindings = bindings + [Hotkeys.emergencyQuit] }

    /// While a shortcut is being recorded in Settings, keys reach it instead of
    /// running their bindings (the emergency quit still works).
    nonisolated(unsafe) static var paused = false

    func start() -> Bool {
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let keyTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: keyCallback, userInfo: me) else { return false }
        self.keyTap = keyTap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, keyTap, 0), .commonModes)
        CGEvent.tapEnable(tap: keyTap, enable: true)

        if let mouseTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.mouseMoved.rawValue)
                | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
                | CGEventMask(1 << CGEventType.leftMouseDragged.rawValue),
            callback: mouseCallback, userInfo: me) {
            self.mouseTap = mouseTap
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, mouseTap, 0), .commonModes)
            CGEvent.tapEnable(tap: mouseTap, enable: true)
        } else {
            print("couldn't create the mouse event tap: focus follows mouse and drag handling are off")
        }
        return true
    }

    /// Returns true to swallow the event.
    /// How late bound keys reach the tap: from the event's own timestamp
    /// (uptime nanoseconds, when the key happened) to now. Hardware and posted
    /// (synthetic) keys kept apart; `miter ctl dump` shows both.
    nonisolated(unsafe) static var delivery: (hardware: [Double], posted: [Double]) = ([], [])

    static func recordDelivery(_ stamp: CGEventTimestamp, posted: Bool) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now >= stamp else { return }
        let ms = Double(now - stamp) / 1e6
        guard ms < 1000 else { return }
        if posted { delivery.posted = Array((delivery.posted + [ms]).suffix(200)) }
        else { delivery.hardware = Array((delivery.hardware + [ms]).suffix(200)) }
    }

    static var deliverySummary: String {
        func stats(_ xs: [Double]) -> String {
            guard !xs.isEmpty else { return "none yet" }
            let s = xs.sorted()
            return String(format: "median %.1f ms, p90 %.1f ms (n=%d)", s[s.count / 2], s[min(s.count - 1, s.count * 9 / 10)], s.count)
        }
        return "key delivery to the tap: hardware \(stats(delivery.hardware)); posted \(stats(delivery.posted))"
    }

    fileprivate func handleKey(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
            return false
        }
        guard type == .keyDown else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection(Hotkeys.relevant)
        if Hotkeys.paused, !(key == Hotkeys.emergencyQuit.key && mods == Hotkeys.emergencyQuit.mods) { return false }
        guard let b = bindings.first(where: { $0.key == key && $0.mods == mods }) else { return false }
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !isRepeat { Hotkeys.recordDelivery(event.timestamp, posted: event.getIntegerValueField(.eventSourceUnixProcessID) != 0) }
        if !isRepeat || b.repeats { manager.run(b.command) }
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

// Both taps are on the main run loop, so the callbacks run on main.
private let keyCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    nonisolated(unsafe) let ev = event, info = userInfo
    let swallow = MainActor.assumeIsolated {
        Unmanaged<Hotkeys>.fromOpaque(info).takeUnretainedValue().handleKey(type, ev)
    }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

private let mouseCallback: CGEventTapCallBack = { _, type, event, userInfo in
    if let userInfo {
        nonisolated(unsafe) let ev = event, info = userInfo
        MainActor.assumeIsolated { Unmanaged<Hotkeys>.fromOpaque(info).takeUnretainedValue().handleMouse(type, ev) }
    }
    return Unmanaged.passUnretained(event)
}

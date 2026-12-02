import ApplicationServices
import Carbon.HIToolbox

/// Two event taps on the main run loop:
/// - keys: an active tap. Table lookup, run the command synchronously
///   (microseconds), swallow only keys we bind.
/// - mouse: listen-only, so focus-follows-mouse can never delay the pointer.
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
                | CGEventMask(1 << CGEventType.leftMouseUp.rawValue),
            callback: mouseCallback, userInfo: me) {
            self.mouseTap = mouseTap
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, mouseTap, 0), .commonModes)
            CGEvent.tapEnable(tap: mouseTap, enable: true)
        } else {
            print("couldn't create the mouse event tap: focus follows mouse and drag handling are off")
        }
        return true
    }

    fileprivate func handleKey(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection(Hotkeys.relevant)
        guard let b = bindings.first(where: { $0.key == key && $0.mods == mods }) else {
            return Unmanaged.passUnretained(event)
        }
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !isRepeat || b.repeats { manager.run(b.command) }
        return nil
    }

    fileprivate func handleMouse(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
            return
        }
        if type == .leftMouseUp { manager.mouseUp(at: event.location) } else { manager.mouseMoved(to: event.location) }
    }
}

private let keyCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<Hotkeys>.fromOpaque(userInfo).takeUnretainedValue().handleKey(type, event)
}

private let mouseCallback: CGEventTapCallBack = { _, type, event, userInfo in
    if let userInfo { Unmanaged<Hotkeys>.fromOpaque(userInfo).takeUnretainedValue().handleMouse(type, event) }
    return Unmanaged.passUnretained(event)
}

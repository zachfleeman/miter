import ApplicationServices
import Carbon.HIToolbox
import LayoutCore

/// Global hotkeys via a CGEventTap on the main run loop. The callback does a
/// table lookup and runs the command synchronously (microseconds); only keys
/// we bind are swallowed, everything else passes through untouched.
final class Hotkeys {
    struct Binding {
        let key: Int64
        let mods: CGEventFlags
        let command: Command
        let repeats: Bool
    }

    private var bindings: [Binding] = []
    private var tap: CFMachPort?
    private static let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// Omarchy's tiling keymap with `mod` standing in for Super.
    init(mod: CGEventFlags) {
        let shift = mod.union(.maskShift)
        let arrows: [(Int, Direction)] = [(kVK_LeftArrow, .left), (kVK_RightArrow, .right),
                                          (kVK_UpArrow, .up), (kVK_DownArrow, .down)]
        for (key, dir) in arrows {
            bindings.append(Binding(key: Int64(key), mods: mod, command: .focus(dir), repeats: false))
            bindings.append(Binding(key: Int64(key), mods: shift, command: .swap(dir), repeats: false))
        }
        bindings += [
            Binding(key: Int64(kVK_ANSI_J), mods: mod, command: .toggleSplit, repeats: false),
            Binding(key: Int64(kVK_ANSI_T), mods: mod, command: .toggleFloat, repeats: false),
            Binding(key: Int64(kVK_ANSI_W), mods: mod, command: .close, repeats: false),
            Binding(key: Int64(kVK_ANSI_Minus), mods: mod, command: .resize(-0.05), repeats: true),
            Binding(key: Int64(kVK_ANSI_Equal), mods: mod, command: .resize(0.05), repeats: true),
            Binding(key: Int64(kVK_ANSI_R), mods: shift, command: .retile, repeats: false),
            Binding(key: Int64(kVK_Escape), mods: shift, command: .quit, repeats: false),
        ]
    }

    func start() -> Bool {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: tapCallback, userInfo: me) else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection(Hotkeys.relevant)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        guard let b = bindings.first(where: { $0.key == key && $0.mods == mods }) else {
            return Unmanaged.passUnretained(event)
        }
        if !isRepeat || b.repeats { manager.run(b.command) }
        return nil
    }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<Hotkeys>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event)
}

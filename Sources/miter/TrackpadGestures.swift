import AppKit
import CMiterRuntime
import Darwin
import Foundation
import os

/// Optional raw multi-finger trackpad workspace gesture recognizer via
/// `MultitouchSupport.framework` (`[settings] trackpad_gestures = true`, OFF by default).
///
/// Strictly opt-in so standard macOS 3/4-finger Mission Control / Space swipes remain untouched
/// unless explicitly enabled. Loaded dynamically via `dlopen` (zero link dependency) and stopped
/// cleanly on sleep, screen lock, disable, and exit.
final class TrackpadGestures: @unchecked Sendable {
    static let shared = TrackpadGestures()

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias ContactCallback = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafePointer<miter_mt_touch_t>?,
        Int32,
        Double,
        Int32
    ) -> Int32
    private typealias RegisterCbFn = @convention(c) (UnsafeMutableRawPointer, ContactCallback) -> Void
    private typealias UnregisterCbFn = @convention(c) (UnsafeMutableRawPointer, ContactCallback) -> Void
    private typealias DeviceStartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias DeviceStopFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    private struct API: @unchecked Sendable {
        let createList: CreateListFn
        let registerCb: RegisterCbFn
        let unregisterCb: UnregisterCbFn
        let start: DeviceStartFn
        let stop: DeviceStopFn

        static let loaded: API? = {
            guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY) else {
                return nil
            }
            func sym<T>(_ name: String, _: T.Type) -> T? {
                dlsym(h, name).map { unsafeBitCast($0, to: T.self) }
            }
            guard let createList = sym("MTDeviceCreateList", CreateListFn.self),
                  let registerCb = sym("MTRegisterContactFrameCallback", RegisterCbFn.self),
                  let unregisterCb = sym("MTUnregisterContactFrameCallback", UnregisterCbFn.self),
                  let start = sym("MTDeviceStart", DeviceStartFn.self),
                  let stop = sym("MTDeviceStop", DeviceStopFn.self) else {
                return nil
            }
            return API(createList: createList, registerCb: registerCb, unregisterCb: unregisterCb, start: start, stop: stop)
        }()
    }

    private struct DeviceBox: @unchecked Sendable {
        let obj: AnyObject
    }

    private struct State: @unchecked Sendable {
        var devices: [DeviceBox] = []       // retains MTDeviceRef CF objects while running
        var running = false
        var requiredFingers: Int = 3
        var onSwipe: (@Sendable (Bool) -> Void)?

        // Per-device recognizer state so built-in + Bluetooth trackpads never interleave frames
        // into one shared gesture (normalized trackpad coordinates 0...1).
        struct Gesture: Sendable {
            var tracking = false
            var startX: Float = 0
            var startY: Float = 0
            var triggered = false
        }
        var gestureByDevice: [UInt: Gesture] = [:]
        var lastTriggerNS: UInt64 = 0   // global cooldown so two trackpads cannot double-trigger
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isRunning: Bool { state.withLock { $0.running } }

    /// Starts listening on all attached Apple trackpads for horizontal N-finger swipes.
    @discardableResult
    func start(fingers: Int, onSwipe: @escaping @Sendable (Bool) -> Void) -> Bool {
        let clamped = min(5, max(3, fingers))
        stop()
        guard let api = API.loaded,
              let arr = api.createList()?.takeRetainedValue() else { return false }
        let count = CFArrayGetCount(arr)
        guard count > 0 else { return false }

        var retained: [DeviceBox] = []
        retained.reserveCapacity(count)
        for i in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(arr, i) else { continue }
            let obj = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
            retained.append(DeviceBox(obj: obj))
        }
        guard !retained.isEmpty else { return false }
        let devices = retained

        state.withLock { s in
            s.devices = devices
            s.requiredFingers = clamped
            s.onSwipe = onSwipe
            s.gestureByDevice.removeAll()
            s.running = true
        }

        for box in devices {
            let ptr = Unmanaged.passUnretained(box.obj).toOpaque()
            api.registerCb(ptr, TrackpadGestures.contactCallback)
            api.start(ptr, 0)
        }
        return true
    }

    func stop() {
        let toStop = state.withLock { s -> [DeviceBox] in
            guard s.running || !s.devices.isEmpty else { return [] }
            let devs = s.devices
            s.devices.removeAll()
            s.running = false
            s.onSwipe = nil
            s.gestureByDevice.removeAll()
            return devs
        }
        guard !toStop.isEmpty, let api = API.loaded else { return }
        for box in toStop {
            let ptr = Unmanaged.passUnretained(box.obj).toOpaque()
            api.stop(ptr)
            api.unregisterCb(ptr, TrackpadGestures.contactCallback)
        }
    }

    private static let contactCallback: ContactCallback = { dev, touches, count, _, _ in
        let key = dev.map { UInt(bitPattern: $0) } ?? 0
        guard let touches, count > 0 else {
            TrackpadGestures.shared.handleFrame(deviceKey: key, activeCount: 0, centroidX: 0, centroidY: 0)
            return 0
        }
        var active = 0
        var sumX: Float = 0
        var sumY: Float = 0
        let n = Int(count)
        for i in 0..<n {
            let t = touches[i]
            // MTTouchState: 3 = MakeTouch / touching, 4 = Touching.
            if t.state == 3 || t.state == 4 {
                active += 1
                sumX += t.normalized.pos.x
                sumY += t.normalized.pos.y
            }
        }
        if active > 0 {
            let inv = 1.0 / Float(active)
            TrackpadGestures.shared.handleFrame(deviceKey: key, activeCount: active, centroidX: sumX * inv, centroidY: sumY * inv)
        } else {
            TrackpadGestures.shared.handleFrame(deviceKey: key, activeCount: 0, centroidX: 0, centroidY: 0)
        }
        return 0
    }

    private func handleFrame(deviceKey: UInt, activeCount: Int, centroidX: Float, centroidY: Float) {
        let now = nowNS()
        let fired: (forward: Bool, cb: @Sendable (Bool) -> Void)? = state.withLock { s in
            guard s.running, let cb = s.onSwipe else { return nil }
            var g = s.gestureByDevice[deviceKey] ?? State.Gesture()
            defer { s.gestureByDevice[deviceKey] = g }
            if activeCount > s.requiredFingers {
                // Extra fingers cancel the gesture until the finger count drops below `requiredFingers`
                // so a 4-finger Mission Control swipe (3→4→3 landing/lift) never triggers a 3-finger switch.
                g.tracking = true
                g.triggered = true
                return nil
            }
            if activeCount < s.requiredFingers {
                g.tracking = false
                g.triggered = false
                return nil
            }
            if !g.tracking {
                g.tracking = true
                g.startX = centroidX
                g.startY = centroidY
                g.triggered = false
                return nil
            }
            guard !g.triggered else { return nil }
            // Cooldown prevents double-triggering on rapid lift/settle bounces.
            guard now &- s.lastTriggerNS > 280_000_000 else { return nil }
            let dx = centroidX - g.startX
            let dy = centroidY - g.startY
            if abs(dx) >= 0.14 && abs(dx) >= abs(dy) * 1.8 {
                g.triggered = true
                s.lastTriggerNS = now
                // Natural direction: swiping fingers left advances to next workspace.
                return (dx < 0, cb)
            }
            return nil
        }
        if let fired {
            fired.cb(fired.forward)
        }
    }
}

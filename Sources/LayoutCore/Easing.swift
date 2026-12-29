import Foundation

// Animation curves (cubic beziers and analytical springs).

/// Cubic bezier from (0,0) to (1,1), CSS style. Call it with a progress to ease it.
public struct CubicBezier: Sendable {
    public let x1, y1, x2, y2: Double

    public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
    }

    /// The default window curve.
    public static let easeOutQuint = CubicBezier(0.23, 1, 0.32, 1)

    /// Curves offered in settings, keyed by `animation_curve` name.
    public static let presets: [(name: String, title: String, curve: CubicBezier)] = [
        ("ease_out_quint", "Ease-out quint", easeOutQuint),
        ("ease_out_cubic", "Ease out", CubicBezier(0.33, 1, 0.68, 1)),
        ("ease_in_out", "Ease in and out", CubicBezier(0.65, 0, 0.35, 1)),
        ("ease_out_back", "Overshoot", CubicBezier(0.34, 1.56, 0.64, 1)),
        ("linear", "Linear", CubicBezier(0, 0, 1, 1)),
    ]

    private func coord(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t
    }

    private func slope(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * p1 + 6 * u * t * (p2 - p1) + 3 * t * t * (1 - p2)
    }

    public func callAsFunction(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        // Solve x(t) = x: Newton, then bisection if the slope is flat.
        var t = x
        for _ in 0..<8 {
            let err = coord(t, x1, x2) - x
            if abs(err) < 1e-6 { return coord(t, y1, y2) }
            let d = slope(t, x1, x2)
            if abs(d) < 1e-6 { break }
            t -= err / d
        }
        var lo = 0.0, hi = 1.0
        t = x
        for _ in 0..<40 {
            let v = coord(t, x1, x2)
            if abs(v - x) < 1e-6 { break }
            if v < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return coord(t, y1, y2)
    }
}

extension Rect {
    /// Linear interpolation toward `other`.
    public func lerp(to other: Rect, _ t: Double) -> Rect {
        Rect(x: x + (other.x - x) * t,
             y: y + (other.y - y) * t,
             width: width + (other.width - width) * t,
             height: height + (other.height - height) * t)
    }

    /// Quantizes a non-overshooting `moveOnly` animation step to whole pixels without stalling in
    /// the sub-pixel spring/bezier tail. Outside `tailPx` (e.g. a mid-flight retarget reversing
    /// velocity), rounds freely so velocity carry never freezes; once every axis is within `tailPx`
    /// of `target`, steps monotonically by at least 1 px per refresh toward `target`.
    public static func quantizeMoveOnly(raw: Rect, shown: Rect, target: Rect, tailPx: Double = 6.0) -> (rect: Rect, done: Bool) {
        let nearAll = abs(target.x - shown.x) <= tailPx && abs(target.y - shown.y) <= tailPx
        if !nearAll {
            let out = Rect(x: raw.x.rounded(), y: raw.y.rounded(),
                           width: target.width.rounded(), height: target.height.rounded())
            let done = abs(out.x - target.x.rounded()) < 0.5 && abs(out.y - target.y.rounded()) < 0.5
            return (done ? target : out, done)
        }
        func stepAxis(_ rawV: Double, _ shownV: Double, _ targetV: Double) -> Double {
            let s = shownV.rounded(), t = targetV.rounded()
            if s == t { return t }
            let dir: Double = t > s ? 1 : -1
            var r = rawV.rounded()
            if (r - s) * dir < 0 { r = s }
            if (t - r) * dir < 0 { r = t }
            if r == s { r = s + dir }
            return r
        }
        let nx = stepAxis(raw.x, shown.x, target.x)
        let ny = stepAxis(raw.y, shown.y, target.y)
        let done = abs(nx - target.x.rounded()) < 0.5 && abs(ny - target.y.rounded()) < 0.5
        let out = done ? target : Rect(x: nx, y: ny, width: target.width.rounded(), height: target.height.rounded())
        return (out, done)
    }
}

/// Analytical damped harmonic oscillator for native interactive spring physics.
/// Unconditionally stable for any timestep `dt` and velocity-preserving across mid-flight retargets.
public struct Spring: Sendable, Equatable {
    /// Undamped natural period in seconds (smaller = snappier).
    public let response: Double
    /// 1.0 = critically damped (zero overshoot), < 1.0 = underdamped bounce, > 1.0 = overdamped.
    public let dampingRatio: Double

    public init(response: Double, dampingRatio: Double) {
        self.response = response.isFinite ? max(0.04, response) : 0.24
        self.dampingRatio = dampingRatio.isFinite ? max(0.2, dampingRatio) : 0.98
    }

    /// Crisp interactive spring (critically damped, zero overshoot, fast settle).
    public static let snappy = Spring(response: 0.18, dampingRatio: 1.0)
    /// Critically damped smooth spring (zero overshoot).
    public static let smooth = Spring(response: 0.28, dampingRatio: 1.0)
    /// Energetic subtle-overshoot spring.
    public static let bouncy = Spring(response: 0.26, dampingRatio: 0.82)
    /// Fast pop-in / scratchpad / close spring.
    public static let quick = Spring(response: 0.16, dampingRatio: 1.0)
    /// Ultra-crisp pure-GPU focus border glide (~145 ms settle with velocityEpsilon = 12).
    public static let focusGlide = Spring(response: 0.085, dampingRatio: 1.0)

    /// Advances `(value, velocity)` toward `target` by `dt` seconds.
    public func step(value: inout Double, velocity: inout Double, target: Double, dt: Double) {
        guard dt > 0 else { return }
        if !dt.isFinite {
            value = target
            velocity = 0
            return
        }
        let w0 = (2.0 * Double.pi) / response
        let z = dampingRatio
        let u0 = value - target
        let v0 = velocity

        let u: Double
        let v: Double
        if abs(z - 1.0) < 1e-4 {
            // Critically damped
            let e = exp(-w0 * dt)
            if e == 0 {
                u = 0; v = 0
            } else {
                let c2 = v0 + w0 * u0
                u = (u0 + c2 * dt) * e
                v = (v0 - w0 * c2 * dt) * e
            }
        } else if z < 1.0 {
            // Underdamped
            let wd = w0 * sqrt(1.0 - z * z)
            let e = exp(-z * w0 * dt)
            if e == 0 || !(wd * dt).isFinite {
                u = 0; v = 0
            } else {
                let cosT = cos(wd * dt)
                let sinT = sin(wd * dt)
                let a = u0
                let b = (v0 + z * w0 * u0) / wd
                u = e * (a * cosT + b * sinT)
                v = e * ((b * wd - a * z * w0) * cosT - (a * wd + b * z * w0) * sinT)
            }
        } else {
            // Overdamped (cancellation-free root form)
            let s = z + sqrt(z * z - 1.0)
            let r1 = -w0 / s
            let r2 = -w0 * s
            let e1 = exp(r1 * dt)
            let e2 = exp(r2 * dt)
            if e1 == 0 && e2 == 0 {
                u = 0; v = 0
            } else {
                let c1 = (v0 - r2 * u0) / (r1 - r2)
                let c2 = u0 - c1
                u = c1 * e1 + c2 * e2
                v = c1 * r1 * e1 + c2 * r2 * e2
            }
        }
        value = target + u
        velocity = v
    }
}

/// One scalar channel driven by a `Spring`, preserving velocity across retargets.
public struct SpringValue: Sendable, Equatable {
    public var value: Double
    public var velocity: Double
    public var target: Double

    public init(value: Double, target: Double, velocity: Double = 0) {
        self.value = value
        self.target = target
        self.velocity = velocity
    }

    /// Advances by `dt`; returns `true` when settled within `epsilon`.
    @discardableResult
    public mutating func step(dt: Double, spring: Spring, epsilon: Double = 0.5, velocityEpsilon: Double = 2.0) -> Bool {
        spring.step(value: &value, velocity: &velocity, target: target, dt: dt)
        if abs(value - target) <= epsilon && abs(velocity) <= velocityEpsilon {
            value = target
            velocity = 0
            return true
        }
        return false
    }
}

/// 4-channel spring-driven rectangle (`x, y, width, height`) preserving velocity on retarget.
public struct SpringRect: Sendable, Equatable {
    public var x, y, width, height: SpringValue

    public init(from: Rect, to: Rect) {
        x = SpringValue(value: from.x, target: to.x)
        y = SpringValue(value: from.y, target: to.y)
        width = SpringValue(value: from.width, target: to.width)
        height = SpringValue(value: from.height, target: to.height)
    }

    public var current: Rect { Rect(x: x.value, y: y.value, width: max(1, width.value), height: max(1, height.value)) }
    public var target: Rect { Rect(x: x.target, y: y.target, width: width.target, height: height.target) }

    public mutating func retarget(to rect: Rect) {
        x.target = rect.x
        y.target = rect.y
        width.target = rect.width
        height.target = rect.height
    }

    /// Advances all 4 channels by `dt`; returns `true` once every channel has settled.
    @discardableResult
    public mutating func step(dt: Double, spring: Spring, epsilon: Double = 0.5, velocityEpsilon: Double = 2.0) -> Bool {
        let sx = x.step(dt: dt, spring: spring, epsilon: epsilon, velocityEpsilon: velocityEpsilon)
        let sy = y.step(dt: dt, spring: spring, epsilon: epsilon, velocityEpsilon: velocityEpsilon)
        let sw = width.step(dt: dt, spring: spring, epsilon: epsilon, velocityEpsilon: velocityEpsilon)
        let sh = height.step(dt: dt, spring: spring, epsilon: epsilon, velocityEpsilon: velocityEpsilon)
        return sx && sy && sw && sh
    }
}

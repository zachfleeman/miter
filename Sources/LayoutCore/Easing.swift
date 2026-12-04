// Animation curves, matching Hyprland's `bezier` definitions.

/// Cubic bezier from (0,0) to (1,1), CSS/Hyprland style. Call it with a progress to ease it.
public struct CubicBezier: Sendable {
    public let x1, y1, x2, y2: Double

    public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
    }

    /// Omarchy's window curve.
    public static let easeOutQuint = CubicBezier(0.23, 1, 0.32, 1)

    /// Curves offered in settings, keyed by `animation_curve` name.
    public static let presets: [(name: String, title: String, curve: CubicBezier)] = [
        ("ease_out_quint", "Omarchy (ease-out quint)", easeOutQuint),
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
}

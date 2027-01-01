// Geometry without CoreGraphics. Coordinates are AX-style (top-left origin).

public struct Rect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    /// Shrinks the rect by `gap` on every side.
    public func inset(by gap: Double) -> Rect {
        Rect(x: x + gap, y: y + gap,
             width: max(0, width - 2 * gap),
             height: max(0, height - 2 * gap))
    }

    /// Rounds to whole pixels, as AX frames are.
    public var rounded: Rect {
        Rect(x: x.rounded(), y: y.rounded(),
             width: width.rounded(), height: height.rounded())
    }

    /// True when `other` lies within `self` (1 px tolerance matching AppKit/AX rounding).
    public func holds(_ other: Rect, tolerance: Double = 1.0) -> Bool {
        other.x >= x - tolerance && other.y >= y - tolerance
            && other.maxX <= maxX + tolerance && other.maxY <= maxY + tolerance
    }

    /// True when `self` and `other` overlap by more than `tolerance` px on both axes.
    public func overlaps(_ other: Rect, tolerance: Double = 1.0) -> Bool {
        min(maxX, other.maxX) > max(x, other.x) + tolerance
            && min(maxY, other.maxY) > max(y, other.y) + tolerance
    }
}

/// Safe same-display AX move+resize order that never clamps against screen edges or spills onto
/// adjacent displays: every intermediate frame fits within `own` (and resizes only once).
public enum MovePlan: Equatable, Sendable {
    case moveThenSize
    case sizeThenMove
    case via(x: Double, y: Double)

    public static func make(from c: Rect, to t: Rect, on own: Rect, others: [Rect] = [],
                            allowOverhang: Bool = false) -> MovePlan {
        let oldThere = Rect(x: t.x, y: t.y, width: c.width, height: c.height)
        let newHere = Rect(x: c.x, y: c.y, width: t.width, height: t.height)
        if own.holds(oldThere) { return .moveThenSize }
        // AppKit's `__NSMakeWindowVisible` never horizontally clamps `AXPosition` on outer edges
        // when >= 40 px of the titlebar stays inside `visibleFrame`. Prefer `.moveThenSize` on
        // outer-edge shrinks so `AXPosition` finishes first and `AXSize` commits both together.
        if allowOverhang,
           t.width <= c.width + 0.5, t.height <= c.height + 0.5,
           oldThere.x >= own.x - 1.0, oldThere.y >= own.y - 1.0,
           oldThere.y + 40.0 <= own.maxY + 1.0,
           min(oldThere.maxX, own.maxX) - max(oldThere.x, own.x) >= max(64.0, 0.5 * c.width),
           min(oldThere.maxY, own.maxY) - max(oldThere.y, own.y) >= max(64.0, 0.5 * c.height),
           !others.contains(where: { $0.overlaps(oldThere) }) {
            return .moveThenSize
        }
        if own.holds(newHere) { return .sizeThenMove }
        let vx = min(max(own.x, min(c.x, t.x)), max(own.x, own.maxX - max(c.width, t.width)))
        let vy = min(max(own.y, min(c.y, t.y)), max(own.y, own.maxY - max(c.height, t.height)))
        return .via(x: vx, y: vy)
    }

    /// SDK 26 primed path keeps `MovePlan`'s seam-safe `.sizeThenMove` intact, and only upgrades `.via`
    /// to a primed `.moveThenSize` when `oldThere` cannot touch `others` and keeps titlebar/visible area on `own`.
    public static func resizePlan(from c: Rect, to t: Rect, on own: Rect, others: [Rect] = [],
                                  allowDirect: Bool) -> MovePlan {
        let base = make(from: c, to: t, on: own, others: others, allowOverhang: true)
        guard allowDirect, case .via = base else { return base }
        let oldThere = Rect(x: t.x, y: t.y, width: c.width, height: c.height)
        if oldThere.x >= own.x - 1.0, oldThere.y >= own.y - 1.0,
           oldThere.y + 40.0 <= own.maxY + 1.0,
           min(oldThere.maxX, own.maxX) - max(oldThere.x, own.x) >= max(64.0, 0.5 * c.width),
           min(oldThere.maxY, own.maxY) - max(oldThere.y, own.y) >= max(64.0, 0.5 * c.height),
           !others.contains(where: { $0.overlaps(oldThere) }) {
            return .moveThenSize
        }
        return base
    }
}

public enum Direction: Sendable {
    case left, right, up, down
}

public enum Orientation: Sendable, Codable {
    case horizontal // children side by side (a vertical split line)
    case vertical   // children stacked (a horizontal split line)
}

public typealias WindowID = UInt32

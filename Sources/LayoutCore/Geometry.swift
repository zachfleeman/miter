// Pure geometry value types. Deliberately independent of CoreGraphics so the
// engine can be tested and reasoned about without any system frameworks; the
// daemon converts to/from CGRect at the boundary.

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

    /// Shrinks the rect inward by `gap` on every side (used for inner gaps).
    public func inset(by gap: Double) -> Rect {
        Rect(x: x + gap, y: y + gap,
             width: max(0, width - 2 * gap),
             height: max(0, height - 2 * gap))
    }

    /// Rounds to whole pixels; AX frames are integral in practice.
    public var rounded: Rect {
        Rect(x: x.rounded(), y: y.rounded(),
             width: width.rounded(), height: height.rounded())
    }
}

public enum Direction: Sendable {
    case left, right, up, down

    var isHorizontal: Bool { self == .left || self == .right }
}

public enum Orientation: Sendable {
    case horizontal // children side by side (a vertical split line)
    case vertical   // children stacked (a horizontal split line)
}

public typealias WindowID = UInt32

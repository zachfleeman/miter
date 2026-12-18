// Directional focus over the visible tiles' frames.

public enum Navigation {
    /// The nearest window in `direction` from `current`, or nil.
    /// Tiles directly beside `current` win over diagonal ones.
    public static func neighbor(of current: WindowID,
                                in frames: [WindowID: Rect],
                                direction: Direction) -> WindowID? {
        guard let from = frames[current] else { return nil }
        var best: WindowID?
        var bestScore = Double.greatestFiniteMagnitude

        for (wid, r) in frames where wid != current {
            let onSide: Bool
            let primaryGap: Double      // distance along the travel axis
            let perpOverlap: Bool       // overlaps on the other axis
            let perpDistance: Double    // how far off-axis the center is

            switch direction {
            case .right:
                onSide = r.midX > from.midX
                primaryGap = r.x - from.maxX
                perpOverlap = r.y < from.maxY && r.maxY > from.y
                perpDistance = abs(r.midY - from.midY)
            case .left:
                onSide = r.midX < from.midX
                primaryGap = from.x - r.maxX
                perpOverlap = r.y < from.maxY && r.maxY > from.y
                perpDistance = abs(r.midY - from.midY)
            case .down:
                onSide = r.midY > from.midY
                primaryGap = r.y - from.maxY
                perpOverlap = r.x < from.maxX && r.maxX > from.x
                perpDistance = abs(r.midX - from.midX)
            case .up:
                onSide = r.midY < from.midY
                primaryGap = from.y - r.maxY
                perpOverlap = r.x < from.maxX && r.maxX > from.x
                perpDistance = abs(r.midX - from.midX)
            }

            guard onSide else { continue }
            // Distance first, then off-axis offset; non-overlapping is penalized.
            let gap = max(0, primaryGap)
            let score = gap + perpDistance * 0.5 + (perpOverlap ? 0 : 10_000)
            // Tie-break by id for determinism.
            if score < bestScore || (score == bestScore && best.map { wid < $0 } == true) {
                bestScore = score
                best = wid
            }
        }
        if best == nil {
            // Tiles exactly on top of each other (minimums as big as the display): by id.
            let same = frames.filter { $0.key != current && $0.value == from }.keys.sorted()
            switch direction {
            case .right, .down: best = same.first { $0 > current }
            case .left, .up: best = same.last { $0 < current }
            }
        }
        return best
    }
}

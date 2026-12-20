// Directional focus over the visible tiles' frames.

public enum Navigation {
    /// The nearest window in `direction` from `current`, or nil.
    /// Tiles directly beside `current` win over diagonal ones.
    public static func neighbor(of current: WindowID,
                                in frames: [WindowID: Rect],
                                direction: Direction) -> WindowID? {
        guard let from = frames[current] else { return nil }
        var best: WindowID?
        var bestTier = (Int.max, Int.max)     // (0 if perpOverlap else 1, 0 if overlapping along axis else 1)
        var bestScore = Double.greatestFiniteMagnitude

        for (wid, r) in frames where wid != current {
            let onSide: Bool
            let primaryGap: Double      // distance along the travel axis
            let centerDist: Double      // center-to-center distance along the travel axis
            let perpOverlap: Bool       // overlaps on the other axis
            let perpDistance: Double    // how far off-axis the center is

            switch direction {
            case .right:
                onSide = r.midX > from.midX + 0.5
                primaryGap = r.x - from.maxX
                centerDist = r.midX - from.midX
                perpOverlap = r.y < from.maxY && r.maxY > from.y
                perpDistance = abs(r.midY - from.midY)
            case .left:
                onSide = r.midX < from.midX - 0.5
                primaryGap = from.x - r.maxX
                centerDist = from.midX - r.midX
                perpOverlap = r.y < from.maxY && r.maxY > from.y
                perpDistance = abs(r.midY - from.midY)
            case .down:
                onSide = r.midY > from.midY + 0.5
                primaryGap = r.y - from.maxY
                centerDist = r.midY - from.midY
                perpOverlap = r.x < from.maxX && r.maxX > from.x
                perpDistance = abs(r.midX - from.midX)
            case .up:
                onSide = r.midY < from.midY - 0.5
                primaryGap = from.y - r.maxY
                centerDist = from.midY - r.midY
                perpOverlap = r.x < from.maxX && r.maxX > from.x
                perpDistance = abs(r.midX - from.midX)
            }

            guard onSide else { continue }
            let tier = (perpOverlap ? 0 : 1, primaryGap < 0 ? 0 : 1)
            let dist = primaryGap >= 0 ? primaryGap : centerDist
            let score = dist + perpDistance * 0.5
            let better = tier < bestTier
                || (tier == bestTier && (score < bestScore || (score == bestScore && best.map { wid < $0 } == true)))
            if better {
                bestTier = tier
                bestScore = score
                best = wid
            }
        }
        // Co-located windows (identical rect or centered floating over a tile): reach by id
        // before jumping across a positive gap to a non-overlapping neighbor.
        if best == nil || bestTier.1 > 0 {
            let colocated = frames.filter {
                $0.key != current && abs($0.value.midX - from.midX) <= 0.5 && abs($0.value.midY - from.midY) <= 0.5
            }.keys.sorted()
            let pick: WindowID?
            switch direction {
            case .right, .down: pick = colocated.first { $0 > current }
            case .left, .up: pick = colocated.last { $0 < current }
            }
            if let pick { return pick }
        }
        return best
    }
}

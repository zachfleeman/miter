// Directional focus — the most-used Omarchy/Hyprland action (Super+hjkl).
// Pure geometry over already-computed frames: no tree walk, no I/O. This is the
// hot path that must feel instant, so it is just arithmetic over a small dict.

public enum Navigation {
    /// The window to focus when moving `direction` from `current`, or nil if
    /// there is nothing that way. Chooses the nearest candidate whose center is
    /// on the requested side, strongly preferring ones that overlap `current`
    /// on the perpendicular axis (so Right from a left tile lands on the tile
    /// actually beside it, not a diagonal one).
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
            // Primary distance dominates; perpendicular offset breaks ties;
            // a non-overlapping candidate is heavily penalized so adjacent
            // tiles always win over diagonal ones.
            let gap = max(0, primaryGap)
            let score = gap + perpDistance * 0.5 + (perpOverlap ? 0 : 10_000)
            // Ties broken by window id so the result is deterministic.
            if score < bestScore || (score == bestScore && best.map { wid < $0 } == true) {
                bestScore = score
                best = wid
            }
        }
        return best
    }
}

/// Orders move targets so vacating movers run before occupying movers while preserving strict
/// rank tiers (lower rank never waits on a higher rank).
public enum VacateOrder {
    /// `ranks[i]` tier of item `i`; input `targets` should already be sorted ascending by rank.
    public static func indices(targets: [Rect], currents: [Rect?], ranks: [Int]) -> [Int] {
        let n = targets.count
        guard n > 1, currents.count == n, ranks.count == n else { return Array(0..<n) }
        var deps = [Set<Int>](repeating: [], count: n)
        for i in 0..<n {
            let ti = targets[i]
            let ci = currents[i]
            for j in 0..<n where j != i {
                if ranks[j] > ranks[i] { continue }   // never let an unpark/move wait on a resize/park
                guard let cj = currents[j], ti.overlaps(cj) else { continue }
                if let ci, targets[j].overlaps(ci) { continue }   // mutual swap -> break by index below
                deps[i].insert(j)
            }
        }
        var out: [Int] = []
        out.reserveCapacity(n)
        var done = [Bool](repeating: false, count: n)
        while out.count < n {
            var minRank = Int.max
            for i in 0..<n where !done[i] && ranks[i] < minRank { minRank = ranks[i] }
            var pick = -1
            for i in 0..<n where !done[i] && ranks[i] == minRank {
                if deps[i].allSatisfy({ done[$0] }) { pick = i; break }
            }
            if pick < 0 {
                for i in 0..<n where !done[i] && ranks[i] == minRank { pick = i; break }
            }
            done[pick] = true
            out.append(pick)
        }
        return out
    }
}

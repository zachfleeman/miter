// Minimum window sizes: a window that won't shrink takes space from its neighbours.

public struct MinSize: Equatable, Sendable, Codable {
    public var width: Double
    public var height: Double
    public init(width: Double = 0, height: Double = 0) { self.width = width; self.height = height }
    public static let zero = MinSize()
}

/// Split `total` into parts in proportion to `want`, but none below its `min`.
/// If the minimums don't fit, each part gets the same fraction of its minimum.
public func distribute(_ total: Double, want: [Double], min: [Double]) -> [Double] {
    let n = want.count
    guard n > 0, total > 0 else { return Array(repeating: 0, count: n) }
    let minSum = min.reduce(0, +)
    if minSum >= total { return min.map { minSum > 0 ? total * $0 / minSum : total / Double(n) } }
    var fixed = Array(repeating: false, count: n)
    var out = Array(repeating: 0.0, count: n)
    while true {
        let free = (0..<n).filter { !fixed[$0] }
        let freeTotal = total - (0..<n).filter { fixed[$0] }.reduce(0) { $0 + min[$1] }
        let wantFree = free.reduce(0) { $0 + Swift.max(0, want[$1]) }
        for i in free {
            out[i] = wantFree > 0 ? freeTotal * Swift.max(0, want[i]) / wantFree : freeTotal / Double(free.count)
        }
        let short = free.filter { out[$0] < min[$0] }
        if short.isEmpty { return out }
        for i in short { fixed[i] = true; out[i] = min[i] }
    }
}

/// Lays parts out along `total` with `gap` between them, none below its `min`.
/// If the minimums don't fit, each part keeps the larger of its share and its minimum and
/// they overlap, spread from the start to the end: nothing is squeezed or pushed outside.
public func place(_ total: Double, gap: Double, want: [Double], min: [Double]) -> [(start: Double, length: Double)] {
    let n = want.count
    guard n > 0, total > 0 else { return Array(repeating: (0, 0), count: n) }
    let room = total - gap * Double(n - 1)
    if room > 0, min.reduce(0, +) <= room {
        var at = 0.0
        return distribute(room, want: want, min: min).map { length in
            defer { at += length + gap }
            return (at, length)
        }
    }
    let basis = room > 0 ? room : total
    let wantSum = want.reduce(0) { $0 + Swift.max(0, $1) }
    return (0..<n).map { i in
        let share = wantSum > 0 ? basis * Swift.max(0, want[i]) / wantSum : basis / Double(n)
        let length = Swift.min(total, Swift.max(min[i], share))
        return (n > 1 ? (total - length) * Double(i) / Double(n - 1) : 0, length)
    }
}

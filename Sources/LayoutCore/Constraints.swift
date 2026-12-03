// Minimum window sizes. macOS apps can refuse to shrink below a minimum (Music
// won't go under 980 px wide); the layout gives such a window at least that
// much and takes the space from its neighbours.

public struct MinSize: Equatable, Sendable, Codable {
    public var width: Double
    public var height: Double
    public init(width: Double = 0, height: Double = 0) { self.width = width; self.height = height }
    public static let zero = MinSize()
}

/// Split `total` into parts in proportion to `want`, but none below its `min`.
/// If the minimums don't all fit, every part gets the same share of its minimum.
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

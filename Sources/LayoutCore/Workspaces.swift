// Workspaces of one display: bookkeeping only; the daemon does the hiding.

public final class WorkspaceSet {
    public let count: Int
    public private(set) var trees: [Dwindle]
    public private(set) var active = 0
    public private(set) var previous: Int?
    /// Window to focus when coming back to each workspace.
    public var lastFocused: [WindowID?]
    /// Layout of each workspace.
    public var modes: [LayoutMode]
    /// Master width in master-stack mode, per workspace.
    public var masterRatio: [Double]

    public init(count: Int = 10, masterRatio ratio: Double = 0.55) {
        self.count = max(1, count)
        trees = (0..<self.count).map { _ in Dwindle() }
        lastFocused = Array(repeating: nil, count: self.count)
        modes = Array(repeating: .dwindle, count: self.count)
        masterRatio = Array(repeating: ratio, count: self.count)
    }

    public var activeTree: Dwindle { trees[active] }

    public func workspace(of w: WindowID) -> Int? {
        trees.firstIndex { $0.contains(w) }
    }

    public func isEmpty(_ i: Int) -> Bool { trees[i].isEmpty }

    public var allWindows: [WindowID] { trees.flatMap(\.windowIDs) }

    /// Shows workspace `i` (or the previous one, with `backAndForth`, if `i` is showing).
    /// Returns the workspace that was showing, or nil if nothing changed.
    @discardableResult
    public func activate(_ i: Int, backAndForth: Bool = false) -> Int? {
        guard (0..<count).contains(i) else { return nil }
        var target = i
        if target == active {
            guard backAndForth, let p = previous else { return nil }
            target = p
        }
        let old = active
        previous = old
        active = target
        return old
    }

    /// Calls the showing workspace `j` instead (its windows were renumbered there).
    public func relabel(active j: Int) {
        guard (0..<count).contains(j) else { return }
        if previous == j { previous = nil }
        active = j
    }

    /// The workspace one step from the active one, optionally skipping empty ones and wrapping.
    /// Pass `isOccupied` to include floating windows alongside tiled trees.
    public func step(forward: Bool, skipEmpty: Bool, wrap: Bool,
                     isOccupied: ((Int) -> Bool)? = nil) -> Int? {
        var i = active
        for _ in 0..<count {
            i += forward ? 1 : -1
            if i < 0 || i >= count {
                guard wrap else { return nil }
                i = (i + count) % count
            }
            if i == active { return nil }
            let occupied = isOccupied?(i) ?? !isEmpty(i)
            if !skipEmpty || occupied { return i }
        }
        return nil
    }

    /// Moves `w` to workspace `j`, splitting its last-focused window.
    public func move(_ w: WindowID, to j: Int, in area: Rect? = nil, gap: Double = 0) {
        guard (0..<count).contains(j), let from = workspace(of: w), from != j else { return }
        trees[from].remove(w)
        if lastFocused[from] == w { lastFocused[from] = trees[from].windowIDs.last }
        trees[j].insert(w, splitting: lastFocused[j], in: area, gap: gap)
    }

    /// Swaps workspace `i` here with workspace `j` of `other`: tiles, focus memory, layout.
    public func exchange(_ i: Int, with other: WorkspaceSet, _ j: Int) {
        guard (0..<count).contains(i), (0..<other.count).contains(j), !(other === self && i == j) else { return }
        (trees[i], other.trees[j]) = (other.trees[j], trees[i])
        (lastFocused[i], other.lastFocused[j]) = (other.lastFocused[j], lastFocused[i])
        (modes[i], other.modes[j]) = (other.modes[j], modes[i])
        (masterRatio[i], other.masterRatio[j]) = (other.masterRatio[j], masterRatio[i])
    }

    public func remove(_ w: WindowID) {
        for (i, t) in trees.enumerated() {
            if t.contains(w) { t.remove(w) }
            if lastFocused[i] == w { lastFocused[i] = t.windowIDs.last }
        }
    }
}

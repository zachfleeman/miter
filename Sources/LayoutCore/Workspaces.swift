// Workspaces for one display (Omarchy: every monitor has workspaces 1–10 of its
// own). Pure bookkeeping — which windows belong where, which workspace is
// showing, and how to step between them. The daemon does the hiding.

public final class WorkspaceSet {
    public let count: Int
    public private(set) var trees: [Dwindle]
    public private(set) var active = 0
    public private(set) var previous: Int?
    /// Window to focus when coming back to each workspace.
    public var lastFocused: [WindowID?]
    /// Layout of each workspace (Omarchy cycles these per workspace).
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

    /// Make workspace `i` the visible one. With `backAndForth`, asking for the
    /// workspace that's already showing goes to the previous one instead.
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

    /// The workspace one step from the active one. `skipEmpty` steps over
    /// workspaces with no windows (rift's `next_workspace = true`); `wrap`
    /// goes around the ends.
    public func step(forward: Bool, skipEmpty: Bool, wrap: Bool) -> Int? {
        var i = active
        for _ in 0..<count {
            i += forward ? 1 : -1
            if i < 0 || i >= count {
                guard wrap else { return nil }
                i = (i + count) % count
            }
            if i == active { return nil }
            if !skipEmpty || !isEmpty(i) { return i }
        }
        return nil
    }

    /// Move `w` into workspace `j` (no-op if it's already there). It joins by
    /// splitting `j`'s last-focused window, like a new window would.
    public func move(_ w: WindowID, to j: Int, in area: Rect? = nil, gap: Double = 0) {
        guard (0..<count).contains(j), let from = workspace(of: w), from != j else { return }
        trees[from].remove(w)
        if lastFocused[from] == w { lastFocused[from] = trees[from].windowIDs.last }
        trees[j].insert(w, splitting: lastFocused[j], in: area, gap: gap)
    }

    public func remove(_ w: WindowID) {
        for (i, t) in trees.enumerated() where t.contains(w) {
            t.remove(w)
            if lastFocused[i] == w { lastFocused[i] = t.windowIDs.last }
        }
    }
}

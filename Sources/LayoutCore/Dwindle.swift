// Dwindle (binary space partition) layout — the Hyprland default. Every new
// window splits the focused leaf's area in two; the split alternates
// orientation with depth so windows "spiral". This is a pure data structure:
// insert/remove mutate the tree, `frames(in:)` computes geometry on demand.

public final class Dwindle {
    indirect enum Node {
        case leaf(WindowID)
        case split(Orientation, ratio: Double, first: Node, second: Node)
    }

    private(set) var root: Node?

    public init() {}

    public var windowIDs: [WindowID] {
        guard let root else { return [] }
        var out: [WindowID] = []
        collect(root, into: &out)
        return out
    }

    public var isEmpty: Bool { root == nil }

    private func collect(_ node: Node, into out: inout [WindowID]) {
        switch node {
        case .leaf(let w): out.append(w)
        case .split(_, _, let a, let b):
            collect(a, into: &out); collect(b, into: &out)
        }
    }

    public func contains(_ w: WindowID) -> Bool { windowIDs.contains(w) }

    // MARK: Insert

    /// Insert `new` by splitting the leaf holding `focused` (or the last leaf,
    /// or the whole area if empty). The new window always becomes the second
    /// child — right or below (Hyprland `force_split = 2`).
    ///
    /// When `area` is given, the split direction follows the shape of the leaf
    /// being split, as Hyprland does: wider than tall → side by side, else
    /// stacked. The direction is then fixed (`preserve_split = true`). Without
    /// an area it falls back to alternating by depth.
    public func insert(_ new: WindowID, splitting focused: WindowID?,
                       in area: Rect? = nil, gap: Double = 0) {
        guard let root else { self.root = .leaf(new); return }
        var forced: Orientation?
        if let area {
            let target = (focused.flatMap { contains($0) ? $0 : nil }) ?? windowIDs.last
            if let target, let r = frames(in: area, gap: gap)[target] {
                forced = r.width >= r.height ? .horizontal : .vertical
            }
        }
        let hint = focused.flatMap { contains($0) ? $0 : nil }
        self.root = insert(new, into: root, splitting: hint, depth: 0, forced: forced)
    }

    private func insert(_ new: WindowID, into node: Node,
                        splitting focused: WindowID?, depth: Int,
                        forced: Orientation?) -> Node {
        switch node {
        case .leaf(let w):
            if focused == nil || focused == w {
                let orientation: Orientation = forced
                    ?? (depth.isMultiple(of: 2) ? .horizontal : .vertical)
                return .split(orientation, ratio: 0.5,
                              first: .leaf(w), second: .leaf(new))
            }
            return node
        case .split(let o, let r, let a, let b):
            // Descend toward the subtree that contains the focused window.
            if let focused, subtree(a, contains: focused) {
                return .split(o, ratio: r,
                              first: insert(new, into: a, splitting: focused, depth: depth + 1, forced: forced),
                              second: b)
            } else if let focused, subtree(b, contains: focused) {
                return .split(o, ratio: r, first: a,
                              second: insert(new, into: b, splitting: focused, depth: depth + 1, forced: forced))
            }
            // No focus hint: append into the deepest-right leaf.
            return .split(o, ratio: r, first: a,
                          second: insert(new, into: b, splitting: nil, depth: depth + 1, forced: forced))
        }
    }

    private func subtree(_ node: Node, contains w: WindowID) -> Bool {
        switch node {
        case .leaf(let x): return x == w
        case .split(_, _, let a, let b):
            return subtree(a, contains: w) || subtree(b, contains: w)
        }
    }

    // MARK: Remove

    /// Remove `w`; its sibling collapses up to take the parent's slot.
    public func remove(_ w: WindowID) {
        guard let root else { return }
        self.root = remove(w, from: root)
    }

    private func remove(_ w: WindowID, from node: Node) -> Node? {
        switch node {
        case .leaf(let x):
            return x == w ? nil : node
        case .split(let o, let r, let a, let b):
            if let na = remove(w, from: a) {
                if let nb = remove(w, from: b) {
                    return .split(o, ratio: r, first: na, second: nb)
                }
                return na // b collapsed away
            }
            return remove(w, from: b) // a collapsed away
        }
    }

    // MARK: Resize a split

    /// Adjust the split ratio of the parent of `w` by `delta` (clamped).
    public func resize(_ w: WindowID, by delta: Double) {
        guard let root else { return }
        self.root = resize(w, by: delta, in: root).0
    }

    private func resize(_ w: WindowID, by delta: Double, in node: Node) -> (Node, Bool) {
        switch node {
        case .leaf(let x):
            return (node, x == w)
        case .split(let o, let r, let a, let b):
            let (na, aHas) = resize(w, by: delta, in: a)
            let (nb, bHas) = resize(w, by: delta, in: b)
            if aHas {
                let nr = min(0.9, max(0.1, r + delta))
                return (.split(o, ratio: nr, first: na, second: nb), true)
            }
            if bHas {
                // if w is in the second child, grow it by shrinking the ratio
                return (.split(o, ratio: min(0.9, max(0.1, r - delta)), first: na, second: nb), true)
            }
            return (.split(o, ratio: r, first: na, second: nb), false)
        }
    }

    // MARK: Resize by pixels along an axis

    /// Grow `w` by `pixels` (negative shrinks) along `axis`: moves the nearest
    /// enclosing divider of that orientation — `.horizontal` = a left/right
    /// split (changes width), `.vertical` = a top/bottom split (height). The
    /// ratio change is computed from that split's actual size. Returns false
    /// if no such divider exists (e.g. a full-width window has no width to trade).
    @discardableResult
    public func resize(_ w: WindowID, by pixels: Double, axis: Orientation,
                       in area: Rect, gap: Double = 0, outer: Double? = nil) -> Bool {
        guard let root else { return false }
        let (node, _, handled) = resize(w, pixels, axis, root, area.inset(by: outer ?? gap), gap)
        self.root = node
        return handled
    }

    private func resize(_ w: WindowID, _ px: Double, _ axis: Orientation, _ node: Node,
                        _ area: Rect, _ gap: Double) -> (Node, Bool, Bool) {
        switch node {
        case .leaf(let x):
            return (node, x == w, false)
        case .split(let o, let r, let a, let b):
            let (aRect, bRect) = childRects(o, r, area, gap)
            let (na, aHas, aDone) = resize(w, px, axis, a, aRect, gap)
            let (nb, bHas, bDone) = resize(w, px, axis, b, bRect, gap)
            guard aHas || bHas else { return (node, false, false) }
            if aDone || bDone || o != axis { return (.split(o, ratio: r, first: na, second: nb), true, aDone || bDone) }
            let span = (o == .horizontal ? area.width : area.height) - gap
            guard span > 0 else { return (node, true, false) }
            let delta = (aHas ? px : -px) / span
            return (.split(o, ratio: min(0.9, max(0.1, r + delta)), first: na, second: nb), true, true)
        }
    }

    private func childRects(_ o: Orientation, _ r: Double, _ area: Rect, _ gap: Double) -> (Rect, Rect) {
        switch o {
        case .horizontal:
            let aw = (area.width - gap) * r
            return (Rect(x: area.x, y: area.y, width: aw, height: area.height),
                    Rect(x: area.x + aw + gap, y: area.y, width: (area.width - gap) * (1 - r), height: area.height))
        case .vertical:
            let ah = (area.height - gap) * r
            return (Rect(x: area.x, y: area.y, width: area.width, height: ah),
                    Rect(x: area.x, y: area.y + ah + gap, width: area.width, height: (area.height - gap) * (1 - r)))
        }
    }

    // MARK: Toggle split

    /// Flip the orientation of the split directly containing `w`
    /// (Hyprland `togglesplit`, Omarchy Super+J).
    public func toggleSplit(_ w: WindowID) {
        guard let root else { return }
        self.root = toggle(w, in: root)
    }

    private func toggle(_ w: WindowID, in node: Node) -> Node {
        guard case .split(let o, let r, let a, let b) = node else { return node }
        if case .leaf(let x) = a, x == w { return .split(o == .horizontal ? .vertical : .horizontal, ratio: r, first: a, second: b) }
        if case .leaf(let x) = b, x == w { return .split(o == .horizontal ? .vertical : .horizontal, ratio: r, first: a, second: b) }
        return .split(o, ratio: r, first: toggle(w, in: a), second: toggle(w, in: b))
    }

    // MARK: Swap

    /// Swap the positions of two windows in the tree (move/swap command).
    public func swap(_ x: WindowID, _ y: WindowID) {
        guard let root, x != y else { return }
        self.root = swap(x, y, in: root)
    }

    private func swap(_ x: WindowID, _ y: WindowID, in node: Node) -> Node {
        switch node {
        case .leaf(let w):
            if w == x { return .leaf(y) }
            if w == y { return .leaf(x) }
            return node
        case .split(let o, let r, let a, let b):
            return .split(o, ratio: r,
                          first: swap(x, y, in: a),
                          second: swap(x, y, in: b))
        }
    }

    // MARK: Frames

    /// Compute each window's frame within `area`: `gap` between tiles and
    /// `outer` (defaults to `gap`) around the edge.
    public func frames(in area: Rect, gap: Double = 0, outer: Double? = nil) -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        guard let root else { return out }
        frames(root, in: area.inset(by: outer ?? gap), gap: gap, into: &out)
        return out
    }

    private func frames(_ node: Node, in area: Rect, gap: Double,
                        into out: inout [WindowID: Rect]) {
        switch node {
        case .leaf(let w):
            out[w] = area.rounded
        case .split(let o, let r, let a, let b):
            switch o {
            case .horizontal:
                let aw = (area.width - gap) * r
                let bw = (area.width - gap) * (1 - r)
                let aRect = Rect(x: area.x, y: area.y, width: aw, height: area.height)
                let bRect = Rect(x: area.x + aw + gap, y: area.y, width: bw, height: area.height)
                frames(a, in: aRect, gap: gap, into: &out)
                frames(b, in: bRect, gap: gap, into: &out)
            case .vertical:
                let ah = (area.height - gap) * r
                let bh = (area.height - gap) * (1 - r)
                let aRect = Rect(x: area.x, y: area.y, width: area.width, height: ah)
                let bRect = Rect(x: area.x, y: area.y + ah + gap, width: area.width, height: bh)
                frames(a, in: aRect, gap: gap, into: &out)
                frames(b, in: bRect, gap: gap, into: &out)
            }
        }
    }
}

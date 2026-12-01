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

    /// Insert `new` by splitting the leaf holding `focused` (or the first leaf,
    /// or the whole area if empty). Split orientation alternates with depth.
    public func insert(_ new: WindowID, splitting focused: WindowID?) {
        guard let root else { self.root = .leaf(new); return }
        self.root = insert(new, into: root, splitting: focused, depth: 0)
    }

    private func insert(_ new: WindowID, into node: Node,
                        splitting focused: WindowID?, depth: Int) -> Node {
        switch node {
        case .leaf(let w):
            if focused == nil || focused == w {
                let orientation: Orientation = depth.isMultiple(of: 2) ? .horizontal : .vertical
                return .split(orientation, ratio: 0.5,
                              first: .leaf(w), second: .leaf(new))
            }
            return node
        case .split(let o, let r, let a, let b):
            // Descend toward the subtree that contains the focused window.
            if let focused, subtree(a, contains: focused) {
                return .split(o, ratio: r,
                              first: insert(new, into: a, splitting: focused, depth: depth + 1),
                              second: b)
            } else if let focused, subtree(b, contains: focused) {
                return .split(o, ratio: r, first: a,
                              second: insert(new, into: b, splitting: focused, depth: depth + 1))
            }
            // No focus hint: append into the deepest-right leaf.
            return .split(o, ratio: r, first: a,
                          second: insert(new, into: b, splitting: nil, depth: depth + 1))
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

    /// Compute each window's frame within `area`, applying an inner `gap`
    /// between tiles and around the edge.
    public func frames(in area: Rect, gap: Double = 0) -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        guard let root else { return out }
        frames(root, in: area.inset(by: gap), gap: gap, into: &out)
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

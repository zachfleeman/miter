// Dwindle (binary space partition) layout, Hyprland's default: each new window
// splits the focused window's tile in two. Pure data: insert/remove mutate the
// tree, `frames(in:)` computes geometry on demand.

public final class Dwindle {
    public indirect enum Node: Codable, Sendable {
        case leaf(WindowID)
        /// Several windows sharing one tile as a cascade (rift's stacks):
        /// each is offset along `axis` so every member's edge stays visible.
        case stack([WindowID], active: Int, axis: Orientation)
        case split(Orientation, ratio: Double, first: Node, second: Node)
    }

    private(set) var root: Node?

    /// The minimum size of a window, if it has one (see Constraints.swift).
    public var minSize: ((WindowID) -> MinSize?)?
    /// The stack cascade offset last laid out with; stacks need that much more room.
    private var stackOffset: Double = 30

    public init() {}

    /// The whole tree, for saving across restarts.
    public var saved: Node? { root }

    /// Restore a saved tree (replacing this one).
    public func restore(_ node: Node?) { root = node }

    /// Drop every window not in `keep` (e.g. ones that closed while macwm
    /// wasn't running), letting their neighbours take the room.
    public func prune(keeping keep: Set<WindowID>) {
        for w in windowIDs where !keep.contains(w) { remove(w) }
    }

    /// The least room `node` needs: a split adds its children along its axis
    /// (plus the gap) and takes the larger across it.
    func minimum(_ node: Node, gap: Double) -> MinSize {
        switch node {
        case .leaf(let w):
            return minSize?(w) ?? .zero
        case .stack(let ws, _, let axis):
            var m = MinSize.zero
            for w in ws {
                let s = minSize?(w) ?? .zero
                m.width = max(m.width, s.width); m.height = max(m.height, s.height)
            }
            let extra = Double(max(0, ws.count - 1)) * stackOffset
            if axis == .horizontal { m.width += m.width > 0 ? extra : 0 } else { m.height += m.height > 0 ? extra : 0 }
            return m
        case .split(let o, _, let a, let b):
            let ma = minimum(a, gap: gap), mb = minimum(b, gap: gap)
            return o == .horizontal
                ? MinSize(width: ma.width + mb.width + (ma.width + mb.width > 0 ? gap : 0), height: max(ma.height, mb.height))
                : MinSize(width: max(ma.width, mb.width), height: ma.height + mb.height + (ma.height + mb.height > 0 ? gap : 0))
        }
    }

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
        case .stack(let ws, _, _): out.append(contentsOf: ws)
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
        case .leaf, .stack:
            if focused == nil || node.holds(focused!) {
                let orientation: Orientation = forced
                    ?? (depth.isMultiple(of: 2) ? .horizontal : .vertical)
                return .split(orientation, ratio: 0.5, first: node, second: .leaf(new))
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
        case .stack(let ws, _, _): return ws.contains(w)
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

    // MARK: Spots

    /// Where a tiled window sits, relative to its neighbours, so it can be put
    /// back exactly there later (after native fullscreen, or a restart).
    public struct Spot: Equatable, Sendable, Codable {
        public var orientation: Orientation
        public var ratio: Double
        public var first: Bool                 // left/top of its split
        public var sibling: Set<WindowID>      // the windows sharing the split
    }

    /// The spot of `w` if it's a tile of its own in a split (nil when it's the
    /// only window, stacked, or not here).
    public func spot(of w: WindowID) -> Spot? {
        guard let root else { return nil }
        func find(_ n: Node) -> Spot? {
            guard case .split(let o, let r, let a, let b) = n else { return nil }
            if case .leaf(w) = a { return Spot(orientation: o, ratio: r, first: true, sibling: Set(parentKey(b))) }
            if case .leaf(w) = b { return Spot(orientation: o, ratio: r, first: false, sibling: Set(parentKey(a))) }
            return find(a) ?? find(b)
        }
        return find(root)
    }

    /// Put `w` back at `spot`: split the subtree holding exactly the spot's
    /// sibling windows the way it was. False (nothing changed) if no subtree
    /// matches any more.
    @discardableResult
    public func insert(_ w: WindowID, at spot: Spot) -> Bool {
        guard let root, !spot.sibling.isEmpty, !contains(w) else { return false }
        var done = false
        func place(_ n: Node) -> Node {
            if done { return n }
            if Set(parentKey(n)) == spot.sibling {
                done = true
                return spot.first ? .split(spot.orientation, ratio: spot.ratio, first: .leaf(w), second: n)
                                  : .split(spot.orientation, ratio: spot.ratio, first: n, second: .leaf(w))
            }
            if case .split(let o, let r, let a, let b) = n {
                return .split(o, ratio: r, first: place(a), second: place(b))
            }
            return n
        }
        let new = place(root)
        if done { self.root = new }
        return done
    }

    private func remove(_ w: WindowID, from node: Node) -> Node? {
        switch node {
        case .leaf(let x):
            return x == w ? nil : node
        case .stack(var ws, let active, let axis):
            guard let i = ws.firstIndex(of: w) else { return node }
            ws.remove(at: i)
            if ws.count == 1 { return .leaf(ws[0]) }
            return .stack(ws, active: min(active > i ? active - 1 : active, ws.count - 1), axis: axis)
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

    // MARK: Resize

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
        if handled { self.root = node }     // nothing moved: leave the stored ratios alone
        return handled
    }

    private func resize(_ w: WindowID, _ px: Double, _ axis: Orientation, _ node: Node,
                        _ area: Rect, _ gap: Double) -> (Node, Bool, Bool) {
        switch node {
        case .leaf, .stack:
            return (node, node.holds(w), false)
        case .split(let o, let r, let a, let b):
            let (aRect, bRect) = childRects(o, r, area, gap, a, b)
            let (na, aHas, aDone) = resize(w, px, axis, a, aRect, gap)
            let (nb, bHas, bDone) = resize(w, px, axis, b, bRect, gap)
            guard aHas || bHas else { return (node, false, false) }
            if aDone || bDone || o != axis { return (.split(o, ratio: r, first: na, second: nb), true, aDone || bDone) }
            let span = (o == .horizontal ? area.width : area.height) - gap
            guard span > 0 else { return (node, true, false) }
            let delta = (aHas ? px : -px) / span
            // Start from where the divider is drawn (a minimum may hold it away
            // from the stored ratio), so every press moves it.
            let shown = (o == .horizontal ? aRect.width : aRect.height) / span
            let ratio = min(0.9, max(0.1, shown + delta))
            // Minimums can pin this divider: keep the new ratio (so room gained
            // further out goes to this window) and let the next divider out move.
            let moved = childRects(o, ratio, area, gap, na, nb).0
            if abs((o == .horizontal ? moved.width - aRect.width : moved.height - aRect.height)) < 1 {
                return (.split(o, ratio: ratio, first: na, second: nb), true, false)
            }
            return (.split(o, ratio: ratio, first: na, second: nb), true, true)
        }
    }

    /// The two halves of a split: `r` of the room to the first child, but each
    /// child at least its minimum along the split's axis.
    private func childRects(_ o: Orientation, _ r: Double, _ area: Rect, _ gap: Double,
                            _ a: Node, _ b: Node) -> (Rect, Rect) {
        let horizontal = o == .horizontal
        let room = (horizontal ? area.width : area.height) - gap
        let ma = minimum(a, gap: gap), mb = minimum(b, gap: gap)
        let parts = distribute(room, want: [r, 1 - r],
                               min: horizontal ? [ma.width, mb.width] : [ma.height, mb.height])
        let first = parts[0], second = parts[1]
        return horizontal
            ? (Rect(x: area.x, y: area.y, width: first, height: area.height),
               Rect(x: area.x + first + gap, y: area.y, width: second, height: area.height))
            : (Rect(x: area.x, y: area.y, width: area.width, height: first),
               Rect(x: area.x, y: area.y + first + gap, width: area.width, height: second))
    }

    // MARK: Stacks

    /// The members of the stack holding `w`, or nil if `w` isn't stacked.
    public func stack(of w: WindowID) -> [WindowID]? {
        guard let root, case .stack(let ws, _, _)? = tile(holding: w, in: root) else { return nil }
        return ws
    }

    /// Stacked windows that aren't the active (front) one of their stack.
    public var stackedBehind: Set<WindowID> {
        var out = Set<WindowID>()
        func walk(_ n: Node) {
            switch n {
            case .leaf: break
            case .stack(let ws, let active, _): for (i, w) in ws.enumerated() where i != active { out.insert(w) }
            case .split(_, _, let a, let b): walk(a); walk(b)
            }
        }
        if let root { walk(root) }
        return out
    }

    /// Make `w` the front window of its stack (no-op if it isn't stacked).
    public func activate(_ w: WindowID) {
        guard let root else { return }
        self.root = map(root) { node in
            guard case .stack(let ws, _, let axis) = node, let i = ws.firstIndex(of: w) else { return node }
            return .stack(ws, active: i, axis: axis)
        }
    }

    /// rift's toggle_stack: if `w` is stacked, unstack its stack back into
    /// tiles; otherwise stack every window under `w`'s parent split. The stack
    /// cascades along the longer side of its tile.
    @discardableResult
    public func toggleStack(_ w: WindowID, in area: Rect, gap: Double = 0) -> Bool {
        guard let root else { return false }
        if let members = stack(of: w) {
            self.root = map(root) { node in
                guard case .stack(let ws, _, _) = node, ws == members else { return node }
                return Dwindle.chain(ws)
            }
            return true
        }
        guard let parent = parentSplit(of: w, in: root) else { return false }
        var ws: [WindowID] = []
        collect(parent, into: &ws)
        let tileRect = rects(in: area, gap: gap)[parentKey(parent)] ?? area
        let axis: Orientation = tileRect.width > tileRect.height ? .horizontal : .vertical
        let stacked = Node.stack(ws, active: ws.firstIndex(of: w) ?? 0, axis: axis)
        self.root = replace(parent, with: stacked, in: root)
        return true
    }

    /// rift's join_window: move `w` into `target`'s tile, as the front window
    /// of its stack (creating the stack if needed).
    public func join(_ w: WindowID, into target: WindowID, in area: Rect, gap: Double = 0) {
        guard w != target, contains(w), contains(target), stack(of: target)?.contains(w) != true else { return }
        let targetRect = frames(in: area, gap: gap)[target] ?? area
        remove(w)
        guard let root else { self.root = .leaf(w); return }
        self.root = map(root) { node in
            switch node {
            case .leaf(let x) where x == target:
                let axis: Orientation = targetRect.width > targetRect.height ? .horizontal : .vertical
                return .stack([x, w], active: 1, axis: axis)
            case .stack(var ws, _, let axis) where ws.contains(target):
                ws.append(w)
                return .stack(ws, active: ws.count - 1, axis: axis)
            default:
                return node
            }
        }
    }

    /// rift's unjoin_windows: take `w` out of its stack into its own tile
    /// beside the stack.
    public func unjoin(_ w: WindowID, in area: Rect, gap: Double = 0) {
        guard let members = stack(of: w), members.count > 1 else { return }
        let rest = members.filter { $0 != w }
        let anchor = rest[0]
        remove(w)
        insert(w, splitting: anchor, in: area, gap: gap)
    }

    // MARK: Tree helpers

    private func tile(holding w: WindowID, in node: Node) -> Node? {
        switch node {
        case .leaf, .stack: return node.holds(w) ? node : nil
        case .split(_, _, let a, let b): return tile(holding: w, in: a) ?? tile(holding: w, in: b)
        }
    }

    private func parentSplit(of w: WindowID, in node: Node) -> Node? {
        guard case .split(_, _, let a, let b) = node else { return nil }
        if a.isTile && a.holds(w) || b.isTile && b.holds(w) { return node }
        return parentSplit(of: w, in: a) ?? parentSplit(of: w, in: b)
    }

    private func map(_ node: Node, _ f: (Node) -> Node) -> Node {
        switch node {
        case .leaf, .stack: return f(node)
        case .split(let o, let r, let a, let b):
            return f(.split(o, ratio: r, first: map(a, f), second: map(b, f)))
        }
    }

    /// Replace the subtree whose windows are exactly `old`'s with `new`.
    private func replace(_ old: Node, with new: Node, in node: Node) -> Node {
        if parentKey(node) == parentKey(old) { return new }
        guard case .split(let o, let r, let a, let b) = node else { return node }
        return .split(o, ratio: r, first: replace(old, with: new, in: a), second: replace(old, with: new, in: b))
    }

    /// Identify a subtree by its windows (each window is in exactly one place).
    private func parentKey(_ node: Node) -> [WindowID] {
        var ws: [WindowID] = []
        collect(node, into: &ws)
        return ws
    }

    /// Rect of every subtree, keyed by its windows.
    private func rects(in area: Rect, gap: Double) -> [[WindowID]: Rect] {
        var out: [[WindowID]: Rect] = [:]
        func walk(_ n: Node, _ r: Rect) {
            out[parentKey(n)] = r
            if case .split(let o, let ratio, let a, let b) = n {
                let (ar, br) = childRects(o, ratio, r, gap, a, b)
                walk(a, ar); walk(b, br)
            }
        }
        if let root { walk(root, area.inset(by: gap)) }
        return out
    }

    /// Windows laid out dwindle-style: w0 | (w1 / (w2 | …)).
    private static func chain(_ ws: [WindowID]) -> Node {
        guard ws.count > 1 else { return .leaf(ws[0]) }
        func build(_ i: Int, _ depth: Int) -> Node {
            if i == ws.count - 1 { return .leaf(ws[i]) }
            return .split(depth.isMultiple(of: 2) ? .horizontal : .vertical, ratio: 0.5,
                          first: .leaf(ws[i]), second: build(i + 1, depth + 1))
        }
        return build(0, 0)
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
        if a.isTile && a.holds(w) || b.isTile && b.holds(w) {
            return .split(o == .horizontal ? .vertical : .horizontal, ratio: r, first: a, second: b)
        }
        return .split(o, ratio: r, first: toggle(w, in: a), second: toggle(w, in: b))
    }

    // MARK: Swap

    /// Swap the positions of two windows. A window that isn't in this tree is
    /// swapped in, which is how cross-display swaps work (apply to both trees).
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
        case .stack(let ws, let active, let axis):
            return .stack(ws.map { $0 == x ? y : $0 == y ? x : $0 }, active: active, axis: axis)
        case .split(let o, let r, let a, let b):
            return .split(o, ratio: r,
                          first: swap(x, y, in: a),
                          second: swap(x, y, in: b))
        }
    }

    // MARK: Frames

    /// Compute each window's frame within `area`: `gap` between tiles and
    /// `outer` (defaults to `gap`) around the edge.
    public func frames(in area: Rect, gap: Double = 0, outer: Double? = nil,
                       stackOffset: Double = 30) -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        guard let root else { return out }
        self.stackOffset = stackOffset
        frames(root, in: area.inset(by: outer ?? gap), gap: gap, offset: stackOffset, into: &out)
        return out
    }

    private func frames(_ node: Node, in area: Rect, gap: Double, offset: Double,
                        into out: inout [WindowID: Rect]) {
        switch node {
        case .leaf(let w):
            out[w] = area.rounded
        case .stack(let ws, _, let axis):
            // rift's cascade: each window is shorter along `axis` by the total
            // offset and shifted by its index, clamped to stay in the tile.
            let horizontal = axis == .horizontal
            let extent = horizontal ? area.width : area.height
            let length = min(extent, max(100, extent - Double(ws.count - 1) * offset))
            for (i, w) in ws.enumerated() {
                let shift = min(Double(i) * offset, extent - length)
                out[w] = (horizontal
                    ? Rect(x: area.x + shift, y: area.y, width: length, height: area.height)
                    : Rect(x: area.x, y: area.y + shift, width: area.width, height: length)).rounded
            }
        case .split(let o, let r, let a, let b):
            let (aRect, bRect) = childRects(o, r, area, gap, a, b)
            frames(a, in: aRect, gap: gap, offset: offset, into: &out)
            frames(b, in: bRect, gap: gap, offset: offset, into: &out)
        }
    }
}

extension Dwindle.Node {
    func holds(_ w: WindowID) -> Bool {
        switch self {
        case .leaf(let x): return x == w
        case .stack(let ws, _, _): return ws.contains(w)
        case .split: return false
        }
    }

    var isTile: Bool { if case .split = self { return false } else { return true } }
}

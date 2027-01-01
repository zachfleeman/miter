// Dwindle (BSP) layout: each new window splits the focused tile in two.

public final class Dwindle {
    public indirect enum Node: Codable, Sendable {
        case leaf(WindowID)
        /// Windows sharing one tile as a cascade, offset along `axis`.
        case stack([WindowID], active: Int, axis: Orientation)
        case split(Orientation, ratio: Double, first: Node, second: Node)
    }

    private(set) var root: Node?

    /// Minimum size of a window, if it has one.
    public var minSize: ((WindowID) -> MinSize?)?
    /// Last stack cascade offset; stacks need that much more room.
    private var stackOffset: Double = 30

    public init() {}

    /// The tree, for saving across restarts.
    public var saved: Node? { root }

    /// Replaces this tree with a saved one, sanitizing any malformed 0/1-element stacks.
    public func restore(_ node: Node?) {
        func sanitize(_ n: Node) -> Node? {
            switch n {
            case .leaf:
                return n
            case .stack(let ws, let active, let axis):
                if ws.isEmpty { return nil }
                if ws.count == 1 { return .leaf(ws[0]) }
                return .stack(ws, active: min(max(0, active), ws.count - 1), axis: axis)
            case .split(let o, let r, let a, let b):
                let sa = sanitize(a), sb = sanitize(b)
                if let sa, let sb { return .split(o, ratio: r, first: sa, second: sb) }
                return sa ?? sb
            }
        }
        root = node.flatMap(sanitize)
    }

    /// Drops every window not in `keep`.
    public func prune(keeping keep: Set<WindowID>) {
        for w in windowIDs where !keep.contains(w) { remove(w) }
    }

    /// The least room `node` needs, given its windows' minimums.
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
            let extra = Double(max(0, ws.count - 1)) * max(0, stackOffset)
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

    /// Inserts `new` right of or below `focused` (else the last leaf).
    /// With `area`, wide tiles split side by side, tall ones stacked; else by depth.
    public func insert(_ new: WindowID, splitting focused: WindowID?,
                       in area: Rect? = nil, gap: Double = 0) {
        guard let root else { self.root = .leaf(new); return }
        var forced: Orientation?
        if let area {
            let target = (focused.flatMap { contains($0) ? $0 : nil }) ?? windowIDs.last
            if let target, let r = frames(in: area, gap: gap, stackOffset: self.stackOffset)[target] {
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
            if let focused, subtree(a, contains: focused) {
                return .split(o, ratio: r,
                              first: insert(new, into: a, splitting: focused, depth: depth + 1, forced: forced),
                              second: b)
            } else if let focused, subtree(b, contains: focused) {
                return .split(o, ratio: r, first: a,
                              second: insert(new, into: b, splitting: focused, depth: depth + 1, forced: forced))
            }
            // No focus: split the deepest-right leaf.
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

    /// Removes `w`; its sibling takes the parent's place.
    public func remove(_ w: WindowID) {
        guard let root else { return }
        self.root = remove(w, from: root)
    }

    // MARK: Spots

    /// Where a tile sits among its neighbours, to put it back later.
    public struct Spot: Equatable, Sendable, Codable {
        public var orientation: Orientation
        public var ratio: Double
        public var first: Bool                 // left/top of its split
        public var sibling: Set<WindowID>      // windows on the other side
    }

    /// The spot of `w`, or nil if it's alone, stacked or not here.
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

    /// Puts `w` back at `spot`. False if its siblings no longer form a subtree.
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
            if ws.isEmpty { return nil }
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

    public enum ResizeOutcome: Sendable { case moved, held, noDivider }

    /// Grows `w` by `pixels` (negative shrinks) along `axis` by moving the nearest
    /// divider of that orientation. False if there is none, or minimum sizes hold it.
    @discardableResult
    public func resize(_ w: WindowID, by pixels: Double, axis: Orientation,
                       in area: Rect, gap: Double = 0, outer: Double? = nil) -> Bool {
        tryResize(w, by: pixels, axis: axis, in: area, gap: gap, outer: outer) == .moved
    }

    /// `resize`, telling a divider held by minimum sizes (`held`) from none at all.
    public func tryResize(_ w: WindowID, by pixels: Double, axis: Orientation,
                          in area: Rect, gap: Double = 0, outer: Double? = nil) -> ResizeOutcome {
        guard let root else { return .noDivider }
        var held = false
        let (node, _, handled) = resize(w, pixels, axis, root, area.inset(by: outer ?? gap), gap, &held)
        if handled { self.root = node }     // else keep the stored ratios
        return handled ? .moved : held ? .held : .noDivider
    }

    private func resize(_ w: WindowID, _ px: Double, _ axis: Orientation, _ node: Node,
                        _ area: Rect, _ gap: Double, _ held: inout Bool) -> (Node, Bool, Bool) {
        switch node {
        case .leaf, .stack:
            return (node, node.holds(w), false)
        case .split(let o, let r, let a, let b):
            let (aRect, bRect) = childRects(o, r, area, gap, a, b)
            let (na, aHas, aDone) = resize(w, px, axis, a, aRect, gap, &held)
            let (nb, bHas, bDone) = resize(w, px, axis, b, bRect, gap, &held)
            guard aHas || bHas else { return (node, false, false) }
            if aDone || bDone || o != axis { return (.split(o, ratio: r, first: na, second: nb), true, aDone || bDone) }
            let span = (o == .horizontal ? area.width : area.height) - gap
            guard span > 0 else { held = true; return (node, true, false) }
            let delta = (aHas ? px : -px) / span
            // Start from the drawn divider (a minimum may hold it off the ratio).
            let shown = (o == .horizontal ? aRect.width : aRect.height) / span
            let ratio = min(0.9, max(0.1, shown + delta))
            // Pinned by minimums: pass to the next divider out; if an outer divider moves,
            // `ratio` lets the grown child claim the newly opened room (discarded if nothing moves).
            let moved = childRects(o, ratio, area, gap, na, nb).0
            if abs((o == .horizontal ? moved.width - aRect.width : moved.height - aRect.height)) < 1 {
                held = true
                return (.split(o, ratio: ratio, first: na, second: nb), true, false)
            }
            return (.split(o, ratio: ratio, first: na, second: nb), true, true)
        }
    }

    /// Splits the room `r` to the first child, each at least its minimum (overlapping
    /// if the minimums don't fit; see `place`).
    private func childRects(_ o: Orientation, _ r: Double, _ area: Rect, _ gap: Double,
                            _ a: Node, _ b: Node) -> (Rect, Rect) {
        let horizontal = o == .horizontal
        let ma = minimum(a, gap: gap), mb = minimum(b, gap: gap)
        let p = place(horizontal ? area.width : area.height, gap: gap, want: [r, 1 - r],
                      min: horizontal ? [ma.width, mb.width] : [ma.height, mb.height])
        return horizontal
            ? (Rect(x: area.x + p[0].start, y: area.y, width: p[0].length, height: area.height),
               Rect(x: area.x + p[1].start, y: area.y, width: p[1].length, height: area.height))
            : (Rect(x: area.x, y: area.y + p[0].start, width: area.width, height: p[0].length),
               Rect(x: area.x, y: area.y + p[1].start, width: area.width, height: p[1].length))
    }

    // MARK: Stacks

    /// Members of the stack holding `w`, or nil.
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

    /// Makes `w` the front window of its stack.
    public func activate(_ w: WindowID) {
        guard let root else { return }
        self.root = map(root) { node in
            guard case .stack(let ws, _, let axis) = node, let i = ws.firstIndex(of: w) else { return node }
            return .stack(ws, active: i, axis: axis)
        }
    }

    /// toggle_stack: unstack `w`'s stack, or stack `w`'s parent split.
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

    /// join_window: moves `w` to the front of `target`'s stack.
    public func join(_ w: WindowID, into target: WindowID, in area: Rect, gap: Double = 0) {
        guard w != target, contains(w), contains(target), stack(of: target)?.contains(w) != true else { return }
        let targetRect = frames(in: area, gap: gap, stackOffset: self.stackOffset)[target] ?? area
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

    /// unjoin_windows: moves `w` out of its stack into a tile beside it.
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

    /// Replaces the subtree with `old`'s windows by `new`.
    private func replace(_ old: Node, with new: Node, in node: Node) -> Node {
        if parentKey(node) == parentKey(old) { return new }
        guard case .split(let o, let r, let a, let b) = node else { return node }
        return .split(o, ratio: r, first: replace(old, with: new, in: a), second: replace(old, with: new, in: b))
    }

    /// A subtree's windows, used as its identity.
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

    /// Flips the split directly containing `w`.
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

    /// Swaps two windows; one not in this tree is swapped in (cross-display).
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

    /// Each window's frame in `area`, with `gap` between tiles and `outer` around.
    public func frames(in area: Rect, gap: Double = 0, outer: Double? = nil,
                       stackOffset: Double = 30) -> [WindowID: Rect] {
        var out: [WindowID: Rect] = [:]
        guard let root else { return out }
        let offset = max(0, stackOffset)
        self.stackOffset = offset
        frames(root, in: area.inset(by: outer ?? gap), gap: gap, offset: offset, into: &out)
        return out
    }

    private func frames(_ node: Node, in area: Rect, gap: Double, offset: Double,
                        into out: inout [WindowID: Rect]) {
        switch node {
        case .leaf(let w):
            out[w] = area.rounded
        case .stack(let ws, _, let axis):
            // Cascade: shrink by the total offset, shift by index.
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

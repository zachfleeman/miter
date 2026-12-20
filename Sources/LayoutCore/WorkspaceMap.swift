// Workspaces numbered once across displays (virtual_workspaces.mode = "global"): where each
// one lives, and what has to change when displays or settings do. Decisions only; the daemon
// acts on them.

public struct WorkspaceMap {
    public typealias DisplayID = UInt32
    public var count: Int
    /// Displays, the main one first.
    public var order: [DisplayID]
    /// The workspace each display shows.
    public var active: [DisplayID: Int]
    /// Workspaces with windows (tiled or floating), per display.
    public var occupied: [DisplayID: Set<Int>]
    /// workspace_rules' displays, for those connected.
    public var pins: [Int: DisplayID]
    /// The workspace each display showed before its current one.
    public var previous: [DisplayID: Int]

    public init(count: Int, order: [DisplayID], active: [DisplayID: Int] = [:],
                occupied: [DisplayID: Set<Int>] = [:], pins: [Int: DisplayID] = [:], previous: [DisplayID: Int] = [:]) {
        self.count = count; self.order = order; self.active = active; self.occupied = occupied; self.pins = pins
        self.previous = previous
    }

    public enum Change: Equatable, Sendable {
        /// Workspace `from` of `display` becomes its workspace `to` (empty until then).
        case renumber(display: DisplayID, from: Int, to: Int)
        /// A workspace moves, windows and all, to another display that has none on it.
        case transfer(workspace: Int, from: DisplayID, to: DisplayID)
        /// A workspace's windows join the same workspace on another display.
        case merge(workspace: Int, from: DisplayID, to: DisplayID)
        case show(display: DisplayID, workspace: Int)
    }

    public mutating func apply(_ change: Change) {
        switch change {
        case .renumber(let d, let i, let j):
            if occupied[d]?.remove(i) != nil { occupied[d, default: []].insert(j) }
            if active[d] == i { active[d] = j }
        case .transfer(let i, let a, let b), .merge(let i, let a, let b):
            if occupied[a]?.remove(i) != nil { occupied[b, default: []].insert(i) }
        case .show(let d, let i):
            active[d] = i
        }
    }

    /// The display a workspace is on: the one showing it, else the one holding its windows.
    /// Nil for a free one (empty and hidden).
    public func home(_ i: Int) -> DisplayID? {
        order.first { active[$0] == i } ?? order.first { occupied[$0]?.contains(i) == true }
    }

    /// Where switching to `i` from display `d` leads: a free workspace opens on the display
    /// it's pinned to, else on `d`.
    public func target(_ i: Int, from d: DisplayID) -> DisplayID { home(i) ?? pins[i] ?? d }

    /// The lowest free workspace for `d`: one pinned to it, else one pinned nowhere.
    public func free(for d: DisplayID) -> Int? {
        let free = (0..<count).filter { home($0) == nil }
        return free.first { pins[$0] == d } ?? free.first { pins[$0] == nil } ?? free.first
    }

    /// What `d` shows once the workspace it shows is no longer its own: the one it showed
    /// before, its lowest with windows, a free one, a hidden one of another display, or
    /// (as last resort) a hidden workspace `d` shares with another display (merged onto `d`).
    public func vacate(_ d: DisplayID, previous given: Int? = nil) -> [Change] {
        let i = active[d], previous = given ?? self.previous[d]
        if let p = previous, p != i, occupied[d]?.contains(p) == true, home(p) == d { return [.show(display: d, workspace: p)] }
        if let o = occupied[d]?.filter({ $0 != i && home($0) == d }).min() { return [.show(display: d, workspace: o)] }
        if let f = free(for: d) { return [.show(display: d, workspace: f)] }
        for other in order where other != d {
            if let o = occupied[other]?.filter({ o in
                o != i && occupied[d]?.contains(o) != true && !order.contains(where: { active[$0] == o })
            }).min() {
                return [.transfer(workspace: o, from: other, to: d), .show(display: d, workspace: o)]
            }
        }
        // Last resort: `d` holds a hidden workspace shared with another display (not showing anywhere).
        if let o = occupied[d]?.filter({ o in
            o != i && !order.contains(where: { active[$0] == o })
        }).min() {
            var changes: [Change] = []
            for other in order where other != d && occupied[other]?.contains(o) == true {
                changes.append(.merge(workspace: o, from: other, to: d))
            }
            changes.append(.show(display: d, workspace: o))
            return changes
        }
        return []
    }

    /// What it takes for every workspace to be on one display and every display to show one
    /// of its own (after a restart, a change of mode, or anything else that broke it).
    public func fixes() -> [Change] {
        var m = self
        var out: [Change] = []
        for d in m.order where m.active[d] == nil {
            for c in m.vacate(d) { m.apply(c); out.append(c) }
        }
        for i in 0..<count {
            let holders = m.order.filter { m.occupied[$0]?.contains(i) == true }
            let showing = m.order.filter { m.active[$0] == i }
            guard Set(holders + showing).count > 1 else { continue }
            // Stay with a display showing its windows; if disjoint, prefer a holder unless
            // vacating the showing display(s) isn't possible (in which case merge into `showing[0]`).
            var keeper = holders.first { showing.contains($0) } ?? holders.first ?? showing[0]
            if !showing.isEmpty && !showing.contains(keeper) {
                var trial = m
                let canVacateAll = showing.allSatisfy { s in
                    let cs = trial.vacate(s)
                    for c in cs { trial.apply(c) }
                    return !cs.isEmpty
                }
                if !canVacateAll { keeper = showing[0] }
            }
            for d in m.order where d != keeper {
                var changes: [Change] = []
                if holders.contains(d) {
                    if let j = m.free(for: d) {
                        changes = [.renumber(display: d, from: i, to: j)]
                    } else {
                        changes = [.merge(workspace: i, from: d, to: keeper)]
                        var after = m
                        after.apply(changes[0])
                        if showing.contains(d) { changes += after.vacate(d) }
                    }
                } else if showing.contains(d) {
                    changes = m.vacate(d)
                }
                for c in changes { m.apply(c); out.append(c) }
            }
        }
        return out
    }

    /// A display joins (it shows nothing yet): the workspaces that left with it (`returning`)
    /// and those pinned to it come over, unless another display is showing them; it shows
    /// `last` if it can, else its lowest with windows, a free one, or a hidden one of another's.
    public func arrive(_ d: DisplayID, returning: Set<Int> = [], last: Int? = nil) -> [Change] {
        var m = self
        if !m.order.contains(d) { m.order.append(d) }
        m.active[d] = nil
        var out: [Change] = []
        func add(_ c: Change, _ m: inout WorkspaceMap) { m.apply(c); out.append(c) }
        for i in 0..<count where returning.contains(i) || m.pins[i] == d {
            guard let h = m.home(i), h != d, m.active[h] != i else { continue }
            add(.transfer(workspace: i, from: h, to: d), &m)
        }
        if let l = last, (0..<count).contains(l), m.home(l) == d || m.home(l) == nil {
            add(.show(display: d, workspace: l), &m)
        } else if let o = m.occupied[d]?.min() {
            add(.show(display: d, workspace: o), &m)
        } else if let f = m.free(for: d) {
            add(.show(display: d, workspace: f), &m)
        } else {
            for other in m.order where other != d {
                guard let o = m.occupied[other]?.filter({ $0 != m.active[other] }).min() else { continue }
                add(.transfer(workspace: o, from: other, to: d), &m)
                add(.show(display: d, workspace: o), &m)
                break
            }
        }
        return out
    }

    /// Workspaces pinned to a display other than their own, and hidden: they move there.
    public func pinMoves() -> [Change] {
        (0..<count).compactMap { i in
            guard let want = pins[i], let h = home(i), h != want, active[h] != i, order.contains(want) else { return nil }
            return .transfer(workspace: i, from: h, to: want)
        }
    }

    /// What's wrong, for `dump` and tests: empty when every display shows one workspace of
    /// its own and no workspace is on two displays.
    public var problems: [String] {
        var out: [String] = []
        for d in order where active[d] == nil { out.append("display \(d) shows no workspace") }
        for i in 0..<count {
            let showing = order.filter { active[$0] == i }
            let holders = order.filter { occupied[$0]?.contains(i) == true }
            if showing.count > 1 { out.append("workspace \(i + 1) is showing on displays \(showing)") }
            if Set(holders + showing).count > 1 { out.append("workspace \(i + 1) is on displays \(Set(holders + showing).sorted())") }
        }
        return Array(Set(out)).sorted()
    }
}

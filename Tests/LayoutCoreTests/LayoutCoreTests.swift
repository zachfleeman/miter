import Foundation
import Testing
@testable import LayoutCore

private let screen = Rect(x: 0, y: 0, width: 1000, height: 800)

@Test func singleWindowFillsArea() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    let f = d.frames(in: screen)
    #expect(f[1] == screen.rounded)
}

@Test func twoWindowsSplitHorizontallyFirst() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    let f = d.frames(in: screen)
    // depth 0 split is horizontal → side by side, 50/50
    #expect(f[1] == Rect(x: 0, y: 0, width: 500, height: 800))
    #expect(f[2] == Rect(x: 500, y: 0, width: 500, height: 800))
}

@Test func thirdWindowSplitsFocusedLeafVertically() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)      // 1 | 2
    d.insert(3, splitting: 2)      // split 2's area vertically (depth 1)
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 500, height: 800))
    #expect(f[2] == Rect(x: 500, y: 0, width: 500, height: 400))
    #expect(f[3] == Rect(x: 500, y: 400, width: 500, height: 400))
}

@Test func removeCollapsesSiblingUp() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    d.insert(3, splitting: 2)
    d.remove(3)
    let f = d.frames(in: screen)
    // back to the two-window layout
    #expect(f[1] == Rect(x: 0, y: 0, width: 500, height: 800))
    #expect(f[2] == Rect(x: 500, y: 0, width: 500, height: 800))
    #expect(f[3] == nil)
}

@Test func removingLastWindowEmptiesTree() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.remove(1)
    #expect(d.isEmpty)
    #expect(d.frames(in: screen).isEmpty)
}

@Test func gapsInsetEveryTile() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    let f = d.frames(in: screen, gap: 10)
    // outer inset 10 → usable 980x780 at (10,10); inner gap 10 between halves
    #expect(f[1] == Rect(x: 10, y: 10, width: 485, height: 780))
    #expect(f[2] == Rect(x: 505, y: 10, width: 485, height: 780))
}

@Test func directionalFocusPicksAdjacentTile() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)      // 1 (left) | 2 (right)
    let f = d.frames(in: screen)
    #expect(Navigation.neighbor(of: 1, in: f, direction: .right) == 2)
    #expect(Navigation.neighbor(of: 2, in: f, direction: .left) == 1)
    #expect(Navigation.neighbor(of: 1, in: f, direction: .left) == nil)
    #expect(Navigation.neighbor(of: 1, in: f, direction: .up) == nil)
}

@Test func directionalFocusPrefersOverlappingNeighbor() {
    // Layout:  1 (left, full height) | [2 top-right / 3 bottom-right]
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    d.insert(3, splitting: 2)
    let f = d.frames(in: screen)
    // From 1, going right should land on the vertically-overlapping tile whose
    // center is nearest 1's center line (midY = 400). 2 spans y0..400, 3 spans
    // 400..800; both overlap. Tie broken by perpendicular center distance.
    let r = Navigation.neighbor(of: 1, in: f, direction: .right)
    #expect(r == 2 || r == 3)
    // From 2, down is 3; from 3, up is 2.
    #expect(Navigation.neighbor(of: 2, in: f, direction: .down) == 3)
    #expect(Navigation.neighbor(of: 3, in: f, direction: .up) == 2)
}

@Test func swapExchangesPositions() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    d.swap(1, 2)
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 500, y: 0, width: 500, height: 800))
    #expect(f[2] == Rect(x: 0, y: 0, width: 500, height: 800))
}

@Test func windowOrderIsStable() {
    let d = Dwindle()
    for i in WindowID(1)...5 { d.insert(i, splitting: i == 1 ? nil : i - 1) }
    #expect(Set(d.windowIDs) == Set([1, 2, 3, 4, 5]))
    #expect(d.frames(in: screen).count == 5)
}

@Test func splitFollowsShapeOfLeaf() {
    // Tall screen: first split stacks; the bottom half is now wide → side by side.
    let tall = Rect(x: 0, y: 0, width: 600, height: 1000)
    let d = Dwindle()
    d.insert(1, splitting: nil, in: tall)
    d.insert(2, splitting: 1, in: tall)
    var f = d.frames(in: tall)
    #expect(f[1] == Rect(x: 0, y: 0, width: 600, height: 500))
    #expect(f[2] == Rect(x: 0, y: 500, width: 600, height: 500))
    d.insert(3, splitting: 2, in: tall)
    f = d.frames(in: tall)
    #expect(f[2] == Rect(x: 0, y: 500, width: 300, height: 500))
    #expect(f[3] == Rect(x: 300, y: 500, width: 300, height: 500))
}

@Test func toggleSplitFlipsParentOrientation() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)   // side by side
    d.toggleSplit(2)                        // now stacked
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 1000, height: 400))
    #expect(f[2] == Rect(x: 0, y: 400, width: 1000, height: 400))
}

@Test func insertWithFocusOnAnotherTreeAppends() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 999, in: screen) // focus not in this tree
    #expect(Set(d.windowIDs) == [1, 2])
}

@Test func directionalTieBreakIsDeterministic() {
    // 1 on the left; 2 and 3 stacked on the right with identical scores from 1's center.
    let f: [WindowID: Rect] = [
        1: Rect(x: 0, y: 0, width: 500, height: 800),
        3: Rect(x: 500, y: 0, width: 500, height: 400),
        2: Rect(x: 500, y: 400, width: 500, height: 400),
    ]
    #expect(Navigation.neighbor(of: 1, in: f, direction: .right) == 2)
}

@Test func easeOutQuintEndpointsAndShape() {
    let e = CubicBezier.easeOutQuint
    #expect(e(0) == 0)
    #expect(e(1) == 1)
    // Front-loaded: most of the motion happens early.
    #expect(e(0.25) > 0.75)
    #expect(e(0.5) > 0.9)
    // Monotonic.
    var prev = 0.0
    for i in 1...100 {
        let v = e(Double(i) / 100)
        #expect(v >= prev - 1e-9)
        prev = v
    }
}

@Test func rectLerp() {
    let a = Rect(x: 0, y: 0, width: 100, height: 100)
    let b = Rect(x: 100, y: 50, width: 300, height: 100)
    #expect(a.lerp(to: b, 0) == a)
    #expect(a.lerp(to: b, 1) == b)
    #expect(a.lerp(to: b, 0.5) == Rect(x: 50, y: 25, width: 200, height: 100))
}

@Test func pixelResizeMovesNearestDividerOfThatAxis() {
    // 1 | [2 / 3]  on 1000x800, no gaps
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)
    d.insert(3, splitting: 2, in: screen)
    // Widening 3 must move the left/right divider (its grandparent), not the
    // top/bottom split it sits in.
    #expect(d.resize(3, by: 100, axis: .horizontal, in: screen))
    var f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 400, height: 800))
    #expect(f[3] == Rect(x: 400, y: 400, width: 600, height: 400))
    // Making 3 taller moves its own top/bottom divider by real pixels.
    #expect(d.resize(3, by: 100, axis: .vertical, in: screen))
    f = d.frames(in: screen)
    #expect(f[2] == Rect(x: 400, y: 0, width: 600, height: 300))
    #expect(f[3] == Rect(x: 400, y: 300, width: 600, height: 500))
}

@Test func pixelResizeWithoutDividerOnAxisDoesNothing() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)   // side by side: no top/bottom divider
    #expect(!d.resize(1, by: 100, axis: .vertical, in: screen))
    #expect(d.frames(in: screen)[1] == Rect(x: 0, y: 0, width: 500, height: 800))
}

@Test func workspaceActivateTracksPrevious() {
    let ws = WorkspaceSet(count: 10)
    #expect(ws.active == 0)
    #expect(ws.activate(3) == 0)
    #expect(ws.active == 3 && ws.previous == 0)
    #expect(ws.activate(3) == nil)                       // already there, no back-and-forth
    #expect(ws.activate(3, backAndForth: true) == 3)     // back-and-forth → previous
    #expect(ws.active == 0 && ws.previous == 3)
    #expect(ws.activate(42) == nil)
}

@Test func workspaceStepSkipsEmptyAndWraps() {
    let ws = WorkspaceSet(count: 5)
    ws.trees[0].insert(1, splitting: nil)
    ws.trees[3].insert(2, splitting: nil)
    #expect(ws.step(forward: true, skipEmpty: false, wrap: true) == 1)
    #expect(ws.step(forward: true, skipEmpty: true, wrap: true) == 3)
    #expect(ws.step(forward: false, skipEmpty: true, wrap: true) == 3)   // wraps backwards to 3
    #expect(ws.step(forward: false, skipEmpty: false, wrap: false) == nil)
    ws.activate(3)
    #expect(ws.step(forward: true, skipEmpty: true, wrap: true) == 0)
    #expect(ws.step(forward: true, skipEmpty: true, wrap: false) == nil)
}

@Test func workspaceMoveWindow() {
    let ws = WorkspaceSet(count: 3)
    ws.trees[0].insert(1, splitting: nil)
    ws.trees[0].insert(2, splitting: 1)
    ws.lastFocused[0] = 2
    ws.move(2, to: 1)
    #expect(ws.workspace(of: 2) == 1)
    #expect(ws.trees[0].windowIDs == [1])
    #expect(ws.lastFocused[0] == 1)                      // focus memory falls back
    ws.move(2, to: 1)                                    // no-op
    #expect(ws.trees[1].windowIDs == [2])
    ws.remove(1)
    #expect(ws.isEmpty(0))
    #expect(Set(ws.allWindows) == [2])
}

// Stacks (toggle_stack / join_window / unjoin_windows), 30 px offset.

@Test func toggleStackCascadesTheParentSplit() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)
    d.insert(3, splitting: 2, in: screen)      // 1 | [2 / 3]
    #expect(d.toggleStack(3, in: screen))      // stacks 2 and 3 in the right half
    #expect(d.stack(of: 3) == [2, 3])
    let f = d.frames(in: screen)
    // Right half is 500x800 (taller than wide) → cascade vertically.
    #expect(f[2] == Rect(x: 500, y: 0, width: 500, height: 770))
    #expect(f[3] == Rect(x: 500, y: 30, width: 500, height: 770))
    #expect(f[1] == Rect(x: 0, y: 0, width: 500, height: 800))
    #expect(d.stackedBehind == [2])            // 3 was focused, so it's in front
}

@Test func toggleStackTwiceUnstacks() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)
    d.toggleStack(2, in: screen)
    #expect(d.stack(of: 1) == [1, 2])
    d.toggleStack(2, in: screen)
    #expect(d.stack(of: 1) == nil)
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 500, height: 800))
    #expect(f[2] == Rect(x: 500, y: 0, width: 500, height: 800))
}

@Test func joinAndUnjoin() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)
    d.insert(3, splitting: 2, in: screen)      // 1 | [2 / 3]
    d.join(1, into: 2, in: screen)              // 1 joins 2's tile
    #expect(d.stack(of: 2) == [2, 1])
    #expect(d.stackedBehind == [2])            // the joining window is in front
    #expect(Set(d.windowIDs) == [1, 2, 3])
    d.unjoin(1, in: screen)
    #expect(d.stack(of: 2) == nil)
    #expect(Set(d.windowIDs) == [1, 2, 3])
}

@Test func removingFromAStackCollapsesIt() {
    let d = Dwindle()
    d.insert(1, splitting: nil, in: screen)
    d.insert(2, splitting: 1, in: screen)
    d.toggleStack(1, in: screen)
    d.activate(2)
    #expect(d.stackedBehind == [1])
    d.remove(2)
    #expect(d.stack(of: 1) == nil)
    #expect(d.frames(in: screen)[1] == screen)
}

@Test func masterStackLayout() {
    #expect(MasterStack.frames([1], in: screen)[1] == screen)
    let f = MasterStack.frames([1, 2, 3], in: screen, ratio: 0.6)
    #expect(f[1] == Rect(x: 0, y: 0, width: 600, height: 800))
    #expect(f[2] == Rect(x: 600, y: 0, width: 400, height: 400))
    #expect(f[3] == Rect(x: 600, y: 400, width: 400, height: 400))
    let g = MasterStack.frames([1, 2], in: screen, gap: 10, ratio: 0.5)
    #expect(g[1] == Rect(x: 10, y: 10, width: 485, height: 780))
    #expect(g[2] == Rect(x: 505, y: 10, width: 485, height: 780))
}

// MARK: Minimum sizes

@Test func distributeRespectsMinimums() {
    #expect(distribute(1000, want: [0.5, 0.5], min: [0, 0]) == [500, 500])
    #expect(distribute(1000, want: [0.5, 0.5], min: [700, 0]) == [700, 300])
    #expect(distribute(1000, want: [1, 1, 1, 1], min: [0, 400, 0, 0]) == [200, 400, 200, 200])
    // Minimums that don't fit: everyone gets the same share of theirs.
    #expect(distribute(1000, want: [0.5, 0.5], min: [900, 600]) == [600, 400])
    #expect(distribute(0, want: [1], min: [10]) == [0])
}

@Test func leafWithMinimumWidensItsTile() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)          // 1 | 2
    d.minSize = { $0 == 2 ? MinSize(width: 700) : nil }
    let f = d.frames(in: screen)
    #expect(f[2] == Rect(x: 300, y: 0, width: 700, height: 800))
    #expect(f[1] == Rect(x: 0, y: 0, width: 300, height: 800))
}

@Test func nestedMinimumWidensAncestorSplit() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)   // 1 | (2 / 3)
    d.minSize = { $0 == 3 ? MinSize(width: 800) : nil }
    let f = d.frames(in: screen)
    #expect(f[3]!.width == 800)
    #expect(f[2]!.width == 800)      // shares the column with 3
    #expect(f[1]!.width == 200)
}

@Test func minimumsThatDontFitOverlapOnScreen() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)
    d.minSize = { _ in MinSize(width: 600) }
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 600, height: 800))       // each keeps its minimum,
    #expect(f[2] == Rect(x: 400, y: 0, width: 600, height: 800))     // from opposite edges
    // One that needs the whole width leaves the other its share, on top of it.
    d.minSize = { $0 == 1 ? MinSize(width: 1000) : MinSize(width: 150) }
    let g = d.frames(in: screen)
    #expect(g[1] == Rect(x: 0, y: 0, width: 1000, height: 800))
    #expect(g[2] == Rect(x: 500, y: 0, width: 500, height: 800))
}

@Test func placeFitsOrOverlaps() {
    let fit = place(1000, gap: 10, want: [1, 1], min: [0, 700])
    #expect(fit[0].start == 0 && fit[0].length == 290 && fit[1].start == 300 && fit[1].length == 700)
    let over = place(900, gap: 0, want: [1, 1, 1], min: [400, 400, 400])
    #expect(over.map(\.length) == [400, 400, 400])
    #expect(over.map(\.start) == [0, 250, 500])                      // first at the start, last at the end
    #expect(place(500, gap: 0, want: [1], min: [800])[0].length == 500)
}

@Test func masterStackMinimumsThatDontFitStayOnScreen() {
    let f = MasterStack.frames([1, 2, 3], in: screen, ratio: 0.5, minSize: { _ in MinSize(width: 700, height: 500) })
    for r in f.values { #expect(r.x >= 0 && r.maxX <= 1000 && r.y >= 0 && r.maxY <= 800 && r.width == 700) }
    #expect(f[2]!.height == 500 && f[3]!.height == 500 && f[2]!.y == 0 && f[3]!.maxY == 800)
}

@Test func tilesOnTopOfEachOtherAreReachable() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)
    d.minSize = { _ in MinSize(width: 1000) }                       // both need the whole width
    let f = d.frames(in: screen)
    #expect(f[1] == f[2])
    #expect(Navigation.neighbor(of: 1, in: f, direction: .right) == 2)
    #expect(Navigation.neighbor(of: 2, in: f, direction: .left) == 1)
    #expect(Navigation.neighbor(of: 2, in: f, direction: .right) == nil)
    // Overlapping but offset: by position, as ever.
    d.minSize = { _ in MinSize(width: 600) }
    let g = d.frames(in: screen)
    #expect(Navigation.neighbor(of: 1, in: g, direction: .right) == 2)
    #expect(Navigation.neighbor(of: 2, in: g, direction: .left) == 1)
}

@Test func heldResizeIsToldFromNoDivider() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    #expect(d.tryResize(1, by: 50, axis: .horizontal, in: screen) == .noDivider)
    d.insert(2, splitting: 1)
    d.minSize = { $0 == 2 ? MinSize(width: 500) : nil }
    #expect(d.tryResize(1, by: 50, axis: .horizontal, in: screen) == .held)
    #expect(d.tryResize(1, by: 50, axis: .vertical, in: screen) == .noDivider)
    #expect(d.tryResize(1, by: -50, axis: .horizontal, in: screen) == .moved)
}

@Test func storedRatioComesBackWhenTheMinimumGoes() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)
    var mins: [WindowID: MinSize] = [2: MinSize(width: 700)]
    d.minSize = { mins[$0] }
    #expect(d.frames(in: screen)[1]!.width == 300)
    mins = [:]
    #expect(d.frames(in: screen)[1]!.width == 500)
}

@Test func resizeStartsFromTheDrawnDivider() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)
    d.minSize = { $0 == 2 ? MinSize(width: 700) : nil }       // divider drawn at 300, stored at 500
    #expect(d.resize(2, by: 100, axis: .horizontal, in: screen))
    #expect(d.frames(in: screen)[2]!.width == 800)            // moved at once, not after 2 presses
}

@Test func stackMinimumIncludesCascade() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)
    #expect(d.toggleStack(2, in: screen))
    d.minSize = { $0 == 3 ? MinSize(height: 300) : nil }
    let stacked = d.stack(of: 3)!
    let f = d.frames(in: screen, stackOffset: 30)
    for w in stacked { #expect(f[w]!.width >= 300 || f[w]!.height >= 300) }
}

@Test func masterStackRespectsMinimums() {
    let f = MasterStack.frames([1, 2, 3], in: screen, ratio: 0.55,
                               minSize: { $0 == 2 ? MinSize(width: 600, height: 600) : nil })
    #expect(f[2]!.width == 600 && f[3]!.width == 600)
    #expect(f[1]!.width == 400)
    #expect(f[2]!.height == 600 && f[3]!.height == 200)
}

@Test func resizePassesToTheNextDividerWhenPinned() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 1)   // (1 / 3) | 2 … then split 1
    d.insert(4, splitting: 3)                     // 3 splits → (1 / (3 | 4)) | 2
    d.minSize = { $0 == 4 ? MinSize(width: 480) : MinSize(width: 10) }
    let before = d.frames(in: screen)[4]!.width
    #expect(d.resize(4, by: 100, axis: .horizontal, in: screen))
    #expect(d.frames(in: screen)[4]!.width > before)
}

@Test func pinnedResizeThatMovesNothingKeepsTheRatio() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1)
    var mins: [WindowID: MinSize] = [2: MinSize(width: 700), 1: MinSize(width: 300)]
    d.minSize = { mins[$0] }
    #expect(!d.resize(2, by: -100, axis: .horizontal, in: screen))   // both pinned: nothing can move
    mins = [:]
    #expect(d.frames(in: screen)[1]!.width == 500)                   // the old 50/50 comes back
}

// MARK: Spots

@Test func windowGoesBackToItsSpot() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)   // 1 | (2 / 3)
    let before = d.frames(in: screen)
    let spot = d.spot(of: 2)!
    d.remove(2)
    #expect(d.insert(2, at: spot))
    #expect(d.frames(in: screen) == before)
}

@Test func spotOfAWindowBesideASubtree() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)   // 1 | (2 / 3)
    let before = d.frames(in: screen)
    let spot = d.spot(of: 1)!                     // sibling is the (2 / 3) subtree
    #expect(spot.sibling == [2, 3] && spot.first)
    d.remove(1)
    #expect(d.insert(1, at: spot))
    #expect(d.frames(in: screen) == before)
}

@Test func spotThatNoLongerMatchesChangesNothing() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)
    let spot = d.spot(of: 2)!                     // sibling: [3]
    d.remove(2); d.remove(3)
    #expect(!d.insert(2, at: spot))
    #expect(d.windowIDs == [1])
}

// MARK: Saving trees

@Test func treeSurvivesEncodingWithStacksAndRatios() throws {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2); d.insert(4, splitting: 3)
    #expect(d.resize(2, by: 120, axis: .horizontal, in: screen))
    #expect(d.toggleStack(3, in: screen))
    let before = d.frames(in: screen)
    let data = try JSONEncoder().encode(d.saved)
    let e = Dwindle()
    e.restore(try JSONDecoder().decode(Dwindle.Node?.self, from: data))
    #expect(e.frames(in: screen) == before)
    #expect(e.stack(of: 3) == d.stack(of: 3))
}

@Test func pruneDropsWindowsThatDidntComeBack() {
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1); d.insert(3, splitting: 2)
    d.prune(keeping: [1, 3])
    #expect(Set(d.windowIDs) == [1, 3])
    #expect(d.frames(in: screen).count == 2)
}

// MARK: Workspaces shared across displays

@Test func workspaceExchangeMovesTilesFocusAndLayout() {
    let a = WorkspaceSet(count: 4), b = WorkspaceSet(count: 4)
    a.trees[2].insert(7, splitting: nil); a.lastFocused[2] = 7; a.modes[2] = .master; a.masterRatio[2] = 0.7
    a.exchange(2, with: b, 2)
    #expect(a.isEmpty(2) && b.trees[2].windowIDs == [7])
    #expect(b.lastFocused[2] == 7 && b.modes[2] == .master && b.masterRatio[2] == 0.7)
    #expect(a.lastFocused[2] == nil && a.modes[2] == .dwindle)
    b.exchange(2, with: b, 0)                       // renumber within one display
    #expect(b.trees[0].windowIDs == [7] && b.isEmpty(2) && b.lastFocused[0] == 7)
}

@Test func springCriticallyDampedConvergesWithoutOvershoot() {
    var sv = SpringValue(value: 0, target: 1000)
    var peak = 0.0
    var settled = false
    for _ in 0..<200 {
        settled = sv.step(dt: 1.0 / 120.0, spring: .smooth)
        peak = max(peak, sv.value)
        if settled { break }
    }
    #expect(settled)
    #expect(sv.value == 1000)
    #expect(sv.velocity == 0)
    #expect(peak <= 1000.01)
}

@Test func springBouncyOvershootsAndSettles() {
    var sv = SpringValue(value: 0, target: 1000)
    var peak = 0.0
    var settled = false
    for _ in 0..<300 {
        settled = sv.step(dt: 1.0 / 120.0, spring: .bouncy)
        peak = max(peak, sv.value)
        if settled { break }
    }
    #expect(settled)
    #expect(sv.value == 1000)
    #expect(peak > 1005.0)
}

@Test func springRectPreservesVelocityOnRetarget() {
    let a = Rect(x: 0, y: 0, width: 500, height: 800)
    let b = Rect(x: 500, y: 0, width: 500, height: 800)
    let c = Rect(x: 1000, y: 0, width: 600, height: 800)
    var sr = SpringRect(from: a, to: b)
    for _ in 0..<8 { _ = sr.step(dt: 1.0 / 120.0, spring: .snappy) }
    let vxBefore = sr.x.velocity
    let xBefore = sr.x.value
    #expect(vxBefore > 100)
    sr.retarget(to: c)
    #expect(sr.x.velocity == vxBefore)
    #expect(sr.x.value == xBefore)
    var settled = false
    for _ in 0..<300 {
        if sr.step(dt: 1.0 / 120.0, spring: .snappy) { settled = true; break }
    }
    #expect(settled)
    #expect(sr.current == c)
}

@Test func workspaceSetRemoveClearsFloatingLastFocused() {
    let ws = WorkspaceSet(count: 3)
    ws.lastFocused[0] = 99   // floating window, never inserted into trees[0]
    ws.remove(99)
    #expect(ws.lastFocused[0] == nil)
}

@Test func navigationReachesMiddleOverlappingAndColocatedTiles() {
    // 3 overlapping minimum-size tiles in a row: middle W2(30) must be reachable from both sides.
    let row: [WindowID: Rect] = [
        10: Rect(x: 0, y: 0, width: 900, height: 800),
        30: Rect(x: 270, y: 0, width: 900, height: 800),
        20: Rect(x: 540, y: 0, width: 900, height: 800),
    ]
    #expect(Navigation.neighbor(of: 10, in: row, direction: .right) == 30)
    #expect(Navigation.neighbor(of: 30, in: row, direction: .right) == 20)
    #expect(Navigation.neighbor(of: 20, in: row, direction: .left) == 30)
    #expect(Navigation.neighbor(of: 30, in: row, direction: .left) == 10)

    // Identical-rect pair above a 3rd tile: W2(20) must be reachable from W1(10).
    let stacked: [WindowID: Rect] = [
        10: Rect(x: 0, y: 0, width: 1000, height: 450),
        20: Rect(x: 0, y: 0, width: 1000, height: 450),
        30: Rect(x: 0, y: 460, width: 1000, height: 440),
    ]
    #expect(Navigation.neighbor(of: 10, in: stacked, direction: .down) == 20)
    #expect(Navigation.neighbor(of: 20, in: stacked, direction: .down) == 30)
    #expect(Navigation.neighbor(of: 20, in: stacked, direction: .up) == 10)

    // Centered floating window over a full-screen tile shares exact center: reachable by direction.
    let centered: [WindowID: Rect] = [
        10: Rect(x: 0, y: 0, width: 1000, height: 800),
        20: Rect(x: 150, y: 120, width: 700, height: 560),
    ]
    #expect(Navigation.neighbor(of: 10, in: centered, direction: .right) == 20)
    #expect(Navigation.neighbor(of: 20, in: centered, direction: .left) == 10)
}

@Test func constraintsPlaceNonZeroWhenRoomNonPositiveAndStackOffsetClamped() {
    // 5 parts in 100 px with 30 px gaps -> room = -20, min = 0: must not collapse to 0 px.
    let placed = place(100, gap: 30, want: [1, 1, 1, 1, 1], min: [0, 0, 0, 0, 0])
    #expect(placed.allSatisfy { $0.length > 0 && $0.start >= 0 && $0.start + $0.length <= 100.01 })
    // Negative stackOffset must clamp to 0 (no off-screen frames).
    let d = Dwindle()
    d.insert(1, splitting: nil); d.insert(2, splitting: 1, in: screen)
    d.toggleStack(1, in: screen)
    let f = d.frames(in: screen, stackOffset: -40)
    #expect(f[1]!.x >= screen.x && f[2]!.x >= screen.x)
}

@Test func springHandlesExtremeTimestepsAndOverdampedCancellation() {
    for s in [Spring.smooth, Spring.snappy, Spring.bouncy, Spring(response: 0.24, dampingRatio: 1e9), Spring(response: .infinity, dampingRatio: .nan)] {
        for dt in [1e308, Double.infinity, 0.0, -1.0] {
            var v = 0.0, vel = 100.0
            s.step(value: &v, velocity: &vel, target: 500, dt: dt)
            #expect(v.isFinite && vel.isFinite)
        }
    }
    // High overdamping must still converge cleanly without catastrophic cancellation.
    let over = Spring(response: 0.24, dampingRatio: 1e8)
    var v = 0.0, vel = 0.0
    over.step(value: &v, velocity: &vel, target: 1000, dt: 1e9)
    #expect(v > 500 && v.isFinite)
}

@Test func springFocusGlideSettlesCrisplyWithoutOvershoot() {
    var sr = SpringRect(from: Rect(x: 0, y: 0, width: 1440, height: 900),
                        to: Rect(x: 1440, y: 0, width: 1440, height: 900))
    var peakX = 0.0
    var steps = 0
    var settled = false
    for i in 1...60 {
        settled = sr.step(dt: 1.0 / 120.0, spring: .focusGlide, epsilon: 0.5, velocityEpsilon: 12.0)
        peakX = max(peakX, sr.x.value)
        if settled { steps = i; break }
    }
    #expect(settled)
    #expect(steps <= 24)        // <= 200 ms at 120 Hz (~145 ms nominal)
    #expect(peakX <= 1440.01)   // critically damped: zero overshoot
    #expect(sr.current == Rect(x: 1440, y: 0, width: 1440, height: 900))
}

@Test func movePlanNeverClampsOrSpillsOnSingleOrMultiDisplay() {
    let leftDisp = Rect(x: 0, y: 0, width: 3008, height: 1692)
    let rightDisp = Rect(x: 3008, y: 0, width: 1728, height: 1117)
    let vis = Rect(x: 0, y: 34, width: 3008, height: 1658)

    // togglesplit both ways (right half ↔ bottom half) on single & multi-display: must use `.via` so neither axis clamps.
    let rightHalf = Rect(x: 1508, y: 42, width: 1492, height: 1642)
    let bottomHalf = Rect(x: 8, y: 868, width: 2992, height: 816)
    #expect(MovePlan.make(from: rightHalf, to: bottomHalf, on: leftDisp, others: []) == .via(x: 8, y: 42))
    #expect(MovePlan.make(from: bottomHalf, to: rightHalf, on: leftDisp, others: []) == .via(x: 8, y: 42))
    #expect(MovePlan.make(from: rightHalf, to: bottomHalf, on: leftDisp, others: [rightDisp]) == .via(x: 8, y: 42))
    #expect(MovePlan.make(from: bottomHalf, to: rightHalf, on: leftDisp, others: [rightDisp]) == .via(x: 8, y: 42))

    // Overhanging corner-parked full-width window shrinking onto right half: `.via` must stay inside `leftDisp`.
    let parkedFull = Rect(x: 3007, y: 1650, width: 2992, height: 1642)
    if case .via(let vx, let vy) = MovePlan.make(from: parkedFull, to: rightHalf, on: leftDisp, others: [rightDisp]) {
        #expect(leftDisp.holds(Rect(x: vx, y: vy, width: parkedFull.width, height: parkedFull.height)))
        #expect(!rightDisp.overlaps(Rect(x: vx, y: vy, width: parkedFull.width, height: parkedFull.height)))
    } else {
        Issue.record("expected .via for overhanging corner-parked full-width window")
    }

    // Exhaustive check across 2-, 3-, and 4-window dwindle tiles (both horizontal and vertical splits):
    // every intermediate frame of the chosen plan must fit strictly inside `leftDisp` and never overlap `rightDisp`.
    var tiles: [Rect] = [vis.inset(by: 8).rounded]
    for count in 2...4 {
        for toggle in [false, true] {
            let d = Dwindle()
            for id in 1...UInt32(count) { d.insert(id, splitting: id > 1 ? id - 1 : nil, in: vis, gap: 8) }
            if toggle { d.toggleSplit(1) }
            tiles.append(contentsOf: d.frames(in: vis, gap: 8, outer: 8).values)
        }
    }
    for c in tiles {
        for t in tiles where c != t {
            let plan = MovePlan.make(from: c, to: t, on: leftDisp, others: [rightDisp])
            let intermediates: [Rect]
            switch plan {
            case .moveThenSize:
                intermediates = [Rect(x: t.x, y: t.y, width: c.width, height: c.height), t]
            case .sizeThenMove:
                intermediates = [Rect(x: c.x, y: c.y, width: t.width, height: t.height), t]
            case .via(let vx, let vy):
                #expect(abs(vx - c.x) >= 0.5 || abs(vy - c.y) >= 0.5)
                #expect(abs(vx - t.x) >= 0.5 || abs(vy - t.y) >= 0.5)
                intermediates = [
                    Rect(x: vx, y: vy, width: c.width, height: c.height),
                    Rect(x: vx, y: vy, width: t.width, height: t.height),
                    t,
                ]
            }
            for step in intermediates {
                #expect(leftDisp.holds(step), "intermediate \(step) escaped \(leftDisp) for \(c) -> \(t) via \(plan)")
                #expect(!rightDisp.overlaps(step), "intermediate \(step) spilled onto \(rightDisp) for \(c) -> \(t) via \(plan)")
            }
        }
    }
}

@Test func quantizeMoveOnlyEliminatesTailRepeatsAndNeverStepsBackwards() {
    for hz in [60.0, 100.0, 120.0, 144.0] {
        let dt = 1.0 / hz
        let from = Rect(x: 8, y: 42, width: 1492, height: 1642)
        let to = Rect(x: 1508, y: 42, width: 1492, height: 1642)
        var srRaw = SpringRect(from: from, to: to)
        var rawShown = from
        var rawRepeats = 0
        var rawSteps = 0
        for i in 1...100 {
            let done = srRaw.step(dt: dt, spring: .snappy)
            let r = done ? to : srRaw.current.rounded
            if !done && r == rawShown { rawRepeats += 1 }
            rawShown = r
            if done { rawSteps = i; break }
        }

        var sr = SpringRect(from: from, to: to)
        var shown = from
        var repeats = 0
        var steps = 0
        var settled = false
        for i in 1...100 {
            let spDone = sr.step(dt: dt, spring: .snappy)
            let q = spDone ? (rect: to, done: true) : Rect.quantizeMoveOnly(raw: sr.current, shown: shown, target: to)
            #expect(q.rect.x >= shown.x)    // never backwards
            #expect(q.rect.x <= to.x)       // never overshoots
            if q.rect == shown { repeats += 1 }
            shown = q.rect
            if q.done { settled = true; steps = i; break }
        }
        #expect(settled)
        #expect(rawRepeats > 0)
        #expect(repeats == 0, "expected 0 repeated refreshes at \(hz) Hz, got \(repeats)")
        #expect(steps < rawSteps, "expected faster settle at \(hz) Hz (\(steps) vs raw \(rawSteps))")
        #expect(shown == to)
    }

    // Mid-flight swap reversal after 30 ms must carry spring momentum smoothly without freezing.
    let a = Rect(x: 8, y: 42, width: 1492, height: 1642)
    let b = Rect(x: 1508, y: 42, width: 1492, height: 1642)
    var rev = SpringRect(from: a, to: b)
    var revShown = a
    for _ in 0..<3 {
        _ = rev.step(dt: 0.01, spring: .snappy)
        revShown = Rect.quantizeMoveOnly(raw: rev.current, shown: revShown, target: b).rect
    }
    rev.retarget(to: a)
    var frozeAfterReverse = 0
    var settledRev = false
    for _ in 0..<60 {
        let done = rev.step(dt: 0.01, spring: .snappy)
        let q = done ? (rect: a, done: true) : Rect.quantizeMoveOnly(raw: rev.current, shown: revShown, target: a)
        if !q.done && q.rect == revShown { frozeAfterReverse += 1 }
        revShown = q.rect
        if q.done { settledRev = true; break }
    }
    #expect(settledRev)
    #expect(frozeAfterReverse <= 1)   // at most 1 apex turn-around frame, never a ~43 ms stall
    #expect(revShown == a)
}

@Test func movePlanAllowOverhangUsesMoveThenSizeOnOuterEdgesOnly() {
    let single = Rect(x: 0, y: 38, width: 3008, height: 1654)
    let wide = Rect(x: 1508, y: 38, width: 1492, height: 1646)
    let narrow = Rect(x: 1708, y: 38, width: 1292, height: 1646)

    // Strict default keeps `.sizeThenMove` (old size overhangs right edge by 192 px).
    #expect(MovePlan.make(from: wide, to: narrow, on: single) == .sizeThenMove)
    // With `allowOverhang: true` and no display to the right, chooses `.moveThenSize`
    // (AppKit `__NSMakeWindowVisible` does not clamp outer-edge horizontal overhang).
    #expect(MovePlan.make(from: wide, to: narrow, on: single, allowOverhang: true) == .moveThenSize)

    // With a sibling display directly to the right, overhang would spill onto it: must stay `.sizeThenMove`.
    let rightSibling = Rect(x: 3008, y: 0, width: 1728, height: 1117)
    #expect(MovePlan.make(from: wide, to: narrow, on: single, others: [rightSibling], allowOverhang: true) == .sizeThenMove)

    // With a sibling display to the LEFT only, right edge is still an outer edge: `.moveThenSize` allowed.
    let leftSibling = Rect(x: -1728, y: 0, width: 1728, height: 1117)
    #expect(MovePlan.make(from: wide, to: narrow, on: single, others: [leftSibling], allowOverhang: true) == .moveThenSize)

    // Growing still never triggers overhang (only shrinks qualify for overhang move-first).
    let smallRight = Rect(x: 2000, y: 38, width: 1000, height: 1646)
    let widerRight = Rect(x: 1508, y: 38, width: 1492, height: 1646)
    #expect(MovePlan.make(from: smallRight, to: widerRight, on: single, allowOverhang: true) == .moveThenSize)
}

@Test func primedResizePlanPreservesSizeThenMoveAndSafeDirectOnly() {
    let own = Rect(x: 0, y: 0, width: 1500, height: 1000)
    let right = Rect(x: 1500, y: 0, width: 1000, height: 1000)
    // Target tile fits own, but move-first old size spills 600 px onto the sibling display.
    // Must stay .sizeThenMove (old code bypassed MovePlan.make with own.holds(target) and chose .moveThenSize).
    // tile fits own AND newHere (cur.origin with tile.size) fits own, while oldThere (cur.size at tile.origin)
    // spills 600 px onto right — so MovePlan.make returns .sizeThenMove (old bypass forced .moveThenSize).
    let cur = Rect(x: 100, y: 60, width: 1200, height: 700)
    let tile = Rect(x: 900, y: 60, width: 580, height: 880)
    #expect(own.holds(tile))
    #expect(own.holds(Rect(x: cur.x, y: cur.y, width: tile.width, height: tile.height)))
    #expect(MovePlan.make(from: cur, to: tile, on: own, others: [right], allowOverhang: true) == .sizeThenMove)
    #expect(MovePlan.resizePlan(from: cur, to: tile, on: own, others: [right], allowDirect: true) == .sizeThenMove)
    #expect(MovePlan.resizePlan(from: cur, to: tile, on: own, others: [right], allowDirect: false) == .sizeThenMove)

    // Mixed-axis resize where newHere doesn't fit own -> .via. Primed conversion allowed only when
    // oldThere has no `others` overlap and >=50% visible on own; never converted when allowDirect is false
    // or when oldThere spills onto `others`.
    let wide = Rect(x: 100, y: 800, width: 1400, height: 200)
    let tall = Rect(x: 800, y: 500, width: 700, height: 480)
    let base = MovePlan.make(from: wide, to: tall, on: own, others: [], allowOverhang: true)
    if case .via = base {
        #expect(MovePlan.resizePlan(from: wide, to: tall, on: own, others: [], allowDirect: false) == base)
        #expect(MovePlan.resizePlan(from: wide, to: tall, on: own, others: [], allowDirect: true) == .moveThenSize)
        #expect(MovePlan.resizePlan(from: wide, to: tall, on: own, others: [right], allowDirect: true) == base)
    } else {
        Issue.record("expected .via base plan for mixed-axis resize")
    }
}

@Test func vacateOrderKeepsLowerTiersFromWaitingOnHigherTiers() {
    let tileA = Rect(x: 0, y: 0, width: 700, height: 1000)
    let tileB = Rect(x: 0, y: 0, width: 700, height: 1000)
    // B is an incoming unpark (rank 0, current = nil); A is an outgoing corner park (rank 2) currently over B.
    let targets = [tileB, Rect(x: 3900, y: 2100, width: 300, height: 200)]
    let currents: [Rect?] = [nil, tileA]
    #expect(VacateOrder.indices(targets: targets, currents: currents, ranks: [0, 2]) == [0, 1])

    // Within the same tier, a non-mutual overlap still runs vacator first, and mutual swaps break by index.
    let cur0 = Rect(x: 0, y: 0, width: 500, height: 500)
    let cur1 = Rect(x: 600, y: 0, width: 500, height: 500)
    // Item 0 moves onto item 1's current spot; item 1 moves far away -> item 1 vacates first.
    let t2 = [Rect(x: 600, y: 0, width: 500, height: 500), Rect(x: 1200, y: 0, width: 500, height: 500)]
    #expect(VacateOrder.indices(targets: t2, currents: [cur0, cur1], ranks: [1, 1]) == [1, 0])
}

@Test func vacateOrderPreservesStrictTiersUnderThreeCycle() {
    // Three rank-1 windows form a directed 3-cycle (0 -> 1 -> 2 -> 0, no mutual overlap)
    // alongside a rank-2 park (3) with zero dependencies and a rank-0 unpark (4) overlapping 3.
    let rA = Rect(x: 0, y: 0, width: 400, height: 400)
    let rB = Rect(x: 500, y: 0, width: 400, height: 400)
    let rC = Rect(x: 1000, y: 0, width: 400, height: 400)
    let parkCur = Rect(x: 0, y: 500, width: 400, height: 400)
    let parkDst = Rect(x: 2500, y: 1500, width: 400, height: 400)

    // 0 moves to B (held by 1), 1 moves to C (held by 2), 2 moves to A (held by 0);
    // 3 parks away (rank 2, zero deps); 4 unparks onto parkCur (rank 0).
    let targets = [rB, rC, rA, parkDst, parkCur]
    let currents: [Rect?] = [rA, rB, rC, parkCur, nil]
    let ranks = [1, 1, 1, 2, 0]

    let order = VacateOrder.indices(targets: targets, currents: currents, ranks: ranks)
    #expect(order.count == 5)
    #expect(order[0] == 4)                           // rank 0 strictly first
    #expect(Set(order[1...3]) == [0, 1, 2])          // entire rank-1 3-cycle before rank 2
    #expect(order[4] == 3)                           // rank 2 strictly last
}

@Test func primedResizePlanUpgradesSafeSingleDisplaySizeThenMove() {
    let own = Rect(x: 0, y: 0, width: 1500, height: 1000)
    let right = Rect(x: 1500, y: 0, width: 1000, height: 1000)
    // Grows vertically while shrinking horizontally near the right edge:
    // MovePlan.make picks .sizeThenMove (newHere fits own; oldThere overhangs right edge by 600 px
    // while keeping 50% of cur.width and 100% of cur.height on own).
    let cur = Rect(x: 100, y: 60, width: 1200, height: 700)
    let tile = Rect(x: 900, y: 60, width: 580, height: 880)
    #expect(MovePlan.make(from: cur, to: tile, on: own, others: [], allowOverhang: true) == .sizeThenMove)
    #expect(MovePlan.resizePlan(from: cur, to: tile, on: own, others: [], allowDirect: false) == .sizeThenMove)
    #expect(MovePlan.resizePlan(from: cur, to: tile, on: own, others: [], allowDirect: true) == .moveThenSize)
    // Adding a sibling display across the right seam blocks the upgrade.
    #expect(MovePlan.resizePlan(from: cur, to: tile, on: own, others: [right], allowDirect: true) == .sizeThenMove)
}

@Test func workspaceStepRespectsFloatingOccupancy() {
    let set = WorkspaceSet(count: 4)
    set.trees[0].insert(1, splitting: nil)
    set.trees[3].insert(2, splitting: nil)
    // Without isOccupied, skipEmpty jumps over empty trees 1 and 2 directly to 3.
    #expect(set.step(forward: true, skipEmpty: true, wrap: true) == 3)
    // With floating occupancy on workspace 2, skipEmpty lands on 2 in both directions.
    let occupied: (Int) -> Bool = { ws in !set.isEmpty(ws) || ws == 2 }
    #expect(set.step(forward: true, skipEmpty: true, wrap: true, isOccupied: occupied) == 2)
    set.activate(3)
    #expect(set.step(forward: false, skipEmpty: true, wrap: true, isOccupied: occupied) == 2)
}

@Test func dwindlePreservesStackOffsetAndSanitizesMalformedStacks() {
    let area = Rect(x: 0, y: 0, width: 2000, height: 800)
    let tree = Dwindle()
    tree.minSize = { w in (w == 1 || w == 2 || w == 4) ? MinSize(width: 400, height: 300) : nil }
    tree.insert(1, splitting: nil)
    tree.insert(2, splitting: 1, in: area)
    tree.join(2, into: 1, in: area)
    tree.insert(3, splitting: 1, in: area)

    // Configure non-default stackOffset = 60 via frames().
    _ = tree.frames(in: area, gap: 0, stackOffset: 60)
    // Subsequent insert() and join() must preserve stackOffset = 60 instead of resetting to 30.
    tree.insert(4, splitting: 3, in: area)
    tree.join(4, into: 1, in: area)
    if let root = tree.saved {
        let minRoom = tree.minimum(root, gap: 0)
        // 3-window horizontal stack [1, 2, 4] needs 400 + 2 * 60 = 520 (not 460).
        #expect(minRoom.width == 520)
    } else {
        Issue.record("expected non-empty tree")
    }

    // restore() must sanitize 0-element stacks, 1-element stacks, and out-of-range active indices.
    let emptyTree = Dwindle()
    emptyTree.restore(.stack([], active: 0, axis: .horizontal))
    #expect(emptyTree.isEmpty)

    let singleTree = Dwindle()
    singleTree.restore(.stack([42], active: 5, axis: .horizontal))
    #expect(singleTree.windowIDs == [42])
    #expect(singleTree.stack(of: 42) == nil)

    let clampedTree = Dwindle()
    clampedTree.restore(.stack([10, 20], active: 99, axis: .horizontal))
    #expect(clampedTree.stackedBehind == [10])

    let prunedSplit = Dwindle()
    prunedSplit.restore(.split(.horizontal, ratio: 0.5,
                               first: .stack([], active: 0, axis: .horizontal),
                               second: .leaf(7)))
    #expect(prunedSplit.windowIDs == [7])
}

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

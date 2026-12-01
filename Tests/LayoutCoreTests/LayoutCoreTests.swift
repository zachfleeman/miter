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

@Test func resizeAdjustsSplitRatio() {
    let d = Dwindle()
    d.insert(1, splitting: nil)
    d.insert(2, splitting: 1)
    d.resize(1, by: 0.2)           // grow 1 to 70%
    let f = d.frames(in: screen)
    #expect(f[1] == Rect(x: 0, y: 0, width: 700, height: 800))
    #expect(f[2] == Rect(x: 700, y: 0, width: 300, height: 800))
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

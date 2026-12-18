// Master-stack: the first window takes the left `ratio`; the rest stack on the right.

public enum LayoutMode: Sendable, Codable { case dwindle, master }

public enum MasterStack {
    public static func frames(_ ids: [WindowID], in area: Rect, gap: Double = 0, outer: Double? = nil,
                              ratio: Double = 0.55, minSize: ((WindowID) -> MinSize?)? = nil) -> [WindowID: Rect] {
        let a = area.inset(by: outer ?? gap)
        guard let first = ids.first else { return [:] }
        guard ids.count > 1 else { return [first: a.rounded] }
        let rest = Array(ids.dropFirst())
        func min(_ w: WindowID) -> MinSize { minSize?(w) ?? .zero }
        // Minimums that don't fit overlap, on screen (see `place`).
        let cols = place(a.width, gap: gap, want: [ratio, 1 - ratio],
                         min: [min(first).width, rest.map { min($0).width }.max() ?? 0])
        var out: [WindowID: Rect] = [first: Rect(x: a.x + cols[0].start, y: a.y, width: cols[0].length, height: a.height).rounded]
        let rows = place(a.height, gap: gap, want: Array(repeating: 1, count: rest.count), min: rest.map { min($0).height })
        for (i, w) in rest.enumerated() {
            out[w] = Rect(x: a.x + cols[1].start, y: a.y + rows[i].start, width: cols[1].length, height: rows[i].length).rounded
        }
        return out
    }
}

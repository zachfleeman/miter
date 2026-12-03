// Master-stack layout (Omarchy's other layout, cycled with Super+L): the first
// window takes the left `ratio` of the area, the rest share the right column.

public enum LayoutMode: Sendable, Codable { case dwindle, master }

public enum MasterStack {
    public static func frames(_ ids: [WindowID], in area: Rect, gap: Double = 0, outer: Double? = nil,
                              ratio: Double = 0.55, minSize: ((WindowID) -> MinSize?)? = nil) -> [WindowID: Rect] {
        let a = area.inset(by: outer ?? gap)
        guard let first = ids.first else { return [:] }
        guard ids.count > 1 else { return [first: a.rounded] }
        let rest = Array(ids.dropFirst())
        func min(_ w: WindowID) -> MinSize { minSize?(w) ?? .zero }
        let widths = distribute(a.width - gap, want: [ratio, 1 - ratio],
                                min: [min(first).width, rest.map { min($0).width }.max() ?? 0])
        let mw = widths[0]
        var out: [WindowID: Rect] = [first: Rect(x: a.x, y: a.y, width: mw, height: a.height).rounded]
        let heights = distribute(a.height - gap * Double(rest.count - 1),
                                 want: Array(repeating: 1, count: rest.count), min: rest.map { min($0).height })
        var y = a.y
        for (i, w) in rest.enumerated() {
            out[w] = Rect(x: a.x + mw + gap, y: y, width: widths[1], height: heights[i]).rounded
            y += heights[i] + gap
        }
        return out
    }
}

// Master-stack layout (Omarchy's other layout, cycled with Super+L): the first
// window takes the left `ratio` of the area, the rest share the right column.

public enum LayoutMode: Sendable { case dwindle, master }

public enum MasterStack {
    public static func frames(_ ids: [WindowID], in area: Rect, gap: Double = 0, outer: Double? = nil,
                              ratio: Double = 0.55) -> [WindowID: Rect] {
        let a = area.inset(by: outer ?? gap)
        guard let first = ids.first else { return [:] }
        guard ids.count > 1 else { return [first: a.rounded] }
        let mw = (a.width - gap) * ratio
        var out: [WindowID: Rect] = [first: Rect(x: a.x, y: a.y, width: mw, height: a.height).rounded]
        let rest = Array(ids.dropFirst())
        let h = (a.height - gap * Double(rest.count - 1)) / Double(rest.count)
        for (i, w) in rest.enumerated() {
            out[w] = Rect(x: a.x + mw + gap, y: a.y + Double(i) * (h + gap),
                          width: a.width - gap - mw, height: h).rounded
        }
        return out
    }
}

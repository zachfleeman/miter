import Foundation

/// Colors in the config file, as Hyprland writes them: "#rrggbb" or
/// "#rrggbbaa" (also "rgba(rrggbbaa)"), components 0–1.
public struct HexColor: Equatable, Sendable {
    public var r, g, b, a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }

    public init?(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasPrefix("rgba(") && t.hasSuffix(")") { t = String(t.dropFirst(5).dropLast()) }
        else if t.hasPrefix("rgb(") && t.hasSuffix(")") { t = String(t.dropFirst(4).dropLast()) }
        if t.hasPrefix("#") { t.removeFirst() }
        guard t.count == 6 || t.count == 8, let v = UInt64(t, radix: 16) else { return nil }
        let n = t.count == 6 ? (v << 8) | 0xff : v
        r = Double((n >> 24) & 0xff) / 255
        g = Double((n >> 16) & 0xff) / 255
        b = Double((n >> 8) & 0xff) / 255
        a = Double(n & 0xff) / 255
    }

    /// "#rrggbbaa" ("#rrggbb" when opaque).
    public var hex: String {
        func h(_ x: Double) -> String { String(format: "%02x", Int((min(max(x, 0), 1) * 255).rounded())) }
        return "#" + h(r) + h(g) + h(b) + (a >= 0.999 ? "" : h(a))
    }
}

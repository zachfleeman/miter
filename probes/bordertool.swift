// bordertool snap            → one line: border x y w h alpha | wid:x,y,w,h ...
// bordertool track <wid> <s> → per-sample border-vs-window offset over s seconds, then a summary
import CoreGraphics; import Foundation
func list() -> [[String: Any]] { CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]] }
func b(_ w: [String: Any]) -> CGRect { CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary)! }
func mine(_ w: [String: Any]) -> Bool { (w[kCGWindowOwnerName as String] as? String)?.lowercased() == "miter" }
// The border is on its window's layer (0, 3 or 8); the parking cover (layer 3) is a few px wide.
func border(_ l: [[String: Any]]) -> ([String: Any])? {
    l.first { mine($0) && (0...8).contains($0[kCGWindowLayer as String] as? Int ?? -1) && b($0).width > 40 && b($0).height > 40 }
}
let a = CommandLine.arguments
if a[1] == "snap" {
    let l = list()
    var s = "none"
    if let br = border(l) { let r = b(br); s = String(format: "%.0f %.0f %.0f %.0f %.2f", r.minX, r.minY, r.width, r.height, (br[kCGWindowAlpha as String] as? Double) ?? -1) }
    let ws = l.filter { ($0[kCGWindowLayer as String] as? Int) == 0 && !mine($0) }.map { w -> String in let r = b(w); return "\(w[kCGWindowNumber as String]!):\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))" }
    print(s + " | " + ws.joined(separator: " "))
} else {
    let target = UInt32(a[2])!; let dur = Double(a[3])!
    let pad = a.count > 4 ? (Double(a[4]) ?? 2.0) : 2.0
    let t0 = Date(); var n = 0, off2 = 0, worst = 0.0, ahead = 0, hidden = 0
    var prevW: CGRect? = nil, prevB: CGRect? = nil
    while Date().timeIntervalSince(t0) < dur {
        let l = list()
        let visible = ((border(l)?[kCGWindowAlpha as String] as? Double) ?? 0) >= 0.1
        if !visible { hidden += 1 }
        if visible, let w = l.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == target }).map(b), let br = border(l).map(b) {
            let inner = br.insetBy(dx: pad, dy: pad); n += 1
            let off = max(abs(inner.minX - w.minX), abs(inner.minY - w.minY), abs(inner.maxX - w.maxX), abs(inner.maxY - w.maxY))
            if off > 2 { off2 += 1 }
            worst = max(worst, off)
            // "ahead": border already moved to a place the window hasn't reached while the window sat still
            if let pw = prevW, let pb = prevB, pw == w, pb != br, off > 2 { ahead += 1 }
            prevW = w; prevB = br
        }
        usleep(3000)
    }
    print("visible samples \(n) (hidden \(hidden))  off>2px \(off2)  worst \(Int(worst))px  border-moved-before-window \(ahead)")
}

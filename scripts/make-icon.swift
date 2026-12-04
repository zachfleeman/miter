// Draws Miter's app icon: a mitre joint (two bars meeting at a 45° seam,
// the corner of a frame) in the border's cyan → green, on a dark rounded
// square. Writes Resources/AppIcon.icns (via an .iconset and iconutil).
//   swift scripts/make-icon.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Miter.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)          // draw in a 1024 grid

    // Background: macOS icon grid (824 px body, ~185 px corner radius), dark gradient.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(shape); ctx.setFillColor(color(0x1e1e2e)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let bg = CGGradient(colorsSpace: nil, colors: [color(0x2a2b3d), color(0x15161e)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])

    // A faint tiled layout inside the frame (the "tiling" hint).
    let inner = CGRect(x: 396, y: 210, width: 418, height: 418)   // inside the bars, an even gap from them
    ctx.setStrokeColor(color(0xffffff, 0.10)); ctx.setLineWidth(10)
    ctx.stroke(inner.insetBy(dx: 5, dy: 5))
    ctx.move(to: CGPoint(x: inner.midX, y: inner.minY + 5)); ctx.addLine(to: CGPoint(x: inner.midX, y: inner.maxY - 5))
    ctx.move(to: CGPoint(x: inner.midX, y: inner.midY)); ctx.addLine(to: CGPoint(x: inner.maxX - 5, y: inner.midY))
    ctx.strokePath()

    // The mitre joint: a top bar and a left bar, cut at 45° where they meet,
    // with a thin seam between them.
    let t: CGFloat = 150                         // bar thickness
    let x0: CGFloat = 210, y1: CGFloat = 814     // outer corner (top-left)
    let xEnd: CGFloat = 814, yEnd: CGFloat = 210 // bar ends
    let seam: CGFloat = 9
    let top = CGMutablePath()                    // horizontal bar, mitred at its left end
    top.move(to: CGPoint(x: x0 + seam, y: y1))
    top.addLine(to: CGPoint(x: xEnd, y: y1))
    top.addLine(to: CGPoint(x: xEnd, y: y1 - t))
    top.addLine(to: CGPoint(x: x0 + t + seam, y: y1 - t))
    top.closeSubpath()
    let left = CGMutablePath()                   // vertical bar, mitred at its top end
    left.move(to: CGPoint(x: x0, y: y1 - seam))
    left.addLine(to: CGPoint(x: x0 + t, y: y1 - t - seam))
    left.addLine(to: CGPoint(x: x0 + t, y: yEnd))
    left.addLine(to: CGPoint(x: x0, y: yEnd))
    left.closeSubpath()
    for (path, from, to) in [(top, 0x33ccff, 0x22e6cc), (left, 0x22e6cc, 0x00ff99)] as [(CGPath, UInt32, UInt32)] {
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        let g = CGGradient(colorsSpace: nil, colors: [color(from), color(to)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: x0, y: y1), end: CGPoint(x: xEnd, y: yEnd), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }
    ctx.restoreGState()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

for (pt, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for sc in scales {
        let name = "icon_\(pt)x\(pt)\(sc == 2 ? "@2x" : "").png"
        try! draw(pt * sc).write(to: iconset.appendingPathComponent(name))
    }
}
let out = root.appendingPathComponent("Resources")
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
try! draw(1024).write(to: out.appendingPathComponent("AppIcon-1024.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote Resources/AppIcon.icns" : "iconutil failed")

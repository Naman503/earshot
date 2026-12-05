// Draws Earshot's 1024 px app icon (same design as docs/images/icon.svg).
//   swiftc -O draw-icon.swift -o /tmp/draw && /tmp/draw /tmp/icon1024.png
// then make Support/AppIcon.icns with sips + iconutil (16–512 pt, @1x and @2x).
import AppKit
let N: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(N), height: Int(N), bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.translateBy(x: 0, y: N); ctx.scaleBy(x: 1, y: -1)   // top-left origin
func c(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(hex >> 16 & 255)/255, green: CGFloat(hex >> 8 & 255)/255, blue: CGFloat(hex & 255)/255, alpha: a) }
// macOS icon grid: 824 pt tile, 100 pt margin
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let s = 824.0 / 480.0
func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 100 + (x - 16) * s, y: 100 + (y - 16) * s) }
func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(origin: P(x, y), size: CGSize(width: w * s, height: h * s)) }
let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
// drop shadow
ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: c(0x000000, 0.35))
ctx.addPath(shape); ctx.setFillColor(c(0x1D1E3F)); ctx.fillPath(); ctx.restoreGState()
// background gradient
ctx.saveGState(); ctx.addPath(shape); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [c(0x34366A), c(0x1A1B3A), c(0x101127)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 924, y: 924), options: [])
// soft glow behind the sound
let glow = CGGradient(colorsSpace: cs, colors: [c(0x6F72F0, 0.30), c(0x6F72F0, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: P(330, 246), startRadius: 0, endCenter: P(330, 246), endRadius: 300, options: [])
// top sheen
let sheen = CGGradient(colorsSpace: cs, colors: [c(0xFFFFFF, 0.10), c(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 480), options: [])
ctx.restoreGState()
// hairline edge
ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 183.5, cornerHeight: 183.5, transform: nil))
ctx.setStrokeColor(c(0xFFFFFF, 0.12)); ctx.setLineWidth(3); ctx.strokePath()
// text lines; the first holds the highlighted word being read
let wave = CGGradient(colorsSpace: cs, colors: [c(0x8E90FF), c(0x5EEAD4)] as CFArray, locations: [0, 1])!
func pill(_ r: CGRect, _ color: CGColor) {
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: r.height/2, cornerHeight: r.height/2, transform: nil))
    ctx.setFillColor(color); ctx.fillPath()
}
// line 1: a word already read, then the word being read under a marker
pill(R(96, 150, 72, 26), c(0xFFFFFF, 0.95))
let hl = R(180, 141, 78, 44)
ctx.saveGState(); ctx.addPath(CGPath(roundedRect: hl, cornerWidth: 10*s, cornerHeight: 10*s, transform: nil)); ctx.clip()
ctx.drawLinearGradient(wave, start: CGPoint(x: hl.minX, y: 0), end: CGPoint(x: hl.maxX, y: 0), options: []); ctx.restoreGState()
pill(R(190, 150, 58, 26), c(0xFFFFFF, 1))
for (y, w, a) in [(CGFloat(214), CGFloat(118), CGFloat(0.55)), (278, 134, 0.32), (342, 96, 0.18)] {
    pill(R(96, y, w, 26), c(0xFFFFFF, a))
}
// dot + arcs with the gradient
ctx.saveGState()
let dot = CGMutablePath(); dot.addEllipse(in: R(280, 220, 52, 52))
ctx.addPath(dot); ctx.clip()
ctx.drawLinearGradient(wave, start: P(280, 0), end: P(332, 0), options: []); ctx.restoreGState()
func arc(_ cx: CGFloat, _ r: CGFloat, _ half: CGFloat) -> CGPath {
    let p = CGMutablePath(); p.addArc(center: P(cx, 246), radius: r * s, startAngle: -half, endAngle: half, clockwise: false); return p
}
ctx.saveGState()
let strokes = CGMutablePath()
strokes.addPath(arc(306, 72, 0.78)); strokes.addPath(arc(306, 126, 0.78))
ctx.addPath(strokes.copy(strokingWithWidth: 22*s, lineCap: .round, lineJoin: .round, miterLimit: 1))
ctx.clip()
ctx.drawLinearGradient(wave, start: P(340, 0), end: P(440, 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()
let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

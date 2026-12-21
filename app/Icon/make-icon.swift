import AppKit
import CoreGraphics

// Tappo's own icon: a bottle cap (a "tappo") seen from above, white on a
// green squircle, with a small speech-bubble tail. Drawn from code: no
// third-party artwork.
let size: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// macOS icon grid: the shape is 824 pt inside 1024, centred.
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let squircle = CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)

// Soft shadow under the shape.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
ctx.addPath(squircle); ctx.setFillColor(CGColor(red: 0.1, green: 0.55, blue: 0.35, alpha: 1)); ctx.fillPath()
ctx.restoreGState()

// Green gradient.
ctx.saveGState()
ctx.addPath(squircle); ctx.clip()
let gradient = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 0.30, green: 0.85, blue: 0.52, alpha: 1),
    CGColor(red: 0.07, green: 0.55, blue: 0.40, alpha: 1)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: size / 2, y: rect.maxY), end: CGPoint(x: size / 2, y: rect.minY), options: [])
ctx.restoreGState()

// The cap: a crown with 21 rounded teeth.
let center = CGPoint(x: size / 2, y: size / 2 + 20)
let teeth = 21
let outer: CGFloat = 270, inner: CGFloat = 245
let cap = CGMutablePath()
let steps = teeth * 24
for i in 0...steps {
    let a = CGFloat(i) / CGFloat(steps) * 2 * .pi
    let wave = (cos(a * CGFloat(teeth)) + 1) / 2
    let r = inner + (outer - inner) * pow(wave, 0.6)
    let p = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
    if i == 0 { cap.move(to: p) } else { cap.addLine(to: p) }
}
cap.closeSubpath()

// Speech-bubble tail at the lower left of the cap.
let tail = CGMutablePath()
tail.move(to: CGPoint(x: center.x - 150, y: center.y - 170))
tail.addQuadCurve(to: CGPoint(x: center.x - 255, y: center.y - 300), control: CGPoint(x: center.x - 190, y: center.y - 270))
tail.addQuadCurve(to: CGPoint(x: center.x - 30, y: center.y - 235), control: CGPoint(x: center.x - 150, y: center.y - 290))
tail.closeSubpath()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(gray: 0, alpha: 0.25))
ctx.setFillColor(CGColor(gray: 1, alpha: 1))
ctx.addPath(cap); ctx.addPath(tail); ctx.fillPath()
ctx.restoreGState()

// The cap's top: a slightly darker ring and a flat face.
ctx.setStrokeColor(CGColor(red: 0.82, green: 0.90, blue: 0.86, alpha: 1))
ctx.setLineWidth(10)
ctx.addEllipse(in: CGRect(x: center.x - 190, y: center.y - 190, width: 380, height: 380)); ctx.strokePath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

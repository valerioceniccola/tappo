import AppKit
import CoreGraphics

// Tappo's own icon: two speech bubbles, white on a green squircle.
// Drawn from code: no third-party artwork. Coordinates are on a 2048
// canvas with y from the top; the output is 1024 × 1024.
// Usage: swiftc -O make-icon.swift -o make-icon && ./make-icon AppIcon-1024.png
let canvas: CGFloat = 2048, out = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.scaleBy(x: CGFloat(out) / canvas, y: CGFloat(out) / canvas)
ctx.translateBy(x: 0, y: canvas); ctx.scaleBy(x: 1, y: -1)   // y down

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 255) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a / 255)
}

// Squircle with its shadow (24 px lower, as y grows down).
let square = CGRect(x: 200, y: 200, width: 1648, height: 1648)
let squircle = CGPath(roundedRect: square, cornerWidth: 371, cornerHeight: 371, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -24), blur: 30, color: rgb(0, 0, 0, 110))
ctx.addPath(squircle); ctx.setFillColor(rgb(37, 201, 94)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(squircle); ctx.clip()
let gradient = CGGradient(colorsSpace: cs, colors: [rgb(96, 236, 124), rgb(37, 201, 94)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 1024, y: square.minY), end: CGPoint(x: 1024, y: square.maxY), options: [])
ctx.restoreGState()

/// A bubble: a rounded rect and its tail, filled as one shape.
func bubble(_ rect: CGRect, tail: [CGPoint], color: CGColor) {
    // Filled one by one inside a transparency layer: as one path their
    // opposite windings would cancel where they overlap, and a translucent
    // colour would show the seam twice as dark.
    ctx.saveGState()
    ctx.setAlpha(color.alpha)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(color.copy(alpha: 1)!)
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height * 0.45, cornerHeight: rect.height * 0.45, transform: nil))
    ctx.fillPath()
    ctx.addLines(between: tail); ctx.closePath(); ctx.fillPath(using: .evenOdd)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

// Behind: translucent, tail at the left.
let back = CGRect(x: 430, y: 520, width: 890, height: 600)
let (x0, by1) = (back.minX, back.maxY)
bubble(back, tail: [CGPoint(x: x0 + 170, y: by1 - 230), CGPoint(x: x0 + 360, y: by1 - 2),
                    CGPoint(x: x0 + 30, y: by1 + 120), CGPoint(x: x0 + 110, y: by1 - 40)],
       color: rgb(255, 255, 255, 110))

// In front: solid white, tail at the right.
let front = CGRect(x: 760, y: 920, width: 880, height: 580)
let (x1, fy1) = (front.maxX, front.maxY)
bubble(front, tail: [CGPoint(x: x1 - 170, y: fy1 - 230), CGPoint(x: x1 - 360, y: fy1 - 2),
                     CGPoint(x: x1 - 30, y: fy1 + 120), CGPoint(x: x1 - 110, y: fy1 - 40)],
       color: rgb(255, 255, 255))

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

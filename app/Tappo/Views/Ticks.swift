import AppKit
import SwiftUI

/// WhatsApp's delivery ticks, drawn: one thin check for sent, two
/// overlapping ones for delivered and read (the right one shows only past
/// the left one's long stroke).
@MainActor
enum Ticks {
    private static var cache: [String: NSImage] = [:]

    /// `count` 1 or 2; about 11 pt tall at `height` 11.
    static func image(_ count: Int, _ color: NSColor, height: CGFloat = 11) -> NSImage {
        let key = "\(count)|\(color)|\(height)"
        if let cached = cache[key] { return cached }
        let s = height / 11
        // Always as wide as the double check (one check sits on its left), so
        // a bubble keeps its width when sent turns into delivered.
        let width = 16 * s
        _ = count
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            color.setStroke()
            func stroke(_ points: [CGPoint]) {
                let path = NSBezierPath()
                path.lineWidth = 1.35 * s
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.move(to: CGPoint(x: points[0].x * s, y: points[0].y * s))
                for p in points.dropFirst() { path.line(to: CGPoint(x: p.x * s, y: p.y * s)) }
                path.stroke()
            }
            // Left (or only) check.
            stroke([CGPoint(x: 1, y: 5.4), CGPoint(x: 4, y: 2.4), CGPoint(x: 10, y: 9)])
            if count == 2 {
                // Right check: its short stroke starts where it meets the left one.
                stroke([CGPoint(x: 7.2, y: 3.8), CGPoint(x: 8.6, y: 2.4), CGPoint(x: 14.6, y: 9)])
            }
            return true
        }
        image.accessibilityDescription = count == 2 ? "Consegnato" : "Inviato"
        cache[key] = image
        return image
    }

    /// Any other status glyph (clock, failed) in the same fixed slot.
    static func slot(_ glyph: NSImage, height: CGFloat) -> NSImage {
        let s = height / 11
        let size = NSSize(width: 16 * s, height: height)
        return NSImage(size: size, flipped: false) { _ in
            let g = glyph.size
            glyph.draw(in: NSRect(x: 0, y: (size.height - g.height) / 2, width: g.width, height: g.height))
            return true
        }
    }

    /// As a text attachment sitting on the baseline of a line of text.
    static func attachment(_ count: Int, _ color: NSColor, font: NSFont) -> NSAttributedString {
        let height = (font.capHeight + 2).rounded()
        let image = image(count, color, height: height)
        let a = NSTextAttachment()
        a.image = image
        a.bounds = NSRect(x: 0, y: -0.5, width: image.size.width, height: image.size.height)
        return NSAttributedString(attachment: a)
    }
}

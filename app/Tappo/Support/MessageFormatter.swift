import Foundation
import SwiftUI

/// WhatsApp text formatting (*bold*, _italic_, ~strike~, `code`, ```block```,
/// "> " quotes) and clickable links, as an AttributedString for `Text`.
enum MessageFormatter {
    private static let cache = NSCache<NSString, Box>()
    private final class Box { let value: AttributedString; init(_ v: AttributedString) { value = v } }

    private static let rules: [(NSRegularExpression, InlinePresentationIntent)] = [
        (try! NSRegularExpression(pattern: "```([\\s\\S]+?)```"), .code),
        (try! NSRegularExpression(pattern: "(?<![\\w`])`(?=\\S)([^`\\n]+?)(?<=\\S)`(?![\\w`])"), .code),
        (try! NSRegularExpression(pattern: "(?<![\\w*])\\*(?=\\S)([^*\\n]+?)(?<=\\S)\\*(?![\\w*])"), .stronglyEmphasized),
        (try! NSRegularExpression(pattern: "(?<![\\w_])_(?=\\S)([^_\\n]+?)(?<=\\S)_(?![\\w_])"), .emphasized),
        (try! NSRegularExpression(pattern: "(?<![\\w~])~(?=\\S)([^~\\n]+?)(?<=\\S)~(?![\\w~])"), .strikethrough),
    ]

    /// A tag as the core marks it: U+2068, "@Name", then U+2063 and the
    /// JID it names when known, U+2069.
    private static let mentionRegex = try! NSRegularExpression(pattern: "\u{2068}(@[^\u{2063}\u{2069}]*)(?:\u{2063}([^\u{2069}]*))?\u{2069}")

    /// The link a tag carries: opens the chat with that person.
    static let tagScheme = "tappo-tag"

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The text without the core's tag marks, to copy or edit.
    static func plain(_ text: String) -> String {
        guard text.contains("\u{2068}") else { return text }
        return text.replacingOccurrences(of: "\u{2063}[^\u{2069}]*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{2068}", with: "").replacingOccurrences(of: "\u{2069}", with: "")
    }

    static func format(_ text: String) -> AttributedString {
        if let hit = cache.object(forKey: text as NSString) { return hit.value }
        var result = AttributedString(text)
        // Links first, on the raw text, so markers inside URLs stay untouched.
        var linkRanges: [NSRange] = []
        if let detector = linkDetector {
            let ns = text as NSString
            for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                // E-mail addresses stay plain text (selectable, not links).
                if match.url?.scheme == "mailto" { continue }
                linkRanges.append(match.range)
                if let url = match.url, let r = Range(match.range, in: result) {
                    result[r].link = url
                    result[r].underlineStyle = .single
                }
            }
        }
        for (regex, intent) in rules {
            let plain = String(result.characters)
            let ns = plain as NSString
            let matches = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
            // From the end, so earlier ranges stay valid while markers go away.
            for match in matches.reversed() {
                let whole = match.range, inner = match.range(at: 1)
                if linkRanges.contains(where: { NSIntersectionRange($0, whole).length > 0 }) && intent != .code { continue }
                guard let innerRange = Range(inner, in: result) else { continue }
                // Nothing is formatted inside code.
                if intent != .code,
                   result[innerRange].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) { continue }
                let current = result[innerRange].inlinePresentationIntent ?? []
                result[innerRange].inlinePresentationIntent = current.union(intent)
                let markerLen = inner.location - whole.location
                let tail = NSRange(location: inner.location + inner.length, length: markerLen)
                let head = NSRange(location: whole.location, length: markerLen)
                if let t = Range(tail, in: result) { result.removeSubrange(t) }
                if let h = Range(head, in: result) { result.removeSubrange(h) }
            }
        }
        // Tags: the core marks them with U+2068 … U+2069; drawn in the
        // accent colour, the marks removed.
        if text.contains("\u{2068}") {
            let plain = String(result.characters) as NSString
            for match in mentionRegex.matches(in: plain as String, range: NSRange(location: 0, length: plain.length)).reversed() {
                let whole = match.range, name = match.range(at: 1), id = match.range(at: 2)
                if let r = Range(name, in: result) {
                    result[r].foregroundColor = Palette.accent
                    result[r].inlinePresentationIntent = (result[r].inlinePresentationIntent ?? []).union(.stronglyEmphasized)
                    // A link handled inside Tappo only (TagLink): the
                    // person's chat, never the system.
                    if id.location != NSNotFound {
                        result[r].link = URL(string: "\(tagScheme):\(plain.substring(with: id))")
                    }
                }
                // Everything after the name (the id and U+2069), then U+2068.
                let after = name.location + name.length
                if let tail = Range(NSRange(location: after, length: whole.location + whole.length - after), in: result) { result.removeSubrange(tail) }
                if let head = Range(NSRange(location: whole.location, length: 1), in: result) { result.removeSubrange(head) }
            }
        }
        // "> quote" lines read as quotes.
        let plain = String(result.characters)
        var offset = 0
        for line in plain.split(separator: "\n", omittingEmptySubsequences: false) {
            let length = (String(line) as NSString).length
            if line.hasPrefix("> "), let r = Range(NSRange(location: offset, length: length), in: result) {
                result[r].foregroundColor = .secondary
            }
            offset += length + 1
        }
        cache.setObject(Box(result), forKey: text as NSString)
        return result
    }
}

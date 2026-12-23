import AppKit
import SwiftUI

/// Plain text messages, the large majority, drawn by AppKit instead of a
/// SwiftUI bubble in a hosting view: laying out and drawing a dozen hosted
/// bubbles was most of the time it took to open a chat. Same look, same
/// actions (hover buttons, context menu, quote jump, reactions).
@MainActor
enum NativeBubble {
    static func handles(_ m: ChatMessage) -> Bool {
        m.kind == .text && !m.deleted && m.linkPreview == nil
    }

    // MARK: Fonts and text

    static var textSize: CGFloat {
        CGFloat(UserDefaults.standard.object(forKey: Prefs.textSize) as? Double ?? 13)
    }
    static let caption = NSFont.preferredFont(forTextStyle: .caption1)
    static let caption2 = NSFont.preferredFont(forTextStyle: .caption2)
    static let captionBold = NSFontManager.shared.convert(caption, toHaveTrait: .boldFontMask)
    static let captionItalic = NSFontManager.shared.convert(caption, toHaveTrait: .italicFontMask)

    /// The text with WhatsApp's formatting, plus room at the end for the
    /// time and ticks, which sit on its last line when they fit.
    static func body(_ m: ChatMessage, size: CGFloat) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: formatted(m.text ?? "", size: size))
        // An empty box exactly as wide as the time and ticks: wrapped like a
        // word, so they never overlap the text.
        let width = ceil(self.size(meta(m), width: .greatestFiniteMagnitude, lines: 1).width) + 2
        let box = NSTextAttachment()
        box.image = NSImage(size: NSSize(width: width, height: 1))
        box.bounds = NSRect(x: 0, y: 0, width: width, height: 1)
        out.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: size)]))
        out.append(NSAttributedString(attachment: box))
        return out
    }

    private static let formattedCache = NSCache<NSString, NSAttributedString>()

    /// MessageFormatter's result, in AppKit attributes.
    static func formatted(_ text: String, size: CGFloat) -> NSAttributedString {
        let key = "\(size)|\(text)" as NSString
        if let hit = formattedCache.object(forKey: key) { return hit }
        let source = MessageFormatter.format(text)
        let base = NSFont.systemFont(ofSize: size)
        let out = NSMutableAttributedString()
        for run in source.runs {
            let piece = String(source[run.range].characters)
            var font = base
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: size - 1, weight: .regular)
                }
                if intent.contains(.stronglyEmphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                }
                if intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            if let link = run.link {
                attrs[.link] = link
                // Tags are links too, but read as names: no underline.
                if link.scheme != MessageFormatter.tagScheme {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            if run.foregroundColor == Palette.accent {
                attrs[.foregroundColor] = NSColor(Palette.accent)  // tags
            } else if run.foregroundColor != nil {
                attrs[.foregroundColor] = NSColor.secondaryLabelColor  // "> quote" lines
            }
            attrs[.font] = font
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        formattedCache.setObject(out, forKey: key)
        return out
    }

    static func senderLabel(_ m: ChatMessage) -> String {
        if let name = m.senderName, !name.isEmpty { return name }
        let parts = m.senderId.split(separator: "@")
        if parts.count == 2, parts[1] == "s.whatsapp.net" { return "+\(parts[0])" }
        return "Partecipante"
    }

    static func replyAuthor(_ m: ChatMessage) -> String? {
        if m.replyFromMe { return "Tu" }
        if let name = m.replySenderName, !name.isEmpty { return name }
        return nil
    }

    static func replyTint(_ m: ChatMessage) -> NSColor {
        if m.replyFromMe { return NSColor(Palette.accent) }
        return NSColor(m.replySenderId.map(Palette.tint(for:)) ?? Palette.accent)
    }

    static func forwardedText(_ m: ChatMessage) -> NSAttributedString {
        let many = m.forwarded > 1
        let out = NSMutableAttributedString()
        if let image = NSImage(systemSymbolName: many ? "arrowshape.turn.up.right.2" : "arrowshape.turn.up.right",
                               accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: caption.pointSize, weight: .regular)) {
            let a = NSTextAttachment()
            a.image = image
            out.append(NSAttributedString(attachment: a))
            out.append(NSAttributedString(string: " "))
        }
        out.append(NSAttributedString(string: many ? "Inoltrato molte volte" : "Inoltrato"))
        out.addAttributes([.font: captionItalic, .foregroundColor: NSColor.secondaryLabelColor],
                          range: NSRange(location: 0, length: out.length))
        return out
    }

    /// "★ modificato 12:34 ✓✓"
    private static var symbols: [String: NSImage] = [:]

    /// Tick, clock, star and timer images, made once each.
    static func symbolImage(_ name: String, _ color: NSColor, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "\(name)|\(color.hashValue)|\(size)|\(weight.rawValue)"
        if let image = symbols[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight).applying(.init(paletteColors: [color])))
        symbols[key] = image
        return image
    }

    static func meta(_ m: ChatMessage) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let secondary: [NSAttributedString.Key: Any] = [.font: caption2, .foregroundColor: NSColor.secondaryLabelColor]
        func symbol(_ name: String, _ color: NSColor, size: CGFloat, weight: NSFont.Weight = .regular, kern: CGFloat = 0) {
            guard let image = symbolImage(name, color, size: size, weight: weight) else { return }
            let a = NSTextAttachment()
            a.image = image
            let s = NSMutableAttributedString(attachment: a)
            if kern != 0 { s.addAttribute(.kern, value: kern, range: NSRange(location: 0, length: s.length)) }
            out.append(s)
        }
        // Clock and failed sit in the ticks' fixed slot.
        func slotted(_ name: String, _ color: NSColor) {
            guard let glyph = symbolImage(name, color, size: 9, weight: .regular) else { return }
            let height = (caption2.capHeight + 2).rounded()
            let image = Ticks.slot(glyph, height: height)
            let a = NSTextAttachment()
            a.image = image
            a.bounds = NSRect(x: 0, y: -0.5, width: image.size.width, height: image.size.height)
            out.append(NSAttributedString(attachment: a))
        }
        if m.starred {
            symbol("star.fill", .secondaryLabelColor, size: 8)
            out.append(NSAttributedString(string: " ", attributes: secondary))
        }
        if m.disappearing {
            symbol("timer", .secondaryLabelColor, size: 8)
            out.append(NSAttributedString(string: " ", attributes: secondary))
        }
        if m.edited { out.append(NSAttributedString(string: "modificato ", attributes: secondary)) }
        out.append(NSAttributedString(string: Formatters.bubbleTime(m.timestamp), attributes: secondary))
        if m.fromMe {
            out.append(NSAttributedString(string: " ", attributes: secondary))
            switch m.status {
            case .pending: slotted("clock", .secondaryLabelColor)
            case .sent: out.append(Ticks.attachment(1, .secondaryLabelColor, font: caption2))
            case .delivered: out.append(Ticks.attachment(2, .secondaryLabelColor, font: caption2))
            case .read: out.append(Ticks.attachment(2, NSColor(Palette.readTicks), font: caption2))
            case .failed: slotted("exclamationmark.circle.fill", .systemRed)
            }
        }
        return out
    }

    /// The reactions capsule: a dark gray a step off the received bubble,
    /// so it reads on it as on the wallpaper.
    static let reactionFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.27, alpha: 1) : NSColor(white: 0.9, alpha: 1)
    }

    static func reactionsText(_ reactions: String) -> NSAttributedString {
        var order: [String] = []
        var seen = Set<String>()
        for ch in reactions where seen.insert(String(ch)).inserted { order.append(String(ch)) }
        let out = NSMutableAttributedString(string: order.joined(separator: " "),
                                            attributes: [.font: NSFont.systemFont(ofSize: 12)])
        if reactions.count > 1 {
            out.append(NSAttributedString(string: " \(reactions.count)", attributes: [
                .font: NSFont.systemFont(ofSize: caption2.pointSize, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        return out
    }

    // MARK: Measuring

    private static let measuring: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.isSelectable = false
        return field
    }()

    static func size(_ text: NSAttributedString, width: CGFloat, lines: Int = 0) -> NSSize {
        measuring.attributedStringValue = text
        measuring.maximumNumberOfLines = lines
        measuring.cell?.truncatesLastVisibleLine = lines > 0
        let size = measuring.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
            ?? .zero
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    // MARK: Layout

    struct Layout {
        var height: CGFloat = 0
        var bubble = NSRect.zero
        var sender: NSRect?
        var forwarded: NSRect?
        var quote: NSRect?
        var quoteAuthor: NSRect?
        var quoteText: NSRect?
        var body = NSRect.zero
        var meta = NSRect.zero
        /// The row of reaction chips inside the bubble, under the text.
        var reactions: NSRect?
        var chips: [ReactionChips.Chip] = []
        var actions = NSRect.zero
        /// The time did not fit after the last line: it sits under the
        /// text, and the text is drawn without the space kept for it.
        var metaOwnLine = false
    }

    static let hoverWidth: CGFloat = 60
    static let sideMargin: CGFloat = 10

    /// Layouts already computed, so a reopened chat (and the cell after its
    /// height) measures no text again.
    private static var layouts: [String: Layout] = [:]

    static func layout(_ m: ChatMessage, showSender: Bool, isGroup: Bool, width: CGFloat) -> Layout {
        let key = "\(m.id)|\(m.text?.hashValue ?? 0)|\(m.edited)|\(m.deleted)|\(m.reactions)|\(m.status)|\(m.starred)|\(m.forwarded)|\(m.disappearing)|\(m.replyPreview?.hashValue ?? 0)|\(m.senderName ?? "")|\(showSender)|\(isGroup)|\(Int(width))|\(textSize)"
        if let known = layouts[key] { return known }
        let l = computeLayout(m, showSender: showSender, isGroup: isGroup, width: width)
        if layouts.count > 3000 { layouts.removeAll(keepingCapacity: true) }
        layouts[key] = l
        return l
    }

    private static func computeLayout(_ m: ChatMessage, showSender: Bool, isGroup: Bool, width: CGFloat) -> Layout {
        var l = Layout()
        let fontSize = textSize
        let maxOuter = max(max((width - 32) * 0.7, 120) - hoverWidth - 6, 60)
        let limit = maxOuter - 24

        let body = self.body(m, size: fontSize)
        let senderText = isGroup && showSender && !m.fromMe ? senderLabel(m) : nil
        var ideal = self.size(body, width: .greatestFiniteMagnitude).width
        var senderSize = NSSize.zero
        if let senderText {
            senderSize = self.size(NSAttributedString(string: senderText, attributes: [.font: captionBold]),
                                   width: .greatestFiniteMagnitude, lines: 1)
            ideal = max(ideal, senderSize.width)
        }
        var forwardedSize = NSSize.zero
        if m.forwarded > 0 {
            forwardedSize = self.size(forwardedText(m), width: .greatestFiniteMagnitude, lines: 1)
            ideal = max(ideal, forwardedSize.width)
        }
        // A quote is as wide as its one-line preview would like (up to the
        // limit), so a short reply does not squeeze it into a narrow column.
        if let preview = m.replyPreview {
            let line = self.size(NSAttributedString(string: preview, attributes: [.font: caption]),
                                 width: .greatestFiniteMagnitude, lines: 1).width
            let author = replyAuthor(m).map {
                self.size(NSAttributedString(string: $0, attributes: [.font: captionBold]), width: .greatestFiniteMagnitude, lines: 1).width
            } ?? 0
            ideal = max(ideal, max(line, author) + 21 + 4, 160)
        }
        let groups = ReactionChips.groups(m.reactions)
        let hasReactions = !groups.isEmpty && !m.deleted
        let metaWidth = self.size(meta(m), width: .greatestFiniteMagnitude, lines: 1).width + 4
        if hasReactions {
            // Room for the chips and, after them, the time on the same line.
            ideal = max(ideal, ReactionChips.oneLineWidth(groups) + 8 + metaWidth)
        }
        let inner = ceil(min(ideal, limit))
        // With the 5 pt tail below the run before and the 3 pt row gap:
        // 9 pt between runs, Messages' 8–9.
        let top: CGFloat = showSender ? 1 : 0
        // Measured on Messages: 10 pt over the capitals, 9 under the
        // baseline, so the line sits in the optical middle.
        // 1 pt less above than below: the line box keeps the descender's
        // room under the text, and with equal margins the words sat low.
        // Telegram's bubble (owner's screenshot): 32 pt for one line, 2 pt
        // more above and below than Messages' 28.
        var y: CGFloat = top + 6
        if senderText != nil {
            l.sender = NSRect(x: 12, y: y, width: inner, height: senderSize.height)
            y += senderSize.height + 4
        }
        if m.forwarded > 0 {
            l.forwarded = NSRect(x: 12, y: y, width: inner, height: forwardedSize.height)
            y += forwardedSize.height + 4
        }
        if let preview = m.replyPreview {
            var qy: CGFloat = 6
            let textWidth = inner - 12 - 9
            if let author = replyAuthor(m) {
                let h = self.size(NSAttributedString(string: author, attributes: [.font: captionBold]), width: textWidth, lines: 1).height
                l.quoteAuthor = NSRect(x: 15, y: qy, width: textWidth, height: h)
                qy += h + 1
            }
            let h = self.size(NSAttributedString(string: preview, attributes: [.font: caption]), width: textWidth, lines: 2).height
            l.quoteText = NSRect(x: 15, y: qy, width: textWidth, height: h)
            qy += h + 6
            l.quote = NSRect(x: 12, y: y, width: inner, height: qy)
            y += qy + 4
        }
        // Time after the last line when it fits there (the text then holds
        // a blank as wide as it); otherwise on a short line of its own.
        let metaSize = self.size(meta(m), width: .greatestFiniteMagnitude, lines: 1)
        let plain = formatted(m.text ?? "", size: fontSize)
        let withMeta = self.size(body, width: inner).height
        let alone = self.size(plain, width: inner)
        // With reactions the time goes on their line: the text has no room
        // kept for it.
        l.metaOwnLine = hasReactions || withMeta > alone.height
        var bodyHeight = withMeta
        var finalInner = inner
        if l.metaOwnLine {
            bodyHeight = alone.height
            // Hug the text: the bubble needs no more than its widest line.
            let needed = max(alone.width, metaSize.width, senderSize.width, forwardedSize.width,
                             m.replyPreview == nil ? 0 : inner,
                             hasReactions ? ReactionChips.oneLineWidth(groups) + 8 + metaWidth : 0)
            finalInner = min(inner, ceil(needed))
        }
        if finalInner < inner {
            l.sender = l.sender.map { NSRect(x: $0.minX, y: $0.minY, width: finalInner, height: $0.height) }
            l.forwarded = l.forwarded.map { NSRect(x: $0.minX, y: $0.minY, width: finalInner, height: $0.height) }
            if let q = l.quote {
                l.quote = NSRect(x: q.minX, y: q.minY, width: finalInner, height: q.height)
                l.quoteAuthor = l.quoteAuthor.map { NSRect(x: $0.minX, y: $0.minY, width: finalInner - 21, height: $0.height) }
                l.quoteText = l.quoteText.map { NSRect(x: $0.minX, y: $0.minY, width: finalInner - 21, height: $0.height) }
            }
        }
        // The field draws its text 2 pt in: 10 here is Messages' 12 on screen.
        l.body = NSRect(x: 9, y: y, width: finalInner + 4, height: bodyHeight)
        y += bodyHeight
        var chipsBox = NSRect.zero
        var metaOnChips = false
        if hasReactions {
            // Telegram's way: the chips on a line of their own under the
            // text, from the left; the time on their last line, at the right
            // when it fits, else under them.
            y += 5
            let (chips, size, lastRowEnd) = ReactionChips.layout(groups, width: finalInner)
            l.chips = chips
            chipsBox = NSRect(x: 12, y: y, width: size.width, height: size.height)
            metaOnChips = lastRowEnd + 8 + metaWidth <= finalInner
            y += size.height + (metaOnChips ? 8 : 2 + metaSize.height + 6)
        } else {
            // One line: 26 pt like Messages (owner's screenshot, 2x).
            y += l.metaOwnLine ? metaSize.height + 6 : 8
        }
        // The quote 6 pt from the bubble's edges, as at its top (Telegram):
        // the tail's 5 pt sits on the left of a received bubble, on the
        // right of a sent one.
        if let q = l.quote {
            // Measured on the owner's screenshot: a received bubble's side
            // shows ~2 pt in from its frame, a sent one's ~3 pt from its end.
            let left: CGFloat = m.fromMe ? 0 : 2, right: CGFloat = m.fromMe ? 3 : 0
            l.quote = NSRect(x: left + 6, y: q.minY,
                             width: finalInner + 24 - left - right - 12, height: q.height)
        }
        let outer = finalInner + 24
        // 10 pt from the chat's sides, as in Telegram.
        let x = m.fromMe ? width - NativeBubble.sideMargin - outer : NativeBubble.sideMargin
        l.bubble = NSRect(x: x, y: top, width: outer, height: y - top)
        // Shift the inner frames into row coordinates.
        func shift(_ r: NSRect?) -> NSRect? { r.map { $0.offsetBy(dx: x, dy: 0) } }
        l.sender = shift(l.sender)
        l.forwarded = shift(l.forwarded)
        l.quote = shift(l.quote)
        l.body = l.body.offsetBy(dx: x, dy: 0)
        let metaY = l.metaOwnLine ? l.body.maxY : l.body.maxY - metaSize.height + 1
        // The label draws 2 pt in from its frame: room for that, so the ticks
        // end 12 pt from the edge like the text, never clipped.
        l.meta = NSRect(x: l.bubble.maxX - 8 - (metaSize.width + 4), y: metaY,
                        width: metaSize.width + 4, height: metaSize.height)
        if hasReactions {
            l.reactions = chipsBox.offsetBy(dx: x, dy: 0)
            // On the chips' last line, sitting low on it as in Telegram;
            // else just under them.
            let lastRow = l.chips.last.map { $0.frame.maxY } ?? 0
            let my = metaOnChips ? chipsBox.minY + lastRow - metaSize.height + 3 : chipsBox.maxY + 2
            l.meta = NSRect(x: l.meta.minX, y: my, width: l.meta.width, height: l.meta.height)
        }
        l.height = l.bubble.maxY
        let groupMid = (l.bubble.minY + l.bubble.maxY) / 2
        let ax = m.fromMe ? l.bubble.minX - 6 - hoverWidth : l.bubble.maxX + 6
        l.actions = NSRect(x: ax, y: groupMid - 13, width: hoverWidth, height: 26)
        return l
    }
}

// MARK: - The text message cell

@MainActor
final class NativeTextCell: NSTableCellView {
    struct Context {
        let model: AppModel
        let isGroup: Bool
        let pinned: Bool
        let onReply: () -> Void
        let onJump: (String) -> Void
        /// Last bubble of a run from one sender: drawn with Messages' tail.
        var tail = false
    }

    private(set) var message: ChatMessage?
    private var showSender = false
    private var context: Context?
    private var laidOutWidth: CGFloat = -1

    private let bubble = BubbleBackground()
    private let sender = NativeTextCell.label()
    private let forwarded = NativeTextCell.label()
    private let quote = QuoteBox()
    private let body = BodyField(wrappingLabelWithString: "")
    private let meta = NativeTextCell.label()
    private let reactions = ReactionChipsView()
    private var actions: NSHostingView<HoverActionsView>?
    private var pickerOpen = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        body.isSelectable = true
        body.allowsEditingTextAttributes = true  // clickable links
        body.drawsBackground = false
        body.isBordered = false
        for v in [bubble, sender, forwarded, quote, body, meta, reactions] as [NSView] { addSubview(v) }
        quote.onClick = { [weak self] in
            guard let self, let id = self.message?.replyToId else { return }
            self.context?.onJump(id)
        }
        reactions.onClick = { [weak self] in self?.showWhoReacted($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func label() -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.lineBreakMode = .byTruncatingTail
        f.maximumNumberOfLines = 1
        return f
    }

    func configure(_ message: ChatMessage, showSender: Bool, context: Context) {
        self.message = message
        self.showSender = showSender
        self.context = context
        laidOutWidth = -1
        removeActions()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let m = message, let c = context, bounds.width != laidOutWidth else { return }
        laidOutWidth = bounds.width
        let l = NativeBubble.layout(m, showSender: showSender, isGroup: c.isGroup, width: bounds.width)

        // The view reaches past the bubble on the outer side for the tail.
        bubble.frame = m.fromMe
            ? NSRect(x: l.bubble.minX, y: l.bubble.minY, width: l.bubble.width + BubbleBackground.tailWidth, height: l.bubble.height + BubbleBackground.tailDrop)
            : NSRect(x: l.bubble.minX - BubbleBackground.tailWidth, y: l.bubble.minY, width: l.bubble.width + BubbleBackground.tailWidth, height: l.bubble.height + BubbleBackground.tailDrop)
        bubble.fromMe = m.fromMe
        bubble.tail = c.tail
        bubble.needsDisplay = true

        sender.isHidden = l.sender == nil
        if let r = l.sender {
            sender.frame = r
            sender.attributedStringValue = NSAttributedString(string: NativeBubble.senderLabel(m), attributes: [
                .font: NativeBubble.captionBold, .foregroundColor: NSColor(Palette.tint(for: m.senderId)),
            ])
        }
        forwarded.isHidden = l.forwarded == nil
        if let r = l.forwarded {
            forwarded.frame = r
            forwarded.attributedStringValue = NativeBubble.forwardedText(m)
        }
        quote.isHidden = l.quote == nil
        if let r = l.quote {
            quote.frame = r
            quote.configure(author: NativeBubble.replyAuthor(m), text: m.replyPreview ?? "",
                            tint: NativeBubble.replyTint(m), authorFrame: l.quoteAuthor, textFrame: l.quoteText)
        }
        body.frame = l.body
        body.attributedStringValue = l.metaOwnLine
            ? NativeBubble.formatted(m.text ?? "", size: NativeBubble.textSize)
            : NativeBubble.body(m, size: NativeBubble.textSize)
        meta.frame = l.meta
        meta.attributedStringValue = NativeBubble.meta(m)
        reactions.isHidden = l.reactions == nil
        if let r = l.reactions {
            reactions.frame = r
            reactions.configure(l.chips, message: m, model: context?.model)
        }
        actions?.frame = l.actions
    }

    // MARK: Hover buttons

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    /// The one bubble showing its buttons: at most one at a time.
    private static weak var hovered: NativeTextCell?

    static func recheckHover() {
        guard let cell = hovered, !cell.pickerOpen, !cell.isMouseInside else { return }
        cell.removeActions()
    }

    override func mouseEntered(with event: NSEvent) {
        NotificationCenter.default.post(name: .bubbleHover, object: message?.id)
        if let other = Self.hovered, other !== self, !other.pickerOpen { other.removeActions() }
        guard actions == nil, let m = message, let c = context else { return }
        Self.hovered = self
        let l = NativeBubble.layout(m, showSender: showSender, isGroup: c.isGroup, width: bounds.width)
        let view = NSHostingView(rootView: HoverActionsView(message: m, model: c.model, onReply: c.onReply) { [weak self] open in
            self?.pickerOpen = open
            if !open, let self, !self.isMouseInside { self.removeActions() }
        })
        view.rootView.onFullPicker = { [weak self] in
            guard let self else { return }
            ReactionPicker.show(for: m, model: c.model, from: self.bubble)
        }
        view.rootView.onQuickPicker = { [weak self, weak view] in
            guard let self, let view else { return }
            self.pickerOpen = true
            let size = view.bounds.size
            let button = NSRect(x: m.fromMe ? size.width - 56 : 0, y: (size.height - 26) / 2, width: 26, height: 26)
            QuickReactions.shared.show(for: m, relativeTo: button, of: view, pick: { emoji in
                c.model.react(to: m, with: emoji)
            }, more: { [weak self] in
                guard let self else { return }
                ReactionPicker.show(for: m, model: c.model, from: self.bubble)
            }, closed: { [weak self] in
                guard let self else { return }
                self.pickerOpen = false
                if !self.isMouseInside { self.removeActions() }
            })
        }
        view.safeAreaRegions = []
        view.frame = l.actions
        addSubview(view)
        actions = view
    }

    override func mouseExited(with event: NSEvent) {
        if !pickerOpen { removeActions() }
    }

    private var isMouseInside: Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func removeActions() {
        if Self.hovered === self { Self.hovered = nil }
        actions?.removeFromSuperview()
        actions = nil
        pickerOpen = false
    }

    private func showWhoReacted(_ rect: NSRect? = nil) {
        guard let m = message, let c = context else { return }
        WhoReacted.show(m, model: c.model, from: reactions, rect: rect ?? reactions.bounds)
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    func contextMenu() -> NSMenu? {
        guard let m = message, let c = context else { return nil }
        let model = c.model
        let menu = NSMenu()
        let react = NSMenu()
        for emoji in MessageBubble.quickReactions {
            react.addItem(BlockMenuItem(m.myReaction == emoji ? "\(emoji) ✓" : emoji) { model.react(to: m, with: emoji) })
        }
        react.addItem(.separator())
        react.addItem(BlockMenuItem("Tutte le emoji…") { [weak self] in
            guard let self else { return }
            ReactionPicker.show(for: m, model: model, from: self.bubble)
        })
        let reactItem = NSMenuItem(title: "Reagisci", action: nil, keyEquivalent: "")
        reactItem.submenu = react
        menu.addItem(reactItem)
        menu.addItem(BlockMenuItem("Rispondi", c.onReply))
        if !m.reactions.isEmpty {
            menu.addItem(BlockMenuItem("Chi ha reagito") { [weak self] in self?.showWhoReacted() })
        }
        menu.addItem(BlockMenuItem("Inoltra…") { model.forwarding = m })
        menu.addItem(BlockMenuItem(m.starred ? "Rimuovi da importanti" : "Segna come importante") { model.star(m, !m.starred) })
        if c.pinned {
            menu.addItem(BlockMenuItem("Rimuovi dai fissati") { model.pin(m, .unpin) })
        } else {
            let pin = NSMenu()
            pin.addItem(BlockMenuItem("24 ore") { model.pin(m, .day) })
            pin.addItem(BlockMenuItem("7 giorni") { model.pin(m, .week) })
            pin.addItem(BlockMenuItem("30 giorni") { model.pin(m, .month) })
            let pinItem = NSMenuItem(title: "Fissa", action: nil, keyEquivalent: "")
            pinItem.submenu = pin
            menu.addItem(pinItem)
        }
        if let text = m.text {
            menu.addItem(BlockMenuItem("Copia") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(MessageFormatter.plain(text), forType: .string)
            })
        }
        if m.fromMe && m.status != .pending && m.status != .failed
            && Date().timeIntervalSince1970 - TimeInterval(m.timestamp) < 15 * 60 {
            menu.addItem(BlockMenuItem("Modifica") { model.editing = m })
        }
        menu.addItem(.separator())
        menu.addItem(BlockMenuItem("Elimina…") { model.deletingAlong = []; model.deleting = m })
        return menu
    }
}

/// The message text. Right-click shows the message's menu, not the text
/// field's own (a selection still copies with ⌘C).
private final class BodyField: NSTextField {
    // The pointing hand over links (web links and tags), the I-beam elsewhere.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { updateCursor(event) }
    override func cursorUpdate(with event: NSEvent) { updateCursor(event) }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    private func updateCursor(_ event: NSEvent) {
        (linkAt(convert(event.locationInWindow, from: nil)) ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }

    /// Whether a link is under the point, laid out as the cell draws the text.
    private func linkAt(_ point: NSPoint) -> Bool {
        let text = attributedStringValue
        guard text.length > 0, let cell else { return false }
        let rect = cell.titleRect(forBounds: bounds)
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: rect.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var p = NSPoint(x: point.x - rect.minX, y: point.y - rect.minY)
        if !isFlipped { p.y = rect.height - (point.y - rect.minY) }
        var fraction: CGFloat = 0
        let glyph = layout.glyphIndex(for: p, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(p) else { return false }
        let index = layout.characterIndexForGlyph(at: glyph)
        return index < text.length && text.attribute(.link, at: index, effectiveRange: nil) != nil
    }

    /// A click on a tag opens that person's chat instead of a browser.
    // The field editor asks its delegate (this field) by the Objective-C
    // name: without it a tag went to macOS, which tried to open it.
    @objc(textView:clickedOnLink:atIndex:)
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        if let url, url.scheme == MessageFormatter.tagScheme {
            TagLink.open(url)
            return true
        }
        return false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var view = superview
        while let v = view, !(v is NativeTextCell) { view = v.superview }
        return (view as? NativeTextCell)?.contextMenu()
    }
}

/// The bubble, a pill for one line, with Messages' tail at the bottom
/// outer corner on the last bubble of a run.
private final class BubbleBackground: NSView {
    static let tailWidth: CGFloat = 5
    /// How far the tail reaches below the bubble, as in Messages.
    static let tailDrop: CGFloat = 5
    var fromMe = false
    var tail = false
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(fromMe ? Palette.outgoing : Palette.incoming).setFill()
        let w = Self.tailWidth
        // Built for a bubble on the right (tail sticking out right), then
        // mirrored for the left: one path, filled once, so no seam.
        let r = NSRect(x: 0, y: 0, width: bounds.width - w, height: bounds.height - Self.tailDrop)
        let radius = min(17, r.height / 2)
        let p: NSBezierPath
        if tail {
            // One outline: the bottom outer corner becomes Messages' tail,
            // running out to a tip and curling back into the bottom edge.
            let e = r.maxX, b = r.maxY, x0 = r.minX, y0 = r.minY
            p = NSBezierPath()
            p.move(to: NSPoint(x: x0 + radius, y: y0))
            p.line(to: NSPoint(x: e - radius, y: y0))
            p.appendArc(withCenter: NSPoint(x: e - radius, y: y0 + radius), radius: radius, startAngle: 270, endAngle: 0)
            // Straight down to just above the bottom: starting the hook at
            // the corner's height drew a long wedge on a one-line bubble.
            p.line(to: NSPoint(x: e, y: b - 4))
            // Messages' hook: down the side, out and below the bubble to a
            // small rounded tip, then back up into the bottom edge.
            let d = Self.tailDrop
            p.curve(to: NSPoint(x: e + w - 0.5, y: b + d - 0.3),
                    controlPoint1: NSPoint(x: e, y: b - 1), controlPoint2: NSPoint(x: e + 1.5, y: b + d - 2))
            p.curve(to: NSPoint(x: e - 9, y: b),
                    controlPoint1: NSPoint(x: e - 1, y: b + d - 0.5), controlPoint2: NSPoint(x: e - 5, y: b + 0.5))
            p.line(to: NSPoint(x: x0 + radius, y: b))
            p.appendArc(withCenter: NSPoint(x: x0 + radius, y: b - radius), radius: radius, startAngle: 90, endAngle: 180)
            p.line(to: NSPoint(x: x0, y: y0 + radius))
            p.appendArc(withCenter: NSPoint(x: x0 + radius, y: y0 + radius), radius: radius, startAngle: 180, endAngle: 270)
            p.close()
        } else {
            p = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        }
        if !fromMe {
            var flip = AffineTransform(translationByX: bounds.width, byY: 0)
            flip.scale(x: -1, y: 1)
            p.transform(using: flip)
        }
        p.fill()
    }
}

/// The quoted message: a colored bar, its author and two lines of it. A
/// click goes to the original.
private final class QuoteBox: NSView {
    var onClick: () -> Void = {}
    private var tint = NSColor.systemGreen
    private let author = NSTextField(labelWithString: "")
    private let text = NSTextField(wrappingLabelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        author.lineBreakMode = .byTruncatingTail
        author.maximumNumberOfLines = 1
        text.isSelectable = false
        text.maximumNumberOfLines = 2
        text.cell?.truncatesLastVisibleLine = true
        addSubview(author)
        addSubview(text)
        toolTip = "Vai al messaggio"
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(author name: String?, text value: String, tint: NSColor, authorFrame: NSRect?, textFrame: NSRect?) {
        self.tint = tint
        author.isHidden = name == nil
        if let name, let f = authorFrame {
            author.frame = f
            author.attributedStringValue = NSAttributedString(string: name, attributes: [
                .font: NativeBubble.captionBold, .foregroundColor: tint,
            ])
        }
        if let f = textFrame {
            text.frame = f
            text.attributedStringValue = NSAttributedString(string: value, attributes: [
                .font: NativeBubble.caption, .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }
        setAccessibilityLabel("Citazione di \(name ?? "un messaggio"): \(value)")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        tint.setFill()
        NSBezierPath(roundedRect: NSRect(x: 6, y: 6, width: 3, height: bounds.height - 12), xRadius: 2, yRadius: 2).fill()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick() }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
}

private final class ReactionsPill: NSView {
    var onClick: () -> Void = {}
    private var mine = false
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(label)
        toolTip = "Chi ha reagito"
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: NSAttributedString, mine: Bool) {
        self.mine = mine
        label.attributedStringValue = text
        label.frame = bounds.insetBy(dx: 6, dy: 3)
        setAccessibilityLabel("Reazioni: \(text.string)")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // Filled, no outline, as in WhatsApp and Messages: whose reaction
        // it is shows in the popover, where yours can be removed.
        let path = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NativeBubble.reactionFill.setFill()
        path.fill()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { onClick() }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
}

final class BlockMenuItem: NSMenuItem {
    private let block: () -> Void

    init(_ title: String, _ block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { block() }
}

/// React, reply and forward, shown beside the bubble under the mouse.
struct HoverActionsView: View {
    let message: ChatMessage
    let model: AppModel
    let onReply: () -> Void
    let onPicker: (Bool) -> Void
    /// Opens the full emoji picker on the bubble (this view may go away).
    var onFullPicker: () -> Void = {}
    /// Shows the quick reactions with AppKit (smooth): set by the native cell.
    var onQuickPicker: (() -> Void)?

    @State private var pickerShown = false
    @State private var fullPicker = false

    var body: some View {
        HStack(spacing: 4) {
            // React, then reply, as Valerio asked: forward stays in the
            // right-click menu.
            react; reply
        }
        .frame(width: NativeBubble.hoverWidth, alignment: message.fromMe ? .trailing : .leading)
        .onChange(of: pickerShown) {
            if !pickerShown { fullPicker = false }
            onPicker(pickerShown)
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(Palette.incoming).shadow(color: .black.opacity(0.15), radius: 1, y: 1))
            .contentShape(Circle())
    }

    private var reply: some View {
        Button(action: onReply) { icon("arrowshape.turn.up.left") }
            .buttonStyle(.plain).help("Rispondi").accessibilityLabel("Rispondi")
    }

    private var forward: some View {
        Button { model.forwarding = message } label: { icon("arrowshape.turn.up.right") }
            .buttonStyle(.plain).help("Inoltra").accessibilityLabel("Inoltra")
    }

    private var react: some View {
        Button { if let onQuickPicker { onQuickPicker() } else { pickerShown = true } } label: { icon("face.smiling") }
            .buttonStyle(.plain).help("Reagisci").accessibilityLabel("Reagisci")
            .popover(isPresented: $pickerShown, arrowEdge: .top) {
                if fullPicker {
                    EmojiPicker { emoji in
                        model.react(to: message, with: emoji)
                        pickerShown = false
                    }
                } else {
                    HStack(spacing: 4) {
                        ForEach(MessageBubble.quickReactions, id: \.self) { emoji in
                            Button {
                                model.react(to: message, with: emoji)
                                pickerShown = false
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 22))
                                    .padding(4)
                                    .background(Circle().fill(message.myReaction == emoji ? Color.secondary.opacity(0.3) : .clear))
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            pickerShown = false
                            onFullPicker()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(Color.secondary.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .help("Altre emoji")
                    }
                    .padding(8)
                }
            }
    }
}

// MARK: - Day, unread and group-event lines

@MainActor
final class NativeLineCell: NSTableCellView {
    enum Style { case pill, unread }

    private let label = NSTextField(wrappingLabelWithString: "")
    private let background = PillBackground()
    private var style = Style.pill

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.isSelectable = false
        label.alignment = .center
        addSubview(background)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    static func text(_ value: String, style: Style) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        return NSAttributedString(string: value, attributes: [
            .font: style == .unread ? NSFont.systemFont(ofSize: NativeBubble.caption.pointSize, weight: .semibold)
                                    : NSFont.systemFont(ofSize: NativeBubble.caption.pointSize, weight: .medium),
            .foregroundColor: style == .unread ? NSColor(Palette.accent) : NSColor.secondaryLabelColor,
            .paragraphStyle: p,
        ])
    }

    /// Row height for a line of this text at this width.
    static func height(_ value: String, style: Style, width: CGFloat) -> CGFloat {
        let s = NativeBubble.size(text(value, style: style), width: min(460, width - 32) - 20)
        return s.height + (style == .unread ? 10 + 12 : 8 + 16)
    }

    func configure(_ value: String, style: Style) {
        self.style = style
        label.attributedStringValue = Self.text(value, style: style)
        background.unread = style == .unread
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let s = NativeBubble.size(label.attributedStringValue, width: min(460, bounds.width - 32) - 20)
        if style == .unread {
            background.frame = NSRect(x: 0, y: 6, width: bounds.width, height: bounds.height - 12)
        } else {
            let w = s.width + 20, h = s.height + 8
            background.frame = NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        }
        label.frame = NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
        background.needsDisplay = true
    }
}

private final class PillBackground: NSView {
    var unread = false
    override func draw(_ dirtyRect: NSRect) {
        if unread {
            NSColor(Palette.incoming).withAlphaComponent(0.8).setFill()
            bounds.fill()
        } else {
            NSColor(Palette.incoming).setFill()
            let r = min(bounds.height / 2, 10)
            NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
        }
    }
}

extension Notification.Name {
    /// A bubble is now under the mouse (object: its message id), or the
    /// list scrolled (nil): any other bubble drops its buttons.
    static let bubbleHover = Notification.Name("TappoBubbleHover")
}

// MARK: Reactions, Telegram's way

/// Reactions as chips inside the bubble: each emoji with the small round
/// photos of who chose it (up to three, overlapped; past that a number).
enum ReactionChips {
    struct Group: Equatable { let emoji: String; let count: Int }
    struct Chip: Equatable { let emoji: String; let count: Int; let frame: NSRect }

    static let height: CGFloat = 24
    static let avatar: CGFloat = 18
    static let maxFaces = 3
    static let spacing: CGFloat = 4

    /// Each emoji once, in the order first seen, with how many chose it.
    static func groups(_ reactions: String) -> [Group] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for ch in reactions {
            let e = String(ch)
            if counts[e] == nil { order.append(e) }
            counts[e, default: 0] += 1
        }
        return order.map { Group(emoji: $0, count: counts[$0]!) }
    }

    static let emojiFont = NSFont.systemFont(ofSize: 14)
    static let countFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    static func width(_ g: Group) -> CGFloat {
        let emoji = ceil((g.emoji as NSString).size(withAttributes: [.font: emojiFont]).width)
        let tail: CGFloat
        if g.count <= maxFaces {
            tail = avatar + CGFloat(g.count - 1) * (avatar * 0.55)
        } else {
            tail = ceil(("\(g.count)" as NSString).size(withAttributes: [.font: countFont]).width)
        }
        return 8 + emoji + 4 + tail + 4
    }

    static func oneLineWidth(_ groups: [Group]) -> CGFloat {
        groups.map(width).reduce(0, +) + spacing * CGFloat(max(groups.count - 1, 0))
    }

    /// Chips from the left, wrapping at `width`; the size they take and
    /// where the last line ends.
    static func layout(_ groups: [Group], width: CGFloat) -> ([Chip], NSSize, CGFloat) {
        var chips: [Chip] = []
        var x: CGFloat = 0, y: CGFloat = 0, widest: CGFloat = 0
        for g in groups {
            let w = self.width(g)
            if x > 0 && x + w > width {
                x = 0
                y += height + spacing
            }
            chips.append(Chip(emoji: g.emoji, count: g.count, frame: NSRect(x: x, y: y, width: w, height: height)))
            x += w + spacing
            widest = max(widest, x - spacing)
        }
        return (chips, NSSize(width: widest, height: y + height), x - spacing)
    }

    /// A step lighter than the bubble in dark mode, darker in light; yours
    /// stronger, as Telegram marks the one you chose.
    /// Ours filled with the blue of the selected chat in the list, as
    /// Telegram fills it; the others' as before.
    static func fill(mine: Bool) -> NSColor {
        if mine { return .controlAccentColor }
        return NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.07)
        }
    }
}

/// Draws the chips of one message; a click on one tells who reacted.
final class ReactionChipsView: NSView {
    var onClick: (NSRect) -> Void = { _ in }
    private var chips: [ReactionChips.Chip] = []
    private var mine: String?
    private var faces: [AvatarView] = []
    private var counts: [NSTextField] = []

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "Chi ha reagito"
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ chips: [ReactionChips.Chip], message: ChatMessage, model: AppModel?) {
        self.chips = chips
        mine = message.myReaction
        setAccessibilityLabel("Reazioni: " + chips.map { "\($0.emoji) \($0.count)" }.joined(separator: ", "))
        faces.forEach { $0.removeFromSuperview() }
        counts.forEach { $0.removeFromSuperview() }
        faces = []
        counts = []
        // Who chose what: a quick local read, only for chips that show faces.
        var people: [ReactionInfo] = []
        if chips.contains(where: { $0.count <= ReactionChips.maxFaces }) {
            people = (try? model?.core?.reactions(chatId: message.chatId, messageId: message.id)) ?? []
        }
        let online = model?.connection == .connected
        for chip in chips {
            let emojiW = ceil((chip.emoji as NSString).size(withAttributes: [.font: ReactionChips.emojiFont]).width)
            var x = chip.frame.minX + 8 + emojiW + 4
            let a = ReactionChips.avatar
            if chip.count <= ReactionChips.maxFaces {
                let who = people.filter { $0.emoji == chip.emoji }.prefix(ReactionChips.maxFaces)
                for person in who {
                    let face = AvatarView(frame: NSRect(x: x, y: chip.frame.midY - a / 2, width: a, height: a))
                    // Yours with your own photo; initials only if there is none.
                    let id = person.fromMe ? (OwnJid.get(model?.core) ?? "me") : person.senderId
                    face.configure(title: person.fromMe ? "Tu" : (person.name ?? ""), id: id, isGroup: false)
                    if id != "me" { face.load(id, core: model?.core, online: online) }
                    face.layer?.borderWidth = 1.5
                    face.layer?.borderColor = NSColor.black.withAlphaComponent(0.25).cgColor
                    addSubview(face)
                    faces.append(face)
                    x += a * 0.55
                }
            } else {
                let label = NSTextField(labelWithString: "\(chip.count)")
                label.font = ReactionChips.countFont
                // On our green the number reads in white.
                label.textColor = chip.emoji == mine ? .white : .labelColor
                label.sizeToFit()
                label.frame.origin = NSPoint(x: x - 2, y: chip.frame.midY - label.frame.height / 2)
                addSubview(label)
                counts.append(label)
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for chip in chips {
            let path = NSBezierPath(roundedRect: chip.frame, xRadius: chip.frame.height / 2, yRadius: chip.frame.height / 2)
            ReactionChips.fill(mine: chip.emoji == mine).setFill()
            path.fill()
            let s = chip.emoji as NSString
            let size = s.size(withAttributes: [.font: ReactionChips.emojiFont])
            s.draw(at: NSPoint(x: chip.frame.minX + 8, y: chip.frame.midY - size.height / 2),
                   withAttributes: [.font: ReactionChips.emojiFont])
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The faces and numbers are part of the chip.
        let p = convert(point, from: superview)
        return chips.contains { $0.frame.contains(p) } ? self : nil
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        onClick(chips.first { $0.frame.contains(p) }?.frame ?? bounds)
    }
    override func accessibilityPerformPress() -> Bool { onClick(bounds); return true }
}

/// The same chips for the SwiftUI bubbles (photos, videos, voice, albums).
struct ReactionChipsRow: NSViewRepresentable {
    let message: ChatMessage
    let width: CGFloat
    let model: AppModel
    let onClick: (NSView, NSRect) -> Void

    static func size(_ reactions: String, width: CGFloat) -> NSSize {
        ReactionChips.layout(ReactionChips.groups(reactions), width: width).1
    }

    func makeNSView(context: Context) -> ReactionChipsView { ReactionChipsView() }

    func updateNSView(_ view: ReactionChipsView, context: Context) {
        let chips = ReactionChips.layout(ReactionChips.groups(message.reactions), width: width).0
        view.configure(chips, message: message, model: model)
        view.onClick = { [weak view] rect in if let view { onClick(view, rect) } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReactionChipsView, context: Context) -> CGSize? {
        Self.size(message.reactions, width: width)
    }
}

/// Our own address, read once from the core: for our own photo.
enum OwnJid {
    private static var cached: String?
    static func get(_ core: TappoCore?) -> String? {
        if cached == nil { cached = core?.ownJid() }
        return cached
    }
}

// MARK: - Quick reactions

/// The six quick reactions and "+", in one AppKit popover built once and
/// reused: no SwiftUI view is made while it opens, so it opens smoothly.
@MainActor
final class QuickReactions: NSObject, NSPopoverDelegate {
    static let shared = QuickReactions()

    private let popover = NSPopover()
    private var buttons: [NSButton] = []
    private var pick: ((String) -> Void)?
    private var more: (() -> Void)?
    private var closed: (() -> Void)?

    private override init() {
        super.init()
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        for emoji in MessageBubble.quickReactions {
            // An image, not a title: the popover's vibrancy would wash a
            // label's colours out; an image keeps the emoji's own.
            let button = NSButton(image: Self.render(emoji), target: self, action: #selector(tapped(_:)))
            button.title = emoji
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 17
            button.widthAnchor.constraint(equalToConstant: 34).isActive = true
            button.heightAnchor.constraint(equalToConstant: 34).isActive = true
            stack.addArrangedSubview(button)
            buttons.append(button)
        }
        let plus = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "Altre emoji")!,
                            target: self, action: #selector(tappedMore))
        plus.isBordered = false
        plus.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        plus.contentTintColor = .secondaryLabelColor
        plus.wantsLayer = true
        plus.layer?.cornerRadius = 16
        plus.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.18).cgColor
        plus.toolTip = "Altre emoji"
        plus.widthAnchor.constraint(equalToConstant: 32).isActive = true
        plus.heightAnchor.constraint(equalToConstant: 32).isActive = true
        stack.addArrangedSubview(plus)
        let controller = NSViewController()
        controller.view = stack
        stack.layoutSubtreeIfNeeded()
        popover.contentViewController = controller
        popover.contentSize = stack.fittingSize
        popover.behavior = .transient
        popover.delegate = self
        stack.wantsLayer = true
        self.stack = stack
    }

    private var stack: NSStackView?

    private static func render(_ emoji: String) -> NSImage {
        let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 22)])
        let size = text.size()
        return NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { rect in
            text.draw(in: rect)
            return true
        }
    }

    func show(for message: ChatMessage, relativeTo rect: NSRect, of view: NSView,
              pick: @escaping (String) -> Void, more: @escaping () -> Void, closed: @escaping () -> Void) {
        if popover.isShown { popover.close() }
        self.pick = pick
        self.more = more
        self.closed = closed
        for button in buttons {
            button.layer?.backgroundColor = button.title == message.myReaction
                ? NSColor.secondaryLabelColor.withAlphaComponent(0.3).cgColor : nil
        }
        // Above the button, as before (SwiftUI's views are flipped).
        popover.show(relativeTo: rect, of: view, preferredEdge: view.isFlipped ? .minY : .maxY)
    }

    @objc private func tapped(_ sender: NSButton) {
        let action = pick
        popover.close()
        action?(sender.title)
    }

    @objc private func tappedMore() {
        let action = more
        popover.close()
        action?()
    }

    func popoverDidClose(_ notification: Notification) {
        let action = closed
        pick = nil; more = nil; closed = nil
        action?()
    }
}


/// Where a click on a tag goes: set by the model.
@MainActor
enum TagLink {
    static var handler: ((String) -> Void)?
    static func open(_ url: URL) {
        let jid = String(url.absoluteString.dropFirst(MessageFormatter.tagScheme.count + 1))
        if !jid.isEmpty { handler?(jid) }
    }
}

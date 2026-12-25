import SwiftUI

struct MessageBubble: View {
    let message: ChatMessage
    let isGroup: Bool
    let showSender: Bool
    let onReply: () -> Void
    /// Development snapshots only: draws the hover actions as if under the mouse.
    var previewHover = false

    @AppStorage(Prefs.textSize) private var textSize = 13.0

    @Environment(AppModel.self) private var model
    @Environment(\.pinnedIds) private var pinnedIds
    @Environment(\.jumpToMessage) private var jumpToMessage
    @State private var hovering = false
    @State private var pickerShown = false
    @State private var fullPicker = false
    @State private var reactionsAnchor = PopoverAnchor.Box()
    @State private var bubbleAnchor = PopoverAnchor.Box()
    @State private var reactAnchor = PopoverAnchor.Box()
    @State private var quickOpen = false

    static let quickReactions = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    @ViewBuilder
    private var menuItems: some View {
            if !message.deleted {
                Menu("Reagisci") {
                    ForEach(Self.quickReactions, id: \.self) { emoji in
                        Button(message.myReaction == emoji ? "\(emoji) ✓" : emoji) {
                            model.react(to: message, with: emoji)
                        }
                    }
                    Divider()
                    Button("Tutte le emoji…") {
                        if let view = bubbleAnchor.view { ReactionPicker.show(for: message, model: model, from: view) }
                    }
                }
                Button("Rispondi", action: onReply)
                if !message.reactions.isEmpty {
                    Button("Chi ha reagito") { showWhoReacted() }
                }
                Button("Inoltra…") { model.forwarding = message }
                Button(message.starred ? "Rimuovi da importanti" : "Segna come importante") {
                    model.star(message, !message.starred)
                }
                if pinnedIds.contains(message.id) {
                    Button("Rimuovi dai fissati") { model.pin(message, .unpin) }
                } else {
                    Menu("Fissa") {
                        Button("24 ore") { model.pin(message, .day) }
                        Button("7 giorni") { model.pin(message, .week) }
                        Button("30 giorni") { model.pin(message, .month) }
                    }
                }
                if let text = message.text {
                    Button("Copia") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MessageFormatter.plain(text), forType: .string)
                    }
                }
                if canEdit {
                    Button("Modifica") { model.editing = message }
                }
                Divider()
                Button("Elimina…", role: .destructive) { model.deletingAlong = []; model.deleting = message }
            }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if message.fromMe { hoverActions }
            bubble.background(PopoverAnchor(box: bubbleAnchor))
            if !message.fromMe { hoverActions }
        }
        // Bubbles hug their text, up to about 70% of the conversation width.
        .modifier(BubbleWidth(fromMe: message.fromMe))
        .frame(maxWidth: .infinity, alignment: message.fromMe ? .trailing : .leading)
        .padding(.top, showSender ? 6 : 0)
        .onHover { inside in
            if inside { NotificationCenter.default.post(name: .bubbleHover, object: message.id) }
            withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
        }
        // One bubble at a time: scrolling moves bubbles under a still mouse
        // and they never hear that it left.
        .onReceive(NotificationCenter.default.publisher(for: .bubbleHover)) { note in
            if hovering, note.object as? String != message.id, !pickerShown, !quickOpen { hovering = false }
        }
        .contextMenu { menuItems }
        // A right click on a photo in the bubble gets these too.
        .environment(\.messageMenu, { _ in AnyView(menuItems) })
    }

    /// WhatsApp allows editing our text messages for 15 minutes.
    private var canEdit: Bool { Self.canEdit(message) }

    /// WhatsApp's rule for editing: ours, text, sent, within 15 minutes.
    static func canEdit(_ message: ChatMessage) -> Bool {
        message.fromMe && !message.deleted && message.kind == .text && message.status != .pending && message.status != .failed
            && Date().timeIntervalSince1970 - TimeInterval(message.timestamp) < 15 * 60
    }

    /// React, reply and forward, beside the bubble on the empty side. Built
    /// only under the mouse (dozens of hidden buttons slowed opening a chat);
    /// the room they need is always kept, so nothing moves.
    private var hoverActions: some View {
        // Hugging the bubble (6 pt from it), as the native rows do.
        ZStack(alignment: message.fromMe ? .trailing : .leading) {
            Color.clear.frame(width: NativeBubble.hoverWidth, height: 1)
            if (hovering || pickerShown || quickOpen || previewHover) && !message.deleted {
                // React, then reply: forward is in the right-click menu.
                HStack(spacing: 4) { reactButton; replyButton }
                .transition(.opacity)
            }
        }
    }

    private func roundIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(Palette.incoming).shadow(color: .black.opacity(0.15), radius: 1, y: 1))
            .contentShape(Circle())
    }

    private var replyButton: some View {
        Button(action: onReply) { roundIcon("arrowshape.turn.up.left") }
            .buttonStyle(.plain)
            .help("Rispondi")
            .accessibilityLabel("Rispondi")
    }

    private var forwardButton: some View {
        Button { model.forwarding = message } label: { roundIcon("arrowshape.turn.up.right") }
            .buttonStyle(.plain)
            .help("Inoltra")
            .accessibilityLabel("Inoltra")
    }

    private var reactButton: some View {
        Button {
            guard let anchor = reactAnchor.view else { pickerShown = true; return }
            quickOpen = true
            QuickReactions.shared.show(for: message, relativeTo: anchor.bounds, of: anchor, pick: { emoji in
                model.react(to: message, with: emoji)
            }, more: {
                if let view = bubbleAnchor.view { ReactionPicker.show(for: message, model: model, from: view) }
            }, closed: { quickOpen = false })
        } label: {
            roundIcon("face.smiling")
        }
            .buttonStyle(.plain)
            .background(PopoverAnchor(box: reactAnchor))
            .help("Reagisci")
            .accessibilityLabel("Reagisci")
            .popover(isPresented: $pickerShown, arrowEdge: .top) {
                if fullPicker {
                    EmojiPicker { emoji in
                        model.react(to: message, with: emoji)
                        pickerShown = false
                    }
                } else {
                    HStack(spacing: 4) {
                        ForEach(Self.quickReactions, id: \.self) { emoji in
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
                            if let view = bubbleAnchor.view { ReactionPicker.show(for: message, model: model, from: view) }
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
            .onChange(of: pickerShown) { if !pickerShown { fullPicker = false } }
    }

    /// A photo, video, GIF or sticker with nothing else: shown on its own,
    /// without a bubble, as WhatsApp and Telegram do.
    private var bareMedia: Bool {
        guard message.media != nil, !message.deleted, message.extra?.viewOnce != true else { return false }
        return [.image, .video, .sticker].contains(message.kind)
            && (message.text ?? "").isEmpty && message.replyPreview == nil
            && message.linkPreview == nil && message.forwarded == 0
    }

    @ViewBuilder
    private var bubble: some View {
        if bareMedia, let info = message.media { bare(info) } else { boxed }
    }

    private func bare(_ info: MediaInfo) -> some View {
        VStack(alignment: message.fromMe ? .trailing : .leading, spacing: 4) {
            if isGroup && showSender && !message.fromMe {
                Text(senderLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.tint(for: message.senderId))
                    .padding(.leading, 4)
            }
            VisualMediaView(message: message, info: info, cornerRadius: 14)
                .overlay {
                    if message.kind != .sticker {
                        RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    meta
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.45), in: Capsule())
                        .environment(\.colorScheme, .dark)
                        .padding(6)
                }
            if hasReactions { chips }
        }
    }

    private var boxed: some View {
        BubbleStack(spacing: 4, key: "\(message.id)|\(message.text?.count ?? 0)|\(message.edited)|\(message.reactions)|\(message.media?.cachedPath != nil)|\(textSize)") {
            if isGroup && showSender && !message.fromMe {
                Text(senderLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.tint(for: message.senderId))
            }
            if message.forwarded > 0 && !message.deleted {
                Label(message.forwarded > 1 ? "Inoltrato molte volte" : "Inoltrato",
                      systemImage: message.forwarded > 1 ? "arrowshape.turn.up.right.2" : "arrowshape.turn.up.right")
                    .font(.caption.italic())
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            }
            if let preview = message.replyPreview {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(replyTint).frame(width: 3)
                    VStack(alignment: .leading, spacing: 1) {
                        if let author = replyAuthor {
                            Text(author)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(replyTint)
                                .lineLimit(1)
                        }
                        Text(preview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.15)))
                // Out to 6 pt from the bubble's sides, as at its top.
                .padding(.horizontal, isVoice ? -2 : -6)
                .contentShape(Rectangle())
                .onTapGesture { if let id = message.replyToId { jumpToMessage.run(id) } }
                .help("Vai al messaggio")
            }
            if let link = message.linkPreview, !message.deleted {
                LinkPreviewCard(preview: link)
            }
            if inlineMeta {
                // Time and ticks sit on the last line of the text when they fit:
                // an invisible copy of them reserves the room at the end.
                (Text(MessageFormatter.format(message.text ?? "")).font(.system(size: textSize))
                    + Text(verbatim: "  " + metaPlaceholder).font(.caption2).foregroundColor(.clear))
                    .modifier(SelectableOnHover(active: hovering))
                    .overlay(alignment: .bottomTrailing) { meta.offset(y: 2) }
            } else if isVoice {
                // The time on the duration's line, bottom right.
                content.overlay(alignment: .bottomTrailing) { meta }
            } else if hasReactions {
                content
                // Telegram's way: the chips under the content from the left,
                // the time on their line at the right.
                HStack(alignment: .bottom, spacing: 8) {
                    chips
                    Spacer(minLength: 0)
                    meta
                }
            } else {
                content
                meta.frame(maxWidth: .infinity, alignment: .trailing)
            }
            if hasReactions && (inlineMeta || isVoice) {
                chips
            }
        }
        .padding(.horizontal, isVoice ? 8 : 12)
        .padding(.vertical, isVoice ? 8 : 9)
        .background(
            RoundedRectangle(cornerRadius: 17)
                .fill(message.fromMe ? Palette.outgoing : Palette.incoming)
        )
    }

    private var replyAuthor: String? {
        if message.replyFromMe { return "Tu" }
        if let name = message.replySenderName, !name.isEmpty { return name }
        return nil
    }

    private var replyTint: Color {
        if message.replyFromMe { return Palette.accent }
        return message.replySenderId.map(Palette.tint(for:)) ?? Palette.accent
    }

    private var isVoice: Bool {
        guard let info = message.media, !message.deleted else { return false }
        return message.kind == .voice || message.kind == .audio
            || (message.kind == .document && FileMediaView.isAudio(info))
    }

    private var inlineMeta: Bool {
        message.kind == .text && !message.deleted
    }

    private var meta: some View {
        HStack(spacing: 3) {
            if message.starred {
                Image(systemName: "star.fill").font(.system(size: 8)).foregroundStyle(.secondary)
            }
            if message.disappearing {
                Image(systemName: "timer").font(.system(size: 8)).foregroundStyle(.secondary)
                    .help("Messaggio effimero")
            }
            if message.edited && !message.deleted {
                Text("modificato").font(.caption2).foregroundStyle(.secondary)
            }
            Text(Formatters.bubbleTime(message.timestamp))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if message.fromMe { StatusIcon(status: message.status) }
        }
    }

    /// Room for `meta`, in caption2 characters ("modificato 12:34 ✓✓").
    private var metaPlaceholder: String {
        (message.starred ? "\u{2003}" : "") + (message.disappearing ? "\u{2003}" : "") + (message.edited ? "modificato " : "") + Formatters.bubbleTime(message.timestamp)
            + (message.fromMe ? "\u{2003}\u{2003}" : "")
    }

    /// Group sender: the name WhatsApp gives us, else the phone number. A LID
    /// is an internal id, never a phone number, so it is not shown as one.
    private var senderLabel: String {
        if let name = message.senderName, !name.isEmpty { return name }
        let parts = message.senderId.split(separator: "@")
        if parts.count == 2, parts[1] == "s.whatsapp.net" { return "+\(parts[0])" }
        return "Partecipante"
    }

    @ViewBuilder
    private var content: some View {
        if message.deleted {
            Label("Messaggio eliminato", systemImage: "nosign")
                .font(.system(size: textSize).italic())
                .foregroundStyle(.secondary)
        } else if message.kind == .text {
            Text(MessageFormatter.format(message.text ?? ""))
                .font(.system(size: textSize))
        } else if let extra = message.extra, extra.viewOnce {
            VStack(alignment: .leading, spacing: 2) { ViewOnceView(kind: message.kind) }
        } else if message.kind == .location, let extra = message.extra, extra.latitude != nil {
            LocationView(extra: extra, live: extra.placeName == nil && message.text == "Posizione in tempo reale")
        } else if message.kind == .contact, let extra = message.extra, !extra.contacts.isEmpty {
            ContactsView(cards: extra.contacts)
        } else if message.kind == .poll, let extra = message.extra, !extra.pollOptions.isEmpty {
            PollView(message: message, extra: extra)
        } else if let info = message.media {
            VStack(alignment: .leading, spacing: 4) {
                switch message.kind {
                case .image, .video, .sticker:
                    VisualMediaView(message: message, info: info)
                case .voice, .audio:
                    AudioMessageView(message: message, info: info)
                case .document where FileMediaView.isAudio(info):
                    AudioMessageView(message: message, info: info)
                default:
                    FileMediaView(message: message, info: info)
                }
                if let caption = message.text, message.kind == .image || message.kind == .video {
                    Text(MessageFormatter.format(caption)).font(.system(size: textSize))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Label(mediaLabel, systemImage: mediaIcon)
                    .font(.system(size: textSize).weight(.medium))
                    .foregroundStyle(.secondary)
                if let caption = message.text, message.kind != .document, message.kind != .location,
                   message.kind != .contact, message.kind != .poll {
                    Text(caption).font(.system(size: textSize))
                }
            }
        }
    }

    private var mediaLabel: String {
        switch message.kind {
        case .image: "Foto"
        case .video: "Video"
        case .audio: "Audio"
        case .voice: "Messaggio vocale"
        case .document: message.text ?? "Documento"
        case .sticker: "Sticker"
        case .location: message.text ?? "Posizione"
        case .contact: message.text ?? "Contatto"
        case .poll: message.text ?? "Sondaggio"
        case .system: message.text ?? ""
        case .text, .other: "Messaggio non supportato: aprilo sul telefono"
        }
    }

    private var mediaIcon: String {
        switch message.kind {
        case .image: "photo"
        case .video: "video"
        case .audio: "music.note"
        case .voice: "waveform"
        case .document: "doc"
        case .sticker: "face.smiling"
        case .location: "mappin.and.ellipse"
        case .contact: "person.crop.circle"
        case .poll: "chart.bar"
        case .system: "info.circle"
        case .text, .other: "questionmark.circle"
        }
    }
}

struct StatusIcon: View {
    let status: MessageStatus

    var body: some View {
        switch status {
        case .pending:
            Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary)
                .frame(width: 15, alignment: .leading)
        case .sent:
            Image(nsImage: Ticks.image(1, .secondaryLabelColor, height: 10))
        case .delivered:
            Image(nsImage: Ticks.image(2, .secondaryLabelColor, height: 10)).accessibilityLabel("Consegnato")
        case .read:
            Image(nsImage: Ticks.image(2, NSColor(Palette.readTicks), height: 10)).accessibilityLabel("Letto")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").font(.caption2).foregroundStyle(.red)
                .frame(width: 15, alignment: .leading)
        }
    }
}


/// A leading-aligned column as wide as its widest child (within the offered
/// width), with every child offered that width: a quote box spans the bubble
/// without widening it past the message text.
private struct BubbleStack: Layout {
    var spacing: CGFloat
    /// Identifies what the bubble shows: same key, same ideal width.
    var key: String

    /// Measuring a text's ideal width is the costliest part of showing a
    /// chat, and it never changes for a given message: it is kept here, by
    /// message, across view updates and reopenings. Bounded.
    nonisolated(unsafe) private static var widths: [String: CGFloat] = [:]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = columnWidth(proposal, subviews)
        let child = ProposedViewSize(width: width, height: nil)
        let total = subviews.reduce(0) { $0 + $1.sizeThatFits(child).height }
            + spacing * CGFloat(max(subviews.count - 1, 0))
        return CGSize(width: width, height: total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let child = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for view in subviews {
            let size = view.sizeThatFits(child)
            view.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: child)
            y += size.height + spacing
        }
    }

    // Layout runs on the main thread only.
    private func columnWidth(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        let limit = proposal.width ?? .infinity
        let ideal: CGFloat
        if let known = Self.widths[key] {
            ideal = known
        } else {
            // Ideal widths, ignoring children that only fill what they are given.
            ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
                .filter { $0.isFinite }
                .max() ?? 0
            if Self.widths.count > 3000 { Self.widths.removeAll(keepingCapacity: true) }
            Self.widths[key] = ideal
        }
        return min(ideal, limit)
    }
}

/// About 70% of the conversation's width. The message table passes the
/// width it lays rows out at, so measuring a row and drawing it agree.
private struct BubbleWidth: ViewModifier {
    let fromMe: Bool
    @Environment(\.bubbleMaxWidth) private var maxWidth

    func body(content: Content) -> some View {
        if let maxWidth {
            content.frame(maxWidth: maxWidth, alignment: fromMe ? .trailing : .leading)
        } else {
            content.containerRelativeFrame(.horizontal, alignment: fromMe ? .trailing : .leading) { width, _ in
                width * 0.7
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var bubbleMaxWidth: CGFloat? = nil
    /// Messages pinned in the open chat (for the context menu).
    @Entry var pinnedIds: Set<String> = []
    /// Brings a message of the open chat into view (a quote was clicked).
    @Entry var jumpToMessage = JumpAction { _ in }
}

/// Selectable text costs a text layout manager per message, a good part of
/// the time it takes to open a chat: it is turned on only under the mouse,
/// which is where a selection starts anyway.
private struct SelectableOnHover: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// Reactions under a bubble, grouped: "👍 2 ❤️". Ours is highlighted.
private struct ReactionsCapsule: View {
    let reactions: String
    let mine: String?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(groups, id: \.emoji) { group in
                Text(group.emoji).font(.system(size: 12))
            }
            if total > 1 {
                Text("\(total)").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        // Filled, no outline, as the text bubbles' capsule.
        .background(Capsule().fill(Color(nsColor: NativeBubble.reactionFill)))
        .help("Chi ha reagito")
    }

    private var total: Int { reactions.count }

    private var groups: [(emoji: String, count: Int)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for ch in reactions {
            let e = String(ch)
            if counts[e] == nil { order.append(e) }
            counts[e, default: 0] += 1
        }
        return order.map { ($0, counts[$0]!) }
    }
}

/// "Go to this message", for the environment: always equal, so passing a
/// new one down does not redraw every bubble.
struct JumpAction: Equatable {
    let run: (String) -> Void
    static func == (a: JumpAction, b: JumpAction) -> Bool { true }
}

extension MessageBubble {
    /// An AppKit popover, so a row redrawn by the table does not close it.
    private var hasReactions: Bool { !message.reactions.isEmpty && !message.deleted }

    private var chips: some View {
        ReactionChipsRow(message: message, width: 220, model: model) { view, rect in
            WhoReacted.show(message, model: model, from: view, rect: rect)
        }
        .fixedSize()
    }

    func showWhoReacted() {
        // At the mouse, in the window: the SwiftUI anchor can sit in a
        // hosting view whose frame is not where the bubble is drawn.
        guard let view = NSApp.keyWindow?.contentView ?? reactionsAnchor.view?.window?.contentView else { return }
        WhoReacted.show(message, model: model, from: view)
    }
}

/// The NSView behind a SwiftUI view, to show AppKit popovers from it.
struct PopoverAnchor: NSViewRepresentable {
    final class Box {
        weak var view: NSView?
    }
    let box: Box
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

/// The full emoji picker for a reaction, in an AppKit popover on the bubble
/// (it stays open however the row is redrawn).
@MainActor
enum ReactionPicker {
    static func show(for message: ChatMessage, model: AppModel, from view: NSView) {
        guard view.window != nil else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: EmojiPicker { [weak popover] emoji in
            model.react(to: message, with: emoji)
            popover?.close()
        })
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }
}

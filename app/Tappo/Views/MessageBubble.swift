import SwiftUI

struct MessageBubble: View {
    let message: ChatMessage
    let isGroup: Bool
    let showSender: Bool
    let onReply: () -> Void

    @AppStorage(Prefs.textSize) private var textSize = 13.0

    var body: some View {
        VStack(alignment: message.fromMe ? .trailing : .leading, spacing: -4) {
            bubble
            if !message.reactions.isEmpty {
                Text(message.reactions)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Palette.incoming).shadow(radius: 1))
                    .padding(.horizontal, 8)
            }
        }
        // Bubbles hug their text, up to about 70% of the conversation width.
        .containerRelativeFrame(.horizontal, alignment: message.fromMe ? .trailing : .leading) { width, _ in
            width * 0.7
        }
        .frame(maxWidth: .infinity, alignment: message.fromMe ? .trailing : .leading)
        .padding(.top, showSender ? 6 : 0)
        .contextMenu {
            if !message.deleted {
                Button("Rispondi", action: onReply)
                if let text = message.text {
                    Button("Copia") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
            }
        }
    }

    private var bubble: some View {
        BubbleStack(spacing: 4) {
            if isGroup && showSender && !message.fromMe {
                Text(senderLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.tint(for: message.senderId))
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
            }
            if inlineMeta {
                // Time and ticks sit on the last line of the text when they fit:
                // an invisible copy of them reserves the room at the end.
                (Text(verbatim: message.text ?? "").font(.system(size: textSize))
                    + Text(verbatim: "  " + metaPlaceholder).font(.caption2).foregroundColor(.clear))
                    .overlay(alignment: .bottomTrailing) { meta.offset(y: 2) }
            } else {
                content
                meta.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(message.fromMe ? Palette.outgoing : Palette.incoming)
        )
        .textSelection(.enabled)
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

    private var inlineMeta: Bool {
        message.kind == .text && !message.deleted
    }

    private var meta: some View {
        HStack(spacing: 3) {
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
        (message.edited ? "modificato " : "") + Formatters.bubbleTime(message.timestamp)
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
            Text(verbatim: message.text ?? "")
                .font(.system(size: textSize))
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
        case .sent:
            Image(systemName: "checkmark").font(.caption2).foregroundStyle(.secondary)
        case .delivered:
            DoubleCheck().foregroundStyle(.secondary)
        case .read:
            DoubleCheck().foregroundStyle(Palette.readTicks)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").font(.caption2).foregroundStyle(.red)
        }
    }
}

private struct DoubleCheck: View {
    var body: some View {
        ZStack {
            Image(systemName: "checkmark").offset(x: -3)
            Image(systemName: "checkmark").offset(x: 2)
        }
        .font(.system(size: 9, weight: .semibold))
        .frame(width: 16)
        .accessibilityLabel("Consegnato")
    }
}

/// A leading-aligned column as wide as its widest child (within the offered
/// width), with every child offered that width: a quote box spans the bubble
/// without widening it past the message text.
private struct BubbleStack: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = columnWidth(proposal, subviews)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let total = heights.reduce(0, +) + spacing * CGFloat(max(subviews.count - 1, 0))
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

    private func columnWidth(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        let limit = proposal.width ?? .infinity
        // Ideal widths, ignoring children that only fill what they are given.
        let ideal = subviews.map { $0.sizeThatFits(ProposedViewSize(width: nil, height: nil)).width }
            .filter { $0.isFinite }
            .max() ?? 0
        return min(ideal, limit)
    }
}

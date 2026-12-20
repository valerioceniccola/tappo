import SwiftUI

struct MessageBubble: View {
    let message: ChatMessage
    let isGroup: Bool
    let showSender: Bool
    let onReply: () -> Void

    @AppStorage(Prefs.textSize) private var textSize = 13.0

    var body: some View {
        HStack {
            if message.fromMe { Spacer(minLength: 80) }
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
            if !message.fromMe { Spacer(minLength: 80) }
        }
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
        VStack(alignment: .leading, spacing: 4) {
            if isGroup && showSender && !message.fromMe {
                Text(message.senderName ?? message.senderId.split(separator: "@").first.map { "+\($0)" } ?? "")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.tint(for: message.senderId))
            }
            if let preview = message.replyPreview {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.accent).frame(width: 3)
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.15)))
            }
            content
            HStack(spacing: 3) {
                Spacer(minLength: 0)
                if message.edited && !message.deleted {
                    Text("modificato").font(.caption2).foregroundStyle(.secondary)
                }
                Text(Formatters.bubbleTime(message.timestamp))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if message.fromMe { StatusIcon(status: message.status) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(message.fromMe ? Palette.outgoing : Palette.incoming)
        )
        .frame(minWidth: 90, alignment: .leading)
        .textSelection(.enabled)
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

private struct StatusIcon: View {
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

import SwiftUI

/// Four or more photos or videos sent together, as one bubble with a 2×2
/// grid; "+N" on the last tile opens them all in the viewer.
struct AlbumView: View {
    @Environment(AppModel.self) private var model
    let messages: [ChatMessage]
    let isGroup: Bool
    let showSender: Bool

    private let gathering = false
    @State private var hovering = false
    @State private var pickerOpen = false

    static let tile: CGFloat = 136
    static let spacing: CGFloat = 3

    /// Runs of 4+ captionless photos and videos from one sender, each within
    /// two minutes of the previous: how WhatsApp groups an album.
    static func groupable(_ a: ChatMessage, after b: ChatMessage) -> Bool {
        a.senderId == b.senderId && a.fromMe == b.fromMe && abs(a.timestamp - b.timestamp) <= 120 && fits(a) && fits(b)
    }

    static func fits(_ m: ChatMessage) -> Bool {
        (m.kind == .image || (m.kind == .video && m.media?.isGif != true)) && !m.deleted
            && (m.text ?? "").isEmpty && m.replyPreview == nil && m.reactions.isEmpty && m.media != nil
    }

    private var last: ChatMessage { messages[messages.count - 1] }
    private var shown: [ChatMessage] { Array(messages.prefix(4)) }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if last.fromMe { actions }
            bubble
            if !last.fromMe { actions }
        }
        .frame(maxWidth: .infinity, alignment: last.fromMe ? .trailing : .leading)
        .onHover { inside in
            if inside { NotificationCenter.default.post(name: .bubbleHover, object: messages[0].id) }
            withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
        }
        // One bubble at a time, as the other bubbles.
        .onReceive(NotificationCenter.default.publisher(for: .bubbleHover)) { note in
            if hovering, note.object as? String != messages[0].id, !pickerOpen { hovering = false }
        }
    }

    /// React and reply, on the album's first photo, as on any bubble.
    private var actions: some View {
        ZStack {
            Color.clear.frame(width: NativeBubble.hoverWidth, height: 1)
            if hovering || pickerOpen {
                HoverActionsView(message: messages[0], model: model,
                                 onReply: { model.replyingTo = messages[0] },
                                 onPicker: { pickerOpen = $0 })
                    .transition(.opacity)
            }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isGroup && showSender && !last.fromMe {
                Text(NativeBubble.senderLabel(last))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.tint(for: last.senderId))
                    .padding(.horizontal, 4)
            }
            Grid(horizontalSpacing: Self.spacing, verticalSpacing: Self.spacing) {
                GridRow { tile(0); tile(1) }
                GridRow { tile(2); tile(3) }
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 3) {
                    Text(Formatters.bubbleTime(last.timestamp)).font(.caption2)
                    if last.fromMe { StatusIcon(status: last.status) }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.black.opacity(0.45), in: Capsule())
                .padding(6)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 12).fill(last.fromMe ? Palette.outgoing : Palette.incoming))
        // Right click anywhere on the album: the message menu, for the
        // photo under the mouse and for the whole album.
        .environment(\.messageMenu, { m in AnyView(menu(for: m)) })
        .contextMenu { menu(for: nil) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Album di \(messages.count) foto")
    }

    @ViewBuilder
    private func tile(_ index: Int) -> some View {
        if index < shown.count, let info = shown[index].media {
            VisualMediaView(message: shown[index], info: info, tile: CGSize(width: Self.tile, height: Self.tile))
                .overlay {
                    if index == 3 && messages.count > 4 {
                        ZStack {
                            Color.black.opacity(0.5)
                            if gathering {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("+\(messages.count - 4)").font(.system(size: 26, weight: .semibold)).foregroundStyle(.white)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                        .onTapGesture { openAll() }
                        .help("Apri tutte le \(messages.count) foto")
                    }
                }
        } else {
            Color.clear.frame(width: Self.tile, height: Self.tile)
        }
    }

    /// Reply, react, forward, star and delete; for one photo when given,
    /// else for the album (its last photo stands for it, as in WhatsApp).
    @ViewBuilder
    private func menu(for photo: ChatMessage?) -> some View {
        let m = photo ?? last
        Menu("Reagisci") {
            ForEach(MessageBubble.quickReactions, id: \.self) { emoji in
                Button(m.myReaction == emoji ? "\(emoji) ✓" : emoji) { model.react(to: m, with: emoji) }
            }
        }
        Button("Rispondi") { model.replyingTo = m }
        Button("Inoltra…") { model.forwarding = m }
        Button(m.starred ? "Rimuovi da importanti" : "Segna come importante") { model.star(m, !m.starred) }
        Divider()
        if photo != nil {
            Button("Elimina questa foto…", role: .destructive) {
                model.deletingAlong = []
                model.deleting = m
            }
        }
        Button("Elimina l'album…", role: .destructive) {
            model.deletingAlong = Array(messages.dropFirst())
            model.deleting = messages[0]
        }
    }

    /// The whole album in the viewer, from the first hidden photo.
    private func openAll() {
        model.openViewer(messages[min(4, messages.count - 1)], among: messages)
    }
}

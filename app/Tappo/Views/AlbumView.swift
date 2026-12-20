import SwiftUI

/// Four or more photos or videos sent together, as one bubble with a 2×2
/// grid; "+N" on the last tile opens them all in Quick Look.
struct AlbumView: View {
    @Environment(AppModel.self) private var model
    let messages: [ChatMessage]
    let isGroup: Bool
    let showSender: Bool

    @State private var gallery: [URL] = []
    @State private var current: URL?
    @State private var gathering = false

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
        .frame(maxWidth: .infinity, alignment: last.fromMe ? .trailing : .leading)
        .quickLookPreview($current, in: gallery)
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

    /// Downloads what is missing, then shows the whole album in Quick Look.
    private func openAll() {
        guard !gathering, let core = model.core else { return }
        gathering = true
        let refs = messages.map { ($0.chatId, $0.id, $0.media?.cachedPath) }
        Task {
            var urls: [URL] = []
            for (chatId, id, cached) in refs {
                if let cached, FileManager.default.fileExists(atPath: cached) {
                    urls.append(URL(fileURLWithPath: cached))
                } else if let path = await Background.download({ try? core.downloadMedia(chatId: chatId, messageId: id) }) {
                    urls.append(URL(fileURLWithPath: path))
                }
            }
            gathering = false
            gallery = urls
            current = urls.first
        }
    }
}

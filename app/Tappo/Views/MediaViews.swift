import AVFoundation
import AppKit
import ImageIO
import QuickLook
import SwiftUI

/// Downsampled images, only for what is on screen (or was a moment ago).
/// Decoding at display size keeps a 12-megapixel photo at a few hundred KB.
enum ImageLoader {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 40
        c.totalCostLimit = 40 * 1_048_576
        return c
    }()

    static func cached(_ path: String, maxPixel: CGFloat) -> NSImage? {
        cache.object(forKey: key(path, maxPixel))
    }

    static func load(_ path: String, maxPixel: CGFloat) async -> NSImage? {
        if let hit = cached(path, maxPixel: maxPixel) { return hit }
        let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            let url = URL(fileURLWithPath: path) as CFURL
            guard let source = CGImageSourceCreateWithURL(url, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let image {
            let cost = Int(image.size.width * image.size.height * 4)
            cache.setObject(image, forKey: key(path, maxPixel), cost: cost)
        }
        return image
    }

    static func thumbnail(_ data: Data?) -> NSImage? {
        guard let data, !data.isEmpty else { return nil }
        return NSImage(data: data)
    }

    private static func key(_ path: String, _ px: CGFloat) -> NSString {
        "\(Int(px))|\(path)" as NSString
    }
}

/// Fetches a message's file through the core, off the main thread.
@MainActor
final class MediaFetcher: ObservableObject {
    @Published var path: String?
    @Published var failed = false
    @Published var loading = false

    func fetch(_ model: AppModel, _ message: ChatMessage) async -> String? {
        if let path { return path }
        if let cached = message.media?.cachedPath {
            path = cached
            return cached
        }
        guard !loading, let core = model.core else { return nil }
        loading = true
        failed = false
        let chatId = message.chatId
        let id = message.id
        let result = await Task.detached(priority: .userInitiated) { () -> String? in
            try? core.downloadMedia(chatId: chatId, messageId: id)
        }.value
        loading = false
        path = result
        failed = result == nil
        return result
    }
}

/// Photo, sticker, GIF or video inside a bubble.
struct VisualMediaView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let info: MediaInfo

    @StateObject private var fetcher = MediaFetcher()
    @State private var image: NSImage?
    @State private var preview: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState

    private var isSticker: Bool { message.kind == .sticker }
    private var isVideo: Bool { message.kind == .video }

    var body: some View {
        let size = displaySize
        ZStack {
            if info.isGif, let path = fetcher.path, !reduceMotion {
                LoopingVideo(url: URL(fileURLWithPath: path), playing: activeState != .inactive)
            } else if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: isSticker ? .fit : .fill)
            } else if let thumb = ImageLoader.thumbnail(info.thumbnail) {
                Image(nsImage: thumb).resizable().aspectRatio(contentMode: isSticker ? .fit : .fill)
                    .blur(radius: isSticker ? 0 : 6)
            } else {
                Rectangle().fill(Color.secondary.opacity(0.15))
            }
            overlay
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: isSticker ? 0 : 8))
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .task(id: message.id) { await loadInline() }
        .quickLookPreview($preview)
        .contextMenu {
            Button("Apri") { open() }
            Button("Salva nei Download") { Task { await saveToDownloads() } }
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if fetcher.failed {
            Label("Media non più disponibile, aprilo sul telefono", systemImage: "exclamationmark.icloud")
                .font(.caption)
                .padding(6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
        } else if fetcher.loading {
            ProgressView().controlSize(.small)
        } else if isVideo && !info.isGif {
            ZStack(alignment: .bottomLeading) {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if info.durationSecs > 0 {
                    Text(Self.duration(info.durationSecs))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(4)
                        .shadow(radius: 2)
                }
            }
        } else if info.isGif && (reduceMotion || fetcher.path == nil) {
            Text("GIF")
                .font(.caption.weight(.bold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.black.opacity(0.5), in: Capsule())
                .foregroundStyle(.white)
        }
    }

    /// Photos, stickers and GIFs come in by themselves; videos wait for a click.
    private func loadInline() async {
        if isVideo && !info.isGif {
            // Use the poster frame only; the video downloads when opened.
            return
        }
        guard let path = await fetcher.fetch(model, message) else { return }
        if !info.isGif || reduceMotion {
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            image = await ImageLoader.load(path, maxPixel: max(displaySize.width, displaySize.height) * scale)
        }
    }

    private func open() {
        Task {
            guard let path = await fetcher.fetch(model, message) else { return }
            preview = URL(fileURLWithPath: path)
        }
    }

    private func saveToDownloads() async {
        guard let path = await fetcher.fetch(model, message) else { return }
        MediaActions.saveToDownloads(path: path, suggestedName: info.fileName)
    }

    /// Fits the media in 280×320 keeping its proportions.
    private var displaySize: CGSize {
        let maxW: CGFloat = isSticker ? 160 : 280
        let maxH: CGFloat = isSticker ? 160 : 320
        let w = CGFloat(info.width), h = CGFloat(info.height)
        guard w > 0, h > 0 else { return CGSize(width: maxW, height: isSticker ? maxH : 200) }
        let scale = min(maxW / w, maxH / h)
        return CGSize(width: max(80, w * scale), height: max(60, h * scale))
    }

    static func duration(_ secs: UInt32) -> String {
        String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

/// A row for documents and audio files: icon, name, size; click to open.
struct FileMediaView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let info: MediaInfo

    @StateObject private var fetcher = MediaFetcher()

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
                if fetcher.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Palette.accent)
                }
            }
            .frame(width: 38, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(2).font(.system(size: 13, weight: .medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.12)))
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .contextMenu {
            Button("Apri") { open() }
            Button("Salva nei Download") {
                Task {
                    if let path = await fetcher.fetch(model, message) {
                        MediaActions.saveToDownloads(path: path, suggestedName: info.fileName)
                    }
                }
            }
        }
        .frame(minWidth: 220)
    }

    private var title: String {
        switch message.kind {
        case .voice: "Messaggio vocale"
        case .audio: info.fileName ?? "Audio"
        default: info.fileName ?? message.text ?? "Documento"
        }
    }

    private var subtitle: String {
        if fetcher.failed { return "Non più disponibile, aprilo sul telefono" }
        var parts: [String] = []
        if info.durationSecs > 0 { parts.append(VisualMediaView.duration(info.durationSecs)) }
        if info.fileSize > 0 { parts.append(ByteCountFormatter.string(fromByteCount: Int64(info.fileSize), countStyle: .file)) }
        if let ext = info.fileName.map({ ($0 as NSString).pathExtension.uppercased() }), !ext.isEmpty { parts.append(ext) }
        return parts.joined(separator: " · ")
    }

    private var icon: String {
        switch message.kind {
        case .voice: "waveform"
        case .audio: "music.note"
        default: "doc.fill"
        }
    }

    private func open() {
        Task {
            guard let path = await fetcher.fetch(model, message) else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }
}

/// WhatsApp's link card: thumbnail, title, description, domain.
struct LinkPreviewCard: View {
    let preview: LinkPreview

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if let thumb = ImageLoader.thumbnail(preview.thumbnail) {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 2) {
                if let title = preview.title {
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                }
                if let description = preview.description {
                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Text(domain).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.15)))
        .contentShape(Rectangle())
        .onTapGesture {
            if let url = url { NSWorkspace.shared.open(url) }
        }
    }

    private var url: URL? {
        let raw = preview.url.hasPrefix("http") ? preview.url : "https://" + preview.url
        return URL(string: raw)
    }

    private var domain: String {
        url?.host() ?? preview.url
    }
}

/// A silent, looping video (WhatsApp GIFs), playing only while shown.
struct LoopingVideo: NSViewRepresentable {
    let url: URL
    let playing: Bool

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.load(url)
        return view
    }

    func updateNSView(_ view: PlayerView, context: Context) {
        if playing { view.player.play() } else { view.player.pause() }
    }

    static func dismantleNSView(_ view: PlayerView, coordinator: ()) {
        view.player.pause()
        view.player.removeAllItems()
    }

    final class PlayerView: NSView {
        let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            let layer = AVPlayerLayer(player: player)
            layer.videoGravity = .resizeAspectFill
            self.layer = layer
            player.isMuted = true
        }

        required init?(coder: NSCoder) { fatalError() }

        func load(_ url: URL) {
            let item = AVPlayerItem(url: url)
            looper = AVPlayerLooper(player: player, templateItem: item)
            player.play()
        }
    }
}

enum MediaActions {
    /// Copies a cached file to ~/Downloads: the only way media stays for good.
    static func saveToDownloads(path: String, suggestedName: String?) {
        let fm = FileManager.default
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let source = URL(fileURLWithPath: path)
        let base = suggestedName ?? "Tappo-\(source.deletingPathExtension().lastPathComponent).\(source.pathExtension)"
        var target = downloads.appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: target.path) {
            let stem = (base as NSString).deletingPathExtension
            let ext = (base as NSString).pathExtension
            target = downloads.appendingPathComponent("\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        do {
            try fm.copyItem(at: source, to: target)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch {
            NSSound.beep()
        }
    }
}

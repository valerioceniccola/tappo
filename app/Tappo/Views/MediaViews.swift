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
        let cg = await Background.decode { () -> CGImage? in
            let url = URL(fileURLWithPath: path) as CFURL
            guard let source = CGImageSourceCreateWithURL(url, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        let image = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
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

/// Blocking work (downloads, decoding) on its own threads, a few at a
/// time: never on Swift's shared pool, where a dozen photos downloading
/// at once would stall every other task in the app.
enum Background {
    private static let downloads: OperationQueue = {
        let q = OperationQueue()
        q.name = "tappo.downloads"
        q.maxConcurrentOperationCount = 6
        q.qualityOfService = .userInitiated
        return q
    }()
    private static let decoding: OperationQueue = {
        let q = OperationQueue()
        q.name = "tappo.decoding"
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()

    static func download<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await run(on: downloads, work)
    }

    static func decode<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await run(on: decoding, work)
    }

    private static func run<T: Sendable>(on queue: OperationQueue, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            queue.addOperation { done.resume(returning: work()) }
        }
    }
}

/// Fetches a message's file through the core, off the main thread.
@MainActor
final class MediaFetcher: ObservableObject {
    enum Failure {
        /// WhatsApp's servers dropped the file: the next try asks the phone.
        case expired
        /// Asked the phone too, or something else went wrong.
        case unavailable
    }

    @Published var path: String?
    @Published var failure: Failure?
    @Published var loading = false
    var failed: Bool { failure != nil }

    /// The file, downloading it if needed. After an `expired` failure this
    /// asks the sender's phone to upload it again (only on a click).
    func fetch(_ model: AppModel, _ message: ChatMessage) async -> String? {
        if let path { return path }
        if let cached = message.media?.cachedPath, FileManager.default.fileExists(atPath: cached) {
            path = cached
            return cached
        }
        guard !loading, let core = model.core else { return nil }
        loading = true
        defer { loading = false }
        let reupload = failure == .expired
        failure = nil
        // Right after launch: wait for the connection rather than fail.
        for _ in 0..<120 where model.connection != .connected {
            try? await Task.sleep(for: .milliseconds(500))
        }
        let chatId = message.chatId, id = message.id
        for attempt in 0..<2 {
            let result = await Background.download { () -> Result<String, CoreError> in
                do {
                    return .success(reupload
                        ? try core.redownloadMedia(chatId: chatId, messageId: id)
                        : try core.downloadMedia(chatId: chatId, messageId: id))
                } catch let error as CoreError {
                    return .failure(error)
                } catch {
                    return .failure(.MediaUnavailable("\(error)"))
                }
            }
            switch result {
            case .success(let found):
                path = found
                return found
            case .failure(.NotConnected) where attempt == 0:
                try? await Task.sleep(for: .seconds(3))
            case .failure(.MediaExpired):
                failure = reupload ? .unavailable : .expired
                return nil
            case .failure:
                failure = .unavailable
                return nil
            }
        }
        failure = .unavailable
        return nil
    }
}

/// Photo, sticker, GIF or video inside a bubble.
struct VisualMediaView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let info: MediaInfo
    /// A square tile in an album instead of the media's own proportions.
    var tile: CGSize? = nil
    /// Rounder when the media stands alone, without a bubble around it.
    var cornerRadius: CGFloat = 8

    @StateObject private var fetcher = MediaFetcher()
    @State private var image: NSImage?
    @State private var preview: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.messageMenu) private var messageMenu

    private var isSticker: Bool { message.kind == .sticker }
    private var isVideo: Bool { message.kind == .video }

    var body: some View {
        let size = displaySize
        ZStack {
            if info.isGif, let path = fetcher.path, !reduceMotion {
                // The poster under it until the first frame is up.
                if let thumb = ImageLoader.thumbnail(info.thumbnail) {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                }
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
        .clipShape(RoundedRectangle(cornerRadius: isSticker ? 0 : cornerRadius))
        .contentShape(Rectangle())
        .onTapGesture { open() }
        .task(id: message.id) { await loadInline() }
        .quickLookPreview($preview)
        .contextMenu {
            Button("Apri") { open() }
            Button("Salva nei Download") { Task { await saveToDownloads() } }
            // The message's own menu too (reply, react, delete…): a right
            // click on the photo used to offer only the two above.
            if let messageMenu {
                Divider()
                messageMenu(message)
            }
        }
    }

    @ViewBuilder
    private var overlay: some View {
        if fetcher.failure == .expired {
            Button { retry() } label: {
                Label("Scarica", systemImage: "arrow.down.circle.fill")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("WhatsApp non ha più il file: lo chiedo al telefono di chi l'ha mandato")
        } else if fetcher.failure == .unavailable {
            Button { retry() } label: {
                Label("Non disponibile, riprova", systemImage: "arrow.clockwise")
                    .font(.caption)
                    .padding(6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .padding(6)
            .help("Se non arriva, aprilo sul telefono")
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
        await show(path)
    }

    private func show(_ path: String) async {
        if !info.isGif || reduceMotion {
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            image = await ImageLoader.load(path, maxPixel: max(displaySize.width, displaySize.height) * scale)
        }
    }

    private func retry() {
        Task {
            guard let path = await fetcher.fetch(model, message) else { return }
            await show(path)
        }
    }

    private func open() {
        if fetcher.failed { return retry() }
        if isSticker {
            Task {
                guard let path = await fetcher.fetch(model, message) else { return }
                preview = URL(fileURLWithPath: path)
            }
            return
        }
        model.openViewer(message)
    }

    private func saveToDownloads() async {
        guard let path = await fetcher.fetch(model, message) else { return }
        MediaActions.saveToDownloads(path: path, suggestedName: info.fileName)
    }

    /// Fits the media in 280×320 keeping its proportions.
    private var displaySize: CGSize {
        if let tile { return tile }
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

/// A row for documents: icon, name, size; a click previews it in Tappo
/// (Quick Look), "Apri con l'app predefinita" hands it to another app.
struct FileMediaView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let info: MediaInfo

    @StateObject private var fetcher = MediaFetcher()
    @State private var preview: URL?

    /// Audio sent as a file (an .ogg, .mp3, .m4a…) plays in the bubble too.
    static func isAudio(_ info: MediaInfo) -> Bool {
        if info.mimetype?.hasPrefix("audio/") == true { return true }
        let ext = (info.fileName as NSString?)?.pathExtension.lowercased() ?? ""
        return ["ogg", "opus", "oga", "mp3", "m4a", "aac", "wav", "aiff", "caf", "flac"].contains(ext)
    }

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
        .quickLookPreview($preview)
        .contextMenu {
            Button("Apri") { open() }
            Button("Apri con l'app predefinita") {
                Task {
                    if let path = await fetcher.fetch(model, message) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                }
            }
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
        if fetcher.failure == .expired { return "Clic per scaricarlo di nuovo dal telefono di chi l'ha mandato" }
        if fetcher.failed { return "Non disponibile: clic per riprovare, o aprilo sul telefono" }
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
            preview = URL(fileURLWithPath: path)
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
            } else if preview.title == nil {
                Image(systemName: "link").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(preview.title ?? domain).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                if let description = preview.description {
                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if preview.title != nil {
                    Text(domain).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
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
        guard let host = url?.host() else { return preview.url }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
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
        view.wanted = playing
    }

    static func dismantleNSView(_ view: PlayerView, coordinator: ()) {
        view.player.pause()
        view.player.removeAllItems()
    }

    final class PlayerView: NSView {
        let player = AVQueuePlayer()
        private var looper: AVPlayerLooper?
        /// Plays when wanted and on screen: a chat kept hidden in the
        /// background does not keep its GIFs running.
        var wanted = true { didSet { apply() } }

        private func apply() {
            if wanted && !isHiddenOrHasHiddenAncestor && window != nil { player.play() } else { player.pause() }
        }

        override func viewDidHide() { super.viewDidHide(); apply() }
        override func viewDidUnhide() { super.viewDidUnhide(); apply() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }

        override init(frame: NSRect) {
            super.init(frame: frame)
            // The player layer is the view's own backing layer: set after
            // wantsLayer it was not always drawn, and the GIF stayed an
            // empty grey box.
            wantsLayer = true
            player.isMuted = true
        }

        override func makeBackingLayer() -> CALayer {
            let layer = AVPlayerLayer(player: player)
            layer.videoGravity = .resizeAspectFill
            return layer
        }

        required init?(coder: NSCoder) { fatalError() }

        func load(_ url: URL) {
            let item = AVPlayerItem(url: url)
            looper = AVPlayerLooper(player: player, templateItem: item)
            apply()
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

/// Plays one voice note or audio file at a time, inside the app.
@MainActor
final class AudioCenter: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = AudioCenter()

    @Published private(set) var currentId: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    /// Playback speed, remembered across notes and launches.
    @Published var rate: Float = UserDefaults.standard.object(forKey: "audio.rate") as? Float ?? 1 {
        didSet {
            player?.rate = rate
            UserDefaults.standard.set(rate, forKey: "audio.rate")
        }
    }
    /// The message whose audio just ended, to move on to the next voice note.
    @Published private(set) var finishedId: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(id: String, path: String) {
        if currentId == id, let player {
            if player.isPlaying { player.pause() } else { player.play() }
            isPlaying = player.isPlaying
            return
        }
        stop()
        // Decoded to plain PCM first, as ZapFast decodes into a buffer: on
        // the Ogg Opus file itself AVAudioPlayer moved its clock on a seek
        // but the sound went on from where it was.
        var made: AVAudioPlayer?
        if let decoded = Self.decoded(path) {
            self.decodedFile = decoded
            made = try? AVAudioPlayer(contentsOf: decoded)
        }
        if made?.prepareToPlay() != true {
            made = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            _ = made?.prepareToPlay()
        }
        guard let p = made else {
            NSSound.beep()
            return
        }
        p.enableRate = true
        p.rate = rate
        p.delegate = self
        p.play()
        // Kept here: a player nobody holds stops at once.
        self.player = p
        currentId = id
        duration = p.duration
        isPlaying = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// Moves the sound itself; the view then reads the position back from
    /// the player, its only source of truth.
    func seek(to fraction: Double) {
        guard let player else { return }
        let wasPlaying = player.isPlaying
        player.currentTime = max(0, min(1, fraction)) * player.duration
        if wasPlaying { player.play() }
        tick()
    }

    func cycleRate() {
        rate = rate == 1 ? 1.5 : rate == 1.5 ? 2 : 1
    }

    /// The decoded copy of the note playing, if it needed one.
    private var decodedFile: URL?

    /// The note as plain PCM in a temporary file.
    private static func decoded(_ path: String) -> URL? {
        guard let input = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)),
              (try? input.read(into: buffer)) != nil else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("tappo-voice-\(UUID().uuidString).caf")
        do {
            let file = try AVAudioFile(forWriting: out, settings: input.processingFormat.settings)
            try file.write(from: buffer)
        } catch {
            return nil
        }
        return out
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        if let decodedFile { try? FileManager.default.removeItem(at: decodedFile) }
        decodedFile = nil
        currentId = nil
        isPlaying = false
        elapsed = 0
    }

    private func tick() {
        guard let player else { return }
        elapsed = player.currentTime
        isPlaying = player.isPlaying
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            let id = self.currentId
            self.stop()
            self.finishedId = id
        }
    }
}

/// A voice note (or audio file) with an inline player: play/pause,
/// waveform or progress bar you can click to seek, time, speed.
struct AudioMessageView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let info: MediaInfo

    @StateObject private var fetcher = MediaFetcher()
    @ObservedObject private var center = AudioCenter.shared

    private var isCurrent: Bool { center.currentId == message.id }

    @State private var hovering = false

    /// Like Messages and WhatsApp: a white play button, the waveform over
    /// the whole width, under it on the left the duration (the elapsed time
    /// while playing) and the speed; the bubble's time sits bottom right.
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                Button(action: play) {
                    ZStack {
                        Circle().fill(Color.white)
                        if fetcher.loading {
                            // Light scheme: the dark-mode spinner was white on the white circle.
                            ProgressView().controlSize(.small).environment(\.colorScheme, .light)
                        } else {
                            Image(systemName: isCurrent && center.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(bubbleColor)
                                .offset(x: isCurrent && center.isPlaying ? 0 : 1.5)
                        }
                    }
                    .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCurrent && center.isPlaying ? "Pausa" : "Riproduci")

                VStack(alignment: .leading, spacing: 1) {
                    // The speed inside the bubble, right of the waveform and
                    // as tall as its middle; its room is always kept, so the
                    // bubble keeps its width at 1×, 1,5× and 2×.
                    HStack(alignment: .center, spacing: 6) {
                        GeometryReader { geo in
                            waveform
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                    if isCurrent { center.seek(to: value.location.x / geo.size.width) }
                                })
                        }
                        .frame(width: Self.waveWidth, height: 16)
                        speedButton
                            .opacity(isCurrent || hovering ? 1 : 0)
                            .allowsHitTesting(isCurrent || hovering)
                    }
                    Text(timeLabel)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(height: 15)
                }
            }
            if fetcher.failure == .expired {
                Text("Premi ▶ per riscaricarlo").font(.caption2).foregroundStyle(.secondary)
                    .help("WhatsApp non ha più il file: lo chiedo al telefono di chi l'ha mandato")
            } else if fetcher.failed {
                Text("Non disponibile, premi ▶ per riprovare").font(.caption2).foregroundStyle(.secondary)
            }
        }
        // As wide as play and waveform: a wider fixed frame centered them,
        // leaving empty room on both sides of the bubble.
        .fixedSize()
        .onHover { hovering = $0 }
    }

    private var bubbleColor: Color { message.fromMe ? Palette.outgoing : Palette.incoming }

    /// 1×, 1,5×, 2×: a click goes to the next speed, the menu picks one.
    /// The choice holds for every note, like WhatsApp.
    private var speedButton: some View {
        Button { center.cycleRate() } label: {
            Text(rateLabel)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.secondary.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .help("Velocità di riproduzione")
        .accessibilityLabel("Velocità \(rateLabel)")
        .contextMenu {
            ForEach([Float(1), 1.5, 2], id: \.self) { r in
                Button(r == 1 ? "1×" : r == 1.5 ? "1,5×" : "2×") { center.rate = r }
            }
        }
    }

    private var progress: Double {
        guard isCurrent, center.duration > 0 else { return 0 }
        return center.elapsed / center.duration
    }

    /// As in Telegram (Valerio's screenshot): thin bars standing on one
    /// baseline, up to 13 pt, the quiet parts as dots; light, and solid
    /// where already heard.
    @ViewBuilder
    private var waveform: some View {
        let bars = info.waveform.flatMap { $0.isEmpty ? nil : Self.resample($0, to: Self.barCount) }
            ?? Self.standIn(message.id, count: Self.barCount)
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(bars.enumerated()), id: \.offset) { index, value in
                let played = Double(index) / Double(bars.count) < progress
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.primary.opacity(played ? 0.95 : 0.45))
                    .frame(width: 2, height: max(2, (13 * value).rounded()))
            }
        }
        .frame(width: Self.waveWidth, height: 16, alignment: .bottomLeading)
    }

    /// 30 bars: the speed capsule sits on their line, in the room 8 more took.
    static let barCount = 30
    static let waveWidth: CGFloat = CGFloat(barCount) * 4 - 2

    /// Bars for notes that came without a waveform: steady per message, so
    /// they look like a voice note and do not change between redraws.
    static func standIn(_ id: String, count: Int) -> [CGFloat] {
        var seed = UInt64(truncatingIfNeeded: id.utf8.reduce(5381) { ($0 << 5) &+ $0 &+ Int($1) })
        return (0..<count).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let r = CGFloat((seed >> 33) % 1000) / 1000
            return r < 0.3 ? 0.1 : 0.3 + r * 0.7
        }
    }

    /// Averages the 64 samples into `count` bars, 0…1, scaled to the loudest.
    static func resample(_ samples: Data, to count: Int) -> [CGFloat] {
        let values = samples.map { CGFloat(min($0, 100)) / 100 }
        let peak = max(values.max() ?? 1, 0.01)
        return (0..<count).map { i in
            let start = i * values.count / count
            let end = max(start + 1, (i + 1) * values.count / count)
            let slice = values[start..<min(end, values.count)]
            let mean = slice.reduce(0, +) / CGFloat(max(slice.count, 1))
            // Telegram keeps the contrast: quiet stretches fall to dots.
            let v = mean / peak
            return v < 0.18 ? 0.1 : min(1, v * 1.1)
        }
    }

    private var timeLabel: String {
        if isCurrent { return VisualMediaView.duration(UInt32(center.elapsed)) }
        return VisualMediaView.duration(info.durationSecs)
    }

    private var rateLabel: String {
        center.rate == 1 ? "1×" : center.rate == 1.5 ? "1,5×" : "2×"
    }

    private func play() {
        Task {
            guard let path = await fetcher.fetch(model, message) else { return }
            let wasStarted = isCurrent
            center.toggle(id: message.id, path: path)
            if !wasStarted && !message.fromMe {
                let core = model.core
                let chatId = message.chatId, id = message.id
                DispatchQueue.global(qos: .utility).async { core?.markPlayed(chatId: chatId, messageId: id) }
            }
        }
    }

    /// Starts this voice note (used to move on from the previous one).
    static func autoplay(_ model: AppModel, _ message: ChatMessage) {
        guard let core = model.core else { return }
        let chatId = message.chatId, id = message.id, fromMe = message.fromMe
        Task {
            let path = await Background.download { try? core.downloadMedia(chatId: chatId, messageId: id) }
            guard let path else { return }
            AudioCenter.shared.toggle(id: id, path: path)
            if !fromMe {
                DispatchQueue.global(qos: .utility).async { core.markPlayed(chatId: chatId, messageId: id) }
            }
        }
    }
}

/// The message menu a photo adds to its own right-click menu: set by the
/// bubble or the album around it.
private struct MessageMenuKey: EnvironmentKey {
    static let defaultValue: ((ChatMessage) -> AnyView)? = nil
}

extension EnvironmentValues {
    var messageMenu: ((ChatMessage) -> AnyView)? {
        get { self[MessageMenuKey.self] }
        set { self[MessageMenuKey.self] = newValue }
    }
}

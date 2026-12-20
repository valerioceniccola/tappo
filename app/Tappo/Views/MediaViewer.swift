import AVKit
import SwiftUI

/// What the in-app viewer shows: the media of a chat (or of an album), and
/// which one is open.
struct ViewerRequest: Identifiable {
    let id = UUID()
    let items: [ChatMessage]
    let index: Int
}

extension AppModel {
    /// Opens `message` in the viewer, among `items` or else among the
    /// photos and videos of its chat, oldest first.
    func openViewer(_ message: ChatMessage, among items: [ChatMessage]? = nil) {
        var list = items ?? {
            let recent = (try? core?.messages(chatId: message.chatId, beforeTimestamp: nil, limit: 400)) ?? []
            return recent.filter(MediaViewer.shows)
        }()
        if !list.contains(where: { $0.id == message.id }) {
            list.append(message)
            list.sort { $0.timestamp < $1.timestamp }
        }
        let index = list.firstIndex { $0.id == message.id } ?? 0
        viewer = ViewerRequest(items: list, index: index)
    }
}

/// Photos and videos inside Tappo, over the window: zoom, play, move to the
/// next or previous one, save. Nothing opens in another app.
struct MediaViewer: View {
    @Environment(AppModel.self) private var model
    let request: ViewerRequest

    @State private var index: Int
    @State private var path: String?
    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    init(request: ViewerRequest) {
        self.request = request
        _index = State(initialValue: request.index)
    }

    static func shows(_ m: ChatMessage) -> Bool {
        (m.kind == .image || m.kind == .video) && !m.deleted && m.media != nil
    }

    private var current: ChatMessage { request.items[index] }
    private var isVideo: Bool { current.kind == .video }

    var body: some View {
        ZStack {
            Color.black.opacity(0.95)
                .contentShape(Rectangle())
            content
                .padding(.horizontal, 70)
                .padding(.top, 64)
                .padding(.bottom, current.text?.isEmpty == false ? 70 : 24)
            VStack(spacing: 0) {
                topBar
                Spacer()
                if let caption = current.text, !caption.isEmpty {
                    Text(caption)
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 80)
                        .padding(.bottom, 20)
                }
            }
            HStack {
                arrow("chevron.left", enabled: index > 0) { move(-1) }
                Spacer()
                arrow("chevron.right", enabled: index < request.items.count - 1) { move(1) }
            }
            .padding(.horizontal, 16)
        }
        .background(KeyCatcher { key in
            switch key {
            case .escape: close()
            case .left: move(-1)
            case .right: move(1)
            case .space: togglePlay()
            }
        })
        .task(id: current.id) { await load() }
        .onDisappear { player?.pause() }
        .transition(.opacity)
    }

    @ViewBuilder
    private var content: some View {
        if isVideo, let player {
            // AppKit's player, not SwiftUI's VideoPlayer: on this macOS
            // SwiftUI's crashed the app as it was first built.
            PlayerView(player: player)
        } else if !isVideo, let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(MagnifyGesture()
                    .onChanged { scale = min(6, max(1, baseScale * $0.magnification)) }
                    .onEnded { _ in baseScale = scale; if scale == 1 { resetZoom() } })
                .simultaneousGesture(DragGesture()
                    .onChanged { value in
                        guard scale > 1 else { return }
                        offset = CGSize(width: baseOffset.width + value.translation.width,
                                        height: baseOffset.height + value.translation.height)
                    }
                    .onEnded { _ in baseOffset = offset })
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        if scale > 1 { resetZoom() } else { scale = 2.5; baseScale = 2.5 }
                    }
                }
        } else if failed {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text("Non riesco a scaricarlo.")
                Button("Riprova") { Task { await load() } }
            }
            .foregroundStyle(.white)
        } else {
            ZStack {
                if let thumb = ImageLoader.thumbnail(current.media?.thumbnail) {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fit).blur(radius: 12)
                }
                ProgressView().controlSize(.large)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(senderName).font(.headline)
                Text(Date(timeIntervalSince1970: TimeInterval(current.timestamp))
                    .formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Locale(identifier: "it_IT"))))
                    .font(.caption)
                    .opacity(0.7)
            }
            Spacer()
            if request.items.count > 1 {
                Text("\(index + 1) di \(request.items.count)").font(.callout).opacity(0.7)
            }
            barButton("square.and.arrow.down", "Salva nei Download") {
                if let path { MediaActions.saveToDownloads(path: path, suggestedName: current.media?.fileName) }
            }
            .disabled(path == nil)
            barButton("arrowshape.turn.up.right", "Inoltra…") {
                let m = current
                close()
                model.forwarding = m
            }
            barButton("xmark", "Chiudi (Esc)") { close() }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.black.opacity(0.35))
    }

    private var senderName: String {
        if current.fromMe { return "Tu" }
        if let name = current.senderName, !name.isEmpty { return name }
        return model.chats.first { $0.id == current.chatId }?.title ?? NativeBubble.senderLabel(current)
    }

    private func barButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func arrow(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
        .accessibilityLabel(symbol == "chevron.left" ? "Precedente" : "Successiva")
    }

    private func resetZoom() {
        scale = 1; baseScale = 1; offset = .zero; baseOffset = .zero
    }

    private func move(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < request.items.count else { return }
        player?.pause()
        player = nil
        image = nil
        path = nil
        failed = false
        resetZoom()
        index = next
    }

    private func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .playing { player.pause() } else { player.play() }
    }

    private func close() {
        player?.pause()
        withAnimation(.easeOut(duration: 0.15)) { model.viewer = nil }
    }

    private func load() async {
        failed = false
        let m = current
        var file = m.media?.cachedPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        if file == nil, let core = model.core {
            let chatId = m.chatId, id = m.id
            file = await Background.download { try? core.downloadMedia(chatId: chatId, messageId: id) }
        }
        guard m.id == current.id else { return }
        guard let file else { failed = true; return }
        path = file
        if m.kind == .video {
            let p = AVPlayer(url: URL(fileURLWithPath: file))
            if m.media?.isGif == true {
                p.isMuted = true
                p.actionAtItemEnd = .none
                NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { _ in
                    p.seek(to: .zero); p.play()
                }
            }
            player = p
            p.play()
        } else {
            // Sharp on a Retina screen without decoding a huge original whole.
            let loaded = await ImageLoader.load(file, maxPixel: 3200)
            guard m.id == current.id else { return }
            if let loaded { image = loaded } else { failed = true }
        }
    }
}

/// Takes the keyboard while the viewer is open: Esc, arrows, space.
private struct KeyCatcher: NSViewRepresentable {
    enum Key { case escape, left, right, space }
    let onKey: (Key) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onKey = onKey
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) { view.onKey = onKey }

    final class CatcherView: NSView {
        var onKey: (Key) -> Void = { _ in }
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 53: onKey(.escape)
            case 123: onKey(.left)
            case 124: onKey(.right)
            case 49: onKey(.space)
            default: super.keyDown(with: event)
            }
        }
    }
}

/// The system's video player view with its controls, wrapped for SwiftUI.
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

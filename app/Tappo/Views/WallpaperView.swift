import AppKit
import SwiftUI

/// The picture behind a conversation: none, the local pattern (if this
/// build has one) or an image the user picked, dimmed so bubbles stay
/// readable. One decoded, screen-sized copy is kept, shared by every chat.
enum Wallpaper {
    enum Kind: String, CaseIterable, Identifiable {
        case none, pattern, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "Nessuno"
            case .pattern: "Motivo"
            case .custom: "Immagine personalizzata"
            }
        }
    }

    /// A pattern bundled from LocalAssets (not part of the repository).
    static var patternURL: URL? { Bundle.main.url(forResource: "ChatPattern", withExtension: "png") }

    static var customURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Tappo/wallpaper.jpg")
    }

    @MainActor private static var cache: (url: URL, date: Date?, image: NSImage)?

    @MainActor
    static func image(for kind: Kind) -> NSImage? {
        let url: URL?
        switch kind {
        case .none: url = nil
        case .pattern: url = patternURL
        case .custom: url = customURL
        }
        guard let url else { return nil }
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let cache, cache.url == url, cache.date == date { return cache.image }
        let maxSide = (NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 2560)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: kind == .pattern ? 1024 : maxSide,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
        cache = (url, date, image)
        return image
    }

    /// Copies a picked image into Tappo's folder, re-encoded and screen-sized.
    @MainActor
    static func importImage(from url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 3200,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary),
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return false }
        try? FileManager.default.createDirectory(at: customURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: customURL, options: .atomic)) != nil
    }
}

struct WallpaperView: View {
    @AppStorage(Prefs.wallpaper) private var kind = Wallpaper.patternURL != nil ? Wallpaper.Kind.pattern : .none
    @AppStorage(Prefs.wallpaperDim) private var dim = 0.55
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Palette.conversationBackground
            if let image = Wallpaper.image(for: kind) {
                if kind == .pattern {
                    Rectangle().fill(ImagePaint(image: Image(nsImage: image), scale: 1))
                        .opacity(scheme == .dark ? 0.9 : 1)
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                }
                (scheme == .dark ? Color.black : Color.white).opacity(dim)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

struct WallpaperSettings: View {
    @AppStorage(Prefs.wallpaper) private var kind = Wallpaper.patternURL != nil ? Wallpaper.Kind.pattern : .none
    @AppStorage(Prefs.wallpaperDim) private var dim = 0.55
    @State private var failed = false

    private var kinds: [Wallpaper.Kind] {
        Wallpaper.Kind.allCases.filter { $0 != .pattern || Wallpaper.patternURL != nil }
    }

    var body: some View {
        Picker("Sfondo chat", selection: $kind) {
            ForEach(kinds) { Text($0.title).tag($0) }
        }
        if kind == .custom {
            LabeledContent("Immagine") {
                Button("Scegli…") { pick() }
            }
        }
        if kind != .none {
            LabeledContent("Attenuazione") {
                Slider(value: $dim, in: 0...0.85)
            }
        }
        if failed {
            Text("Impossibile usare questa immagine.").font(.callout).foregroundStyle(.red)
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        failed = !Wallpaper.importImage(from: url)
        // Re-reads the file: the cache notices the new modification date.
        kind = .none
        kind = .custom
    }
}

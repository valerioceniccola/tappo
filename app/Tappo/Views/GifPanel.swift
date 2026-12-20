import AppKit
import SwiftUI

/// "@gif cats" in the composer: a row of GIFs above it, as in Telegram.
/// Click or Return sends the highlighted one, ← → move, Esc closes.
struct GifPanel: View {
    let query: String
    @Binding var results: [Giphy.Gif]
    @Binding var selected: Int
    let onPick: (Giphy.Gif) -> Void

    @State private var failure: Giphy.Failure?
    @State private var loading = false

    var body: some View {
        Group {
            if failure == .noKey || failure == .badKey {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure == .noKey ? "Per cercare le GIF serve una chiave GIPHY" : "La chiave GIPHY non è valida")
                        .font(.callout.weight(.semibold))
                    Text("È gratuita: crea un'app su developers.giphy.com, copia la chiave API e incollala in Impostazioni ▸ Generale.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Link("Apri developers.giphy.com", destination: URL(string: "https://developers.giphy.com/dashboard/")!)
                        SettingsLink { Text("Apri Impostazioni") }.buttonStyle(.link)
                    }
                    .font(.caption)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if results.isEmpty {
                HStack {
                    if loading { ProgressView().controlSize(.small) }
                    Text(loading ? "Cerco…" : failure == .network ? "GIPHY non risponde" : "Nessuna GIF trovata")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, gif in
                                AnimatedImage(url: gif.preview)
                                    .frame(width: max(60, min(180, gif.width * 100 / max(gif.height, 1))), height: 100)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(Palette.accent, lineWidth: index == selected ? 3 : 0))
                                    .contentShape(Rectangle())
                                    .onTapGesture { onPick(gif) }
                                    .help(gif.title)
                                    .id(index)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selected) { _, new in withAnimation { proxy.scrollTo(new, anchor: .center) } }
                }
            }
        }
        .frame(height: 116)
        .background(RoundedRectangle(cornerRadius: 14).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.secondary.opacity(0.2)))
        .shadow(radius: 8, y: 2)
        .task(id: query) {
            // A new word: the old GIFs go at once and the wait shows, so
            // "@gif ciao" never keeps the cats of "@gif cat".
            let asked = query
            results = []
            selected = 0
            failure = nil
            loading = true
            // Typing pauses before asking GIPHY; a newer word cancels this.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            do {
                let found = try await Giphy.search(asked)
                // Only the answer to the word still in the box.
                guard !Task.isCancelled, asked == query else { return }
                results = found
                selected = 0
                failure = nil
            } catch let error as Giphy.Failure {
                guard !Task.isCancelled, asked == query else { return }
                results = []
                failure = error
            } catch {
                guard !Task.isCancelled, asked == query else { return }
                results = []
                failure = .network
            }
            loading = false
        }
    }

    /// The query after "@gif", or nil when the draft is not a GIF search.
    static func query(in draft: String) -> String? {
        let lower = draft.lowercased()
        guard lower == "@gif" || lower.hasPrefix("@gif ") else { return nil }
        return String(draft.dropFirst(4)).trimmingCharacters(in: .whitespaces)
    }
}

/// An animated GIF preview, loaded in memory only.
private struct AnimatedImage: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.animates = true
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        load(into: view)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.toolTip != url.absoluteString { load(into: view) }
    }

    private func load(into view: NSImageView) {
        view.toolTip = url.absoluteString
        view.image = nil
        let url = url
        Task {
            guard let (data, _) = try? await Giphy.session.data(from: url), let image = NSImage(data: data) else { return }
            await MainActor.run { if view.toolTip == url.absoluteString { view.image = image } }
        }
    }
}

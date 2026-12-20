import AppKit
import MapKit
import SwiftUI

/// A shared place: the small map WhatsApp sends, the name and address.
/// A click opens it in Maps.
struct LocationView: View {
    let extra: MessageExtra
    let live: Bool
    @State private var map: NSImage?

    init(extra: MessageExtra, live: Bool) {
        self.extra = extra
        self.live = live
        _map = State(initialValue: MapSnapshots.cached(extra.latitude, extra.longitude))
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    if let data = extra.mapThumbnail, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else if let map {
                        Image(nsImage: map).resizable().scaledToFill()
                    } else {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                    }
                    Image(systemName: "mappin.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white, .red)
                        .shadow(radius: 2)
                }
                .frame(width: 240, height: 130)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                if live {
                    Label("Posizione in tempo reale", systemImage: "location.fill")
                        .font(.callout.weight(.medium))
                }
                if let name = extra.placeName {
                    Text(name).font(.callout.weight(.medium)).lineLimit(2)
                }
                if let address = extra.placeAddress {
                    Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(width: 240, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(extra.latitude ?? 0),\(extra.longitude ?? 0)") {
            if extra.mapThumbnail == nil { map = await MapSnapshots.image(extra.latitude, extra.longitude) }
        }
        .help("Apri in Mappe")
        .accessibilityLabel("Posizione: \(extra.placeName ?? "apri in Mappe")")
    }

    private func open() {
        guard let lat = extra.latitude, let lon = extra.longitude else { return }
        var parts = URLComponents(string: "maps://")!
        parts.queryItems = [URLQueryItem(name: "ll", value: "\(lat),\(lon)"),
                            URLQueryItem(name: "q", value: extra.placeName ?? "Posizione")]
        if let url = parts.url { NSWorkspace.shared.open(url) }
    }
}

/// Shared contacts: name and numbers; a click on a number copies it.
struct ContactsView: View {
    let cards: [ContactCard]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(cards.prefix(5).enumerated()), id: \.offset) { _, card in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.name.isEmpty ? "Contatto" : card.name).font(.callout.weight(.semibold))
                        ForEach(card.phones, id: \.self) { phone in
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(phone, forType: .string)
                            } label: {
                                Text(phone).font(.caption).foregroundStyle(Palette.accent)
                            }
                            .buttonStyle(.plain)
                            .help("Copia il numero")
                        }
                    }
                }
            }
            if cards.count > 5 {
                Text("e altri \(cards.count - 5)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 200, alignment: .leading)
    }
}

/// A poll: the question, each option with its votes as a bar. Read only:
/// voting happens on the phone. Votes are loaded (and, the first time,
/// decrypted) in the background; the layout never changes height.
struct PollView: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let extra: MessageExtra
    @State private var results: [PollOptionResult] = []

    var body: some View {
        let total = results.reduce(0) { $0 + Int($1.votes) }
        VStack(alignment: .leading, spacing: 8) {
            Label(message.text ?? "Sondaggio", systemImage: "chart.bar.fill")
                .font(.callout.weight(.semibold))
            Text(extra.pollMultiple ? "Seleziona una o più opzioni" : "Seleziona un'opzione")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(Array(extra.pollOptions.enumerated()), id: \.offset) { i, option in
                let result = i < results.count ? results[i] : nil
                let votes = Int(result?.votes ?? 0)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Image(systemName: result?.mine == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(result?.mine == true ? Palette.accent : .secondary)
                        Text(option).font(.callout)
                        Spacer(minLength: 8)
                        Text("\(votes)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.2))
                            Capsule().fill(Palette.accent)
                                .frame(width: total > 0 ? geo.size.width * CGFloat(votes) / CGFloat(total) : 0)
                        }
                    }
                    .frame(height: 4)
                }
            }
            Text(total == 1 ? "1 voto · vota dal telefono" : "\(total) voti · vota dal telefono")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 240, alignment: .leading)
        .task(id: "\(message.id)|\(message.reactions)|\(model.revision(of: message.chatId))") { await load() }
    }

    private func load() async {
        let core = model.core
        let chat = message.chatId, id = message.id
        let loaded = await Task.detached(priority: .utility) {
            (try? core?.pollResults(chatId: chat, pollId: id)) ?? []
        }.value
        if loaded != results { results = loaded }
    }
}

/// "View once" media, which WhatsApp only lets the phone open.
struct ViewOnceView: View {
    let kind: MessageKind

    var body: some View {
        Label(kind == .video ? "Video visualizzabile una volta" : kind == .voice || kind == .audio
              ? "Audio ascoltabile una volta" : "Foto visualizzabile una volta",
              systemImage: "1.circle")
            .font(.callout.weight(.medium))
        Text("Aprilo sul telefono.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// Small maps drawn by MapKit, for places sent without a picture. Kept in
/// memory (few and small).
@MainActor
enum MapSnapshots {
    private static let cache = NSCache<NSString, NSImage>()

    static func cached(_ lat: Double?, _ lon: Double?) -> NSImage? {
        guard let lat, let lon else { return nil }
        return cache.object(forKey: "\(lat),\(lon)" as NSString)
    }

    static func image(_ lat: Double?, _ lon: Double?) async -> NSImage? {
        guard let lat, let lon else { return nil }
        let key = "\(lat),\(lon)" as NSString
        if let known = cache.object(forKey: key) { return known }
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                            latitudinalMeters: 600, longitudinalMeters: 600)
        options.size = NSSize(width: 240, height: 130)
        guard let shot = try? await MKMapSnapshotter(options: options).start() else { return nil }
        cache.setObject(shot.image, forKey: key)
        return shot.image
    }
}

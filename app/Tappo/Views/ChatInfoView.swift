import AppKit
import SwiftUI

/// The chat's details, as WhatsApp and ZapFast show them beside the
/// conversation: photo, name, number or members, shared media and
/// documents, important messages, notifications. Everything here only
/// reads, except silencing, which the chat menu already does.
struct ChatInfoView: View {
    let chat: ChatSummary
    let onClose: () -> Void
    @Environment(AppModel.self) private var model

    @State private var group: GroupInfo?
    @State private var groupFailed = false
    @State private var media: [ChatMessage] = []
    @State private var documents: [ChatMessage] = []
    @State private var starred = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                header
                if let description = group?.description, !description.isEmpty {
                    section("Descrizione") {
                        Text(description)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !media.isEmpty { mediaSection }
                if !documents.isEmpty { documentsSection }
                section(nil) {
                    VStack(spacing: 0) {
                        row("star", "Messaggi importanti", value: starred > 0 ? "\(starred)" : "Nessuno") {
                            model.showingStarred = true
                        }
                        Divider().padding(.leading, 30)
                        muteRow
                    }
                }
                if chat.isGroup { membersSection }
            }
            .padding(16)
        }
        // In the panel, not the toolbar: a toolbar item here showed up in
        // the window's toolbar even with the panel closed.
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Chiudi i dettagli (Esc)")
            .padding(12)
        }
        .task(id: chat.id) { await load() }
    }

    // MARK: Parts

    private var header: some View {
        VStack(spacing: 6) {
            ChatAvatar(chat: chat, model: model)
                .frame(width: 96, height: 96)
            Text(chat.title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            if let number = Self.number(chat.id) {
                Text(number).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if chat.isGroup {
                if let group {
                    Text("Gruppo · \(group.members.count) partecipanti").foregroundStyle(.secondary)
                } else {
                    Text("Gruppo").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var mediaSection: some View {
        section("Foto e video") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                ForEach(media.prefix(12), id: \.id) { message in
                    Button { model.openViewer(message, among: media.reversed()) } label: {
                        Thumbnail(message: message)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var documentsSection: some View {
        section("Documenti") {
            VStack(spacing: 0) {
                ForEach(documents.prefix(6), id: \.id) { message in
                    row("doc", message.media?.fileName ?? message.text ?? "Documento",
                        value: message.timestamp.formattedDay) {
                        model.open(chat.id, at: message.id)
                    }
                    if message.id != documents.prefix(6).last?.id { Divider().padding(.leading, 30) }
                }
            }
        }
    }

    private var muteRow: some View {
        Menu {
            if chat.muted {
                Button("Riattiva notifiche") { model.chatAction(chat.id, .unmute) }
            } else {
                Button("8 ore") { mute(hours: 8) }
                Button("1 settimana") { mute(hours: 24 * 7) }
                Button("Sempre") { model.chatAction(chat.id, .mute(until: -1)) }
            }
        } label: {
            HStack {
                Image(systemName: chat.muted ? "bell.slash" : "bell").frame(width: 22)
                Text(chat.muted ? "Notifiche silenziate" : "Silenzia notifiche")
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.vertical, 8)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var membersSection: some View {
        section(group.map { "\($0.members.count) partecipanti" } ?? "Partecipanti") {
            if let group {
                LazyVStack(spacing: 0) {
                    ForEach(group.members, id: \.id) { member in
                        HStack {
                            Text(member.name).lineLimit(1)
                            Spacer()
                            if member.isAdmin {
                                Text("Amministratore")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(.quaternary))
                            }
                        }
                        .padding(.vertical, 6)
                        if member.id != group.members.last?.id { Divider() }
                    }
                }
            } else if groupFailed {
                Text("Serve la connessione a WhatsApp per vedere i partecipanti.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.5)))
    }

    private func row(_ icon: String, _ title: String, value: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon).frame(width: 22)
                Text(title).lineLimit(1)
                Spacer()
                if let value { Text(value).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func mute(hours: Int) {
        let until = Int64(Date().timeIntervalSince1970) + Int64(hours * 3600)
        model.chatAction(chat.id, .mute(until: until))
    }

    // MARK: Data

    private func load() async {
        let core = model.core, id = chat.id, isGroup = chat.isGroup
        group = nil
        groupFailed = false
        let (found, docs, stars) = await Task.detached(priority: .userInitiated) {
            let found = (try? core?.mediaMessages(chatId: id, kinds: [.image, .video], limit: 60)) ?? []
            let docs = (try? core?.mediaMessages(chatId: id, kinds: [.document], limit: 20)) ?? []
            let stars = ((try? core?.starredMessages()) ?? []).filter { $0.chatId == id }.count
            return (found, docs, stars)
        }.value
        media = found
        documents = docs
        starred = stars
        guard isGroup else { return }
        let info = await Task.detached(priority: .userInitiated) { try? core?.groupInfo(chatId: id) }.value
        if let info { group = info } else { groupFailed = true }
    }

    /// "+39 327 582 8683" for a phone chat; nil for groups and hidden numbers.
    static func number(_ id: String) -> String? {
        guard id.hasSuffix("@s.whatsapp.net"), let digits = id.split(separator: "@").first else { return nil }
        return "+" + digits
    }
}

/// A square photo or video frame from the thumbnail the message carries.
private struct Thumbnail: View {
    let message: ChatMessage
    @Environment(AppModel.self) private var model
    @State private var loaded: NSImage?

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                // The downloaded photo when there is one (many messages
                // carry no small preview), else the preview they carry.
                if let image = loaded ?? ImageLoader.thumbnail(message.media?.thumbnail) {
                    Image(nsImage: image).resizable().scaledToFill()
                }
            }
            .task(id: message.id) {
                guard message.kind == .image, ImageLoader.thumbnail(message.media?.thumbnail) == nil || message.media?.cachedPath != nil else { return }
                var path = message.media?.cachedPath
                if path == nil, let core = model.core {
                    // As the chat itself would: photos come in by themselves.
                    let chatId = message.chatId, id = message.id
                    path = await Background.download { try? core.downloadMedia(chatId: chatId, messageId: id) }
                }
                guard let path else { return }
                loaded = await ImageLoader.load(path, maxPixel: 200)
            }
            .overlay(alignment: .bottomLeading) {
                if message.kind == .video {
                    Image(systemName: "video.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

private extension Int64 {
    var formattedDay: String {
        Date(timeIntervalSince1970: TimeInterval(self)).formatted(.dateTime.day().month(.abbreviated).year(.twoDigits))
    }
}

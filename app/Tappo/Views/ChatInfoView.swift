import AppKit
import SwiftUI

/// The chat's details as Telegram for Mac shows them: in place of the
/// conversation, a page of its own with the photo, the name, round
/// buttons and grouped rows as in macOS Settings. Back (or Esc) returns.
/// Everything here only reads, except silencing, which the chat menu
/// already does.
struct ChatInfoView: View {
    let chat: ChatSummary
    let onSearch: () -> Void
    @Binding var confirm: PendingChatAction?
    @Environment(AppModel.self) private var model

    @State private var group: GroupInfo?
    @State private var groupFailed = false
    @State private var media: [ChatMessage] = []
    @State private var documents: [ChatMessage] = []
    @State private var starred = 0
    /// The other groups of the chat's community, on this Mac.
    @State private var communityGroups: [ChatSummary] = []
    @State private var copied = false

    var body: some View {
        // Up to the window's top edge, under the toolbar's glass capsules as
        // the sidebar is: no band of its own under the title bar.
        GeometryReader { geo in
        ScrollView {
            VStack(spacing: 22) {
                header
                buttons
                if let number = Self.number(chat.id) {
                    card {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("cellulare").font(.caption).foregroundStyle(.secondary)
                                Text(number).textSelection(.enabled)
                            }
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(number, forType: .string)
                                copied = true
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .frame(width: 28, height: 28)
                                    .background(Circle().fill(.quaternary))
                            }
                            .buttonStyle(.plain)
                            .help("Copia il numero")
                        }
                        .padding(.vertical, 8)
                    }
                }
                if let description = group?.description, !description.isEmpty {
                    card {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("descrizione").font(.caption).foregroundStyle(.secondary)
                            Text(description)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 8)
                    }
                }
                card {
                    row("star", "Messaggi importanti", value: starred > 0 ? "\(starred)" : "Nessuno") {
                        model.showingStarred = true
                    }
                    if !documents.isEmpty {
                        Divider().padding(.leading, 30)
                        row("doc", "Documenti", value: "\(documents.count)\(documents.count >= 20 ? "+" : "")") {
                            showingDocuments.toggle()
                        }
                    }
                }
                if showingDocuments { documentsSection }
                if chat.communityId != nil { communitySection }
                if chat.isGroup { membersSection }
                if !media.isEmpty { mediaSection }
            }
            .padding(.horizontal, 24)
            .padding(.top, geo.safeAreaInsets.top + 8)
            .padding(.bottom, 20)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .ignoresSafeArea(edges: .top)
        .modifier(NoTopEdgeEffect())
        }
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .task(id: chat.id) { await load() }
    }

    @State private var showingDocuments = false

    // MARK: Parts

    private var header: some View {
        VStack(spacing: 6) {
            ChatAvatar(chat: chat, model: model)
                .frame(width: 110, height: 110)
                .padding(.bottom, 6)
            Text(chat.title)
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            Group {
                if chat.isAnnouncement {
                    Text("Annunci della community")
                } else if chat.isGroup {
                    if let group {
                        Text("\(group.members.count) partecipanti")
                    } else {
                        Text("Gruppo")
                    }
                } else if let number = Self.number(chat.id) {
                    Text(number)
                }
            }
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    /// Round buttons with a label under each, as Telegram's.
    private var buttons: some View {
        HStack(spacing: 22) {
            Menu {
                if chat.muted {
                    Button("Riattiva notifiche") { model.chatAction(chat.id, .unmute) }
                } else {
                    Button("Per 8 ore") { mute(hours: 8) }
                    Button("Per 1 settimana") { mute(hours: 24 * 7) }
                    Button("Sempre") { model.chatAction(chat.id, .mute(until: -1)) }
                }
            } label: {
                roundLabel(chat.muted ? "bell.slash.fill" : "bell.fill", chat.muted ? "Riattiva" : "Silenzia")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Button(action: onSearch) { roundLabel("magnifyingglass", "Cerca") }
                .buttonStyle(.plain)

            Menu {
                Button("Messaggi importanti") { model.showingStarred = true }
                Divider()
                ChatMenu(chat: chat, confirm: $confirm)
            } label: {
                roundLabel("ellipsis", "Altro")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func roundLabel(_ icon: String, _ title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Palette.accent)
                .frame(width: 46, height: 46)
                .background(Circle().fill(.quaternary.opacity(0.7)))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: 64)
        .contentShape(Rectangle())
    }

    private var mediaSection: some View {
        titled("Foto e video") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 4), spacing: 3) {
                ForEach(media.prefix(24), id: \.id) { message in
                    Button { model.openViewer(message, among: media.reversed()) } label: {
                        Thumbnail(message: message)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 10)
        }
    }

    private var documentsSection: some View {
        titled("Documenti") {
            ForEach(documents, id: \.id) { message in
                row("doc", message.media?.fileName ?? message.text ?? "Documento",
                    value: message.timestamp.formattedDay) {
                    model.open(chat.id, at: message.id)
                }
                if message.id != documents.last?.id { Divider().padding(.leading, 30) }
            }
        }
    }

    /// The community this group is part of, and its other groups: a click
    /// opens one.
    private var communitySection: some View {
        titled("Community \(chat.communityTitle ?? "")") {
            ForEach(communityGroups, id: \.id) { other in
                Button {
                    model.selectedChatId = other.id
                } label: {
                    HStack(spacing: 10) {
                        ChatAvatar(chat: other, model: model).frame(width: 30, height: 30)
                        Text(other.isAnnouncement ? "Annunci" : other.title).lineLimit(1)
                        Spacer()
                        if other.id == chat.id {
                            Text("questo gruppo").font(.caption).foregroundStyle(.secondary)
                        } else if other.unreadCount > 0 {
                            Text("\(other.unreadCount)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(other.id == chat.id)
                if other.id != communityGroups.last?.id { Divider().padding(.leading, 40) }
            }
            if communityGroups.isEmpty {
                Text("Nessun altro gruppo della community su questo Mac.")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 10)
            }
        }
    }

    private var membersSection: some View {
        titled(group.map { "\($0.members.count) partecipanti" } ?? "Partecipanti") {
            if let group {
                ForEach(group.members, id: \.id) { member in
                    HStack {
                        Text(member.isMe ? "Tu" : member.name).lineLimit(1)
                        Spacer()
                        if member.isAdmin {
                            Text("amministratore").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 9)
                    if member.id != group.members.last?.id { Divider() }
                }
            } else if groupFailed {
                Text("Serve la connessione a WhatsApp per vedere i partecipanti.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 10)
            }
        }
    }

    /// A rounded group of rows, as in macOS Settings.
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
    }

    private func titled<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.leading, 14)
            card(content)
        }
    }

    private func row(_ icon: String, _ title: String, value: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon).frame(width: 22).foregroundStyle(.secondary)
                Text(title).lineLimit(1)
                Spacer()
                if let value { Text(value).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 9)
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
        if let community = chat.communityId {
            communityGroups = (try? model.core?.communityGroups(communityId: community)) ?? []
        }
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

/// No blurred band of the toolbar's scroll edge effect over the details:
/// the capsules float on the page, as on the chat.
private struct NoTopEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

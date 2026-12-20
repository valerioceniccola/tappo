import SwiftUI

struct ChatListView: View {
    @Environment(AppModel.self) private var model
    @State private var confirm: PendingChatAction?

    var body: some View {
        #if DEBUG
        let _ = Bench.mark("list")
        #endif
        @Bindable var model = model
        VStack(spacing: 0) {
            Picker("Filtro", selection: $model.filter) {
                ForEach(ChatFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            StatusBanner()

            List(selection: $model.selectedChatId) {
                ForEach(model.chats) { chat in
                    ChatRow(chat: chat)
                        .tag(chat.id)
                        .contextMenu { ChatMenu(chat: chat, confirm: $confirm) }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if model.chats.isEmpty {
                    Text(model.searchText.isEmpty ? "Nessuna chat" : "Nessun risultato")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { pending in
            Button(pending.button, role: .destructive) { model.chatAction(pending.chatId, pending.action) }
        } message: { pending in
            Text(pending.message)
        }
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Cerca")
        .modifier(SearchShortcut())
        .navigationTitle("Chat")
    }
}

/// Cmd+F moves the focus to the chat search (macOS 15 and later).
private struct SearchShortcut: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .searchFocused($focused)
                .background {
                    Button("Cerca") { focused = true }
                        .keyboardShortcut("f", modifiers: .command)
                        .hidden()
                }
        } else {
            content
        }
    }
}

/// A destructive chat action waiting for confirmation.
struct PendingChatAction: Identifiable {
    let chatId: String
    let action: ChatAction
    let title: String
    let message: String
    let button: String
    var id: String { chatId + title }
}

/// Right-click menu of a chat, like WhatsApp desktop; changes go to the phone too.
/// The actions on a chat: right-click in the list, "…" in the chat.
struct ChatMenu: View {
    @Environment(AppModel.self) private var model
    let chat: ChatSummary
    @Binding var confirm: PendingChatAction?

    var body: some View {
        if chat.unreadCount > 0 {
            Button("Segna come già letto") { model.chatAction(chat.id, .markRead) }
        } else {
            Button("Segna come da leggere") { model.chatAction(chat.id, .markUnread) }
        }
        Button(chat.pinned ? "Rimuovi dai fissati" : "Fissa chat") {
            model.chatAction(chat.id, chat.pinned ? .unpin : .pin)
        }
        if chat.muted {
            Button("Riattiva notifiche") { model.chatAction(chat.id, .unmute) }
        } else {
            Menu("Silenzia notifiche") {
                Button("8 ore") { mute(hours: 8) }
                Button("1 settimana") { mute(hours: 24 * 7) }
                Button("Sempre") { model.chatAction(chat.id, .mute(until: -1)) }
            }
        }
        Button(chat.archived ? "Rimuovi dall'archivio" : "Archivia chat") {
            model.chatAction(chat.id, chat.archived ? .unarchive : .archive)
        }
        if chat.id.hasSuffix("@s.whatsapp.net"), let number = chat.id.split(separator: "@").first {
            Button("Copia numero") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("+" + number, forType: .string)
            }
        }
        Divider()
        Button("Svuota chat…") {
            confirm = PendingChatAction(chatId: chat.id, action: .clear, title: "Svuotare \(chat.title)?",
                                        message: "I messaggi verranno eliminati su questo Mac e sul telefono.",
                                        button: "Svuota chat")
        }
        Button("Elimina chat…", role: .destructive) {
            confirm = PendingChatAction(chatId: chat.id, action: .delete, title: "Eliminare \(chat.title)?",
                                        message: "La chat e i suoi messaggi verranno eliminati su questo Mac e sul telefono.",
                                        button: "Elimina chat")
        }
    }

    private func mute(hours: Int) {
        let until = Int64(Date().timeIntervalSince1970) + Int64(hours * 3600)
        model.chatAction(chat.id, .mute(until: until))
    }
}

private struct StatusBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.connection == .disconnected {
            banner("Non connesso. Riprovo…", systemImage: "wifi.slash")
        } else if model.connection == .connecting {
            banner("Connessione in corso…", systemImage: "arrow.triangle.2.circlepath")
        } else if let p = model.syncProgress {
            banner("Sincronizzo le chat… \(p)%", systemImage: "arrow.down.circle")
        }
    }

    private func banner(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
    }
}

struct ChatRow: View {
    let chat: ChatSummary
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Avatar(title: chat.title, id: chat.id, isGroup: chat.isGroup, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(chat.title)
                        .font(.body.weight(chat.unreadCount > 0 ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Formatters.listTime(chat.lastMessageAt))
                        .font(.caption)
                        .foregroundStyle(chat.unreadCount > 0 ? Palette.accent : .secondary)
                }
                HStack(spacing: 4) {
                    if let activity = model.activityText(chat.id) {
                        Text(activity)
                            .font(.callout)
                            .foregroundStyle(Palette.accent)
                            .lineLimit(1)
                    } else {
                    if chat.lastMessageFromMe {
                        StatusIcon(status: chat.lastMessageStatus)
                    }
                    Text(chat.lastMessagePreview ?? " ")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if chat.muted {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.tertiary)
                    }
                    if chat.pinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tertiary)
                    }
                    if chat.unreadCount > 0 {
                        Text("\(chat.unreadCount)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(chat.muted ? Color.secondary : Palette.accent))
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct Avatar: View {
    let title: String
    let id: String
    var isGroup = false
    var size: CGFloat = 40

    @Environment(AppModel.self) private var model
    @State private var photo: NSImage?

    var body: some View {
        ZStack {
            Circle().fill(Palette.tint(for: id).opacity(0.35))
            if let photo {
                Image(nsImage: photo)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else if initials.isEmpty {
                Image(systemName: isGroup ? "person.3.fill" : "person.fill")
                    .font(.system(size: size * (isGroup ? 0.32 : 0.42)))
            } else {
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
            }
        }
        .foregroundStyle(.primary.opacity(0.9))
        .frame(width: size, height: size)
        .task(id: "\(id)|\(model.connection == .connected)") {
            photo = AvatarStore.shared.cached(id)
            let online = model.connection == .connected
            if let fetched = await AvatarStore.shared.load(id, core: model.core, online: online) { photo = fetched }
        }
    }

    private var initials: String {
        let words = title.split(separator: " ").filter { $0.first?.isLetter ?? false }
        return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }
}

/// Small profile photos: fetched lazily for the rows on screen, kept on disk
/// by the core and here, decoded and small, in a bounded memory cache.
@MainActor
final class AvatarStore {
    static let shared = AvatarStore()

    private let memory: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        return cache
    }()
    /// Two lookups at a time: WhatsApp rate-limits photo requests.
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }()
    private var asked: Set<String> = []

    func cached(_ id: String) -> NSImage? { memory.object(forKey: id as NSString) }

    func load(_ id: String, core: TappoCore?, online: Bool) async -> NSImage? {
        if let image = cached(id) { return image }
        guard let core else { return nil }
        // On disk already: show it now, refresh at most once per launch.
        if let path = core.avatarPath(chatId: id), let image = Self.decode(path) {
            memory.setObject(image, forKey: id as NSString)
            guard !asked.contains(id) else { return image }
        }
        guard online, asked.insert(id).inserted else { return cached(id) }
        let result: Result<String?, Error> = await withCheckedContinuation { done in
            queue.addOperation {
                done.resume(returning: Result { try core.fetchAvatar(chatId: id) })
            }
        }
        // Not connected after all: try again next time the row shows.
        if case .failure = result { asked.remove(id) }
        guard case .success(let path?) = result, let image = Self.decode(path) else { return cached(id) }
        memory.setObject(image, forKey: id as NSString)
        return image
    }

    /// Decoded at 2× the largest avatar size, never more.
    private static func decode(_ path: String) -> NSImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 112,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2))
    }
}

enum Formatters {
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.timeStyle = .short
        return f
    }()

    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.setLocalizedDateFormatFromTemplate("EEEE")
        return f
    }()

    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateStyle = .short
        return f
    }()

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.setLocalizedDateFormatFromTemplate("EEEE d MMMM")
        return f
    }()

    static func listTime(_ unix: Int64) -> String {
        guard unix > 0 else { return "" }
        let d = Date(timeIntervalSince1970: TimeInterval(unix))
        let cal = Calendar.current
        if cal.isDateInToday(d) { return time.string(from: d) }
        if cal.isDateInYesterday(d) { return "Ieri" }
        if let days = cal.dateComponents([.day], from: d, to: .now).day, days < 7 {
            return weekday.string(from: d).capitalized
        }
        return date.string(from: d)
    }

    static func bubbleTime(_ unix: Int64) -> String {
        time.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }

    static func dayHeader(_ unix: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(unix))
        if Calendar.current.isDateInToday(d) { return "Oggi" }
        if Calendar.current.isDateInYesterday(d) { return "Ieri" }
        return day.string(from: d).capitalized
    }
}

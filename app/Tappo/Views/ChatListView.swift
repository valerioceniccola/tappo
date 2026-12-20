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
            SidebarSearchField(text: $model.searchText)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 10)
            // Like Messages: the active filter's name over the list.
            if model.filter != .all {
                HStack {
                    Text(model.filter.title).font(.headline)
                    Spacer()
                    Button("Mostra tutte") { model.filter = .all }
                        .buttonStyle(.link)
                        .font(.callout)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            StatusBanner()

            ChatTableView(
                chats: model.chats,
                hits: model.messageHits,
                selectedId: model.selectedChatId,
                activities: activities,
                connected: model.connection == .connected,
                listKey: "\(model.filter.rawValue)|\(model.searchText)",
                model: model,
                onConfirm: { confirm = $0 }
            )
            .overlay {
                if model.chats.isEmpty && model.messageHits.isEmpty {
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
        .navigationTitle("Chat")
    }

    /// "sta scrivendo…" for the chats in the list.
    private var activities: [String: String] {
        var out: [String: String] = [:]
        for chat in model.chats { if let text = model.activityText(chat.id) { out[chat.id] = text } }
        return out
    }
}

/// Messages' search capsule: 36 pt tall, glass, a large "Cerca". Cmd+F
/// focuses it, Esc clears it.
private struct SidebarSearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        // Measured on Messages: 35 pt tall, glass 15 pt in front of the
        // glass icon, 9 pt from it to the text, a light rim.
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Cerca", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($focused)
                .onKeyPress(.escape) {
                    guard !text.isEmpty else { return .ignored }
                    text = ""
                    return .handled
                }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancella la ricerca")
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 12)
        .frame(height: 35)
        .modifier(SearchCapsule())
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .background {
            Button("Cerca") { focused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
    }
}

private struct SearchCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .background(Capsule().fill(Color.white.opacity(0.05)))
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        } else {
            content
                .background(Capsule().fill(.quaternary))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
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

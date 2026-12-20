import SwiftUI

struct ChatListView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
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
                    if chat.lastMessageFromMe {
                        StatusIcon(status: chat.lastMessageStatus)
                    }
                    Text(chat.lastMessagePreview ?? " ")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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

    var body: some View {
        ZStack {
            Circle().fill(Palette.tint(for: id).opacity(0.35))
            if initials.isEmpty {
                Image(systemName: isGroup ? "person.3.fill" : "person.fill")
                    .font(.system(size: size * (isGroup ? 0.32 : 0.42)))
            } else {
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
            }
        }
        .foregroundStyle(.primary.opacity(0.9))
        .frame(width: size, height: size)
    }

    private var initials: String {
        let words = title.split(separator: " ").filter { $0.first?.isLetter ?? false }
        return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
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

import SwiftUI

/// Full emoji panel: search, Recenti and categories. Used for reactions and
/// for the composer.
struct EmojiPicker: View {
    let onPick: (String) -> Void

    @State private var query = ""
    @State private var recents = EmojiCatalog.recents
    @FocusState private var searchFocused: Bool

    private let columns = Array(repeating: GridItem(.fixed(34), spacing: 2), count: 9)

    var body: some View {
        VStack(spacing: 0) {
            TextField("Cerca emoji", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .padding(10)
            ScrollViewReader { proxy in
                ScrollView {
                    if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                            section(id: "recents", title: "Recenti", emoji: recents)
                            ForEach(EmojiCatalog.categories) { category in
                                section(id: category.id, title: category.title, emoji: category.emoji)
                            }
                        }
                        .padding(.horizontal, 8)
                    } else {
                        let found = EmojiCatalog.search(query)
                        if found.isEmpty {
                            Text("Nessuna emoji trovata")
                                .foregroundStyle(.secondary)
                                .padding(30)
                        } else {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 2) {
                                ForEach(found, id: \.self) { cell($0) }
                            }
                            .padding(.horizontal, 8)
                        }
                    }
                }
                Divider()
                HStack(spacing: 0) {
                    tab("recents", "clock", proxy)
                    ForEach(EmojiCatalog.categories) { tab($0.id, $0.symbol, proxy) }
                }
                .padding(.vertical, 4)
            }
        }
        .frame(width: 340, height: 380)
        .onAppear { searchFocused = true }
    }

    @ViewBuilder
    private func section(id: String, title: String, emoji: [String]) -> some View {
        Section {
            ForEach(emoji, id: \.self) { cell($0) }
        } header: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .background(.bar)
                .id(id)
        }
    }

    private func cell(_ emoji: String) -> some View {
        Button {
            EmojiCatalog.used(emoji)
            recents = EmojiCatalog.recents
            onPick(emoji)
        } label: {
            Text(emoji)
                .font(.system(size: 24))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(EmojiCatalog.names[emoji]?.components(separatedBy: "  ").first ?? "")
    }

    private func tab(_ id: String, _ symbol: String, _ proxy: ScrollViewProxy) -> some View {
        Button {
            query = ""
            proxy.scrollTo(id, anchor: .top)
        } label: {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Who reacted to a message: "Tutte" and one tab per emoji. Clicking our own
/// reaction removes it.
struct ReactionsDetail: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage

    @State private var people: [ReactionInfo] = []
    @State private var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                filter(nil, "Tutte \(people.count)")
                ForEach(emojiCounts, id: \.emoji) { item in
                    filter(item.emoji, "\(item.emoji) \(item.count)")
                }
            }
            .padding(8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shown, id: \.senderId) { person in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(person.fromMe ? "Tu" : (person.name ?? phone(person.senderId)))
                                    .lineLimit(1)
                                if person.fromMe {
                                    Text("Clicca per rimuovere").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(person.emoji).font(.title3)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if person.fromMe { model.react(to: message, with: person.emoji) }
                        }
                    }
                }
            }
        }
        .frame(width: 280, height: min(CGFloat(people.count) * 40 + 60, 320))
        .onAppear {
            people = (try? model.core?.reactions(chatId: message.chatId, messageId: message.id)) ?? []
        }
    }

    private var shown: [ReactionInfo] {
        guard let selected else { return people }
        return people.filter { $0.emoji == selected }
    }

    private var emojiCounts: [(emoji: String, count: Int)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for p in people {
            if counts[p.emoji] == nil { order.append(p.emoji) }
            counts[p.emoji, default: 0] += 1
        }
        return order.map { ($0, counts[$0]!) }
    }

    private func filter(_ emoji: String?, _ label: String) -> some View {
        Button { selected = emoji } label: {
            Text(label)
                .font(.callout)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(selected == emoji ? Color.secondary.opacity(0.25) : .clear))
        }
        .buttonStyle(.plain)
    }

    private func phone(_ jid: String) -> String {
        let user = jid.split(separator: "@").first.map(String.init) ?? jid
        return jid.hasSuffix("@s.whatsapp.net") ? "+" + user : "Partecipante"
    }
}

import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let error = model.startupError {
                ContentUnavailableView("Impossibile avviare Tappo", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if model.connection == .waitingForPairing || model.connection == .loggedOut {
                PairingView()
            } else if model.chats.isEmpty && model.filter == .all && model.searchText.isEmpty && model.connection == .connecting {
                ProgressView("Connessione a WhatsApp…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MainView()
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        // No band of its own under the title bar: the glass capsules float
        // on the chat and on the details, as in Telegram.
        .modifier(HiddenToolbarBackground())
    }
}

private struct HiddenToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            ChatListView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
                // As in Messages: no sidebar button (Vista ▸ Mostra/Nascondi
                // barra laterale and ⌃⌘S still work).
                .toolbar(removing: .sidebarToggle)
                .toolbar {
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.flexible)
                    }
                    // Messages' filter button: a menu with the views of the
                    // list, and the starred messages.
                    ToolbarItem {
                        Menu {
                            // As in Messages: the places of the list, the
                            // current one checked (no more Tutte/Non lette/Gruppi).
                            Picker("Mostra", selection: $model.filter) {
                                ForEach([ChatFilter.all, .archived]) { filter in
                                    Label(filter.title, systemImage: filter.symbol).tag(filter)
                                }
                            }
                            .pickerStyle(.inline)
                            Button { model.showingStarred = true } label: {
                                Label("Importanti", systemImage: "star")
                            }
                        } label: {
                            Image(systemName: model.filter == .all
                                  ? "line.3.horizontal.decrease"
                                  : "line.3.horizontal.decrease.circle.fill")
                                .foregroundStyle(model.filter == .all ? Color.primary : Color.accentColor)
                        }
                        .menuIndicator(.hidden)
                        .help("Filtra le chat")
                        .accessibilityLabel("Filtra le chat")
                    }
                }
        } detail: {
            if let id = model.selectedChatId {
                ConversationView(chatId: id, core: model.core, revision: model.revision(of: id))
            } else {
                ContentUnavailableView("Nessuna chat aperta", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Scegli una chat dalla lista."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.conversationBackground)
            }
        }
        .background {
            // Cmd+1…9 opens the Nth chat of the list.
            ForEach(1..<10) { n in
                Button("Chat \(n)") {
                    if model.chats.count >= n { model.selectedChatId = model.chats[n - 1].id }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                .hidden()
            }
        }
        .onChange(of: model.viewer?.id) {
            if let request = model.viewer {
                ViewerWindow.shared.show(request, model: model, over: NSApp.mainWindow ?? NSApp.keyWindow)
            } else {
                ViewerWindow.shared.hide()
            }
        }
        .sheet(item: $model.forwarding) { message in
            ForwardSheet(message: message)
        }
        .sheet(isPresented: $model.showingStarred) { StarredSheet() }
    }
}

/// "Inoltra a…": pick one or more chats, then send.
struct ForwardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let message: ChatMessage

    @State private var query = ""
    @State private var picked: [String] = []

    private var results: [ChatSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        // Not the groups where we may not write.
        let all = model.chats.filter { model.canSend(in: $0.id) }
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Inoltra messaggio a")
                .font(.headline)
                .padding(.top, 14)
            TextField("Cerca", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(12)
            List(results, id: \.id) { chat in
                Button {
                    if let i = picked.firstIndex(of: chat.id) { picked.remove(at: i) } else { picked.append(chat.id) }
                } label: {
                    HStack {
                        Image(systemName: picked.contains(chat.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(picked.contains(chat.id) ? Palette.accent : .secondary)
                        Text(chat.title).lineLimit(1)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            Divider()
            HStack {
                Text(picked.isEmpty ? "Nessuna chat scelta" : "\(picked.count) chat")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Annulla", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Inoltra") {
                    model.forward(message, to: picked)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 380, height: 480)
    }
}

/// Every starred message, newest first; a click opens it in its chat.
struct StarredSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var items: [StarredMessage] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Messaggi importanti").font(.headline)
                Spacer()
                Button("Chiudi") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            if items.isEmpty {
                ContentUnavailableView("Nessun messaggio importante", systemImage: "star",
                                       description: Text("Clic destro su un messaggio → Segna come importante."))
                    .frame(maxHeight: .infinity)
            } else {
                List(items, id: \.messageId) { item in
                    Button {
                        dismiss()
                        model.open(item.chatId, at: item.messageId)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(title(of: item)).font(.callout.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text(Formatters.listTime(item.timestamp)).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(item.preview).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(width: 460, height: 520)
        .task { items = (try? model.core?.starredMessages()) ?? [] }
    }

    private func title(of item: StarredMessage) -> String {
        let chat = model.chats.first { $0.id == item.chatId }
        let author = item.fromMe ? "Tu" : (item.senderName ?? "")
        guard let chat else { return author }
        return chat.isGroup && !author.isEmpty ? "\(author) · \(chat.title)" : (item.fromMe ? "Tu → \(chat.title)" : chat.title)
    }
}

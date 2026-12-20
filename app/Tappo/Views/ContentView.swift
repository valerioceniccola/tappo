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
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            ChatListView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
        } detail: {
            if let id = model.selectedChatId {
                ConversationView(chatId: id, core: model.core, revision: model.revision(of: id))
                    .id(id)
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
        .sheet(item: $model.forwarding) { message in
            ForwardSheet(message: message)
        }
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
        let all = model.chats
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

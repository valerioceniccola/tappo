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
        NavigationSplitView {
            ChatListView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
        } detail: {
            if let id = model.selectedChatId {
                ConversationView(chatId: id)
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
    }
}

import SwiftUI

/// One chat. Only a window of messages is loaded at a time; scrolling to the
/// top loads the previous page from the core's database.
struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let chatId: String

    @State private var messages: [ChatMessage] = []
    @State private var hasOlder = true
    @State private var draft = ""
    @FocusState private var composerFocused: Bool

    private let pageSize: UInt32 = 60
    /// Upper bound on what stays in memory for an open chat.
    private let maxLoaded = 600

    var body: some View {
        let chat = model.selectedChat
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    if hasOlder {
                        ProgressView()
                            .controlSize(.small)
                            .padding(8)
                            .onAppear(perform: loadOlder)
                    }
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        if index == 0 || !sameDay(messages[index - 1].timestamp, message.timestamp) {
                            DayHeader(text: Formatters.dayHeader(message.timestamp))
                        }
                        MessageBubble(
                            message: message,
                            isGroup: chat?.isGroup ?? false,
                            showSender: index == 0 || messages[index - 1].senderId != message.senderId,
                            onReply: { model.replyingTo = message; composerFocused = true }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .background(Palette.conversationBackground)

            ComposerView(draft: $draft, focused: $composerFocused) {
                model.send(draft, in: chatId)
                draft = ""
            }
        }
        .navigationTitle(chat?.title ?? "")
        .navigationSubtitle(chat?.isGroup == true ? "Gruppo" : "")
        .toolbarBackground(.visible, for: .windowToolbar)
        .onAppear {
            reload()
            composerFocused = true
        }
        .onChange(of: model.revision(of: chatId)) { reload() }
        // Like WhatsApp: when a voice note ends, the next one in a row starts.
        .onReceive(AudioCenter.shared.$finishedId) { finished in
            guard let finished, let index = messages.firstIndex(where: { $0.id == finished }),
                  index + 1 < messages.count, messages[index + 1].kind == .voice else { return }
            AudioMessageView.autoplay(model, messages[index + 1])
        }
        .onDisappear { model.replyingTo = nil }
    }

    private func reload() {
        let count = min(max(Int(pageSize), messages.count), maxLoaded)
        messages = (try? model.core?.messages(chatId: chatId, beforeTimestamp: nil, limit: UInt32(count))) ?? []
        if messages.count < count { hasOlder = false }
    }

    private func loadOlder() {
        guard let oldest = messages.first else {
            hasOlder = false
            return
        }
        let page = (try? model.core?.messages(chatId: chatId, beforeTimestamp: oldest.timestamp, limit: pageSize)) ?? []
        if page.count < Int(pageSize) { hasOlder = false }
        // Messages sharing the boundary second may come back again.
        let known = Set(messages.map(\.id))
        messages.insert(contentsOf: page.filter { !known.contains($0.id) }, at: 0)
        if messages.count > maxLoaded * 2 { messages.removeLast(messages.count - maxLoaded * 2) }
    }

    private func sameDay(_ a: Int64, _ b: Int64) -> Bool {
        Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval(a)),
                                inSameDayAs: Date(timeIntervalSince1970: TimeInterval(b)))
    }
}

private struct DayHeader: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Palette.incoming))
            .padding(.vertical, 8)
    }
}

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let onSend: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let reply = model.replyingTo {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(Palette.accent).frame(width: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reply.fromMe ? "Tu" : (reply.senderName ?? "Risposta"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                        Text(reply.previewText).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.replyingTo = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Annulla risposta")
                }
                .frame(height: 34)
                .padding(.horizontal, 14)
                .padding(.top, 8)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Scrivi un messaggio", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused(focused)
                    // Return sends; Shift- or Option-Return starts a new line.
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.option) { return .ignored }
                        if press.modifiers.contains(.shift) {
                            draft.append("\n")
                            return .handled
                        }
                        send()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard model.replyingTo != nil else { return .ignored }
                        model.replyingTo = nil
                        return .handled
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Palette.incoming))
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(canSend ? Palette.accent : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Invia")
            }
            .padding(12)
        }
        .background(.bar)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.connection == .connected
    }

    private func send() {
        guard canSend else { return }
        onSend()
    }
}

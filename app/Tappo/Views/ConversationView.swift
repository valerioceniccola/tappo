import SwiftUI

/// One chat. Only a window of messages is loaded at a time; scrolling to the
/// top loads the previous page from the core's database.
struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let chatId: String

    @State private var messages: [ChatMessage]
    @State private var hasOlder = true
    @State private var draft = ""
    @FocusState private var composerFocused: Bool

    private let pageSize: UInt32 = 60
    /// Upper bound on what stays in memory for an open chat.
    private let maxLoaded = 600

    @State private var loaded: Bool
    @State private var atBottom = true
    @State private var unseen = 0
    @State private var pendingAnchor: String?
    @State private var askedPhone = false
    @State private var phoneGaveUp = false

    /// The first page is read here, before the first frame: the query takes a
    /// few milliseconds, and the chat then appears already filled and at the
    /// bottom instead of empty for a frame and laid out twice.
    init(chatId: String, core: TappoCore?, revision: Int) {
        self.chatId = chatId
        let first = FirstPages.page(chatId, revision: revision) {
            (try? core?.messages(chatId: chatId, beforeTimestamp: nil, limit: 40)) ?? []
        }
        _messages = State(initialValue: first)
        _loaded = State(initialValue: !first.isEmpty)
        _hasOlder = State(initialValue: first.count >= 40)
    }

    var body: some View {
        let chat = model.selectedChat
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if hasOlder && loaded && !messages.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                                .padding(8)
                                .onAppear { loadOlder() }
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
                            .id(message.id)
                        }
                        // Tells whether the end of the chat is on screen.
                        Color.clear.frame(height: 1)
                            .id("bottom")
                            .onAppear { atBottom = true; unseen = 0 }
                            .onDisappear { atBottom = false }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .overlay {
                    if loaded && messages.isEmpty {
                        VStack(spacing: 8) {
                            if askedPhone && !phoneGaveUp {
                                ProgressView().controlSize(.small)
                                Text("Carico i messaggi dal telefono…")
                            } else {
                                Image(systemName: "bubble.left.and.bubble.right").font(.title2)
                                Text("Nessun messaggio su questo Mac")
                                Button("Chiedi al telefono") { askPhone() }
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .defaultScrollAnchor(.bottom)
                // Shown only once the first page is in, so opening a chat
                // never shows it jumping to the bottom.
                .opacity(loaded ? 1 : 0)
                .background(Palette.conversationBackground)
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom && loaded {
                        Button {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(width: 36, height: 36)
                                    .background(Circle().fill(Palette.incoming).shadow(radius: 2))
                                if unseen > 0 {
                                    Text("\(unseen)")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Capsule().fill(Palette.accent))
                                        .offset(x: 6, y: -6)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(16)
                        .accessibilityLabel("Vai in fondo")
                    }
                }
                .onChange(of: pendingAnchor) {
                    // After a page of older messages, keep the same message on top.
                    guard let anchor = pendingAnchor else { return }
                    proxy.scrollTo(anchor, anchor: .top)
                    pendingAnchor = nil
                }
                .onChange(of: messages.last?.id) { old, new in
                    guard loaded, old != nil, new != old else { return }
                    if atBottom || messages.last?.fromMe == true {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    } else {
                        unseen += 1
                    }
                }
            }

            ComposerView(draft: $draft, focused: $composerFocused) {
                model.send(draft, in: chatId)
                draft = ""
            }
        }
        .navigationTitle(chat?.title ?? "")
        // Always a subtitle, so the header keeps its height from chat to chat.
        .navigationSubtitle(subtitle(chat))
        .toolbarBackground(Palette.incoming, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .onAppear {
            if !loaded { reload() }
            if messages.count < 15 { askPhone() }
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

    private func subtitle(_ chat: ChatSummary?) -> String {
        guard let chat else { return " " }
        if chat.isGroup { return "Gruppo" }
        let parts = chat.id.split(separator: "@")
        if parts.count == 2, parts[1] == "s.whatsapp.net", chat.title != "+\(parts[0])" { return "+\(parts[0])" }
        return " "
    }

    private func reload() {
        let count = min(max(Int(pageSize), messages.count), maxLoaded)
        #if DEBUG
        let t0 = CFAbsoluteTimeGetCurrent()
        #endif
        messages = (try? model.core?.messages(chatId: chatId, beforeTimestamp: nil, limit: UInt32(count))) ?? []
        #if DEBUG
        let t1 = CFAbsoluteTimeGetCurrent()
        if model.benchStart > 0 {
            let start = model.benchStart
            DispatchQueue.main.async {
                let t2 = CFAbsoluteTimeGetCurrent()
                FileHandle.standardError.write("[bench] query \(Int((t1 - t0) * 1000)) ms, select→query \(Int((t0 - start) * 1000)) ms, select→next runloop \(Int((t2 - start) * 1000)) ms, \(messages.count) msgs, mem \(memoryFootprint() / 1_048_576) MB\n".data(using: .utf8)!)
            }
        }
        #endif
        if messages.count < count { hasOlder = false }
        if !loaded {
            // Let the first layout settle at the bottom before showing it.
            DispatchQueue.main.async { loaded = true }
        }
    }

    /// Asks the phone for older messages; they show up when they arrive.
    private func askPhone() {
        guard !askedPhone || phoneGaveUp else { return }
        askedPhone = true
        phoneGaveUp = false
        let core = model.core, id = chatId
        DispatchQueue.global(qos: .userInitiated).async {
            try? core?.requestHistory(chatId: id, count: 50)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { phoneGaveUp = true }
    }

    private func loadOlder() {
        guard let oldest = messages.first else { return }
        let page = (try? model.core?.messages(chatId: chatId, beforeTimestamp: oldest.timestamp, limit: pageSize)) ?? []
        if page.count < Int(pageSize) {
            hasOlder = false
            // Nothing older here: the phone may still have it.
            askPhone()
        }
        // Messages sharing the boundary second may come back again.
        let known = Set(messages.map(\.id))
        let fresh = page.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return }
        messages.insert(contentsOf: fresh, at: 0)
        pendingAnchor = oldest.id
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
    @State private var emojiShown = false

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
                Button { emojiShown = true } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                        .frame(height: 34)
                }
                .buttonStyle(.plain)
                .help("Emoji")
                .accessibilityLabel("Emoji")
                .popover(isPresented: $emojiShown, arrowEdge: .top) {
                    EmojiPicker { emoji in draft.append(emoji) }
                }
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

/// The last page of the few most recent chats, so reopening one (and SwiftUI
/// re-creating the view, which it does often) costs no query. Small on purpose.
@MainActor
enum FirstPages {
    private static var entries: [(chat: String, revision: Int, page: [ChatMessage])] = []

    static func page(_ chat: String, revision: Int, load: () -> [ChatMessage]) -> [ChatMessage] {
        if let i = entries.firstIndex(where: { $0.chat == chat }) {
            let entry = entries.remove(at: i)
            if entry.revision == revision {
                entries.append(entry)
                return entry.page
            }
        }
        let page = load()
        entries.append((chat, revision, page))
        if entries.count > 5 { entries.removeFirst() }
        return page
    }
}

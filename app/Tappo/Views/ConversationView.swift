import SwiftUI

/// One chat. Only a window of messages is loaded at a time; scrolling to the
/// top loads the previous page from the core's database.
struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let chatId: String

    /// The loaded messages of `storedFor`. Right after switching chat they
    /// are still the previous chat's: `messages` then reads the new chat's
    /// first page instead, so the switch takes one pass, not two.
    @State private var stored: [ChatMessage]
    @State private var storedFor: String
    private var messages: [ChatMessage] {
        get {
            storedFor == chatId ? stored : Self.firstPage(chatId, core: model.core, revision: model.revision(of: chatId))
        }
        nonmutating set {
            stored = newValue
            if storedFor != chatId { storedFor = chatId }
            // Coming back to this chat shows exactly these rows: its table,
            // kept in the background, then has nothing to redo.
            FirstPages.remember(chatId, revision: model.revision(of: chatId), newValue)
        }
    }
    @State private var hasOlder = true
    /// At the first message this Mac has: offer to ask the phone for more.
    @State private var atTop = false
    /// The text being written, in a box: the chat view only hands it to the
    /// composer and reads it when sending, so a keystroke redraws the
    /// composer alone, never the message list around it.
    @State private var draftBox = DraftBox()
    @FocusState private var composerFocused: Bool

    private let pageSize: UInt32 = 60
    /// Upper bound on what stays in memory for an open chat.
    private let maxLoaded = 600

    @State private var loaded: Bool
    @State private var atBottom = true
    @State private var unseen = 0
    /// The floating composer's height: the messages keep that much room
    /// below them, so the last one shows above the bar.
    @State private var composerHeight: CGFloat = 60
    @State private var showingInfo = false
    @State private var askedPhone = false
    @State private var phoneGaveUp = false

    @State private var scrollRequest = 0
    @State private var pinned: [PinnedMessage] = []
    @State private var pinIndex = 0
    @State private var reveal: (id: String, count: Int)?
    /// Bumped when a group's members arrive (they are in `memberCache`).
    @State private var membersLoaded = 0
    @State private var attachments: [URL] = []
    @State private var pasteMonitor: Any?
    /// More than the usual window of messages, after jumping far back.
    @State private var jumpLimit = 0
    @State private var confirm: PendingChatAction?
    @State private var searching = false
    @State private var query = ""
    @State private var hits: [String] = []
    @State private var hitIndex = 0

    /// The view lives on from chat to chat (so does its message table): a
    /// new chat replaces the state instead of rebuilding everything.
    init(chatId: String, core: TappoCore?, revision: Int) {
        self.chatId = chatId
        #if DEBUG
        Bench.mark("init")
        #endif
        let first = Self.firstPage(chatId, core: core, revision: revision)
        #if DEBUG
        Bench.mark("page")
        #endif
        _stored = State(initialValue: first)
        _storedFor = State(initialValue: chatId)
        _loaded = State(initialValue: true)
        _hasOlder = State(initialValue: first.count >= 25)
    }

    private static func firstPage(_ chatId: String, core: TappoCore?, revision: Int) -> [ChatMessage] {
        FirstPages.page(chatId, revision: revision) {
            (try? core?.messages(chatId: chatId, beforeTimestamp: nil, limit: 25)) ?? []
        }
    }

    var body: some View {
        #if DEBUG
        let _ = Bench.mark("body")
        #endif
        let chat = model.selectedChat
        withEditing(stack)
            // Under the details the chat steps aside, as in a navigation
            // push: nothing of it shows under the toolbar either.
            .opacity(showingInfo ? 0 : 1)
            .offset(x: showingInfo ? -60 : 0)
            // Animated here only: the toolbar must switch in one go, with
            // no in-between state of its capsules.
            .animation(.easeOut(duration: 0.2), value: showingInfo)
        // WhatsApp for Mac's header: profile on the left, the pinned
        // message in the middle, the buttons on the right, each a glass
        // capsule of the toolbar; the messages run on under it.
        // The details take the conversation's place and slide in from the
        // right, as a navigation push does (Telegram for Mac).
        .overlay {
            ZStack {
                if showingInfo, let chat {
                    ChatInfoView(chat: chat,
                                 onSearch: { showingInfo = false; searching = true },
                                 confirm: $confirm)
                        .transition(.move(edge: .trailing))
                }
            }
            .animation(.easeOut(duration: 0.2), value: showingInfo)
        }
        .modifier(HiddenTitle(title: chat?.title ?? ""))
        .task(id: "\(chatId)|\(model.pendingJump?.messageId ?? "")") {
            guard let target = model.pendingJump, target.chatId == chatId else { return }
            model.pendingJump = nil
            try? await Task.sleep(for: .milliseconds(150))  // the table first shows the chat
            jump(to: target.messageId)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if showingInfo {
                    // Back to the conversation, round like Telegram's.
                    Button { showingInfo = false } label: {
                        Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                    }
                    .keyboardShortcut(.cancelAction)
                    .help("Torna alla chat (Esc)")
                    .accessibilityLabel("Indietro")
                } else if let chat {
                    Button { showingInfo.toggle() } label: {
                        ProfileLabel(chat: chat, subtitle: subtitle(chat), model: model)
                    }
                    .buttonStyle(.plain)
                    .help("Dettagli della chat")
                    .accessibilityLabel("Dettagli di \(chat.title)")
                }
            }
            if !pinned.isEmpty && !showingInfo {
                ToolbarItem(placement: .principal) {
                    PinnedBar(pinned: pinned, index: pinIndex % pinned.count,
                              onSelect: { message in
                                  reveal = (message.messageId, (reveal?.count ?? 0) + 1)
                                  pinIndex += 1
                              },
                              onJump: { message in
                                  reveal = (message.messageId, (reveal?.count ?? 0) + 1)
                              })
                }
            }
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
            if !showingInfo {
            ToolbarItem {
                Button { searching.toggle(); if !searching { query = ""; hits = [] } } label: {
                    Image(systemName: "magnifyingglass")
                }
                .keyboardShortcut("f", modifiers: .command)
                .help("Cerca nella chat (⌘F)")
                .accessibilityLabel("Cerca nella chat")
            }
            ToolbarItem {
                if let chat = model.selectedChat {
                    Menu {
                        ChatMenu(chat: chat, confirm: $confirm)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .help("Altre azioni sulla chat")
                    .accessibilityLabel("Altre azioni sulla chat")
                }
            }
            }
        }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { pending in
            Button(pending.button, role: .destructive) { model.chatAction(pending.chatId, pending.action) }
        } message: { pending in
            Text(pending.message)
        }
        .onAppear {
            loadExtras()
            if model.openedUnread.chatId == chatId { unseen = model.openedUnread.count }
            composerFocused = true
        }
        .onChange(of: chatId) {
            #if DEBUG
            Bench.mark("onChange")
            defer { Bench.mark("onChanged") }
            #endif
            // Another chat in the same view: start over with its first page.
            // Only what differs is written: every write is another pass.
            let first = Self.firstPage(chatId, core: model.core, revision: model.revision(of: chatId))
            if hasOlder != (first.count >= 25) { hasOlder = first.count >= 25 }
            if !atBottom { atBottom = true }
            // Opened at the first unread: the button down shows how many.
            let opened = model.openedUnread.chatId == chatId ? model.openedUnread.count : 0
            if unseen != opened { unseen = opened }
            if askedPhone { askedPhone = false }
            if atTop { atTop = false }
            if showingInfo { showingInfo = false }
            if phoneGaveUp { phoneGaveUp = false }
            if !draftBox.text.isEmpty { draftBox.text = "" }
            if !draftBox.mentions.isEmpty { draftBox.mentions = [] }
            if model.replyingTo != nil { model.replyingTo = nil }
            if pinIndex != 0 { pinIndex = 0 }
            if !attachments.isEmpty { attachments = [] }
            if jumpLimit != 0 { jumpLimit = 0 }
            if searching { searching = false }
            if !query.isEmpty { query = "" }
            if !hits.isEmpty { hits = [] }
            loadExtras()
            if !composerFocused && !ChatTable.browsingByKeys { composerFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .chatReselected)) { note in
            if showingInfo, note.object as? String == chatId { showingInfo = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .typeIntoComposer)) { note in
            ChatTable.browsingByKeys = false
            // Off and on again: the state may still say focused while the
            // list holds the keyboard.
            composerFocused = false
            DispatchQueue.main.async {
                composerFocused = true
                if let event = note.object as? NSEvent {
                    DispatchQueue.main.async {
                        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                            editor.keyDown(with: event)
                        }
                    }
                }
            }
        }
        // Members need the connection, which may come after the chat opens.
        .onChange(of: model.connection) {
            if model.connection == .connected { loadExtras() }
        }
        .onChange(of: model.revision(of: chatId)) {
            reload()
            pinned = (try? model.core?.pinnedMessages(chatId: chatId)) ?? []
        }
        // Like WhatsApp: when a voice note ends, the next one in a row starts.
        .onReceive(AudioCenter.shared.$finishedId) { finished in
            guard let finished, let index = messages.firstIndex(where: { $0.id == finished }),
                  index + 1 < messages.count, messages[index + 1].kind == .voice else { return }
            AudioMessageView.autoplay(model, messages[index + 1])
        }
        .onDisappear { model.replyingTo = nil }
    }

    /// Why we may not write here, or nil when we may (or do not know yet).
    private var blockedReason: String? {
        switch model.selectedChat?.sendRule ?? .unknown {
        case .adminsOnly: return "Solo gli amministratori possono inviare messaggi"
        case .notMember: return "Non fai più parte di questo gruppo"
        default: return nil
        }
    }

    private var stack: some View {
        let chat = model.selectedChat
        return         ZStack(alignment: .bottom) {
            ZStack {
            // Under the toolbar and the sidebar's glass too, as in Messages:
            // no band of window background between the sidebar and the chat.
            WallpaperView()
                .ignoresSafeArea(edges: [.top, .leading])
            // The messages run on under the toolbar, as in Messages: the
            // list reaches the top and starts its content below the bar.
            GeometryReader { geo in
            MessageListView(
                chatId: chatId,
                // Right after switching, the state still holds the previous
                // chat until onChange runs: show the new one in this pass.
                messages: messages,
                isGroup: chat?.isGroup ?? chatId.hasSuffix("@g.us"),
                model: model,
                onReply: { message in model.replyingTo = message; composerFocused = true },
                onNearTop: { if hasOlder { loadOlder() } else if !messages.isEmpty { atTop = true } },
                onBottomChange: { bottom in atBottom = bottom; if bottom { unseen = 0; atTop = false } },
                scrollToBottomRequest: scrollRequest,
                pinnedIds: Set(pinned.map(\.messageId)),
                revealRequest: reveal,
                unreadCount: model.openedUnread.chatId == chatId ? model.openedUnread.count : 0,
                onJump: { jump(to: $0) },
                topInset: geo.safeAreaInsets.top,
                // The messages scroll on under the floating bar.
                bottomInset: composerHeight
            )
            .ignoresSafeArea(edges: .top)
            .overlay(alignment: .top) {
                // Only on a click: a request the phone can't answer (WhatsApp
                // closed on it) leaves its sync hanging, and it nags.
                if atTop && !messages.isEmpty {
                    Button {
                        askedPhone = false
                        askPhone()
                    } label: {
                        Group {
                            if askedPhone && !phoneGaveUp {
                                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Chiedo al telefono…") }
                            } else {
                                Label("Carica messaggi più vecchi dal telefono", systemImage: "arrow.down.circle")
                            }
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .transition(.opacity)
                }
            }
            }
            }
            // Search floats over the chat in a glass capsule, as in Telegram.
            .overlay(alignment: .top) {
                if searching {
                    SearchBar(query: $query, position: hits.isEmpty ? nil : (hitIndex + 1, hits.count),
                              onSubmit: runSearch, onOlder: { step(-1) }, onNewer: { step(1) },
                              onClose: { searching = false; query = ""; hits = [] })
                        .padding(.horizontal, 12)
                        // ~8 pt under the header's capsules, as in Telegram.
                        .padding(.top, 0)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: searching)
            .overlay {
                if messages.isEmpty {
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
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        scrollRequest += 1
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
                    .padding(.bottom, composerHeight)
                    .accessibilityLabel("Vai in fondo")
                }
            }
            .onChange(of: messages.last?.id) { old, new in
                guard old != nil, new != old, !atBottom, messages.last?.fromMe == false else { return }
                unseen += 1
            }

            Group {
                if let reason = blockedReason {
                    // Where the bar was: one glass line saying why, nothing to send with.
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: ComposerView.barHeight)
                        .modifier(GlassLine())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                } else {
                ComposerView(draft: $draftBox.text, mentions: $draftBox.mentions, attachments: $attachments, focused: $composerFocused,
                             onVoice: { model.send(voice: $0, in: chatId) }) {
                    let draft = draftBox.text
                    if let editing = model.editing {
                        model.edit(editing, to: draft)
                    } else if !attachments.isEmpty {
                        model.send(files: attachments, caption: draft, in: chatId)
                        attachments = []
                    } else {
                        let out = draftBox.outgoing()
                        model.send(out.text, in: chatId, mentions: out.jids)
                    }
                    draftBox.text = ""
                    draftBox.mentions = []
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
                }
            }
            // Ask, each time the group opens, whether we may write there.
            .task(id: chatId) { model.refreshSendRule(chatId) }
        }
    }

    private func withEditing(_ content: some View) -> some View {
        content
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard blockedReason == nil else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    DispatchQueue.main.async { add([url]) }
                }
            }
            return true
        }
        .onChange(of: model.editing?.id) {
            if let editing = model.editing, editing.chatId == chatId {
                attachments = []
                model.replyingTo = nil
                draftBox.text = MessageFormatter.plain(editing.text ?? "")
                composerFocused = true
            }
        }
        .confirmationDialog(
            model.deletingAlong.isEmpty ? "Eliminare il messaggio?" : "Eliminare l'album (\(model.deletingAlong.count + 1) foto)?",
            isPresented: Binding(get: { model.deleting?.chatId == chatId },
                                 set: { if !$0 { model.deleting = nil; model.deletingAlong = [] } }),
            presenting: model.deleting
        ) { message in
            // An album goes as a whole: one delete for each of its photos.
            let all = [message] + model.deletingAlong
            if all.allSatisfy({ $0.fromMe && !$0.deleted
                && Date().timeIntervalSince1970 - TimeInterval($0.timestamp) < 60 * 3600 }) {
                Button("Elimina per tutti", role: .destructive) { for m in all { model.delete(m, forEveryone: true) } }
            }
            Button("Elimina per me", role: .destructive) { for m in all { model.delete(m, forEveryone: false) } }
            Button("Annulla", role: .cancel) {}
        } message: { _ in
            Text("\"Elimina per me\" lo toglie solo da questo Mac.")
        }
        .onAppear(perform: installPasteMonitor)
        .onDisappear {
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            pasteMonitor = nil
        }
    }

    private func add(_ urls: [URL]) {
        model.editing = nil
        attachments.append(contentsOf: urls.filter { !attachments.contains($0) }.prefix(30 - attachments.count))
        composerFocused = true
    }

    /// Command-V with a picture or files on the clipboard attaches them
    /// (text still pastes as usual).
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "TappoAttach") { add([URL(fileURLWithPath: path)]) }
        // `-TappoSearch <text>`: searches the open chat and goes three results back.
        if let text = UserDefaults.standard.string(forKey: "TappoSearch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                searching = true
                query = text
                runSearch()
                step(-1); step(-1); step(-1)
                FileHandle.standardError.write("[search] \(hits.count) hits, at \(hitIndex + 1), loaded \(messages.count)\n".data(using: .utf8)!)
            }
        }
        #endif
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Shift- or Option-Return in the composer: a new line where the
            // cursor is, never a send. Handled here, before the text field,
            // which otherwise treats every Return the same.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 36 || event.keyCode == 76,
               !flags.intersection([.shift, .option]).isEmpty, flags.isDisjoint(with: [.command, .control]),
               composerFocused, event.window?.isKeyWindow == true, NSApp.keyWindow?.attachedSheet == nil,
               let editor = event.window?.firstResponder as? NSTextView, !editor.hasMarkedText() {
                editor.insertNewlineIgnoringFieldEditor(nil)
                return nil
            }
            // ⌥⌘↑ ⌥⌘↓ go to the previous or next chat. Up in an empty
            // composer edits our last message, as in Telegram and Slack.
            if event.keyCode == 125 || event.keyCode == 126,
               event.window?.isKeyWindow == true, NSApp.keyWindow?.attachedSheet == nil {
                let plain = flags.intersection([.command, .option, .control, .shift]).isEmpty
                let always = flags.intersection([.command, .option, .control, .shift]) == [.command, .option]
                let editor = event.window?.firstResponder as? NSTextView
                if plain, event.keyCode == 126, composerFocused, editor?.string.isEmpty == true,
                   editor?.hasMarkedText() == false, attachments.isEmpty, model.replyingTo == nil, model.editing == nil {
                    // Our very last message only: an older one is never picked.
                    if let mine = messages.last(where: { $0.fromMe && $0.kind != .system }), MessageBubble.canEdit(mine) {
                        model.editing = mine
                        return nil
                    }
                    return event
                }
                if always {
                    let list = model.chats
                    if let current = list.firstIndex(where: { $0.id == model.selectedChatId }) {
                        let next = current + (event.keyCode == 125 ? 1 : -1)
                        if list.indices.contains(next) { model.selectedChatId = list[next].id }
                    } else if let first = list.first {
                        model.selectedChatId = first.id
                    }
                    return nil
                }
            }
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  event.window?.isKeyWindow == true,
                  NSApp.keyWindow?.attachedSheet == nil
            else { return event }
            let board = NSPasteboard.general
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                add(urls)
                return nil
            }
            if board.string(forType: .string) == nil,
               let data = board.data(forType: .png) ?? board.data(forType: .tiff),
               let url = Attachments.save(pasted: data) {
                add([url])
                return nil
            }
            return event
        }
    }

    /// Pinned messages now; group members from the network, then cached.
    private func loadExtras() {
        let current = chatId, pinCore = model.core
        if !pinned.isEmpty { pinned = [] }
        DispatchQueue.global(qos: .userInitiated).async {
            let list = (try? pinCore?.pinnedMessages(chatId: current)) ?? []
            guard !list.isEmpty else { return }
            DispatchQueue.main.async { if chatId == current { pinned = list } }
        }
        if model.connection == .connected {
            model.core?.subscribePresence(chatId: chatId)
        }
        guard chatId.hasSuffix("@g.us") else { return }
        let id = chatId, core = model.core
        if Self.memberCache[id] != nil { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let names: [String]
            do { names = try core?.groupMembers(chatId: id) ?? [] } catch {
                #if DEBUG
                FileHandle.standardError.write("[members] \(error)\n".data(using: .utf8)!)
                #endif
                return
            }
            guard !names.isEmpty else { return }
            let text = names.joined(separator: ", ")
            #if DEBUG
            FileHandle.standardError.write("[members] \(names.count) names, \(names.filter { $0.hasPrefix("+") }.count) numbers\n".data(using: .utf8)!)
            #endif
            DispatchQueue.main.async {
                Self.memberCache[id] = text
                if chatId == id { membersLoaded += 1 }
            }
        }
    }

    @MainActor private static var memberCache: [String: String] = [:]

    private func subtitle(_ chat: ChatSummary?) -> String {
        guard let chat else { return "" }
        if let activity = model.activityText(chat.id) { return activity }
        if chat.isGroup { _ = membersLoaded; return Self.memberCache[chat.id] ?? "Gruppo" }
        if let presence = model.presence[chat.id] {
            if presence.online { return "online" }
            if let seen = presence.lastSeen, seen > 0 { return Self.lastSeen(seen) }
        }
        return ""
    }

    /// "ultimo accesso oggi alle 12:30", "ieri alle…", "il 12/12 alle…".
    static func lastSeen(_ seconds: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let time = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "ultimo accesso oggi alle \(time)" }
        if calendar.isDateInYesterday(date) { return "ultimo accesso ieri alle \(time)" }
        return "ultimo accesso il \(date.formatted(.dateTime.day().month(.twoDigits))) alle \(time)"
    }

    private func reload() {
        let count = min(max(25, messages.count), max(maxLoaded, jumpLimit))
        messages = (try? model.core?.messages(chatId: chatId, beforeTimestamp: nil, limit: UInt32(count))) ?? []
        if messages.count < count { hasOlder = false }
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

    /// Brings a message into view, loading what lies between if needed.
    private func jump(to id: String) {
        if !messages.contains(where: { $0.id == id }) {
            guard let needed = try? model.core?.countFrom(chatId: chatId, messageId: id) else {
                NSSound.beep()  // not on this Mac
                return
            }
            let limit = min(Int(needed) + 15, 5000)
            jumpLimit = max(jumpLimit, limit)
            messages = (try? model.core?.messages(chatId: chatId, beforeTimestamp: nil, limit: UInt32(limit))) ?? messages
            hasOlder = messages.count >= limit
        }
        // Next update: the table has the rows by then.
        DispatchQueue.main.async { reveal = (id, (reveal?.count ?? 0) + 1) }
    }

    private func runSearch() {
        hits = (try? model.core?.searchInChat(chatId: chatId, query: query)) ?? []
        hitIndex = max(0, hits.count - 1)
        if let last = hits.last { jump(to: last) }
    }

    private func step(_ delta: Int) {
        guard !hits.isEmpty else { return }
        hitIndex = (hitIndex + delta + hits.count) % hits.count
        jump(to: hits[hitIndex])
    }

    private func loadOlder() {
        guard let oldest = messages.first else { return }
        let page = (try? model.core?.messages(chatId: chatId, beforeTimestamp: oldest.timestamp, limit: pageSize)) ?? []
        if page.count < Int(pageSize) {
            hasOlder = false
            // Never ask the phone by itself: with WhatsApp closed on the
            // iPhone such a request stalls, and the phone then nags
            // ("sync interrupted, open WhatsApp to resume"). Only the
            // "Chiedi al telefono" button asks.
        }
        // Messages sharing the boundary second may come back again.
        let known = Set(messages.map(\.id))
        let fresh = page.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return }
        messages.insert(contentsOf: fresh, at: 0)
        if messages.count > maxLoaded * 2 { messages.removeLast(messages.count - maxLoaded * 2) }
    }

}

@Observable
final class DraftBox {
    var text = ""
    /// People tagged in `text` (as "@Name"), with the JID each stands for.
    var mentions: [Mention] = []

    struct Mention: Equatable {
        let name: String
        let jid: String
    }

    /// The text to send, each "@Name" written back as "@" and the JID's
    /// user part as WhatsApp expects, and the JIDs tagged.
    func outgoing() -> (text: String, jids: [String]) {
        var text = self.text
        var jids: [String] = []
        for m in mentions where text.contains("@" + m.name) {
            let user = m.jid.split(separator: "@").first.map(String.init) ?? m.jid
            text = text.replacingOccurrences(of: "@" + m.name, with: "@" + user)
            if !jids.contains(m.jid) { jids.append(m.jid) }
        }
        return (text, jids)
    }
}

/// A member's photo when Tappo has it, else the initial on their colour.
private struct MemberPhoto: View {
    @Environment(AppModel.self) private var model
    let member: GroupMember
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(String(member.name.prefix(1)).uppercased())
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.tint(for: member.mentionId))
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
        .task(id: member.id) {
            let core = model.core, id = member.id
            image = await Task.detached(priority: .userInitiated) {
                core?.avatarPath(chatId: id).flatMap { NSImage(contentsOfFile: $0) }
            }.value
        }
    }
}

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: String
    @Binding var mentions: [DraftBox.Mention]
    @Binding var attachments: [URL]
    var focused: FocusState<Bool>.Binding
    let onVoice: (VoiceRecorder.Recording) -> Void
    let onSend: () -> Void
    @State private var emojiShown = false
    /// The word whose suggestion was closed with Esc: not offered again.
    @State private var dismissedToken: String?
    @State private var suggestionIndex = 0
    @State private var gifs: [Giphy.Gif] = []
    @State private var gifIndex = 0

    private var gifQuery: String? { attachments.isEmpty && model.editing == nil ? GifPanel.query(in: draft) : nil }

    // MARK: Tags ("@" in a group)

    @State private var members: [GroupMember] = []
    @State private var membersFor: String?
    @State private var mentionIndex = 0
    /// The "@word" closed with Esc: not offered again.
    @State private var dismissedMention: String?

    /// The "@word" being written at the end of the draft, in a group.
    private var mentionToken: String? {
        guard gifQuery == nil, model.editing == nil, let chat = model.selectedChatId, chat.hasSuffix("@g.us"),
              let r = draft.range(of: "(?:^|\\s)@[^\\s@]*$", options: .regularExpression) else { return nil }
        let token = draft[r].trimmingCharacters(in: .whitespacesAndNewlines)
        return token == dismissedMention ? nil : token
    }

    /// A row of the "@" list: GIF search first, as in Telegram, then people.
    private enum MentionRow: Hashable {
        case gif
        case person(GroupMember)
    }

    private var mentionCandidates: [MentionRow] {
        guard let token = mentionToken else { return [] }
        let query = String(token.dropFirst())
        let people = members.filter { !$0.isMe && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
        let gif = query.isEmpty || "gif".hasPrefix(query.lowercased())
        return (gif ? [.gif] : []) + people.map { .person($0) }
    }

    /// The group's members, fetched once per chat off the main thread.
    private func loadMembers() {
        guard let chat = model.selectedChatId, membersFor != chat else { return }
        membersFor = chat
        members = []
        let core = model.core
        DispatchQueue.global(qos: .userInitiated).async {
            let list = (try? core?.groupInfo(chatId: chat))?.members ?? []
            DispatchQueue.main.async { if membersFor == chat { members = list } }
        }
    }

    private func acceptMention() -> Bool {
        let list = mentionCandidates
        guard !list.isEmpty, let at = draft.lastIndex(of: "@") else { return false }
        switch list[min(mentionIndex, list.count - 1)] {
        case .gif:
            // Into the GIF search, the panel taking the list's place.
            draft = String(draft[..<at]) + "@gif "
        case .person(let person):
            draft = String(draft[..<at]) + "@" + person.name + " "
            if !mentions.contains(where: { $0.name == person.name }) {
                mentions.append(DraftBox.Mention(name: person.name, jid: person.mentionId))
            }
        }
        mentionIndex = 0
        return true
    }

    private static let mentionRowHeight: CGFloat = 42

    /// Over the composer like the GIF panel, as wide as the field: at most
    /// six rows, then it scrolls; the selected row follows the arrows.
    private var mentionList: some View {
        let list = mentionCandidates
        let selected = min(mentionIndex, max(list.count - 1, 0))
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.offset) { index, row in
                        Button {
                            mentionIndex = index
                            _ = acceptMention()
                        } label: {
                            mentionRow(row, selected: index == selected)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: mentionIndex) { _, new in proxy.scrollTo(new) }
        }
        .frame(height: Self.mentionRowHeight * CGFloat(min(list.count, 6)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .background(RoundedRectangle(cornerRadius: 14).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.secondary.opacity(0.2)))
        .shadow(radius: 8, y: 2)
    }

    private func mentionRow(_ row: MentionRow, selected: Bool) -> some View {
        HStack(spacing: 10) {
            switch row {
            case .gif:
                Text("GIF")
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.accentColor))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Cerca GIF")
                    Text("@gif").font(.caption).foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                }
            case .person(let person):
                MemberPhoto(member: person)
                Text(person.name).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(selected ? .white : .primary)
        .padding(.horizontal, 12)
        .frame(height: Self.mentionRowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor : .clear)
        .contentShape(Rectangle())
    }

    private func sendGif(_ gif: Giphy.Gif) {
        guard let chatId = model.selectedChatId else { return }
        model.send(gif: gif, in: chatId)
        draft = ""
        gifs = []
    }
    @ObservedObject private var recorder = VoiceRecorder.shared

    private var suggestions: [String] {
        let token = EmojiSuggestions.token(draft)
        guard token != nil, token != dismissedToken else { return [] }
        return EmojiSuggestions.suggestions(for: draft)
    }

    private func acceptSuggestion() -> Bool {
        let list = suggestions
        guard !list.isEmpty else { return false }
        let emoji = list[min(suggestionIndex, list.count - 1)]
        EmojiCatalog.used(emoji)
        draft = EmojiSuggestions.apply(emoji, to: draft)
        suggestionIndex = 0
        return true
    }

    private var suggestionBar: some View {
        HStack(spacing: 2) {
            ForEach(Array(suggestions.enumerated()), id: \.offset) { index, emoji in
                Button {
                    suggestionIndex = index
                    _ = acceptSuggestion()
                } label: {
                    Text(emoji)
                        .font(.system(size: 22))
                        .frame(width: 34, height: 32)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(index == min(suggestionIndex, suggestions.count - 1) ? Palette.accent.opacity(0.25) : .clear))
                }
                .buttonStyle(.plain)
                .help(EmojiCatalog.names[emoji]?.components(separatedBy: "  ").first ?? "")
            }
            Text(suggestions.count > 1 ? "← → per scegliere, Tab o Invio per inserire" : "Tab o Invio per inserire")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 12).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
        .shadow(radius: 6, y: 2)
    }
    @State private var micDenied = false

    var body: some View {
        VStack(spacing: 0) {
            if !attachments.isEmpty {
                AttachmentStrip(attachments: $attachments)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if let editing = model.editing {
                HStack(spacing: 8) {
                    Image(systemName: "pencil").foregroundStyle(Palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Modifica messaggio").font(.caption.weight(.semibold)).foregroundStyle(Palette.accent)
                        Text(editing.text ?? "").font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.editing = nil
                        draft = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Annulla modifica")
                }
                .frame(height: 34)
                .padding(.horizontal, 12)
                // Floating over the chat like the bar: a glass card.
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 8)
            } else if let reply = model.replyingTo {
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
                .padding(.horizontal, 12)
                // Floating over the chat like the bar: a glass card.
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            if recorder.isRecording {
                RecordingBar(recorder: recorder, onSend: {
                    if let chatId = model.selectedChatId { model.recording(false, in: chatId) }
                    if let recording = recorder.stop() { onVoice(recording) } else { NSSound.beep() }
                })
                .onDisappear {
                    if let chatId = model.selectedChatId { model.recording(false, in: chatId) }
                }
            } else {
            // Telegram's bar: a round glass button each side and the field a
            // glass capsule between them, the emoji inside it on the right.
            HStack(alignment: .bottom, spacing: 8) {
                Button(action: pickFiles) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.barHeight, height: Self.barHeight)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .modifier(GlassCircle())
                .disabled(model.editing != nil)
                .help("Allega foto, video o documenti")
                .accessibilityLabel("Allega")
                TextField(attachments.isEmpty ? "Scrivi un messaggio…" : "Aggiungi una didascalia", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused(focused)
                    // Return sends; Shift- or Option-Return starts a new line.
                    .onKeyPress(.return, phases: .down) { press in
                        // Shift/Option-Return become new lines in ConversationView's key monitor.
                        if !press.modifiers.isDisjoint(with: [.shift, .option]) { return .ignored }
                        if gifQuery != nil {
                            if gifs.indices.contains(gifIndex) { sendGif(gifs[gifIndex]) }
                            return .handled
                        }
                        if acceptMention() { return .handled }
                        if acceptSuggestion() { return .handled }
                        send()
                        return .handled
                    }
                    .onKeyPress(.tab) { acceptMention() || acceptSuggestion() ? .handled : .ignored }
                    .onKeyPress(.upArrow) {
                        guard !mentionCandidates.isEmpty else { return .ignored }
                        mentionIndex = max(0, min(mentionIndex, mentionCandidates.count - 1) - 1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard !mentionCandidates.isEmpty else { return .ignored }
                        mentionIndex = min(mentionCandidates.count - 1, mentionIndex + 1)
                        return .handled
                    }
                    .onKeyPress(.leftArrow) {
                        if gifQuery != nil, !gifs.isEmpty {
                            gifIndex = max(0, gifIndex - 1)
                            return .handled
                        }
                        guard suggestions.count > 1 else { return .ignored }
                        suggestionIndex = max(0, suggestionIndex - 1)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        if gifQuery != nil, !gifs.isEmpty {
                            gifIndex = min(gifs.count - 1, gifIndex + 1)
                            return .handled
                        }
                        guard suggestions.count > 1 else { return .ignored }
                        suggestionIndex = min(suggestions.count - 1, suggestionIndex + 1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        if let token = mentionToken, !mentionCandidates.isEmpty {
                            dismissedMention = token
                            return .handled
                        }
                        if gifQuery != nil {
                            draft = ""
                            gifs = []
                            return .handled
                        }
                        if !suggestions.isEmpty {
                            dismissedToken = EmojiSuggestions.token(draft)
                            return .handled
                        }
                        if model.editing != nil {
                            model.editing = nil
                            draft = ""
                            return .handled
                        }
                        if !attachments.isEmpty {
                            attachments = []
                            return .handled
                        }
                        guard model.replyingTo != nil else { return .ignored }
                        model.replyingTo = nil
                        return .handled
                    }
                    .onChange(of: draft) { old, new in
                        // A tag goes as one piece: one character deleted
                        // inside "@Name" takes the whole tag.
                        if new.count == old.count - 1 {
                            for m in mentions {
                                guard let r = old.range(of: "@" + m.name),
                                      new.hasPrefix(old[..<r.lowerBound]), new.hasSuffix(old[r.upperBound...]) else { continue }
                                draft = String(old[..<r.lowerBound]) + String(old[r.upperBound...])
                                return
                            }
                        }
                        suggestionIndex = 0
                        if mentionToken != nil { loadMembers() } else { mentionIndex = 0 }
                        if let dismissed = dismissedMention, !new.hasSuffix(dismissed) { dismissedMention = nil }
                        // A tag whose name was deleted is no longer one.
                        if !mentions.isEmpty { mentions.removeAll { !new.contains("@" + $0.name) } }
                        if EmojiSuggestions.token(new) != dismissedToken { dismissedToken = nil }
                        // No "sta scrivendo" while searching GIFs.
                        if GifPanel.query(in: new) != nil { return }
                        if !new.isEmpty, model.editing == nil, let chatId = model.selectedChatId { model.userTyped(in: chatId) }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 40)
                    .padding(.vertical, 10)
                    .frame(minHeight: Self.barHeight)
                    // The whole capsule, padding included, starts typing: a
                    // click there puts the caret at the nearest point.
                    // Behind the text field, so clicks on the text itself
                    // stay the field's own (selecting, placing the caret).
                    .background {
                        Color.clear
                            .contentShape(RoundedRectangle(cornerRadius: Self.barHeight / 2, style: .continuous))
                            .onTapGesture { focusAtClick() }
                    }
                    .modifier(TextPointer())
                    .overlay(alignment: .bottomTrailing) {
                        Button { emojiShown = true } label: {
                            Image(systemName: "face.smiling")
                                .font(.system(size: 19))
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: Self.barHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(ArrowPointer())
                        .padding(.trailing, 4)
                        .help("Emoji")
                        .accessibilityLabel("Emoji")
                        .popover(isPresented: $emojiShown, arrowEdge: .top) {
                            EmojiPicker { emoji in draft.append(emoji) }
                        }
                    }
                    .modifier(GlassField())
                    .overlay(alignment: .bottom) {
                        if let query = gifQuery {
                            GifPanel(query: query, results: $gifs, selected: $gifIndex, onPick: sendGif)
                                .offset(y: -50)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        // As the GIF panel: above the field, never over it.
                        if !mentionCandidates.isEmpty {
                            mentionList.offset(y: -50)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if !mentionCandidates.isEmpty {
                            EmptyView()
                        } else if gifQuery == nil, !suggestions.isEmpty {
                            suggestionBar.offset(y: -48).fixedSize()
                        }
                    }
                if showsMic {
                    Button {
                        Task {
                            micDenied = !(await recorder.start())
                            if !micDenied, let chatId = model.selectedChatId { model.recording(true, in: chatId) }
                        }
                    } label: {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.barHeight, height: Self.barHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .modifier(GlassCircle())
                    .disabled(model.connection != .connected)
                    .help("Registra una nota vocale")
                    .accessibilityLabel("Registra una nota vocale")
                    .alert("Tappo non può usare il microfono", isPresented: $micDenied) {
                        Button("Apri Impostazioni di Sistema") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                        }
                        Button("Annulla", role: .cancel) {}
                    } message: {
                        Text("Consenti l'accesso in Impostazioni di Sistema > Privacy e sicurezza > Microfono.")
                    }
                } else {
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: Self.barHeight, height: Self.barHeight)
                        .background(Circle().fill(canSend ? Palette.accent : Color.secondary.opacity(0.5)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Invia")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            }
        }
        // No band: the glass floats over the chat, which runs on under it.
    }

    /// Focus from a click on the field's padding: the caret where the click
    /// was (nearest character), never the whole text selected.
    private func focusAtClick() {
        let screen = NSEvent.mouseLocation
        focused.wrappedValue = true
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow, let editor = window.firstResponder as? NSTextView else { return }
            let inWindow = window.convertPoint(fromScreen: screen)
            let point = editor.convert(inWindow, from: nil)
            let index = editor.characterIndexForInsertion(at: point)
            let length = (editor.string as NSString).length
            editor.setSelectedRange(NSRange(location: min(max(index, 0), length), length: 0))
        }
    }

    /// The bar's buttons and the field's one-line height.
    static let barHeight: CGFloat = 40

    private var canSend: Bool {
        (!attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && model.connection == .connected
    }

    /// Like WhatsApp: the microphone while there is nothing to send.
    private var showsMic: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && model.editing == nil
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        attachments.append(contentsOf: panel.urls.filter { !attachments.contains($0) })
        focused.wrappedValue = true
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
        if entries.count > Prewarm.count + 4 { entries.removeFirst() }
        return page
    }

    /// What the chat shows now, older pages included, for when it is opened again.
    static func remember(_ chat: String, revision: Int, _ messages: [ChatMessage]) {
        guard messages.first.map({ $0.chatId == chat }) ?? true else { return }
        entries.removeAll { $0.chat == chat }
        entries.append((chat, revision, messages))
        if entries.count > Prewarm.count + 4 { entries.removeFirst() }
    }
}

/// The pinned message bar under the header: click to jump to the message;
/// with several, each click moves to the next, like WhatsApp.
private struct PinnedBar: View {
    let pinned: [PinnedMessage]
    let index: Int
    let onSelect: (PinnedMessage) -> Void
    let onJump: (PinnedMessage) -> Void

    /// WhatsApp's: ticks for how many, "Messaggio fissato" over the text on
    /// one line; a click goes to it and on to the next, the list icon
    /// shows them all.
    var body: some View {
        let current = pinned[index]
        HStack(spacing: 8) {
            Button { onSelect(current) } label: {
                HStack(spacing: 8) {
                    if pinned.count > 1 {
                        VStack(spacing: 2) {
                            ForEach(pinned.indices, id: \.self) { i in
                                Capsule().fill(i == index ? Palette.accent : Color.secondary.opacity(0.4))
                                    .frame(width: 2)
                            }
                        }
                        .frame(height: 26)
                    } else {
                        Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Messaggio fissato")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Palette.accent)
                        Text((current.fromMe ? "Tu: " : current.senderName.map { "\($0): " } ?? "") + current.preview)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 260, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Messaggio fissato: \(current.preview)")
            Menu {
                ForEach(pinned, id: \.messageId) { item in
                    Button((item.fromMe ? "Tu: " : item.senderName.map { "\($0): " } ?? "") + item.preview) { onJump(item) }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Tutti i messaggi fissati")
        }
        .padding(.horizontal, 10)
    }
}

/// Files waiting to be sent, above the composer: a thumbnail or icon each,
/// removable. The text typed goes with the first one as its caption.
private struct AttachmentStrip: View {
    @Binding var attachments: [URL]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { url in
                    AttachmentTile(url: url) { attachments.removeAll { $0 == url } }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
        }
    }
}

private struct AttachmentTile: View {
    let url: URL
    let onRemove: () -> Void
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit().padding(8)
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.6))
                }
                .buttonStyle(.plain)
                .padding(3)
                .accessibilityLabel("Rimuovi \(url.lastPathComponent)")
            }
            Text(url.lastPathComponent).font(.caption2).lineLimit(1).truncationMode(.middle).frame(width: 64)
        }
        .task(id: url) {
            let path = url
            image = await Task.detached(priority: .utility) { () -> NSImage? in
                guard let source = CGImageSourceCreateWithURL(path as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                          kCGImageSourceThumbnailMaxPixelSize: 128,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                      ] as CFDictionary)
                else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: 64, height: 64))
            }.value
        }
    }
}

/// While recording: discard, a red dot with the time and live bars, send.
private struct RecordingBar: View {
    @ObservedObject var recorder: VoiceRecorder
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { recorder.cancel() } label: {
                Image(systemName: "trash").font(.system(size: 16)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Annulla la registrazione")
            .accessibilityLabel("Annulla la registrazione")
            Circle().fill(.red).frame(width: 8, height: 8)
            Text(Self.time(recorder.elapsed)).monospacedDigit().foregroundStyle(.secondary)
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(recorder.levels.enumerated()), id: \.offset) { _, level in
                    Capsule().fill(Color.secondary).frame(width: 3, height: max(3, CGFloat(level) * 22))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .frame(height: 24)
            .accessibilityHidden(true)
            Button(action: onSend) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(Palette.accent)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [])
            .accessibilityLabel("Invia la nota vocale")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onExitCommand { recorder.cancel() }
    }

    static func time(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Search within the chat: Invio cerca, ↑/↓ vanno ai risultati più vecchi o
/// più recenti, Esc chiude.
private struct SearchBar: View {
    @Binding var query: String
    let position: (Int, Int)?
    let onSubmit: () -> Void
    let onOlder: () -> Void
    let onNewer: () -> Void
    let onClose: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Cerca", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(onSubmit)
                    .onKeyPress(.upArrow) { onOlder(); return .handled }
                    .onKeyPress(.downArrow) { onNewer(); return .handled }
                    .onExitCommand(perform: onClose)
                if let (index, total) = position {
                    Text("\(index) di \(total)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
            icon("chevron.up", "Risultato precedente", action: onOlder).disabled(position == nil)
            icon("chevron.down", "Risultato successivo", action: onNewer).disabled(position == nil)
            icon("xmark", "Chiudi la ricerca", action: onClose)
        }
        .padding(5)
        .modifier(GlassCapsule())
        .onAppear { focused = true }
    }

    private func icon(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The window keeps the chat's name as its title (Mission Control, the
/// Window menu), shown only in the middle of the toolbar.
private struct HiddenTitle: ViewModifier {
    let title: String
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.navigationTitle(title).toolbar(removing: .title)
        } else {
            content.navigationTitle("")
        }
    }
}

/// The toolbar's profile capsule: photo, name, and under it the status
/// (online, typing, last seen, members).
private struct ProfileLabel: View {
    let chat: ChatSummary
    let subtitle: String
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            ChatAvatar(chat: chat, model: model)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text(chat.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(.leading, 3)
        .padding(.trailing, 10)
        .contentShape(Rectangle())
    }
}

/// A round glass button of the composer.
/// The plain arrow over a button inside the field.
private struct ArrowPointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) { content.pointerStyle(.default) } else { content }
    }
}

/// The I-beam over the whole field, as over its text.
private struct TextPointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.pointerStyle(.horizontalText)
        } else {
            content.onHover { inside in inside ? NSCursor.iBeam.push() : NSCursor.pop() }
        }
    }
}

/// The line that takes the composer's place where we may not write.
private struct GlassLine: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ComposerView.barHeight / 2, style: .continuous)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(shape.fill(.regularMaterial))
                .overlay(shape.strokeBorder(Color.white.opacity(0.12)))
        }
    }
}

private struct GlassCircle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(Circle().fill(.regularMaterial))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12)))
        }
    }
}

/// The composer's field: a glass capsule, rounder as one line, with a thin
/// light border; it grows with the lines.
private struct GlassField: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ComposerView.barHeight / 2, style: .continuous)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.12)))
        } else {
            content.background(shape.fill(.regularMaterial))
                .overlay(shape.strokeBorder(Color.white.opacity(0.12)))
        }
    }
}

private struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(Capsule().fill(.regularMaterial))
        }
    }
}

/// How many chats at the top of the list are made ready to open in advance.
enum Prewarm {
    static let count = 6
}

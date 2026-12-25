import AppKit
import Foundation
import SwiftUI
import Observation

enum ChatFilter: String, CaseIterable, Identifiable {
    case all = "Tutte"
    case unread = "Non lette"
    case groups = "Gruppi"
    case archived = "Archiviate"

    var id: String { rawValue }

    /// As in Messages' filter menu: "Chat" for everything.
    var title: String { self == .all ? "Chat" : rawValue }

    var symbol: String {
        switch self {
        case .all: "bubble.left.and.bubble.right"
        case .unread: "message.badge"
        case .groups: "person.3"
        case .archived: "archivebox"
        }
    }
}

/// App-wide state. Everything heavy (messages, history) stays in the Rust
/// core's SQLite store; this only holds what is on screen.
@MainActor
@Observable
final class AppModel {
    var connection: ConnectionState = .connecting
    var qrCode: String?
    var chats: [ChatSummary] = []
    var selectedChatId: String? {
        didSet {
            guard let id = selectedChatId else { return }
            // Remembered before marking read: the "N messaggi non letti" line.
            openedUnread = (id, Int(chats.first { $0.id == id }?.unreadCount ?? 0))
            markRead(id)
        }
    }
    /// Unread messages of the chat just opened, when it was opened.
    private(set) var openedUnread: (chatId: String, count: Int) = ("", 0)
    /// Messages found by the list search, under the chats ("Messaggi").
    var messageHits: [MessageHit] = []
    var searchText = "" {
        didSet { reloadChats() }
    }
    var filter: ChatFilter = .all {
        didSet { reloadChats() }
    }
    var syncProgress: UInt32?
    var replyingTo: ChatMessage? {
        didSet {
            // No reply in a group where we may not write.
            if let m = replyingTo, !canSend(in: m.chatId) { replyingTo = nil }
        }
    }
    /// Our message being edited in the composer.
    var editing: ChatMessage?
    /// A message waiting for "Elimina per tutti / per me".
    var deleting: ChatMessage?
    /// The rest of an album deleted with `deleting`: one revoke each.
    var deletingAlong: [ChatMessage] = []
    /// The message whose "forward to…" sheet is open.
    var forwarding: ChatMessage?
    /// Photos and videos open in the in-app viewer.
    var viewer: ViewerRequest?
    /// "Messaggi importanti" is open.
    var showingStarred = false
    /// A message to bring into view once its chat is open.
    var pendingJump: (chatId: String, messageId: String)?
    var startupError: String?
    /// Bumped when a chat's messages change; the open conversation watches it.
    private(set) var messageRevisions: [String: Int] = [:]
    /// "sta scrivendo…" and the like, per chat, until it expires.
    private(set) var activities: [String: (text: String, until: Date)] = [:]
    /// One-to-one chats: online now, or last seen (Unix seconds).
    private(set) var presence: [String: (online: Bool, lastSeen: Int64?)] = [:]

    let core: TappoCore?
    private let bridge: ListenerBridge
    private var chatReloadScheduled = false
    private let notifier = Notifier()

    init() {
        var dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tappo", isDirectory: true)
        #if DEBUG
        // `-TappoDataDir <path>`: another data folder (the demo for screenshots).
        if let other = UserDefaults.standard.string(forKey: "TappoDataDir") {
            dir = URL(fileURLWithPath: other, isDirectory: true)
        }
        #endif
        let bridge = ListenerBridge()
        var core: TappoCore?
        var failure: String?
        do {
            core = try TappoCore(dataDir: dir.path, listener: bridge)
        } catch {
            failure = String(describing: error)
        }
        self.bridge = bridge
        self.core = core
        startupError = failure
        bridge.model = self
        for (name, online) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateOnline(online) }
            }
        }
        applyMediaPolicy()
        reloadChats()
        #if DEBUG
        // Development aid: `-TappoOpenChat <id>` opens a chat at launch.
        if let id = UserDefaults.standard.string(forKey: "TappoOpenChat") { selectedChatId = id }
        // `-TappoListFilter Archiviate` and `-TappoListSearch <text>`: the chat list as shown then.
        if let raw = UserDefaults.standard.string(forKey: "TappoListFilter"), let f = ChatFilter(rawValue: raw) { filter = f }
        if let text = UserDefaults.standard.string(forKey: "TappoListSearch") { searchText = text }
        #if DEBUG
        // `-TappoPrepare <file>` logs what would be sent for a file (nothing is sent).
        if let path = UserDefaults.standard.string(forKey: "TappoPrepare") {
            Task.detached {
                let m = await Attachments.prepare(URL(fileURLWithPath: path), caption: "x")
                let size = m.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
                FileHandle.standardError.write("[prepare] \(m.map { "\($0.kind) \($0.mimetype) \($0.width)x\($0.height) \($0.seconds)s thumb \($0.thumbnailJpeg?.count ?? 0) B, file \(size) B, name \($0.fileName ?? "-")" } ?? "nil")\n".data(using: .utf8)!)
            }
        }
        #endif
        // `-TappoShowStarred YES` opens "Messaggi importanti" at launch.
        if UserDefaults.standard.bool(forKey: "TappoShowStarred") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.showingStarred = true }
        }
        // `-TappoSnapshot <png>` renders the open chat's last bubbles to a file
        // (works with the screen locked, where screenshots don't).
        if let path = UserDefaults.standard.string(forKey: "TappoSnapshot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                Task { @MainActor in
                    // The renderer runs no `.task`: draw the maps first.
                    if let id = self?.selectedChatId, let all = try? self?.core?.messages(chatId: id, beforeTimestamp: nil, limit: 400) {
                        for m in all where m.kind == .location && m.extra?.mapThumbnail == nil {
                            _ = await MapSnapshots.image(m.extra?.latitude, m.extra?.longitude)
                        }
                    }
                    self?.snapshot(to: path)
                }
            }
        }
        // `-TappoWindowSnapshot <png>` draws the window to a file, chats and all.
        // `-TappoOpenChats a,b,a`: opens these chats in turn, one a second, from the start.
        if let list = UserDefaults.standard.string(forKey: "TappoOpenChats") {
            for (i, id) in list.split(separator: ",").enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i)) { [weak self] in self?.selectedChatId = String(id) }
            }
        }
        // `-TappoOpenViewer YES`: the latest photo or video of the open chat, in the viewer.
        if UserDefaults.standard.bool(forKey: "TappoOpenViewer") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, let id = self.selectedChatId,
                      let last = ((try? self.core?.messages(chatId: id, beforeTimestamp: nil, limit: 400)) ?? [])
                        .last(where: MediaViewer.shows) else { return }
                self.openViewer(last)
            }
        }
        if let path = UserDefaults.standard.string(forKey: "TappoWindowSnapshot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        // `-TappoMediaCheck YES` downloads the photos of the first 15 chats
        // (newest 200 messages each) and logs what fails, and why.
        if UserDefaults.standard.bool(forKey: "TappoMediaCheck"), let core {
            let ids = chats.prefix(15).map(\.id)
            Task.detached {
                try? await Task.sleep(for: .seconds(12))
                var ok = 0, failed: [String: Int] = [:]
                for id in ids {
                    let page = (try? core.messages(chatId: id, beforeTimestamp: nil, limit: 200)) ?? []
                    for m in page where [.image, .sticker, .voice, .audio].contains(m.kind) {
                        do { _ = try core.downloadMedia(chatId: id, messageId: m.id); ok += 1 }
                        catch { failed["\(error)".prefix(90).description, default: 0] += 1; FileHandle.standardError.write(("[mediafail] \(m.kind) \(error)\n").data(using: .utf8)!) }
                    }
                    FileHandle.standardError.write(("[mediachat] ok \(ok) failed \(failed.values.reduce(0, +))\n").data(using: .utf8)!)
                }
                FileHandle.standardError.write(("[mediacheck] ok \(ok) failed \(failed)\n").data(using: .utf8)!)
            }
        }
        // `-TappoBenchSwitch YES` opens the first 10 chats in turn and logs timings.
        if UserDefaults.standard.bool(forKey: "TappoBenchSwitch") {
            setvbuf(stdout, nil, _IONBF, 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.benchSwitch(0) }
        }
        // `-TappoDemo YES`: never connects; shows the data folder as it is.
        if UserDefaults.standard.bool(forKey: "TappoDemo") {
            connection = .connected
            reloadChats()
            return
        }
        #endif
        core?.start()
        // Media kept "until Tappo quits" go at quit.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak core] _ in
            if Prefs.retentionHours == 0 { core?.clearMediaCache() }
        }
        // Old media also expire while the app stays open.
        Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak core] _ in
            DispatchQueue.global(qos: .utility).async { core?.evictMediaCache() }
        }
        notifier.open = { [weak self] id in self?.openFromNotification(id) }
        TagLink.handler = { [weak self] id in self?.openTagged(id) }
        notifier.photo = { [weak core] id in core?.avatarPath(chatId: id) }
        notifier.requestPermission()
    }

    /// A notification was clicked: show its chat, whatever the list shows.
    private func openFromNotification(_ chatId: String) {
        if !searchText.isEmpty { searchText = "" }
        if filter != .all && filter != .archived { filter = .all }
        selectedChatId = chatId
    }

    /// A tag clicked: that person's own chat, opened empty if there is none
    /// yet; a tag of ourselves does nothing.
    private func openTagged(_ jid: String) {
        let user = { (j: String) in j.split(separator: "@").first.map { String($0.split(separator: ":").first ?? $0) } }
        if let me = core?.ownJid(), user(me) == user(jid) { return }
        openFromNotification(jid)
    }

    /// The Dock badge: unread chats, not counting muted or archived ones.
    private func updateBadge(_ list: [ChatSummary]) {
        let count = list.filter { $0.unreadCount > 0 && !$0.muted && !$0.archived }.count
        let label = count > 0 ? String(count) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    #if DEBUG
    private func snapshot(to path: String) {
        guard let id = selectedChatId,
              var messages = try? core?.messages(chatId: id, beforeTimestamp: nil, limit: 400) else { return }
        // `-TappoSnapshotReplies YES`: only short replies, to check quotes.
        if UserDefaults.standard.bool(forKey: "TappoSnapshotReplies") {
            messages = messages.filter { $0.replyPreview != nil && ($0.text?.count ?? 99) < 25 }
        }
        // `-TappoSnapshotSpecial YES`: only polls, places and contacts.
        if UserDefaults.standard.bool(forKey: "TappoSnapshotSpecial") {
            messages = messages.filter { [.poll, .location, .contact].contains($0.kind) || $0.extra?.viewOnce == true }
        }
        messages = Array(messages.suffix(14))
        let isGroup = chats.first { $0.id == id }?.isGroup ?? id.hasSuffix("@g.us")
        let view = VStack(spacing: 2) {
            ForEach(Array(messages.enumerated()), id: \.element.id) { i, m in
                MessageBubble(message: m, isGroup: isGroup,
                              showSender: i == 0 || messages[i - 1].senderId != m.senderId, onReply: {},
                              previewHover: i == messages.count - 1)
            }
        }
        .padding(16)
        .frame(width: 760)
        .background(Palette.conversationBackground)
        .environment(self)
        .environment(\.bubbleMaxWidth, 530)
        .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let image = renderer.cgImage {
            let rep = NSBitmapImageRep(cgImage: image)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        NSApp.terminate(nil)
    }

    var benchStart: CFAbsoluteTime = 0
    private func benchSwitch(_ n: Int) {
        guard n < max(20, UserDefaults.standard.integer(forKey: "TappoBenchCount")), !chats.isEmpty else { return }
        let start = CFAbsoluteTimeGetCurrent()
        Bench.start = start
        // Each time the main thread is about to sleep: the last such moment
        // before it stays idle is when the switch is fully done.
        var idles: [Int] = []
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { _, activity in
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            if activity == .beforeWaiting { idles.append(ms) }
            if ms < 120 {
                let name: String
                switch activity {
                case .entry: name = "entry"
                case .beforeTimers: name = "timers"
                case .beforeSources: name = "sources"
                case .beforeWaiting: name = "WAIT"
                case .afterWaiting: name = "woke"
                default: name = "exit"
                }
                Bench.lines.append("\(name)@\(ms)")
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            FileHandle.standardError.write("  [idle at] \(idles.filter { $0 < 350 })\n".data(using: .utf8)!)
        }
        let span = UserDefaults.standard.integer(forKey: "TappoBenchSpan")
        selectedChatId = chats[n % min(span > 0 ? span : 10, chats.count)].id
        Bench.mark("set")
        // Two hops: the view update, layout and commit all happen in between.
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                Bench.flush()
                FileHandle.standardError.write("[switch] \(ms) ms, mem \(memoryFootprint() / 1_048_576) MB\n".data(using: .utf8)!)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.benchSwitch(n + 1) }
    }
    #endif

    /// Pushes the cache size and retention from Settings to the core.
    func applyMediaPolicy() {
        let defaults = UserDefaults.standard
        let mb = defaults.object(forKey: Prefs.mediaCacheMB) as? Int ?? 250
        let hours = Prefs.retentionHours
        // "Until Tappo quits": no age limit now, emptied at quit.
        let maxAge = hours == 0 ? UInt64(365 * 86_400) : UInt64(hours) * 3600
        let core = core
        DispatchQueue.global(qos: .utility).async {
            core?.setMediaCachePolicy(maxBytes: UInt64(mb) * 1_048_576, maxAgeSecs: maxAge)
        }
    }

    /// Whether we may write in this chat: not in a group where only admins
    /// write (and we are not one), nor in one we left. Unknown means yes.
    func canSend(in chatId: String) -> Bool {
        let chat = chats.first(where: { $0.id == chatId }) ?? (selectedChatId == chatId ? selectedChat : nil)
        switch chat?.sendRule ?? .unknown {
        case .adminsOnly, .notMember: return false
        default: return true
        }
    }

    /// Asks the group's metadata whether we may write there (the answer
    /// comes back through the chat list).
    func refreshSendRule(_ chatId: String) {
        guard chatId.hasSuffix("@g.us"), let core else { return }
        DispatchQueue.global(qos: .utility).async { core.refreshSendRule(chatId: chatId) }
    }

    var selectedChat: ChatSummary? {
        guard let id = selectedChatId else { return nil }
        if let chat = chats.first(where: { $0.id == id }) { return chat }
        return (try? core?.chat(chatId: id)) ?? nil
    }

    func revision(of chatId: String) -> Int { messageRevisions[chatId, default: 0] }

    // MARK: - Actions

    func reloadChats() {
        guard let core else { return }
        #if DEBUG
        Bench.count("chats")
        #endif
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let list: [ChatSummary]
        if !query.isEmpty {
            list = (try? core.searchChats(query: query)) ?? []
        } else if filter == .archived {
            list = (try? core.chats(archived: true)) ?? []
        } else {
            list = (try? core.chats(archived: false)) ?? []
            updateBadge(list)
        }
        messageHits = query.isEmpty || filter == .archived ? [] : ((try? core.searchMessages(query: query)) ?? [])
        switch filter {
        case .unread: chats = list.filter { $0.unreadCount > 0 || $0.id == selectedChatId }
        case .groups: chats = list.filter(\.isGroup)
        case .all, .archived: chats = list
        }
        // A message that came into the chat on screen is read at once, as in
        // WhatsApp for Mac: no "1" on it. (messagesChanged ran before the
        // list knew of it, so its count was still 0 there.)
        if let id = selectedChatId, NSApp?.isActive ?? false,
           let open = list.first(where: { $0.id == id }), open.unreadCount > 0 {
            core.markChatRead(chatId: id)
        }
    }

    func send(_ text: String, in chatId: String, mentions: [String] = []) {
        guard canSend(in: chatId) else { return }
        stopTyping()
        let reply = replyingTo?.chatId == chatId ? replyingTo?.id : nil
        do {
            try core?.sendText(chatId: chatId, text: text, replyToId: reply, mentions: mentions)
            replyingTo = nil
        } catch {
            NSSound.beep()
        }
    }

    func edit(_ message: ChatMessage, to text: String) {
        do {
            try core?.editMessage(chatId: message.chatId, messageId: message.id, text: text)
        } catch {
            NSSound.beep()
        }
        editing = nil
    }

    func delete(_ message: ChatMessage, forEveryone: Bool) {
        do {
            try core?.deleteMessage(chatId: message.chatId, messageId: message.id, forEveryone: forEveryone)
        } catch {
            NSSound.beep()
        }
    }

    /// Sends files in order; the caption goes with the first one, as in WhatsApp.
    func send(files: [URL], caption: String, in chatId: String) {
        guard canSend(in: chatId) else { return }
        let reply = replyingTo?.chatId == chatId ? replyingTo?.id : nil
        replyingTo = nil
        let core = core
        let caption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        Task.detached(priority: .userInitiated) {
            for (i, url) in files.enumerated() {
                let text = i == 0 && !caption.isEmpty ? caption : nil
                guard let media = await Attachments.prepare(url, caption: text) else {
                    await MainActor.run { NSSound.beep() }
                    continue
                }
                do {
                    try core?.sendMedia(chatId: chatId, media: media, replyToId: i == 0 ? reply : nil)
                } catch {
                    await MainActor.run { NSSound.beep() }
                }
            }
        }
    }

    /// A GIF from the "@gif" panel, sent as WhatsApp sends GIFs.
    func send(gif: Giphy.Gif, in chatId: String) {
        guard canSend(in: chatId) else { return }
        let reply = replyingTo?.chatId == chatId ? replyingTo?.id : nil
        replyingTo = nil
        let core = core
        Task.detached(priority: .userInitiated) {
            guard let media = await Giphy.outgoing(gif) else {
                await MainActor.run { NSSound.beep() }
                return
            }
            do {
                try core?.sendMedia(chatId: chatId, media: media, replyToId: reply)
            } catch {
                await MainActor.run { NSSound.beep() }
            }
        }
    }

    func send(voice: VoiceRecorder.Recording, in chatId: String) {
        guard canSend(in: chatId) else { return }
        let reply = replyingTo?.chatId == chatId ? replyingTo?.id : nil
        replyingTo = nil
        let media = OutgoingMedia(
            path: voice.url.path,
            kind: .voice,
            mimetype: "audio/ogg; codecs=opus",
            fileName: nil,
            caption: nil,
            thumbnailJpeg: nil,
            width: 0,
            height: 0,
            seconds: UInt32(max(1, voice.seconds.rounded())),
            gif: false,
            waveform: voice.waveform
        )
        do {
            try core?.sendMedia(chatId: chatId, media: media, replyToId: reply)
        } catch {
            NSSound.beep()
        }
    }

    func forward(_ message: ChatMessage, to chats: [String]) {
        let chats = chats.filter { canSend(in: $0) }
        guard !chats.isEmpty else { return }
        let core = core
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try core?.forwardMessage(chatId: message.chatId, messageId: message.id, to: chats)
            } catch {
                DispatchQueue.main.async { NSSound.beep() }
            }
        }
    }

    func chatAction(_ chatId: String, _ action: ChatAction) {
        // Like WhatsApp: a chat marked unread (or deleted) closes, or opening
        // it would mark it read again at once.
        if (action == .delete || action == .markUnread) && selectedChatId == chatId { selectedChatId = nil }
        do {
            try core?.chatAction(chatId: chatId, action: action)
        } catch {
            NSSound.beep()
        }
    }

    /// Reacts with `emoji`; choosing the reaction already there removes it.
    func star(_ message: ChatMessage, _ starred: Bool) {
        do {
            try core?.starMessage(chatId: message.chatId, messageId: message.id, starred: starred)
        } catch {
            NSSound.beep()
        }
    }

    /// Opens a chat at one of its messages.
    func open(_ chatId: String, at messageId: String) {
        pendingJump = (chatId, messageId)
        if selectedChatId != chatId { selectedChatId = chatId }
    }

    func pin(_ message: ChatMessage, _ choice: PinChoice) {
        do {
            try core?.pinMessage(chatId: message.chatId, messageId: message.id, choice: choice)
        } catch {
            NSSound.beep()
        }
    }

    func react(to message: ChatMessage, with emoji: String) {
        let value = message.myReaction == emoji ? "" : emoji
        do {
            try core?.sendReaction(chatId: message.chatId, messageId: message.id, emoji: value)
        } catch {
            NSSound.beep()
        }
    }

    func markRead(_ chatId: String) {
        guard NSApp?.isActive ?? true else { return }
        if chats.first(where: { $0.id == chatId })?.unreadCount ?? 0 > 0 {
            core?.markChatRead(chatId: chatId)
        }
    }

    func logout() {
        core?.logout()
        selectedChatId = nil
        chats = []
        qrCode = nil
        core?.start()
    }

    // MARK: - Core callbacks (already on the main actor)

    fileprivate func connectionChanged(_ state: ConnectionState) {
        connection = state
        if state == .connected {
            qrCode = nil
            updateOnline(NSApp.isActive)
        }
    }

    /// Online while Tappo is in front (like WhatsApp on the computer).
    private func updateOnline(_ active: Bool) {
        guard connection == .connected else { return }
        let online = active && UserDefaults.standard.object(forKey: Prefs.showOnline) as? Bool ?? true
        core?.setOnline(online: online)
        // Contacts' presence reaches us only while we are online: ask again.
        if online, let chat = selectedChatId { core?.subscribePresence(chatId: chat) }
    }

    fileprivate func activity(_ chatId: String, name: String?, kind: ChatActivityKind) {
        let text: String
        switch kind {
        case .typing: text = name.map { "\($0) sta scrivendo…" } ?? "sta scrivendo…"
        case .recording: text = name.map { "\($0) sta registrando…" } ?? "sta registrando un audio…"
        case .idle:
            activities[chatId] = nil
            return
        }
        // WhatsApp repeats "composing" while typing; without news it ends.
        let until = Date().addingTimeInterval(8)
        activities[chatId] = (text, until)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.1) { [weak self] in
            if let entry = self?.activities[chatId], entry.until <= Date() { self?.activities[chatId] = nil }
        }
    }

    func activityText(_ chatId: String) -> String? {
        activities[chatId]?.text
    }

    fileprivate func presenceChanged(_ chatId: String, online: Bool, lastSeen: Int64?) {
        presence[chatId] = (online, lastSeen ?? presence[chatId]?.lastSeen)
        if !online, activities[chatId] != nil { activities[chatId] = nil }
    }

    /// Our own typing, sent at most every few seconds and stopped after a pause.
    @ObservationIgnored private var typingChat: String?
    @ObservationIgnored private var typingSentAt = Date.distantPast
    @ObservationIgnored private var typingStop: DispatchWorkItem?

    func privacyChanged() {
        updateOnline(NSApp.isActive)
    }

    private var showTyping: Bool {
        UserDefaults.standard.object(forKey: Prefs.showTyping) as? Bool ?? true
    }

    func userTyped(in chatId: String) {
        guard connection == .connected, showTyping else { return }
        if typingChat != chatId || Date().timeIntervalSince(typingSentAt) > 5 {
            if let previous = typingChat, previous != chatId { core?.sendActivity(chatId: previous, activity: .idle) }
            core?.sendActivity(chatId: chatId, activity: .typing)
            typingChat = chatId
            typingSentAt = Date()
        }
        typingStop?.cancel()
        let stop = DispatchWorkItem { [weak self] in self?.stopTyping() }
        typingStop = stop
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: stop)
    }

    func stopTyping() {
        typingStop?.cancel()
        guard let chat = typingChat else { return }
        core?.sendActivity(chatId: chat, activity: .idle)
        typingChat = nil
        typingSentAt = .distantPast
    }

    func recording(_ on: Bool, in chatId: String) {
        guard connection == .connected, showTyping else { return }
        stopTyping()
        core?.sendActivity(chatId: chatId, activity: on ? .recording : .idle)
    }

    fileprivate func chatsChanged() {
        // History sync fires this hundreds of times: coalesce into one reload.
        guard !chatReloadScheduled else { return }
        chatReloadScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.chatReloadScheduled = false
            self.reloadChats()
        }
    }

    fileprivate func messagesChanged(_ chatId: String) {
        #if DEBUG
        Bench.count("msgs")
        #endif
        messageRevisions[chatId, default: 0] += 1
        if chatId == selectedChatId { markRead(chatId) }
    }

    fileprivate func incoming(_ chat: ChatSummary, _ message: ChatMessage) {
        let visible = NSApp.isActive && chat.id == selectedChatId
        if !visible { notifier.notify(chat: chat, message: message) }
    }

    fileprivate func syncProgressChanged(_ percent: UInt32) {
        syncProgress = percent >= 100 ? nil : percent
    }
}

/// Receives core callbacks on Rust threads and hops to the main actor.
final class ListenerBridge: CoreListener, @unchecked Sendable {
    weak var model: AppModel?

    private func onMain(_ body: @escaping @MainActor (AppModel) -> Void) {
        Task { @MainActor [weak self] in
            if let model = self?.model { body(model) }
        }
    }

    func onConnectionState(state: ConnectionState) { onMain { $0.connectionChanged(state) } }
    func onQrCode(code: String) { onMain { $0.qrCode = code } }
    func onChatsChanged() { onMain { $0.chatsChanged() } }
    func onMessagesChanged(chatId: String) { onMain { $0.messagesChanged(chatId) } }
    func onIncomingMessage(chat: ChatSummary, message: ChatMessage) { onMain { $0.incoming(chat, message) } }
    func onSyncProgress(percent: UInt32) { onMain { $0.syncProgressChanged(percent) } }
    func onChatActivity(chatId: String, name: String?, activity: ChatActivityKind) {
        onMain { $0.activity(chatId, name: name, kind: activity) }
    }
    func onPresence(chatId: String, online: Bool, lastSeen: Int64?) {
        onMain { $0.presenceChanged(chatId, online: online, lastSeen: lastSeen) }
    }
}

extension ChatSummary: Identifiable {}
extension ChatMessage: Identifiable {}

#if DEBUG
/// Timing marks for `-TappoBenchSwitch`.
@MainActor
enum Bench {
    static var start: CFAbsoluteTime = 0
    static var lines: [String] = []
    static var counters: [String: Int] = [:]
    static func mark(_ label: String) {
        guard start > 0 else { return }
        lines.append("\(label) \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000))")
    }
    static func count(_ label: String) { if start > 0 { counters[label, default: 0] += 1 } }
    static func flush() {
        FileHandle.standardError.write("  [marks] \(lines.joined(separator: ", ")) \(counters)\n".data(using: .utf8)!)
        lines = []; counters = [:]
    }
}
#endif

import AppKit
import Foundation
import Observation

enum ChatFilter: String, CaseIterable, Identifiable {
    case all = "Tutte"
    case unread = "Non lette"
    case groups = "Gruppi"
    case archived = "Archiviate"

    var id: String { rawValue }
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
        didSet { if let id = selectedChatId { markRead(id) } }
    }
    var searchText = "" {
        didSet { reloadChats() }
    }
    var filter: ChatFilter = .all {
        didSet { reloadChats() }
    }
    var syncProgress: UInt32?
    var replyingTo: ChatMessage?
    var startupError: String?
    /// Bumped when a chat's messages change; the open conversation watches it.
    private(set) var messageRevisions: [String: Int] = [:]

    let core: TappoCore?
    private let bridge: ListenerBridge
    private var chatReloadScheduled = false
    private let notifier = Notifier()

    init() {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tappo", isDirectory: true)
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
        applyMediaPolicy()
        reloadChats()
        #if DEBUG
        // Development aid: `-TappoOpenChat <id>` opens a chat at launch.
        if let id = UserDefaults.standard.string(forKey: "TappoOpenChat") { selectedChatId = id }
        #endif
        core?.start()
        // Old media also expire while the app stays open.
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak core] _ in
            DispatchQueue.global(qos: .utility).async { core?.evictMediaCache() }
        }
        notifier.requestPermission()
    }

    /// Pushes the cache size and retention from Settings to the core.
    func applyMediaPolicy() {
        let defaults = UserDefaults.standard
        let mb = defaults.object(forKey: Prefs.mediaCacheMB) as? Int ?? 250
        let days = defaults.object(forKey: Prefs.mediaRetentionDays) as? Int ?? 7
        let core = core
        DispatchQueue.global(qos: .utility).async {
            core?.setMediaCachePolicy(maxBytes: UInt64(mb) * 1_048_576, maxAgeSecs: UInt64(days) * 86_400)
        }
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
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let list: [ChatSummary]
        if !query.isEmpty {
            list = (try? core.searchChats(query: query)) ?? []
        } else if filter == .archived {
            list = (try? core.chats(archived: true)) ?? []
        } else {
            list = (try? core.chats(archived: false)) ?? []
        }
        switch filter {
        case .unread: chats = list.filter { $0.unreadCount > 0 || $0.id == selectedChatId }
        case .groups: chats = list.filter(\.isGroup)
        case .all, .archived: chats = list
        }
    }

    func send(_ text: String, in chatId: String) {
        let reply = replyingTo?.chatId == chatId ? replyingTo?.id : nil
        do {
            try core?.sendText(chatId: chatId, text: text, replyToId: reply)
            replyingTo = nil
        } catch {
            NSSound.beep()
        }
    }

    func chatAction(_ chatId: String, _ action: ChatAction) {
        if action == .delete && selectedChatId == chatId { selectedChatId = nil }
        do {
            try core?.chatAction(chatId: chatId, action: action)
        } catch {
            NSSound.beep()
        }
    }

    /// Reacts with `emoji`; choosing the reaction already there removes it.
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
        if state == .connected { qrCode = nil }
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
}

extension ChatSummary: Identifiable {}
extension ChatMessage: Identifiable {}

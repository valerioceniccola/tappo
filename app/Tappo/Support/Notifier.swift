import AppKit
import UserNotifications

/// Local notifications for new messages, honoring the Notifiche settings.
/// A click opens the chat; the photo of the chat (or of who wrote, in a
/// group) rides along when Tappo has it.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// Opens a chat: set by the model.
    var open: ((String) -> Void)?
    /// The cached photo of a chat or person, if any.
    var photo: ((String) -> String?)?

    override init() {
        super.init()
        // Set at launch, so a click that launched Tappo still arrives.
        center.delegate = self
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let chat = response.notification.request.content.userInfo["chat"] as? String
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            if let chat { self.open?(chat) }
            completionHandler()
        }
    }

    func notify(chat: ChatSummary, message: ChatMessage) {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Prefs.notifications) as? Bool ?? true else { return }
        let showPreview = defaults.object(forKey: Prefs.notificationPreview) as? Bool ?? true
        // Silent unless turned on in Impostazioni ▸ Notifiche.
        let sound = defaults.object(forKey: Prefs.notificationSound) as? Bool ?? false

        let content = UNMutableNotificationContent()
        content.title = chat.title
        if showPreview {
            let body = message.previewText
            content.body = chat.isGroup ? "\(message.senderName ?? "Qualcuno"): \(body)" : body
        } else {
            content.body = "Nuovo messaggio"
        }
        content.threadIdentifier = chat.id
        content.userInfo = ["chat": chat.id]
        // The photo, copied: a notification takes its attachment's file away.
        let who = chat.isGroup && !message.senderId.isEmpty ? message.senderId : chat.id
        if let path = photo?(who) ?? photo?(chat.id) {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("tappo-notifica-\(UUID().uuidString).jpg")
            if (try? FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "photo", url: copy) {
                content.attachments = [attachment]
            }
        }
        if sound { content.sound = .default }
        center.add(UNNotificationRequest(identifier: "\(chat.id)/\(message.id)", content: content, trigger: nil))
    }
}

extension ChatMessage {
    /// Mirrors the core's preview: a label for media, the first line for text.
    var previewText: String {
        if deleted { return "Messaggio eliminato" }
        let caption = text?.split(separator: "\n").first.map(String.init)
        switch kind {
        case .text: return caption ?? ""
        case .image: return caption.map { "📷 \($0)" } ?? "📷 Foto"
        case .video: return caption.map { "🎥 \($0)" } ?? "🎥 Video"
        case .audio: return "🎵 Audio"
        case .voice: return "🎤 Messaggio vocale"
        case .document: return "📄 \(caption ?? "Documento")"
        case .sticker: return "Sticker"
        case .location: return "📍 \(caption ?? "Posizione")"
        case .contact: return "👤 \(caption ?? "Contatto")"
        case .poll: return "📊 \(caption ?? "Sondaggio")"
        case .system: return caption ?? ""
        case .other: return "Messaggio non supportato"
        }
    }
}

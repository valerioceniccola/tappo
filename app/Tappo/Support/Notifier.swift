import Foundation
import UserNotifications

/// Local notifications for new messages, honoring the Notifiche settings.
final class Notifier {
    private let center = UNUserNotificationCenter.current()

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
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

import AppKit
import SwiftUI

enum Prefs {
    static let theme = "theme"
    static let notifications = "notifications.enabled"
    static let notificationPreview = "notifications.preview"
    static let notificationSound = "notifications.sound"
    static let textSize = "chat.textSize"
    static let mediaCacheMB = "media.cacheMB"
    static let mediaRetentionDays = "media.retentionDays"   // old setting, read once
    /// How long downloaded media stay on the Mac, in hours; 0 = until Tappo quits.
    static let mediaRetentionHours = "media.retentionHours"

    static var retentionHours: Int {
        let d = UserDefaults.standard
        if let hours = d.object(forKey: mediaRetentionHours) as? Int { return hours }
        if let days = d.object(forKey: mediaRetentionDays) as? Int { return days * 24 }
        return 24
    }
    static let showOnline = "privacy.showOnline"
    static let showTyping = "privacy.showTyping"
    static let wallpaper = "chat.wallpaper"          // Wallpaper.Kind raw value
    static let wallpaperDim = "chat.wallpaperDim"    // 0…0.85
}

enum AppTheme: String, CaseIterable, Identifiable {
    case system = "Sistema"
    case light = "Chiaro"
    case dark = "Scuro"

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Colors from the mockup: charcoal list, near-black conversation, dark green
/// for own messages, an accent green lightened enough to read on dark.
enum Palette {
    static let accent = Color(light: NSColor(srgbRed: 0.05, green: 0.50, blue: 0.36, alpha: 1),
                              dark: NSColor(srgbRed: 0.33, green: 0.80, blue: 0.58, alpha: 1))
    static let outgoing = Color(light: NSColor(srgbRed: 0.85, green: 0.96, blue: 0.88, alpha: 1),
                                dark: NSColor(srgbRed: 0.08, green: 0.33, blue: 0.25, alpha: 1))
    static let incoming = Color(light: NSColor.white,
                                dark: NSColor(srgbRed: 0.17, green: 0.18, blue: 0.19, alpha: 1))
    static let conversationBackground = Color(light: NSColor(srgbRed: 0.94, green: 0.93, blue: 0.91, alpha: 1),
                                              dark: NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1))
    static let readTicks = Color(light: NSColor(srgbRed: 0.10, green: 0.55, blue: 0.85, alpha: 1),
                                 dark: NSColor(srgbRed: 0.45, green: 0.75, blue: 1.0, alpha: 1))

    /// A stable, muted color per contact, for avatars and group sender names.
    static func tint(for id: String) -> Color {
        let hues: [Double] = [0.0, 0.08, 0.15, 0.33, 0.47, 0.55, 0.62, 0.72, 0.83, 0.92]
        let hash = id.unicodeScalars.reduce(UInt32(5381)) { ($0 &<< 5) &+ $0 &+ $1.value }
        return Color(hue: hues[Int(hash % UInt32(hues.count))], saturation: 0.45, brightness: 0.75)
    }
}

extension Color {
    init(light: NSColor, dark: NSColor) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

/// Resident memory of this process, as Activity Monitor's "Memory" column.
func memoryFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

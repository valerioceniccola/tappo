import SwiftUI

@main
struct TappoApp: App {
    @State private var model = AppModel()
    @AppStorage(Prefs.theme) private var theme = AppTheme.dark

    // Starts the updater, so the daily check runs from launch.
    init() { _ = Updates.shared }

    var body: some Scene {
        Window("Tappo", id: "main") {
            ContentView()
                .environment(model)
                .preferredColorScheme(theme.colorScheme)
                // Tags in SwiftUI bubbles open the person's chat.
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == MessageFormatter.tagScheme else { return .systemAction }
                    TagLink.open(url)
                    return .handled
                })
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if let id = model.selectedChatId { model.markRead(id) }
                }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) { CheckForUpdatesCommand() }
            // View ▸ Show/Hide Sidebar (⌃⌘S): the toolbar has no button for it.
            SidebarCommands()
        }

        Settings {
            SettingsView()
                .environment(model)
                .preferredColorScheme(theme.colorScheme)
        }
    }
}

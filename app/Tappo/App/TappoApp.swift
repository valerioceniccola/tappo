import SwiftUI

@main
struct TappoApp: App {
    @State private var model = AppModel()
    @AppStorage(Prefs.theme) private var theme = AppTheme.dark

    var body: some Scene {
        Window("Tappo", id: "main") {
            ContentView()
                .environment(model)
                .preferredColorScheme(theme.colorScheme)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if let id = model.selectedChatId { model.markRead(id) }
                }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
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

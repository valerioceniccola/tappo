import Sparkle
import SwiftUI

/// Updates from the GitHub releases: Sparkle reads the appcast attached to
/// the latest release, checks the EdDSA signature and replaces the app.
/// The data folder and the WhatsApp link are never touched.
@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = Updates()

    private(set) lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    var updater: SPUUpdater { controller.updater }

    @Published var canCheck = false

    private override init() {
        super.init()
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() { controller.checkForUpdates(nil) }

    var automatic: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue; objectWillChange.send() }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    // `-TappoFeedURL <url>` points the check at another appcast, to try it.
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.string(forKey: "TappoFeedURL")
    }
}

struct CheckForUpdatesCommand: View {
    @ObservedObject var updates = Updates.shared
    var body: some View {
        Button("Controlla aggiornamenti…") { updates.check() }
            .disabled(!updates.canCheck)
    }
}

struct UpdateSettings: View {
    @ObservedObject var updates = Updates.shared
    var body: some View {
        Section("Aggiornamenti") {
            Toggle("Controlla automaticamente", isOn: Binding(
                get: { updates.automatic }, set: { updates.automatic = $0 }))
            LabeledContent("Versione \(Updates.version)") {
                Button("Controlla ora") { updates.check() }.disabled(!updates.canCheck)
            }
        }
    }
}

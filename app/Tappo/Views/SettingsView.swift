import Combine
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("Generale", systemImage: "gearshape") }
            NotificationSettings().tabItem { Label("Notifiche", systemImage: "bell") }
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }
            StorageSettings().tabItem { Label("Archivio", systemImage: "internaldrive") }
            AccountSettings().tabItem { Label("Account", systemImage: "person.crop.circle") }
        }
        .frame(width: 480)
        .scenePadding()
    }
}

private struct GeneralSettings: View {
    @AppStorage(Prefs.theme) private var theme = AppTheme.dark
    @AppStorage(Prefs.textSize) private var textSize = 13.0

    var body: some View {
        Form {
            Picker("Tema", selection: $theme) {
                ForEach(AppTheme.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            LabeledContent("Dimensione testo") {
                HStack {
                    Slider(value: $textSize, in: 11...18, step: 1)
                    Text("\(Int(textSize)) pt").monospacedDigit().frame(width: 40)
                }
            }
            WallpaperSettings()
            UpdateSettings()
            Section("GIF") {
                GiphyKeyField()
            }
            Text("Invio manda il messaggio, Maiuscole-Invio va a capo.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        // Grouped rows grow with what they hold: the key's result and help
        // text no longer spill over the next row.
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }
}

private struct NotificationSettings: View {
    @AppStorage(Prefs.notifications) private var enabled = true
    @AppStorage(Prefs.notificationPreview) private var preview = true
    @AppStorage(Prefs.notificationSound) private var sound = false

    var body: some View {
        Form {
            Toggle("Mostra notifiche per i nuovi messaggi", isOn: $enabled)
            Toggle("Mostra l'anteprima del testo", isOn: $preview).disabled(!enabled)
            Toggle("Suono delle notifiche", isOn: $sound).disabled(!enabled)
            Text("Le chat silenziate sul telefono non mandano notifiche.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PrivacySettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.showOnline) private var online = true
    @AppStorage(Prefs.showTyping) private var typing = true

    var body: some View {
        Form {
            Toggle("Mostra quando sono online", isOn: $online)
            Text("Tappo risulta online solo mentre è in primo piano. Se lo spegni, WhatsApp non ti mostra neanche quando gli altri sono online.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Toggle("Mostra quando sto scrivendo o registrando", isOn: $typing)
            Text("Le conferme di lettura e l'ultimo accesso seguono le impostazioni privacy del telefono.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .onChange(of: online) { model.privacyChanged() }
    }
}

private struct StorageSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.mediaCacheMB) private var cacheMB = 250
    @AppStorage(Prefs.mediaRetentionHours) private var retentionHours = Prefs.retentionHours
    @State private var memory: UInt64 = 0
    @State private var disk: UInt64 = 0
    @State private var media: UInt64 = 0
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                LabeledContent("Memoria in uso", value: format(memory))
                LabeledContent("Messaggi su disco", value: format(disk))
            }
            Section {
                Picker("Spazio massimo per i media", selection: $cacheMB) {
                    ForEach([50, 100, 250, 500, 1024, 2048], id: \.self) { mb in
                        Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                    }
                }
                Picker("Tieni i media scaricati", selection: $retentionHours) {
                    Text("Finché Tappo resta aperto").tag(0)
                    Text("Per 1 ora").tag(1)
                    Text("Per 1 giorno").tag(24)
                    Text("Per 3 giorni").tag(72)
                    Text("Per 1 settimana").tag(168)
                    Text("Per 1 mese").tag(720)
                }
                LabeledContent("Media sul Mac") {
                    HStack {
                        Text(format(media))
                        Button("Svuota cache") {
                            let core = model.core
                            DispatchQueue.global(qos: .utility).async {
                                core?.clearMediaCache()
                                DispatchQueue.main.async { refresh() }
                            }
                        }
                    }
                }
                Text("Foto, video e file si scaricano quando li apri e restano qui solo per il tempo scelto; oltre lo spazio massimo vanno via prima i meno usati. Se servono di nuovo si riscaricano da WhatsApp. Per tenerne uno, usa Salva nei Download.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
        .onChange(of: cacheMB) { model.applyMediaPolicy() }
        .onChange(of: retentionHours) { model.applyMediaPolicy() }
    }

    private func refresh() {
        memory = memoryFootprint()
        disk = model.core?.storageBytes() ?? 0
        media = model.core?.mediaCacheStats().bytes ?? 0
    }

    private func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

private struct AccountSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirming = false

    var body: some View {
        Form {
            LabeledContent("Stato", value: stateText)
            Button("Scollega questo Mac…", role: .destructive) { confirming = true }
                .disabled(model.connection == .waitingForPairing || model.connection == .loggedOut)
                .confirmationDialog("Scollegare Tappo da WhatsApp?", isPresented: $confirming) {
                    Button("Scollega ed elimina i messaggi", role: .destructive) { model.logout() }
                } message: {
                    Text("Tutti i messaggi salvati su questo Mac verranno eliminati. Sul telefono restano.")
                }
        }
    }

    private var stateText: String {
        switch model.connection {
        case .connected: "Connesso"
        case .connecting: "Connessione in corso"
        case .disconnected: "Non connesso"
        case .waitingForPairing: "Da collegare"
        case .loggedOut: "Scollegato"
        }
    }
}

/// The user's own GIPHY key for "@gif", kept in a private file of Tappo.
private struct GiphyKeyField: View {
    @State private var key = Giphy.key ?? ""
    @State private var visible = false
    @State private var state: CheckState = Giphy.key == nil ? .idle : .idle
    @FocusState private var focused: Bool

    enum CheckState: Equatable { case idle, checking, valid, invalid, offline }

    var body: some View {
        LabeledContent("Chiave GIPHY") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Group {
                        if visible {
                            TextField("Incolla la chiave API", text: $key)
                        } else {
                            SecureField("Incolla la chiave API", text: $key)
                        }
                    }
                    .focused($focused)
                    .onSubmit(saveAndCheck)
                    .onChange(of: key) { state = .idle }
                    Button { visible.toggle() } label: {
                        Image(systemName: visible ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(visible ? "Nascondi la chiave" : "Mostra la chiave")
                    Button("Salva e verifica", action: saveAndCheck)
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || state == .checking)
                }
                status
                Text("Scrivi \"@gif\" e una parola nella chat per cercare le GIF. La chiave è gratuita su developers.giphy.com e resta solo su questo Mac, nella cartella di Tappo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .idle:
            if Giphy.key != nil {
                Label("Chiave salvata", systemImage: "key.fill").foregroundStyle(.secondary).font(.callout)
            }
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Verifico…") }.font(.callout)
        case .valid:
            Label("Chiave valida", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
        case .invalid:
            Label("Chiave non valida", systemImage: "xmark.circle.fill").foregroundStyle(.red).font(.callout)
        case .offline:
            Label("Nessuna connessione a GIPHY, riprova", systemImage: "wifi.exclamationmark").foregroundStyle(.orange).font(.callout)
        }
    }

    /// Saves the key and asks GIPHY for one page of trending GIFs.
    private func saveAndCheck() {
        Giphy.key = key
        guard Giphy.key != nil else { state = .idle; return }
        state = .checking
        Task {
            do {
                _ = try await Giphy.search("")
                state = .valid
            } catch Giphy.Failure.badKey {
                state = .invalid
            } catch {
                state = .offline
            }
        }
    }
}

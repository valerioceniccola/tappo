<div align="center">

# Tappo

**WhatsApp sul Mac, nativo e leggero.**

Solo chat, niente Electron né pagine web: SwiftUI e AppKit per l'interfaccia, un nucleo in Rust per il protocollo.<br>
Poca RAM, chat che si aprono subito.

[**Scarica l'ultima versione**](https://github.com/valerioceniccola/tappo/releases/latest) · macOS 14 o successivo · Apple Silicon e Intel

<img src="docs/screenshot.png" alt="Tappo: lista delle chat e una conversazione in modalità scura" width="880">

<sub>Nello screenshot: chat e nomi inventati.</sub>

</div>

> [!WARNING]
> Tappo è un client **non ufficiale**, non affiliato a WhatsApp o Meta. Usarlo può violare i Termini di servizio di WhatsApp e, in teoria, portare alla sospensione dell'account. Usalo a tuo rischio.

## Installare

1. Scarica `Tappo-<versione>.zip` dall'[ultima release](https://github.com/valerioceniccola/tappo/releases/latest).
2. Estrailo e sposta **Tappo** in Applicazioni.
3. Aprilo e collega il Mac dal telefono: WhatsApp › Dispositivi collegati › Collega un dispositivo, poi inquadra il QR.

L'app è firmata con Developer ID e notarizzata da Apple: si apre senza avvisi.

**Aggiornamenti.** Una volta al giorno Tappo controlla se c'è una nuova versione e si aggiorna con un clic, grazie a [Sparkle](https://sparkle-project.org). Puoi controllare anche a mano da **Tappo › Controlla aggiornamenti…**, e spegnere il controllo automatico in Impostazioni › Generale. Messaggi e collegamento restano dove sono.

## Cosa c'è

| | |
|---|---|
| 💬 **Chat** | Ricerca anche dentro i messaggi, filtri, chat fissate, silenziate e archiviate sincronizzate dal telefono, "sta scrivendo…" |
| ↩️ **Conversazioni** | Risposte con salto al messaggio citato, reazioni, inoltro, modifica ed eliminazione, spunte, riga dei non letti, ricerca nella chat (⌘F) |
| 🖼️ **Media** | Foto, video e album nel visore interno, GIF (anche scrivendo `@gif`), sticker, documenti, anteprime dei link |
| 🎤 **Vocali** | Player integrato con la velocità regolabile, registrazione delle note vocali |
| 👥 **Gruppi e community** | Dettagli del gruppo e dei partecipanti, community con annunci e gruppi collegati, messaggi fissati, eventi del gruppo |
| 📊 **Altro** | Sondaggi, posizioni, contatti, messaggi importanti, "visualizza una volta" |
| ⚙️ **Impostazioni** | Tema chiaro o scuro, dimensione del testo, sfondo, notifiche, privacy (online, "sta scrivendo"), spazio usato dalla cache |

## Privacy

Tutto resta sul tuo Mac, in `~/Library/Application Support/Tappo`:

- `session.db`: le chiavi del dispositivo collegato;
- `tappo.db`: chat e messaggi;
- `media/`: la cache di foto e video, che si svuota da sola secondo le Impostazioni.

I messaggi viaggiano cifrati end-to-end come nell'app ufficiale. Tappo non ha server propri, non raccoglie statistiche e non scarica le anteprime dei link. Le uniche altre connessioni sono il controllo degli aggiornamenti su GitHub e, se aggiungi una tua chiave, la ricerca di GIF su GIPHY.

## Come funziona

```
core/   Rust: protocollo WhatsApp, archivio SQLite, cache dei media
app/    SwiftUI + AppKit: l'interfaccia, con celle native per i messaggi
```

- [whatsapp-rust](https://github.com/oxidezap/whatsapp-rust) gestisce il protocollo: collegamento come dispositivo con il QR e cifratura Signal.
- [UniFFI](https://github.com/mozilla/uniffi-rs) genera il codice Swift che chiama il nucleo Rust.
- L'interfaccia tiene in memoria solo i messaggi che mostra: il resto sta su disco.

## Compilare

Servono Xcode 26 o successivo (l'app usa l'SDK di macOS 26), [Rust](https://rustup.rs) e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
./scripts/build-core.sh     # nucleo Rust universale + binding Swift
cd app && xcodegen generate # crea Tappo.xcodeproj
open Tappo.xcodeproj
```

Test del nucleo: `cd core && cargo test`.

## Pubblicare una versione

```sh
scripts/release.sh 0.3.0            # compila, firma, notarizza e prepara zip e appcast in dist/
scripts/release.sh 0.3.0 --publish  # in più crea il tag e la release su GitHub
```

Una volta sola, prima:

```sh
xcrun notarytool store-credentials tappo-notary --apple-id <apple-id> --team-id <team-id>
```

La chiave privata che firma gli aggiornamenti resta nel Portachiavi (account `tappo` di Sparkle). GitHub Actions compila ogni push su `main`, come controllo.

## Licenza

MIT. Anche whatsapp-rust è MIT. WhatsApp è un marchio di Meta Platforms, Inc.

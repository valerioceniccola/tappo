# Tappo

Un client WhatsApp nativo per macOS, leggero: solo chat e impostazioni, niente chiamate, niente multi-account. L'obiettivo è usare pochissima RAM.

> ⚠️ Tappo è un client **non ufficiale**, non affiliato a WhatsApp o Meta. Usarlo può violare i Termini di servizio di WhatsApp e, in teoria, portare alla sospensione dell'account. Usalo a tuo rischio.

## Scaricare

Scarica `Tappo-macOS.zip` dall'ultima [release](https://github.com/valerioceniccola/tappo/releases), estrailo e sposta Tappo in Applicazioni.

L'app non è firmata con un certificato Apple, quindi la prima volta macOS la blocca: fai clic destro su Tappo › **Apri**, poi conferma. Per gli aggiornamenti, scarica la nuova release e sostituisci l'app: messaggi e collegamento restano.

## Come funziona

- **`core/`**: il nucleo in Rust. Usa [whatsapp-rust](https://github.com/oxidezap/whatsapp-rust) per il protocollo (cifratura end-to-end, collegamento come dispositivo con QR) e salva chat e messaggi in SQLite. L'interfaccia carica solo la pagina di messaggi che sta mostrando, il resto resta su disco.
- **`app/`**: l'interfaccia in SwiftUI, in stile macOS e in modalità scura di default.
- I due si parlano con [UniFFI](https://github.com/mozilla/uniffi-rs), che genera il codice Swift per chiamare Rust.

I dati stanno in `~/Library/Application Support/Tappo`: `session.db` (chiavi del dispositivo collegato) e `tappo.db` (chat e messaggi).

## Cosa c'è

- Collegamento con QR code
- Lista chat con ricerca, filtri (Tutte, Non lette, Gruppi, Archiviate), foto profilo, chat fissate, silenziate e archiviate sincronizzate dal telefono, "sta scrivendo…" al posto dell'anteprima
- Conversazioni con risposte (clic sulla citazione per andare al messaggio), reazioni, inoltro, messaggi modificati ed eliminati, spunte di consegna e lettura, riga "N messaggi non letti", ricerca nella chat (⌘F)
- Foto, video, GIF, sticker, documenti, anteprime dei link; note vocali e audio nel player interno
- Sondaggi con i voti, posizioni (apre Mappe), contatti condivisi, avviso per i contenuti "visualizza una volta"
- Eventi dei gruppi (chi entra, esce, cambia nome o immagine), membri nell'intestazione, messaggi fissati, messaggi importanti
- Invio di testo, risposte, allegati (trascina, incolla o graffetta), GIF, note vocali; modifica ed eliminazione dei propri messaggi
- Online, "sta scrivendo" e ultimo accesso, con interruttori di privacy
- Sfondo delle chat, notifiche, tema chiaro/scuro, dimensione del testo
- Memoria e spazio su disco in uso, scollegamento del Mac

Lo stato dei controlli (cosa è verificato e cosa no) è in [docs/QA.md](docs/QA.md).

## Compilare

Servono macOS 14+, Xcode 16, [Rust](https://rustup.rs) e [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
./scripts/build-core.sh     # nucleo Rust universale + binding Swift
cd app && xcodegen generate # crea Tappo.xcodeproj
open Tappo.xcodeproj
```

I test del nucleo: `cd core && cargo test`.

## Pubblicare una versione

Ogni push su `main` compila l'app su GitHub Actions. Per una release:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

L'Action compila, firma ad-hoc e allega `Tappo-macOS.zip` alla release.

## Licenza

MIT. whatsapp-rust è anch'esso MIT.

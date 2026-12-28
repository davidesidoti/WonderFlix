# Guardare senza rete, piano A — il motore

**Spec:** `docs/superpowers/specs/2026-12-27-offline-design.md` (§5, §6, §7). Leggila prima di ogni task.

**Obiettivo:** scaricare un titolo su Android, Windows e Linux e riprodurlo dal disco. Senza interfaccia (piano C) e senza avvio offline (piano B).

**Architettura:** `core/offline` ha i dati e il disco, `features/offline` la logica.
- `OfflineEntry` (`offline_models.dart`): tutto di un titolo, in un solo `entry.json`.
- `OfflineStore` → `FileOfflineStore`: le cartelle.
- `OfflineTransfer`: i video, uno alla volta. `DioOfflineTransfer` sul PC, `BackgroundOfflineTransfer` su Android.
- `OfflineController`: prepara, mette in coda, segue gli eventi.
- `OfflinePlayback`: dà al player il piano dal disco.

**Scelte prese scrivendo il piano (la spec §5 è aggiornata):**
- Un solo `entry.json` al posto di quattro file: stato e dati non possono essere di due momenti diversi.
- La coda è di `OfflineTransfer`, non del controller: su Android deve andare avanti ad app chiusa. Quindi ogni titolo si **prepara prima** (dati, tracce, immagini) e poi va in coda.
- Il token non si salva mai: `sourceJson` è senza `TranscodingUrl`, `Path` e indirizzi. Fa eccezione la coda di Android, nello spazio privato dell'app (spec §6).

## Vincoli

- Worktree `.claude/worktrees/offline`, ramo `offline`, comandi Flutter da `app/`.
- **Ogni comando pesante passa da `pc-slot heavy --label "wonderflix: …" -- …`**: `flutter test`, `flutter analyze`, ogni build. Se la coda è occupata il comando aspetta: lancialo in background. Mai aggirarla.
- Mai fermare processi per nome (`pkill`, `killall`, `taskkill /IM`): solo per PID e solo i propri.
- Build Android mobile completa: `flutter build apk --flavor mobile --release --dart-define-from-file=config/wonderflix.json`. Linux: `flutter build linux --release --dart-define-from-file=config/wonderflix.json`.
- Niente `dart:io` nuovo nei file che il web compila: schema `x.dart` che esporta `x_io.dart` / `x_web.dart`, come `default_video_engine.dart`. Il web deve continuare a compilare.
- I test girano uguali su Windows (CI) e Linux: sistema, ambiente e percorsi si passano come parametri.
- Codice in inglese, commenti e commit in italiano. Commit solo dell'utente: nessun `Co-Authored-By`, nessun "Generated with"; mai `closes`, `fixes`, `resolves`. Niente push.
- Nei log mai token, URL con query o header.
- API di librerie nuove: documentazione attuale, non memoria.

## Punti da guardare nella revisione

1. **Perdere byte.** Una ripresa non deve mai aggiungere byte nel punto sbagliato: risposta 200 a una richiesta con `Range`, file parziale più lungo del totale, due download dello stesso titolo insieme.
2. **"Pronto" falso.** Solo con la dimensione esatta.
3. **Token su disco** fuori dalla coda di Android, o nei log.
4. **Cancellare troppo.** `delete` e `deleteUser` restano dentro la cartella giusta.
5. **La TV e il web** non cambiano.
6. **Player online invariato** quando non c'è una copia locale.

## Task

### 1. Fondamenta — fatto con questo piano
`offline_models.dart`, `offline_store.dart`, `file_offline_store.dart`, `offline_transfer.dart`, `LibraryApi.itemJson`, `PlaybackApi.playbackInfoJson`, `test/support/offline_fakes.dart`.

### 2. Download sul PC
- `lib/core/offline/dio_offline_transfer.dart` (+ test): coda FIFO, un file alla volta, su `<targetPath>.part`.
- Ripresa con `Range: bytes=N-` e `If-Range` con il `Last-Modified` salvato accanto. 206 con `Content-Range` coerente → si aggiunge; 200 → si riparte da zero; 416 → se il parziale è già completo si verifica, altrimenti da zero.
- Totale diverso da `totalBytes` → `changed`, e il parziale si toglie.
- Tentativi con attese crescenti (1, 2, 5, 15, 30 s); il conto riparte se sono arrivati byte nuovi. 401, 403, 404 e disco pieno falliscono subito.
- Avanzamento al massimo due volte al secondo. Flush prima di rinominare.
- `lib/core/offline/free_space_io.dart` (+ test): spazio libero su Linux e Windows.
- `lib/core/offline/offline_root.dart` (+ test): cartella dei dati. Linux `$XDG_DATA_HOME/wonderflix/offline` (helper di `desktop_entry.dart`), Windows `%LOCALAPPDATA%\WonderFlix\offline`; con `WONDERFLIX_PROFILE` una cartella separata.

### 3. Download su Android
- `background_downloader` in `pubspec.yaml`; `lib/core/offline/background_offline_transfer.dart` (+ test, con il pacchetto dietro un'interfaccia piccola).
- Coda nativa con un download alla volta; pausa, ripresa, notifica con avanzamento; trasferimento avviato dall'utente su Android 14+, primo piano sotto. File temporanei mai nella cache.
- Permessi e servizi **solo** in `android/app/src/mobile/AndroidManifest.xml`.
- `TvPlayer.kt`: `DefaultDataSource.Factory` sopra la factory HTTP, così `file://` si apre; HTTP invariato.
- Spazio libero con un canale nativo.
- Build debug dei due flavor.

### 4. Riproduzione locale
- `lib/features/offline/offline_playback.dart` (+ test): da `OfflineEntry` allo stesso `PlaybackPlan`, con percorso locale, senza header, sottotitoli esterni dai file.
- `PlayerController`: con una copia pronta e fuori dai watch party usa il disco per elemento, segmenti, episodio prima e dopo; con la rete i report restano quelli di oggi.
- File locale che non si apre: con la rete si passa allo streaming.
- Anteprime della barra e immagini dai file (`assets`).

### 5. Controller — dopo 2, 3 e 4
- `lib/features/offline/offline_controller.dart` e `offline_providers.dart` (+ test): preparazione, coda, eventi, pausa, ripresa, cancellazione, avvio, cambio di profilo.
- Verifica finale con `videoIntact` prima di "pronto".

### 6. Revisione e prove
- `flutter analyze`, `flutter test` completo, build Linux e Android, `flutter build web`.
- Revisione finale indipendente sui sei punti qui sopra.
- Prova vera su Linux e sull'emulatore Android, contro un server finto con interruzioni.

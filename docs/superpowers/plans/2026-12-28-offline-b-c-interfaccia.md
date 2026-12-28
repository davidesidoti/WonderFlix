# Piano B + C: senza rete e interfaccia

Spec: `docs/superpowers/specs/2026-12-27-offline-design.md` (§6–§10). Bozza **approvata dall'utente il 2026-12-28**: `docs/superpowers/specs/2026-12-27-offline-bozze/scaricati.html` (5 riquadri). La bozza decide aspetto e testi.

## Base (fatta)

- `SessionOffline(profile, reason)` e `SessionState.userId`; `SessionController.retryOnline()` (non fa nulla mentre `playerActiveProvider` è `true`); all'uscita i titoli si cancellano.
- `offline_controller.dart`: `offlineAvailableProvider` (qui si può scaricare: non TV, non web), `canDownloadOfflineProvider` (server e permesso), `offlineSpaceProvider` (`free`, `total`), `offlineWifiOnlyProvider` (`.notifier.set`), `OfflineState.{entries, library, remaining, usedBytes, entry(id)}`, e sul notifier `download`, `pause`, `resume`, `pauseAll`, `resumeAll`, `delete`, `summary`.
- `LibraryApi.episodesWithSize`, `LibraryApi.mediaInfo` (dimensione di un film).
- `features/offline/ui/`: `offline_labels.dart` (dimensioni, titoli, riga di stato, errori), `offline_status_icon.dart` (icona e anello), `offline_actions.dart` (`confirmDeleteOffline`, `confirmLogout`).
- Rotte in `navigation.dart`: `downloadedRoute`, `downloadedSeriesRoute(id)`, `offlineSettingsRoute`. Le schermate sono segnaposto.
- Testi: tutte le chiavi `offline*` e `navDownloaded` in `l10n/app_{it,en}.arb`. Se ne manca una, aggiungerla in tutt'e due e rifare `flutter gen-l10n`.

## Task 1: Scarica nella scheda, e player

File: nuovi `features/offline/ui/offline_button.dart`, `offline_download_dialog.dart`; `features/detail/{detail_header,series_detail_view}.dart`; `features/player/{player_screen,player_loading,player_pill,player_chrome}.dart`.

1. **Pulsante** (bozza 1). C'è solo con `canDownloadOfflineProvider`, o se il titolo ha già una voce e `offlineAvailableProvider`. Mai sulla TV né nel browser.
   - Film ed episodio aperto da solo: nella testata. Telefono: azione con il nome sotto ("Scarica", poi lo stato: "In coda", "42%", "In pausa", "Scaricato", "Riprova"), con la dimensione sotto il nome quando si sa. Per non averne sette, **quando Scarica c'è, Consiglia passa nel "⋯"**. PC: icona come le altre, stato nel tooltip.
   - Episodio nella lista: solo l'icona, tra le azioni della riga.
   - Serie: "Scarica" nella testata apre il dialogo. Stagione: voce nel "⋯" della stagione, stesso dialogo aperto su quella stagione.
2. **Tocco:** senza voce, scarica (prima lo spazio: dimensione + `OfflineController.spareBytes`; se non basta, dialogo `offlineNoSpaceTitle/Body` e non parte). Con una voce, menu: pausa o riprendi, annulla o cancella (con conferma se è pronto), "Vai agli scaricati". Fermo per un errore: la riga dell'errore in cima al menu; con `unplayable` niente "Riprova".
3. **Dialogo di serie e stagione** (bozza 2): pillole "Stagione N" / "Tutta la serie", scelta "Solo i non visti" / "Tutti" con numero e peso, spazio libero, pulsante "Scarica N episodi". Si contano solo gli episodi non ancora scaricati né in coda; con zero, `offlineNothingLeft`. "Visto" legge anche `userDataOverridesProvider`. "Tutta la serie" non prende gli speciali, a meno che la serie abbia solo quelli: si scaricano scegliendo la loro stagione. Se non c'è spazio il pulsante è spento e la riga dello spazio lo dice in rosso. Dopo: avviso `offlineStarted` con "Vai agli scaricati".
4. **Player:** quando `localFallback` diventa `true`, avviso `offlineFallbackNotice`. Se il file non si apre e nemmeno lo streaming, l'errore dice `offlineFileBroken` e, con il server, offre `offlineDownloadAgain` (cancella la voce e riscarica). Senza server niente pulsanti che lo chiedono (party, sottotitoli, voto).

## Task 2: Scaricati, senza rete, impostazioni

File: `features/offline/ui/{downloaded_screen,downloaded_series_screen,offline_shell,offline_settings_screen}.dart` e nuovi accanto; `app/{app_shell,shell_bottom_bar}.dart`; `features/settings/*`; `ui/states.dart`; `features/startup/unreachable_screen.dart` se serve.

1. **Scaricati** (bozze 3, 4, 5): titolo, barra dello spazio (oro: scaricati; grigio: altro; resto: libero), "In corso" con "Pausa a tutti"/"Riprendi tutti", poi "Pronti" con "Modifica". Larga: due colonne; con "In corso" vuoto una sola. Riga in corso: anello che mette in pausa o riprende, e X che annulla (con conferma solo oltre i 100 MB già scaricati). Riga con errore: Riprova (non per `unplayable` e `forbidden`) e X. Film pronti: toccando la riga o il triangolo si riproduce (`playItem`); la barra è il punto di ripresa (`watchUserData`). Le serie sono raggruppate e aprono la loro pagina.
2. **Modifica:** su ogni riga il cestino (film, serie intera), in cima "Cancella i visti" e "Cancella tutti gli scaricati". Sempre con conferma.
3. **Pagina della serie:** episodi per stagione, in ordine; riproduci, barra, cestino in Modifica, "Cancella la stagione" e "Cancella la serie". Se resta vuota si torna indietro.
4. **Senza server** (bozza 4): `OfflineShell` ha in cima la riga "Sei offline" (o `unreachableDownTitle` / `unreachableStartingTitle` secondo `SessionOffline.reason`) con "Riprova", e le voci Impostazioni e "Cambia profilo". Prova `retryOnline()` ogni 15 secondi, mai con il player aperto; subito quando il player si chiude. Indietro come in `AppShell` (doppio Indietro su Android). In Scaricati la sezione "Continua a guardare" (titoli iniziati, dal più recente; poi il prossimo episodio di una serie iniziata) e "Tutti".
5. **Di nuovo online:** passando da `SessionOffline` a `SessionSignedIn` si resta su Scaricati, con una riga "Di nuovo online" e "Vai alla Home"; sparisce andando altrove.
6. **Menu:** "Scaricati" nella barra in alto (deve starci a 1024 px in italiano e inglese con tutte le voci; altrimenti va nel menu del profilo sotto una certa larghezza) e in "Altro". Solo con `offlineAvailableProvider`.
7. **Impostazioni:** sezione "Scaricati": solo Wi-Fi (Android), spazio usato, "Cancella tutti gli scaricati". `OfflineSettingsScreen` ha riproduzione, dimensione dei sottotitoli e questa sezione: niente che chieda qualcosa al server.
8. **Rete caduta ad app aperta:** `ErrorView` ha anche "Vai agli scaricati" se l'errore è `ServerUnreachableException` e c'è almeno un titolo pronto.

## Regole per tutti

- Codice in inglese; commenti, commit e nomi dei test in italiano, come i file vicini.
- `form.tv` non deve cambiare: né nell'aspetto né nel focus.
- Lavori pesanti solo con `pc-slot heavy --label "wonderflix: …" -- …`. Un solo file di test senza coda, tranne quando `pc-slot status` mostra una misura.
- Mai chiudere processi per nome (`pkill`, `killall`, `taskkill /IM`). Niente commit, stash o push.
- Build completa, se serve: `flutter build linux --release --dart-define-from-file=config/wonderflix.json`.

# WonderFlix — Guardare senza rete

Data: 2026-12-27. Stato: **approvata dall'utente il 2026-12-28**. La prova su iPhone (§9) è riuscita lo stesso giorno. Il 2026-12-30 l'utente ha confermato che sull'iPhone il titolo scaricato resta anche nei giorni dopo.

Origine: idea 3 di `docs/IDEE.md` ("Download per la visione offline") e handoff del 2026-09-30.

## 1. Cosa vuole l'utente

Scaricare un film, un episodio, una stagione o una serie e guardarli anche senza internet.

Deciso con l'utente il 2026-12-27:

| Domanda | Scelta |
|---|---|
| Dispositivi | Android (telefoni e tablet), Windows, Linux, iPhone e iPad. **Non** la TV: una Fire Stick ha posto per uno o due film |
| Qualità | solo l'originale, nessuna versione più piccola: il server non ha GPU |
| Serie | scaricamento una volta sola, tutti gli episodi o solo i non visti; niente automatismi |
| iPhone/iPad | dal sito aggiunto alla Home, dopo una prova; niente app iOS |

**Differenze da Netflix, dette all'utente:** Jellyfin non ha copie piccole già pronte né scadenze. I file restano finché si cancellano, anche se il titolo esce dalla libreria.

## 2. Numeri (server, 2026-12-27)

- Film: mediana 3,2 GB, il 10% oltre 7,1 GB, massimo 19,4 GB. Episodi: 1,2 / 2,6 / 9,9 GB.
- 98% dei file è MKV. Video: H.264 a 8 bit e HEVC in circa il 98,5% dei titoli. Audio: quasi solo EAC3, AAC e AC3.
- Il permesso Jellyfin "scaricare contenuti" (`EnableContentDownloading`) è acceso per tutti i 33 utenti.
- Il server risponde come Jellyfin 12.4.0: gli endpoint di questa spec vanno provati lì, non solo letti nella documentazione della 10.11.

## 3. Obiettivi e non obiettivi

**Obiettivi**
- Un pulsante solo, uguale ovunque, che dice prima quanto pesa e quanto spazio c'è.
- Un download interrotto riparte da dove era: rete persa, app chiusa, telefono riavviato.
- Senza rete l'app si apre sui titoli scaricati, non su "Sei offline".
- Senza rete funzionano: tracce audio, sottotitoli, locandine, anteprime della barra, salto dell'intro, episodio successivo se scaricato.
- I progressi arrivano a Jellyfin quando torna la rete.

**Non obiettivi (prima versione)**
- Versioni più piccole, conversione, scaricamento automatico dei nuovi episodi, cancellazione automatica dei visti.
- TV, scheda SD, scelta della cartella.
- Download dal sito su PC e Android: lì c'è l'app.
- Watch party con il file scaricato: il party usa lo streaming come oggi.

## 4. Nomi

`features/downloads` e `core/downloads` esistono già e sono i torrent dell'admin. Il codice nuovo si chiama **offline** (`core/offline`, `features/offline`). Nell'interfaccia: pulsante **Scarica** / *Download*, pagina **Scaricati** / *Downloaded*. La scheda admin "Download" non cambia.

## 5. Cosa si salva

Una cartella per utente e titolo, nella cartella dati privata dell'app: `offline/<userId>/<itemId>/`.

| File | Contenuto |
|---|---|
| `video.<ext>` | il file originale (durante il download un file parziale) |
| `entry.json` | stato, byte, date e tutto quello che serve senza server: la risposta grezza di `GET /Items/{id}`, la `MediaSource` di `PlaybackInfo` con le tracce, intro e titoli di coda |
| `sub-<indice>.<ext>` | solo i sottotitoli **esterni**; gli altri sono già nel video |
| immagini e anteprime | locandina, sfondo, logo, fotogramma; i mosaici della larghezza che il player sceglie già |

- Per un episodio `entry.json` ha anche i dati della serie.
- Un file solo, scritto a parte e poi rinominato: stato e dati non sono mai di due momenti diversi. Il token non si salva mai lì.
- **Un titolo è "pronto" solo quando** il video ha la dimensione dichiarata dal server e gli altri file obbligatori ci sono. Immagini, trickplay e segmenti sono facoltativi: se mancano il titolo si guarda lo stesso.
- All'avvio i download interrotti dalla chiusura dell'app ripartono da soli; quelli messi in pausa dall'utente restano in pausa. Un titolo pronto senza il suo video torna "da scaricare". Si tolgono da soli solo i resti di una cancellazione non finita.
- **Disinstallare cancella i titoli scaricati, su ogni piattaforma** (deciso dall'utente il 2026-12-30); un aggiornamento li tiene.
  - Android: lo fa il sistema, la cartella è privata e senza backup.
  - Windows: il disinstallatore, che lo dice nella domanda.
  - Linux: "Rimuovi dal menu" nelle Impostazioni, con una conferma se ci sono titoli. Chi cancella solo il file AppImage li lascia in `~/.local/share/wonderflix/offline`: lì l'app non può fare niente.
  - iPhone e iPad (piano D): togliere l'app dalla Home deve cancellare i dati; da provare.

## 6. Scaricare

1. **Permesso:** senza `EnableContentDownloading` il pulsante non c'è.
2. **Si può leggere?** Si chiede `PlaybackInfo` con il profilo del dispositivo. Se il direct play non è possibile, il pulsante apre "Questo telefono non può riprodurre questo file" e non scarica. Sul PC mpv legge tutto. Su telefoni e tablet AC3, EAC3 e DTS li legge l'app stessa (`SoftwareAudio.kt`, decoder FFmpeg di Jellyfin) se il telefono non sa farlo; sulla TV no.
3. **Spazio:** servono la dimensione del titolo (o la somma, per stagioni e serie) più 1 GB di margine. Se non basta, il dialogo lo dice prima di iniziare.
4. **File:** `GET /Items/{id}/Download` con ripresa (`Range`).
5. **Coda:** un titolo alla volta, in ordine; gli episodi in ordine di stagione.

Interfaccia unica `OfflineTransfer` (avvia, pausa, riprendi, annulla, flusso di avanzamento), con tre implementazioni:

| Dove | Come | Perché |
|---|---|---|
| Android | pacchetto `background_downloader` (9.8.1), con notifica | continua ad app chiusa. Su Android 14+ usa i trasferimenti avviati dall'utente, prima cicli da 9 minuti con ripresa |
| Windows, Linux | downloader nostro con dio, ad app aperta | il pacchetto salva gli header, quindi il token, in chiaro su disco: su Android è spazio privato dell'app, sul PC no (il token sta nel portachiavi) |
| iPhone, iPad | §9 | |

- **Solo Wi-Fi** sul telefono: acceso di partenza, si cambia in Impostazioni.
- Errori di rete: si riprova da soli con attese crescenti, poi ogni 2 minuti ad app aperta e a ogni avvio. 401: in pausa fino al nuovo accesso. 404: "Non è più sul server".
- Se il file sul server cambia a metà (altra dimensione o `ETag`), si riparte da zero.

**Da provare per primo nel piano, sul server vero:** `Range`, `Accept-Ranges` ed `ETag` di `/Items/{id}/Download`. Il pacchetto ne ha bisogno per la ripresa. Se non bastano si usa `/Videos/{id}/stream?static=true`, che il player usa già.

## 7. Guardare

- Se il titolo è pronto **si usa sempre il file locale**, anche con la rete: parte subito e non consuma banda.
- `PlaybackService` ha davanti un `OfflinePlaybackSource`: costruisce lo stesso `PlaybackPlan` da `source.json`, con il percorso locale al posto dell'URL. Il player non sa la differenza.
- Media3 oggi apre solo HTTP (`DefaultHttpDataSource` in `TvPlayer.kt`): passa a `DefaultDataSource.Factory`, che legge anche i file. Vale anche per i sottotitoli esterni.
- Le tracce predefinite seguono le preferenze di lingua salvate con il profilo.
- Se il file locale non si apre: con la rete si passa allo streaming e lo si dice; senza rete, errore con "Scarica di nuovo".
- L'episodio successivo e il precedente, senza rete, sono quelli scaricati della stessa serie.
- Il ripiego sulla transcodifica, senza rete, non parte.

**Progressi.** Durante la visione la posizione si salva sul dispositivo ogni 10 secondi e alla chiusura.
- Con la rete i report vanno a Jellyfin come oggi.
- Senza rete restano in una coda, una voce per titolo: posizione, visto, data. Visto = oltre il 90%, come Jellyfin; sotto il 5% nessun punto di ripresa.
- Al ritorno della rete, per ogni voce si legge lo stato sul server. **Vince la visione più recente:** se `LastPlayedDate` del server è dopo la nostra, la voce si scarta; altrimenti si manda. Una voce si toglie solo dopo la conferma del server.

## 8. Aprire l'app senza rete

Oggi `openProfile` chiama `/Users/Me` e senza rete porta a `/unreachable`.

- Nuovo stato `SessionOffline(profilo)`: ci si entra quando il motivo è `offline`, `starting` o `notResponding` **e** quel profilo ha almeno un titolo pronto. Senza titoli pronti resta la schermata di oggi.
- Mostra solo **Scaricati**, le impostazioni del player e "Cambia profilo", con una riga "Sei offline". Il resto dell'app non si apre.
- Si riprova ogni 15 secondi come oggi. Al ritorno della rete compare "Di nuovo online" con "Vai alla Home"; **non interrompe mai un video**.
- Se la rete cade ad app aperta, la schermata d'errore delle pagine ha anche "Vai agli scaricati".
- Un 401 non è offline: il profilo è scaduto e rifà l'accesso. I file restano.
- L'aggiornamento obbligatorio non blocca l'uso offline: senza rete non si può aggiornare.

**Profili.** I titoli sono di chi li ha scaricati; gli altri profili non li vedono. "Esci" e "Rimuovi" dicono quanti titoli e GB si cancellano, e li cancellano.

## 9. iPhone e iPad

**Prova riuscita il 2026-12-28** (pagina in `2026-12-27-offline-bozze/prova-iphone/`, pubblicata in `/wonderflix-prova/offline-iphone/`).

- Safari non legge l'MKV. Il server lo rimpacchetta in HLS fMP4 **copiando il video**: stessa immagine, poca CPU. Si salvano i segmenti nello spazio privato del sito (OPFS), uno per file: la ripresa riparte dal segmento mancante.
- Riproduzione con hls.js e un loader che legge dai file.
- Il service worker di oggi (`push_sw.js`, l'unico del sito) tiene anche i file dell'app, per aprirla senza rete. Va aggiornato a ogni versione senza lasciare utenti su quella vecchia.
- Solo dalla Home, dove il sito può chiedere di non cancellare i dati.

Limiti da dire nell'interfaccia:
- si scarica solo con WonderFlix aperto e lo schermo acceso;
- **una sola traccia audio**, scelta prima di scaricare: l'HLS del server ne contiene una;
- i titoli di cui il server dovrebbe convertire il video (circa l'1,5%) non si scaricano.

**Criteri della prova**, su un episodio e su un film di almeno 3 GB:
1. in modalità aereo, app chiusa e riaperta: il controllo finisce con `RESULT: PASSED`;
2. il download riprende dopo che il telefono è stato bloccato;
3. il giorno dopo i file ci sono ancora (`files still here`).

**Risultato (iPhone dell'utente, Safari 27.3, dalla Home):** film di 169 minuti, HEVC 1080p con AC3, 1015 file, 3,82 GB a 30 Mbit/s. In modalità aereo, app chiusa e riaperta: `PASSED`, partenza in 0,3 s, salti in 1,2–1,5 s. Quota 41 GB, dati protetti. Funziona anche il player di Safari, con i segmenti dati dal service worker.
- Cinque segmenti hanno dato 404 e sono arrivati al secondo tentativo: i tentativi servono anche con la rete buona. Il piano D ne cerca la causa.
- Dopo i passaggi in background il download è ripartito da solo.
- Da provare nel piano D: il film intero, non solo i salti, perché una ripresa del server può lasciare buchi tra i segmenti.
- Criterio 3 (il giorno dopo) superato: confermato dall'utente il 2026-12-30.

## 10. Interfaccia

Bozza: [`2026-12-27-offline-bozze/scaricati.html`](2026-12-27-offline-bozze/scaricati.html), **approvata dall'utente il 2026-12-28**. Punti fermi:

- **Pulsante Scarica** nella scheda del film, su ogni episodio, sulla stagione e sulla serie. Stati: scarica, in coda, anello con la percentuale, scaricato, errore.
- **Dialogo** per stagioni e serie: "Tutti (24 episodi, 29 GB)" o "Solo i non visti (9 episodi, 11 GB)", con lo spazio libero.
- Sul telefono, dove c'è Scarica, Consiglia sta nel "⋯": sette azioni non ci starebbero.
- **Pagina Scaricati** nel menu (sul PC sotto i 1200 px nel menu del profilo): in cima lo spazio usato e quello libero, poi "In corso" con pausa e annulla, poi film e serie. La serie si apre sugli episodi. Cancellazione singola, di una stagione, di una serie o di tutti i visti, sempre con conferma.
- **Impostazioni:** solo Wi-Fi (telefono), spazio usato, "Cancella tutti gli scaricati".

## 11. Piani

| Piano | Contenuto | Si può provare |
|---|---|---|
| A | salvataggio, download su Android, Windows e Linux, riproduzione locale | scaricare un film e guardarlo |
| B | avvio senza rete, progressi in coda, profili | modalità aereo dall'inizio alla fine |
| C | interfaccia completa: stagioni, serie, pagina Scaricati, impostazioni | l'uso di tutti i giorni |
| D | iPhone e iPad | un film scaricato dal sito, in modalità aereo |

A, B e C escono insieme. D può uscire dopo senza bloccarli.

## 12. Prove

- **Test automatici:** ripresa a metà file, risposta 200 al posto di 206, disco pieno, app chiusa mentre scrive lo stato, 401 e 404 durante il download, file del server cambiato, conflitto dei progressi nei due versi, `SessionOffline` con e senza titoli, cambio e rimozione di un profilo, piano locale uguale a quello del server.
- **A mano:** Android con schermo spento per oltre 9 minuti (sopra e sotto Android 14); passaggio Wi-Fi → dati; telefono riavviato a metà; modalità aereo; un film con PGS e uno con ASS; un episodio finito offline e poi visto su un altro dispositivo.

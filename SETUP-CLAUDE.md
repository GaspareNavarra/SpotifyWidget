# Spotify Widget: setup su un nuovo PC

> **Per Claude Code:** l'utente ti ha chiesto di leggere questo file. Esegui la sezione
> [Procedura di setup](#procedura-di-setup) dall'inizio, un passo alla volta, verificando ogni
> risultato prima di passare al successivo. I passi segnati con 👤 li deve fare l'utente
> (pagine web di Spotify): guidalo e aspetta che ti confermi. Parla in italiano.
> Tutti i percorsi sono relativi alla cartella che contiene questo file (`SpotifyWidget\`).

---

## Cos'è

Un widget desktop per Windows che controlla Spotify, come quello del telefono:

- copertina, titolo, artista, barra di avanzamento cliccabile
- precedente / play-pausa / successivo
- **riproduzione casuale** e **ripeti** (disattivato → ripeti playlist → ripeti solo questo brano)
- **♡ Mi piace** e **+ aggiungi a playlist**: richiedono il collegamento dell'account (vedi sotto)
- effetto vetro (Acrylic nativo su Windows 11 22H2+, vetro semitrasparente senza sfocatura su Windows 10)
- icona vicino all'orologio: click = mostra/nascondi, tasto destro = menu
- la ✕ nasconde il widget, **Esci** (menu) lo chiude davvero
- trascinabile, ricorda la posizione, opzioni "Sempre in primo piano" e "Avvia con Windows"

Scritto in PowerShell 5.1 + WPF: non va installato niente, gira su qualsiasi Windows 10/11.

## File

| File | Cosa fa |
|---|---|
| `SpotifyWidget.ps1` | Tutto il widget |
| `Avvia widget.vbs` | Avvia il widget senza finestra di console (doppio click) |
| `spotify-app.json` | Client ID dell'app sviluppatore Spotify. **Non esiste ancora**: viene creato al primo collegamento e poi viaggia con la cartella |
| `SETUP-CLAUDE.md` | Questo file |

Dati per-utente in `%APPDATA%\SpotifyWidget\`:
- `settings.json`: posizione e opzioni
- `auth.dat`: token Spotify cifrati con DPAPI (valgono solo per quell'utente Windows su quel PC, **non** vanno copiati)
- `glass.log`: diagnostica dell'effetto vetro

## Come funziona (in breve)

- **Riproduzione, casuale, ripeti, copertina**: API Windows *Global System Media Transport Controls* (WinRT).
  Nessun login, basta che Spotify desktop sia aperto. La sessione viene cercata per `SourceAppUserModelId` che contiene `spotify`.
- **Copertina mancante**: per alcuni brani Spotify non la passa a Windows → ripiego su iTunes Search API e poi Deezer (pubbliche, senza chiave).
- **Mi piace / playlist**: Spotify Web API con **Authorization Code + PKCE** (nessun client secret).
  Redirect su loopback `http://127.0.0.1:43821/callback` (TcpListener, non serve essere admin).
  L'ID del brano si ricava da `GET /me/player/currently-playing` confrontando il titolo con quello di Windows.
  Per gli endpoint che Spotify sta migrando, il codice prova prima la variante nuova e poi quella classica:
  - mi piace: `/me/library?uris=` → `/me/tracks?ids=`
  - controlla mi piace: `/me/library/contains?uris=` → `/me/tracks/contains?ids=`
  - aggiungi a playlist: `/playlists/{id}/items` → `/playlists/{id}/tracks`

## Modalità diagnostiche

```powershell
# metadati e copertina letti da Windows (Spotify deve essere aperto e con un brano caricato)
powershell -NoProfile -ExecutionPolicy Bypass -File .\SpotifyWidget.ps1 -Test

# verifica degli endpoint Web API con l'account collegato (Spotify deve stare suonando)
powershell -NoProfile -ExecutionPolicy Bypass -File .\SpotifyWidget.ps1 -ApiTest

# salva un PNG del widget renderizzato con i dati reali (NON mostra l'Acrylic, vedi Note)
powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\SpotifyWidget.ps1 -Snapshot C:\percorso\snap.png
```

---

## Procedura di setup

### 1. Controlli preliminari
1. Verifica la versione di Windows: `(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber`.
   Con build ≥ 22621 c'è l'effetto vetro Acrylic, altrimenti il widget è semitrasparente senza sfocatura (va bene così).
2. Verifica che Spotify desktop sia installato (`Get-StartApps | Where-Object Name -match Spotify`).
   Se non è aperto, aprilo con `Start-Process 'spotify:'` e chiedi all'utente di far partire un brano.
3. Se la cartella arriva da zip, mail o cloud, togli il blocco "scaricato da Internet":
   `Get-ChildItem -Path <cartella> | Unblock-File`.

### 2. Test di base (senza login)
1. Esegui `-Test`: devi vedere `Sessione: ...Spotify...`, titolo, artista, stato e tempo.
   Se dice "Spotify non trovato", Spotify non è aperto o non ha ancora caricato un brano.
2. Avvia il widget: `Start-Process wscript.exe -ArgumentList '"<percorso completo>\Avvia widget.vbs"'`.
   Controlla che il processo resti attivo (`Get-CimInstance Win32_Process -Filter "Name='powershell.exe'"` con `CommandLine` che contiene `SpotifyWidget.ps1`).
3. Chiedi all'utente di confermare che vede il widget in basso a destra e l'icona verde vicino all'orologio, e di provare
   play/pausa, successivo, casuale e ripeti.

### 3. Collegamento account Spotify (per ♡ e +)
1. Se esiste già `spotify-app.json` con un `clientId`, l'app sviluppatore è già stata creata su un altro PC:
   salta al punto 4 (basta rifare il login).
2. 👤 L'utente apre la finestra guidata: tasto destro sul widget → **Collega account Spotify...**
   (oppure click su ♡ o +). Puoi aprirgli tu la dashboard: `Start-Process 'https://developer.spotify.com/dashboard'`.
3. 👤 Nella dashboard l'utente:
   - crea un'app con nome e descrizione a piacere
   - in **Redirect URIs** aggiunge esattamente `http://127.0.0.1:43821/callback`
   - seleziona **Web API** e salva
   - copia il **Client ID** (32 caratteri esadecimali) e lo incolla nella finestra del widget

   Nota: Spotify potrebbe chiedere un account Premium per creare app sviluppatore.
4. 👤 L'utente preme **Collega account**: si apre il browser, accede e preme **Accetta**.
   La finestra deve mostrare "Collegato come <nome>".
5. Verifica che esistano `spotify-app.json` (cartella del widget) e `%APPDATA%\SpotifyWidget\auth.dat`.

### 4. Verifica Web API
Con un brano **in riproduzione**, esegui `-ApiTest`. Risultato atteso:
- `Utente: ...`
- `In riproduzione: <titolo> [spotify:track:...]`
- almeno una riga `OK  .../contains... -> [true]` o `[false]` (di solito una delle due varianti risponde `ERR`, è normale: il widget usa quella che funziona)
- `Playlist totali ..., modificabili: N`

Poi chiedi all'utente di provare nel widget: ♡ (deve diventare verde e comparire "Aggiunto ai brani che ti piacciono") e +
(deve aprirsi l'elenco delle playlist; scegliendone una compare "Aggiunto a <playlist>").
Fagli poi verificare nell'app Spotify che il brano sia davvero tra i preferiti o nella playlist.

### 5. Rifiniture
- Se l'utente lo vuole: tasto destro → **Avvia con Windows** (crea un collegamento nella cartella Esecuzione automatica).
- Proponi un collegamento sul desktop ad `Avvia widget.vbs`.

---

## Risoluzione problemi

| Sintomo | Causa probabile / cosa fare |
|---|---|
| Doppio click sul `.vbs` e non succede nulla | Il widget è già aperto (istanza singola: guarda l'icona vicino all'orologio). Altrimenti avvia il `.ps1` da console senza `-WindowStyle Hidden` per vedere l'errore |
| ♡ e + restano semitrasparenti | Il brano non è stato riconosciuto via Web API: `currently-playing` non risponde o il titolo non coincide. Controlla con `-ApiTest`. Per podcast e file locali è normale |
| "Mi piace non salvato (errore 403)" | Scope mancanti o app in modalità sviluppo non autorizzata per l'utente: scollega e ricollega dalla finestra Account. Verifica che l'app sia dell'utente stesso |
| "Non aggiunto a X (errore 403)" | La playlist non è dell'utente né collaborativa |
| Errori 404/410 su tutte le varianti | Spotify ha cambiato di nuovo gli endpoint: cerca la documentazione aggiornata (developer.spotify.com/documentation/web-api) e aggiorna `Switch-Like`, `Step-TrackLookup`, `Add-ToPlaylist`, `-ApiTest` |
| "La porta 43821 è occupata" | Chiudi il programma che la usa, oppure cambia `$script:RedirectPort` **e** il Redirect URI nella dashboard |
| Login: errore `INVALID_CLIENT: Invalid redirect URI` | Il Redirect URI nella dashboard non è identico a `http://127.0.0.1:43821/callback` (non va bene `localhost`) |
| Widget grigio pieno invece che effetto vetro | Su Win11 l'Acrylic si vede solo su finestre "attive": il codice lo forza intercettando `WM_NCACTIVATE` (`GlassDwm.KeepActiveLook`). Controlla `glass.log`: tutti i valori devono essere `0x0` e `sempreAttivo=True` |
| Manca la copertina | Spotify non l'ha passata e iTunes/Deezer non l'hanno trovata: resta l'icona con la nota |

## Note tecniche (errori già fatti, da non ripetere)

- **`[math]::Max(0, x)` con interi** fa scegliere a PowerShell l'overload intero e azzera i decimali: usare `0.0` / `1.0`.
- **Non verificare l'effetto vetro con catture GDI** (`CopyFromScreen`) né con `-Snapshot`: non mostrano la sfocatura come la compone DWM.
  Chiedi uno screenshot all'utente (lo Strumento di cattura li salva in `Immagini\Screenshots` e sul Desktop).
- **Non usare la sfocatura `SetWindowCompositionAttribute` (ACCENT_ENABLE_BLURBEHIND)**: sfoca sempre il rettangolo intero e ignora
  `SetWindowRgn`, quindi gli angoli sporgono. Al suo posto: finestra non layered + `WindowChrome` + `DwmSetWindowAttribute`
  (20 = tema scuro, 33 = angoli arrotondati, 38 = backdrop Acrylic).
- **Niente `HwndSourceHook` scritti come scriptblock PowerShell**: hanno ristretto la finestra a 2 px. I message hook vanno scritti in C# (`Add-Type`).
- **`AsStreamForRead` sugli stream WinRT** va chiamato via reflection (`GetMethod(...).Invoke`), non come metodo statico diretto.
- Le richieste HTTP alla Web API sono asincrone: `Send-Api` mette i task in coda e un `DispatcherTimer` (100 ms) li completa in `Step-Pending`.
  Solo il rinnovo del token e il login sono sincroni (rari).
- Nei callback degli scriptblock non usare `GetNewClosure()`: cambia il significato di `$script:`. Lo stato si passa con il parametro `$State`.
- Il file `.ps1` è salvato in **UTF-8 con BOM**: senza BOM, PowerShell 5.1 legge male le lettere accentate.

## Stato al 26/11/2026 (PC di lavoro)

- ✅ Riproduzione, copertina (anche via web), barra, casuale e ripeti: **testati** con Spotify reale.
- ✅ Effetto vetro Acrylic e angoli: confermati dall'utente con uno screenshot.
- ✅ Icona vicino all'orologio, nascondi ed esci.
- ⏳ **Mi piace e playlist: scritti ma mai testati**. Il collegamento dell'account non è ancora stato fatto su nessun PC.
  Il primo setup completo con `-ApiTest` va fatto a casa seguendo la sezione 3 e la sezione 4.

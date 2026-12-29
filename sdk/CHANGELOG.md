# Cambiamenti

Le correzioni che prima stavano in mezzo alle pagine ("fino al 16 settembre non
era vero…") sono qui. Le pagine descrivono come funziona adesso; per sapere se un
comportamento dipende dalla versione del firmware, guarda questo elenco.

## 29 dicembre 2026 · onde e giochi .gb (API 0.13.0 e 0.14.0, firmware V3 0.38)

- **API 0.13.0.** Dai a `orion.audio.wave_new` una tabella di numeri e diventa
  un suono; `wave_play` lo suona come una nota, fino a otto insieme. L'ha
  chiesto un beta tester per scrivere un synth.
- **API 0.14.0.** `orion.gb.play` fa girare i giochi `.gb`, con suono e
  salvataggi. L'ha scritto JB Kopecky. I giochi li metti tu.

## 26 dicembre 2026 · chiavi, preferiti, scheda del nodo e traceroute (API 0.11.0 e 0.12.0, firmware V3 0.37)

I messaggi diretti a nodi lontani 2-3 hop che «fallivano subito» erano il
nodo che li **rifiuta** senza la chiave pubblica del destinatario
(Meshtastic 2.5+ li cifra con quella, errore 39).

- **API 0.11.0.** I nodi hanno `key`, `favorite`, e quando sono veri `mqtt`
  e `no_dm`. `orion.mesh.request_info(to)` scambia le informazioni (e le
  chiavi) con un nodo; `orion.mesh.favorite(to, on)` lo mette fra i
  preferiti del nodo, che non lo toglie mai dalla sua memoria. Un messaggio
  fallito porta l'errore di instradamento di Meshtastic. ORION chiede le
  chiavi da solo quando un diretto fallisce per una chiave.
- `orion.mesh.nodes(false, "list")` rende nodi leggeri per un elenco di
  destinazioni (metà della memoria): 79 nodi completi non entravano.
- **API 0.12.0.** `node(num)` ha anche modello (`hw_model`), ruolo, tensione,
  uso del canale, airtime e uptime. `orion.mesh.traceroute(to)` chiede la
  strada nei due versi, `orion.mesh.trace()` dice l'ultima risposta, con il
  segnale a ogni passo.
- L'app Mesh mostra preferiti (tasto F), `nokey`, `net`, `nodm`, `far`
  (oltre il nostro hop limit), gli errori a parole, e una scheda del nodo con
  il traceroute (ENTER su un nodo). È fatta di quattro moduli in
  `data/mesh/`: `main`, `map`, `card`, `settings`, più `hw.txt`.


## 6 dicembre 2026 · meno memoria per una mesh affollata (API 0.10.0)

Su una rete con molti nodi e la storia piena, l'app Mesh poteva finire la
memoria, soprattutto aprendo Map & GPS dalla chat. Due aggiunte permettono a
un'app di chiedere solo quello che mostra:

- **API 0.10.0.** `orion.mesh.messages(from, to, channel, last)` rende solo gli
  ultimi `last` messaggi di una conversazione. L'app Mesh chiede una finestra
  e la allarga quando si scorre in su.
- `orion.mesh.nodes(true, true)` rende nodi leggeri per una mappa: solo `num`,
  `short_name`, `heard` e la posizione, circa un terzo della memoria.

Un firmware più vecchio ignora gli argomenti in più e manda tutto: un'app che
li usa funziona lo stesso, con la memoria di prima.

## 6 dicembre 2026 · FLAC (API 0.9.0, firmware V3 0.31)

Il firmware suona i FLAC da solo, quindi la Companion non li trasforma più in
MP3. Mono o stereo, fino a 24 bit e 192 kHz: un file ad alta risoluzione lo
porta il firmware a 48 o 44,1 kHz con un filtro vero, e i 24 bit diventano 16
col dither. I file con più di due canali, più di 24 bit o blocchi più lunghi
di 4608 campioni vengono rifiutati, dicendo perché.

- `orion.music` e `orion.audio.play_file` accettano i `.flac`, e la durata di
  un FLAC è esatta.
- **API 0.9.0.** `orion.music.seek(ms)` salta dentro il brano in corso. Per ora
  funziona solo coi FLAC: MP3 e WAV rispondono `false`. L'app Musica lo usa con
  le frecce, come il lettore video.

## 6 dicembre 2026 · le app di sistema sono app Lua (API dalla 0.5.0 alla 0.8.0, firmware V3 0.30)

Dal firmware V3 0.30 Musica, Registratore, Ebook, Calendario, Video, Mesh e GPS
non sono più dentro il firmware: sono app Lua sulla card, come le tue. Nel
firmware restano Note, Settings e il menu del tasto MENU. Le app sono in
`examples/system/` e si installano dallo store (Orion Companion 0.14.0, sezione
**System apps**). Per modificarne una, copiala con un altro nome: lo spiega la
testa di `music.lua`.

Per farle è cresciuta l'API, e ogni funzione nuova è aperta a tutte le app:

- **API 0.5.0.** `orion.sys.status_bar(true)`: la barra di stato del sistema in
  alto, disegnata dal firmware. `orion.sys.sleep_after(ms)`: il dispositivo dorme
  (circa 2 mA) mentre la tua app aspetta un tasto. `orion.gfx.blit(x, y, w, h,
  data, mode)`: un'immagine a 1 bit da una stringa, copiata una riga alla volta
  nel firmware.
- **API 0.6.0.** `orion.music`: una coda di brani suonata dal sistema, che va
  avanti anche dopo che l'app si è chiusa; mentre suona, PLAY, PLAY- e PLAY+ sono
  del sistema. `orion.mic.rec_auto` e `orion.mic.rec_info`: una registrazione come
  quella del registratore, che anche lei continua dopo la chiusura dell'app.
- **API 0.7.0.** `orion.gps` (il GPS sulle schede senza radio) e `orion.video` (il
  lettore video del firmware, con pausa e salti di 10 s e di un minuto).
- **API 0.8.0.** `orion.mesh` legge la storia del servizio radio: conversazioni,
  non letti, segni di consegna, nodi con la posizione, impostazioni del nodo (hop
  limit, Bluetooth, il bip).
- **`tools/luacomp`** compila un modulo in bytecode sul PC e scrive un `.stamp` con
  la dimensione del sorgente. Le app grandi (Musica, Mesh) caricano il bytecode, e
  se il sorgente è cambiato senza rifare `luacomp` lo dicono, invece di compilarlo
  sulla scheda e finire la memoria più tardi.
- **Corretto.** La coda dei tasti delle app ne teneva 4: premendo in fretta il
  quinto si perdeva. Ora ne tiene 16. Un nome di file con `..` dentro
  (`03 S.S.S..mp3`) veniva rifiutato come se uscisse dalla sandbox. Le date dei
  file in `orion.fs.list` avevano un'unità diversa sul dispositivo e
  nell'emulatore: ora sono secondi dal 2000 in tutti e due.

## 3 dicembre 2026 · nome, descrizione e icona nel launcher

- **Il launcher mostra le app a griglia, con un'icona** (firmware V3 0.19), e
  MENU passa a un elenco con una riga di descrizione. Si dichiarano in testa
  allo script: `-- name:` e `-- description:`, e l'icona e' un file
  `icon.pbm` (48x48, 1 bit) nella cartella dell'app. Senza, il launcher usa il
  nome del file e disegna l'iniziale. Gli esempi le hanno tutte e tre.
- **`tools/icon.py`**: fa l'icona da qualunque immagine (`--preview` per
  vederla, `--check` per controllarne una). `make check` controlla le icone
  degli esempi.
- **Lo store le mostra** (Orion Companion 0.13.3), e la pubblicazione avvisa
  se l'icona manca o non e' valida.

## 27 novembre 2026 · sveglie per le app (API 0.4.0)

- **`orion.sys.alarm`, `orion.sys.alarm_clear`, `orion.sys.alarms`**: un'app
  programma una sveglia per un giorno e un'ora, e ORION suona come per un
  promemoria del calendario, anche da spento. Il firmware sceglie il prossimo
  fra calendario (30 minuti prima) e sveglie delle app (all'ora esatta).
  L'emulatore le conserva in `/apps/alarms.tsv` ma non suona.
- **Esempi nuovi**: `todo.lua` (liste, sveglie), `shopping.lua` (spesa per
  reparto), `code.lua` (editor ed esecuzione di app sulla scheda, con
  l'editor in `examples/code/`).

## 25 novembre 2026 · l'emulatore in WebAssembly, e l'App Store

- **`make -C emulator web`**: lo stesso emulatore come modulo WebAssembly
  (`emulator/web/dist/orion-emu.mjs`, un file con dentro i suoni di sistema),
  per una pagina web. `web/emu_web.c` sostituisce `emu_main.c`; runtime ed
  `emu_*.c` sono gli stessi, il suono passa da WebAudio. Vuole Emscripten.
  ⚠️ A 32 bit come la scheda: i limiti di memoria di Lua sono quelli veri, e
  DOOM gira senza `ORION_LUA_KB=210`. Istruzioni in `emulator/README.md`.
- **L'Orion Companion lo usa per l'App Store**: chiunque pubblica la sua app
  (login GitHub, moderazione di ogni versione), tutti la provano nell'emulatore,
  la installano via USB o Bluetooth, la votano e la commentano. La guida per chi
  pubblica e' `APP_STORE.md` della Companion; le righe di testa dello script
  (`-- category:`, `-- version:`, `-- api:`, `-- title:`) compilano il modulo.

## 9 novembre 2026 · `orion.mesh` (API 0.3.0)

- **`orion.mesh`: la radio LoRa (Meshtastic).** Sulle schede con il modulo RAK4630 un'app
  manda e riceve messaggi attraverso il servizio di sistema: `present`, `state`, `on`,
  `me`, `nodes`, `channels`, `send`, `receive`, `lost`. La sezione del riferimento non è
  più "prevista". Rispetto a com'era descritta: i nodi hanno anche `id` (`"!1b2c3d4e"`,
  e `send` lo accetta come destinatario), c'è `state()`, e non ci sono ancora il modo
  "usa col telefono", la porta grezza `orion.serial.open(115200, "lora")` e l'ora data al
  nodo.
- **Nell'emulatore la rete è simulata** (`emulator/emu_mesh.c`); `ORION_MESH=off` dà un
  esemplare senza modulo.
- **`file:seek(pos)` e `file:tell()`.** Una posizione in un file, per leggerlo
  come una tabella di record fissi. Il firmware usa il fast seek di FatFs: il
  primo `seek` costruisce la mappa del file sulla card, poi ogni salto costa un
  calcolo. Posizioni fino a 2 GB.
- **L'emulatore prende un copione di tasti** (`ORION_TASTI`), per provare
  un'app senza nessuno alla tastiera.
- **`orion.mesh.position()`**: la posizione dal GPS del nodo, per le app ("Near me" del lettore di Wikipedia).

## 26 ottobre 2026 · API 0.2.0

- Nuovi moduli: `orion.gpio`, `orion.i2c`, `orion.ble`, sul connettore J4.
- **Dialoghi.** Prima di questa data un dialogo (`orion.ui`) aperto mentre il
  pannello stava ancora trasferendo il frame precedente restava invisibile: era
  aperto ma non sullo schermo, e il successivo ESC lo annullava. Chi ha un'app che
  presenta a ogni frame lo vedeva quasi sempre. Corretto nel runtime; per il
  firmware vecchio si apre il dialogo solo se non si è presentato da circa 80 ms.
- **`orion.math.sincos`.** Prima di questa data dava risultati sbagliati dopo
  qualunque `atan2`, perché le due funzioni condividono un registro del
  coprocessore. Corretto nel firmware; per il vecchio, `math.sin` e `math.cos`.
- **`orion.mem.alloc`.** Il secondo argomento era documentato come `"veloce"`, ma la
  parola riconosciuta è `"fast"`. Qualunque altra parola dà la memoria grande senza
  errore: `is_fast()` dice dove si è finiti.
- **Richiamo del calendario.** Trenta minuti prima di un appuntamento il dispositivo
  suona e chiude l'app in esecuzione, che non riparte da sola.
- L'emulatore suona: WAV, effetti brevi, volume e posizione, con i limiti del
  dispositivo.

## 23 ottobre 2026

- L'emulatore ottiene l'audio da SDL2. Restano fuori MP3, Bluetooth e microfono.

## 10 ottobre 2026

- `orion.gfx.present()` restituisce il risultato a Lua, come `present_area`.
- Le app dichiarano una categoria del launcher con `-- category: …` in testa al file.
- Chiarito che la scala 2 è il minimo per un testo da leggere e che i file audio
  sotto i 48 kHz si suonano.

## 23 settembre 2026

- `play_file` accetta file a 44,1, 32 e 22,05 kHz, che il firmware porta a 48. Prima
  accettava solo 48 kHz. Sopra i 48 resta rifiutato.

## 16 settembre 2026

- **Pannello.** Prima di questa data il pannello si spegneva mentre un'app girava e i
  tasti non lo svegliavano, perché il codice che svuota la tastiera per le app non
  era quello che segnala l'attività. Ora disegnare e premere un tasto contano come
  attività.
- Formato pannello (`--pannello`): un fondale a schermo intero passa da 31,65 a
  0,70 ms.
- `orion.math`: `sincos`, `atan2`, `dist`. Documentata la soglia a cui il
  coprocessore conta davvero.
- Nasce `docs/`, con riferimento, guide e il sito navigabile.

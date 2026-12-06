# Il formato ORION Wiki (versione 1)

Una Wikipedia convertita per ORION dalla Companion (`OrionCompanion/src/main/wiki/`), letta da `wiki.lua`.
Sta in una cartella sulla microSD, `wiki/<nome>/` (dall'app: `shared/wiki/<nome>/`).

Tutto il lavoro pesante si fa una volta sul PC: su ORION l'app fa solo
`seek` e letture corte. Tutti gli interi sono **little endian, senza segno**.

| file | cosa contiene |
|---|---|
| `info.txt` | righe `chiave=valore`: `format=1`, `name`, `lang`, `source`, `date`, `articles`, `titles`, `geo`, `text_files` |
| `text.000`, `text.001`, ... | il testo degli articoli, uno dopo l'altro. Ogni file sotto i 512 MB; un articolo non sta mai a cavallo di due file |
| `art.idx` | 12 byte per articolo, nell'ordine dei numeri d'articolo: `u32 offset`, `u32 lunghezza`, `u16 file`, `u16 flag` (bit 0: ha coordinate) |
| `titles.idx` | 32 byte per titolo, ordinati per chiave: `chiave[24]` (vedi sotto, completata con zeri), `u32 articolo`, `u32 offset in titles.dat` |
| `titles.dat` | i titoli da mostrare: `u8 lunghezza` e i byte del titolo |
| `titles.top` | la chiave di un record ogni 128 di `titles.idx` (24 byte ciascuna): sta in PSRAM e dice in quale gruppo di 128 cercare |
| `geo.idx` | 16 byte per articolo con coordinate, ordinati per cella: `u32 cella`, `i32 lat` e `i32 lon` in milionesimi di grado, `u32 articolo` |

## Perche' cosi'

- **Record a dimensione fissa**: il record `i` sta a `i * 32`, quindi una
  ricerca binaria e' una manciata di `seek`. Con il fast seek di FatFs
  (firmware dal 9/11/2026) un salto costa un calcolo, non una camminata
  lungo la FAT.
- **File sotto i 512 MB**: gli interi Lua di ORION sono a 32 bit con segno
  (offset fino a 2 GB) e la card e' FAT32 (file fino a 4 GB). E un file piu'
  corto si attraversa piu' in fretta anche senza fast seek.
- **`titles.top` in PSRAM**: con 2 milioni di titoli sono ~16 000 chiavi,
  ~380 KB. Una ricerca: binaria su `titles.top` (letture da 24 byte dalla
  PSRAM), poi **un** `seek` e **una** lettura da 4 KB del gruppo giusto.
- **I link sono gia' numeri d'articolo**: seguirli e' leggere 12 byte di
  `art.idx`, nessuna ricerca. I redirect sono risolti nell'indice dei titoli.

## La chiave di ricerca

Il titolo in minuscolo, traslitterato in ASCII (le lettere accentate
diventano la lettera semplice), con tutto cio' che non e' `a-z` o `0-9`
cambiato in spazio, spazi ripetuti ridotti a uno, tagliato a 24 byte.
"Città del Vaticano" diventa `citta del vaticano`. L'app fa la stessa cosa
con quello che si batte.

## La cella geografica

Il mondo diviso in celle di 0,01 gradi (circa 1 km di latitudine):
`cella = floor((lat + 90) * 100) * 36000 + floor((lon + 180) * 100)`.
Per cercare vicino a un punto: la cella del punto e le 8 intorno, ognuna una
ricerca binaria su `geo.idx`.

## Il testo di un articolo

UTF-8 con soli caratteri che il font del pannello sa disegnare: ASCII
stampabile, `à è é ì ò ù £ €`. Il resto e' traslitterato dal convertitore
("Müller" -> "Muller", "Αθήνα" -> "Athina", "È" -> "E'"). Piu' quattro
codici di controllo:

| byte | significato |
|---|---|
| `0x0A` | fine paragrafo |
| `0x01` + cifra `1`..`4` a inizio riga | titolo di sezione di quel livello (1 = titolo dell'articolo) |
| `0x02` a inizio riga | voce di elenco |
| `0x03` testo `0x04` numero `0x05` | un link: il testo da mostrare e, in cifre decimali, l'articolo di destinazione |

Un link a una voce che non e' nella raccolta diventa testo normale.

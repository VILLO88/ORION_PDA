/**
 * MP3 manager — porta i file audio sulla SD del device, convertendoli **solo
 * se serve**.
 *
 * ⚠️ **Un MP3 non si riconverte piu'** (20 settembre 2026). Fino a ieri ogni
 * file passava per libmp3lame perche' il firmware accettava solo 48 kHz;
 * dal 15/9/2026 il lettore ricampiona da solo qualunque frequenza **fino a**
 * 48 kHz, quindi un MP3 a 44,1 suona senza toccarlo.
 *
 * E riconvertire un MP3 vuol dire **decodificarlo e ricodificarlo**: la
 * codifica MP3 e' con perdita, quindi si buttava via qualita' a ogni
 * passaggio anche ricodificando a 320 kbps. Chi ci mette sopra la sua musica
 * se ne accorgeva.
 *
 * ⚠️ E il caso limite non esiste: il formato MP3 **non puo'** superare i
 * 48 kHz. MPEG-1 Layer III ammette 32/44,1/48, MPEG-2 16/22,05/24,
 * MPEG-2.5 8/11,025/12. Quindi "un MP3 si copia sempre" e' una regola senza
 * eccezioni, non una scommessa.
 *
 * Le strade (dal 6/12/2026, firmware V3 0.31: il device suona i FLAC):
 *
 *   MP3  →  **copia** (`-c:a copy`): il flusso audio esce identico al byte,
 *           si riscrivono solo i tag ID3 che servono al device per ordinare
 *           l'album. Istantaneo.
 *
 *   FLAC che il firmware suona (mono/stereo, fino a 24 bit, fino a 192 kHz,
 *        blocchi fino a 4608: letti dallo STREAMINFO)  →  **copia** anche
 *        lui, tag riscritti (TRACKNUMBER, che l'app Musica legge). Niente
 *        loudnorm: e' la musica com'e'.
 *
 *   altri lossless (FLAC fuori da quei limiti, ALAC, WAV, APE…)  →  **FLAC**
 *        a 16 o 24 bit, al massimo stereo e 192 kHz, blocchi da 4096.
 *        Senza perdita, come il sorgente.
 *
 *   lossy che non e' MP3 (AAC, OGG, OPUS…) →  loudnorm
 *           → libmp3lame CBR clamp(src, 192, 320), VBR q=2 se la probe non
 *             ha detto niente.
 *
 * Su un device col firmware vecchio (meno di V3 0.31, letto da
 * `.orion-device`) i FLAC e gli altri lossless vanno in MP3 come prima
 * (CBR 320 kbps).
 *
 * ⚠️ **CBR e non VBR, e c'e' una ragione che vale solo su questo
 * dispositivo**: il firmware stima la durata del brano dal bitrate del
 * **primo frame**. Con un CBR il conto e' esatto; con un VBR la barra di
 * avanzamento e il tempo residuo sbagliano per tutto il brano.
 *
 * Progress: parsing dello stderr di ffmpeg (`time=HH:MM:SS.xx`) confrontato
 * con la durata totale ottenuta da una chiamata ffprobe iniziale.
 */

import { spawn } from "node:child_process";
import { getFfmpegPathSync, getFfprobePathSync } from "../ffmpeg/paths";
import { artistaSulDevice, nomeConfronto, writeAlbumCover, writeCoverFromUrl } from "./cover";
import { mkdir, mkdtemp, open, readdir, readFile, rm, stat } from "node:fs/promises";
import { existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, extname, join, parse as parsePath } from "node:path";
import type {
  FfmpegProbe,
  Mp3ConvertRequest,
  Mp3ConvertResponse,
  Mp3JobInput,
  Mp3JobResult,
  Mp3ProgressEvent,
} from "../../shared/ipc-types";

export type Mp3ProgressEmitter = (ev: Mp3ProgressEvent) => void;

const DEFAULT_LUFS = -14;

// ---------------------------------------------------------------------------
//  Probing
// ---------------------------------------------------------------------------

/** Esegue `<bin> -version` e ritorna la prima riga di stdout. */
function runProbe(bin: string): Promise<{ ok: boolean; firstLine?: string; err?: string }> {
  return new Promise((resolve) => {
    let out = "";
    let err = "";
    const p = spawn(bin, ["-version"]);
    p.stdout.on("data", (d: Buffer) => (out += d.toString()));
    p.stderr.on("data", (d: Buffer) => (err += d.toString()));
    p.on("error", (e) => resolve({ ok: false, err: e.message }));
    p.on("close", (code) => {
      if (code === 0) {
        resolve({ ok: true, firstLine: out.split("\n")[0]?.trim() });
      } else {
        resolve({ ok: false, err: err || `exit code ${code}` });
      }
    });
  });
}

export async function probeFfmpeg(): Promise<FfmpegProbe> {
  const bin = getFfmpegPathSync();
  const r = await runProbe(bin);
  if (r.ok) {
    return { available: true, versionLine: r.firstLine, bin };
  }
  return { available: false, error: r.err };
}

// ---------------------------------------------------------------------------
//  Source probe via ffprobe (best effort)
//
//  Restituisce durata, codec dello stream audio, e bitrate effettivo (stream
//  o format-level fallback). Usato sia per la barra di progresso sia per la
//  scelta del bitrate di output (vedi pickEncoderArgs).
// ---------------------------------------------------------------------------

interface SourceInfo {
  durationSec: number | null;
  codec: string | null;
  /** Bitrate in kbps (stream a:0 se disponibile, altrimenti format/8). */
  bitrateKbps: number | null;
  /** Frequenza di campionamento, Hz. Serve a non ricampionare per niente. */
  sampleRate: number | null;
  /** Canali del sorgente: un mono non va gonfiato a stereo. */
  channels: number | null;
  /** Bit per campione (lossless), null se ffprobe non lo dice. */
  bits: number | null;
}

// Codec audio considerati lossless: vengono sempre transcodati a CBR 320.
const LOSSLESS_CODECS = new Set([
  "flac",
  "alac",
  "wavpack",
  "tta",
  "ape",
  "monkeysaudio",
  "truehd",
  "mlp",
  "pcm_s8",
  "pcm_u8",
  "pcm_s16le",
  "pcm_s16be",
  "pcm_s24le",
  "pcm_s24be",
  "pcm_s32le",
  "pcm_s32be",
  "pcm_f32le",
  "pcm_f32be",
  "pcm_f64le",
  "pcm_f64be",
]);

function probeSource(sourcePath: string): Promise<SourceInfo> {
  return new Promise((resolve) => {
    const args = [
      "-v", "error",
      "-print_format", "json",
      "-show_entries",
      "stream=codec_name,codec_type,bit_rate,sample_rate,channels,bits_per_raw_sample,bits_per_sample,sample_fmt:format=duration,bit_rate",
      "-select_streams", "a:0",
      sourcePath,
    ];
    let out = "";
    const p = spawn(getFfprobePathSync(), args);
    p.stdout.on("data", (d: Buffer) => (out += d.toString()));
    const vuoto: SourceInfo = {
      durationSec: null, codec: null, bitrateKbps: null,
      sampleRate: null, channels: null, bits: null,
    };
    p.on("error", () => resolve(vuoto));
    p.on("close", (code) => {
      if (code !== 0) return resolve(vuoto);
      try {
        const j = JSON.parse(out) as {
          streams?: {
            codec_name?: string;
            bit_rate?: string;
            sample_rate?: string;
            channels?: number;
            bits_per_raw_sample?: string;
            bits_per_sample?: number;
            sample_fmt?: string;
          }[];
          format?: { duration?: string; bit_rate?: string };
        };
        const stream = j.streams?.[0];
        const codec = stream?.codec_name?.toLowerCase() ?? null;

        const durRaw = parseFloat(j.format?.duration ?? "");
        const durationSec =
          Number.isFinite(durRaw) && durRaw > 0 ? durRaw : null;

        const streamBr = parseInt(stream?.bit_rate ?? "", 10);
        const formatBr = parseInt(j.format?.bit_rate ?? "", 10);
        const bps = Number.isFinite(streamBr) && streamBr > 0
          ? streamBr
          : Number.isFinite(formatBr) && formatBr > 0
            ? formatBr
            : null;
        const bitrateKbps = bps !== null ? Math.round(bps / 1000) : null;

        const sr = parseInt(stream?.sample_rate ?? "", 10);
        const sampleRate = Number.isFinite(sr) && sr > 0 ? sr : null;
        const ch = stream?.channels;
        const channels = Number.isFinite(ch) && (ch as number) > 0
          ? (ch as number) : null;

        const braw = parseInt(stream?.bits_per_raw_sample ?? "", 10);
        const bps2 = stream?.bits_per_sample ?? 0;
        const fmt = stream?.sample_fmt ?? "";
        const bits = Number.isFinite(braw) && braw > 0 ? braw
          : bps2 > 0 ? bps2
          : /^s16/.test(fmt) ? 16 : /^(s32|flt|dbl)/.test(fmt) ? 24 : null;

        resolve({ durationSec, codec, bitrateKbps, sampleRate, channels, bits });
      } catch {
        resolve(vuoto);
      }
    });
  });
}

/** Un MP3 si copia, tutto il resto si converte.
 *
 *  ⚠️ Non c'e' un controllo sulla frequenza, e non e' una dimenticanza: il
 *  formato MP3 non puo' superare i 48 kHz (MPEG-1 32/44,1/48, MPEG-2
 *  16/22,05/24, MPEG-2.5 8/11,025/12) e il firmware ricampiona da solo tutto
 *  cio' che sta sotto. Non esiste un MP3 che il device non sappia suonare. */
function siCopia(src: SourceInfo): boolean {
  return src.codec === "mp3";
}

/** La frequenza a cui codificare.
 *
 *  ⚠️ **Si resta nella famiglia del sorgente**, e da oggi si puo': il firmware
 *  suona 44,1 kHz senza problemi, quindi portare un FLAC da 44,1 a 48 sarebbe
 *  un ricampionamento in piu' — cioe' una perdita — **per niente**. 88,2 e
 *  176,4 scendono a 44,1 (rapporto intero, filtro pulito), 96 e 192 a 48.
 *
 *  ⚠️ Sopra i 48 kHz il firmware rifiuta davvero, quindi qui si scende sempre:
 *  interpolare verso l'alto non genera alias, scendere si' e pretende un
 *  filtro — che e' esattamente cio' che ffmpeg fa qui, una volta sola, sul
 *  PC. */
function frequenzaUscita(src: SourceInfo): number {
  const sr = src.sampleRate;
  if (sr === null) return 48000;
  if (sr === 44100 || sr === 48000) return sr;
  if (sr % 44100 === 0) return 44100;     // 88,2 · 176,4
  if (sr % 48000 === 0) return 48000;     // 96 · 192
  if (sr < 48000) return sr;              // 32, 22,05, … il device li suona
  return 48000;
}

// ---------------------------------------------------------------------------
//  FLAC sul device (firmware V3 0.31)
// ---------------------------------------------------------------------------

/** Il primo firmware che suona i FLAC. */
const FW_FLAC = "V3 0.31";
/** I limiti della sorgente FLAC del firmware (audio_src_flac.c). */
const FLAC_CANALI_MAX = 2;
const FLAC_BIT_MAX = 24;
const FLAC_RATE_MAX = 192000;
const FLAC_BLOCCO_MAX = 4608;

/** Il device collegato suona i FLAC? Lo dice `fw_version` di `.orion-device`
 *  (confronto "naturale", come l'aggiornamento del firmware). Senza device
 *  (esportazione in una cartella) si assume di si': si prepara per il
 *  firmware nuovo. */
async function deviceSuonaFlac(mountPath?: string): Promise<boolean> {
  if (!mountPath) return true;
  try {
    const o = JSON.parse(await readFile(join(mountPath, ".orion-device"), "utf8")) as { fw_version?: unknown };
    const v = typeof o.fw_version === "string" ? o.fw_version : "";
    return v.localeCompare(FW_FLAC, undefined, { numeric: true, sensitivity: "base" }) >= 0;
  } catch {
    return false;
  }
}

interface Streaminfo { bloccoMax: number; rate: number; canali: number; bit: number }

/** I 42 byte in testa a un FLAC: "fLaC" e lo STREAMINFO. ffprobe non dice
 *  il blocco massimo, ed e' proprio il limite di memoria del device. */
async function leggiStreaminfo(path: string): Promise<Streaminfo | null> {
  let fh;
  try {
    fh = await open(path, "r");
    const b = Buffer.alloc(42);
    const { bytesRead } = await fh.read(b, 0, 42, 0);
    if (bytesRead < 42 || b.toString("latin1", 0, 4) !== "fLaC" || (b[4] & 0x7f) !== 0) return null;
    return {
      bloccoMax: (b[10] << 8) | b[11],
      rate: (b[18] << 12) | (b[19] << 4) | (b[20] >> 4),
      canali: ((b[20] >> 1) & 0x07) + 1,
      bit: (((b[20] & 0x01) << 4) | (b[21] >> 4)) + 1,
    };
  } catch {
    return null;
  } finally {
    await fh?.close();
  }
}

function flacSuonabile(si: Streaminfo | null): boolean {
  return si !== null && si.canali <= FLAC_CANALI_MAX && si.bit <= FLAC_BIT_MAX &&
    si.rate <= FLAC_RATE_MAX && si.bloccoMax <= FLAC_BLOCCO_MAX;
}

/** Codifica FLAC per il device: stereo al massimo, 16 o 24 bit, la frequenza
 *  del sorgente finche' sta sotto i 192 kHz (oltre si dimezza, restando
 *  nella sua famiglia), blocchi da 4096. */
function argsFlac(src: SourceInfo): string[] {
  let sr = src.sampleRate ?? 48000;
  while (sr > FLAC_RATE_MAX) sr = sr / 2;
  const canali = Math.min(FLAC_CANALI_MAX, Math.max(1, src.channels ?? 2));
  const a24 = (src.bits ?? 16) > 16;
  return [
    "-ar", String(sr),
    "-ac", String(canali),
    ...(a24 ? ["-sample_fmt", "s32", "-bits_per_raw_sample", "24"] : ["-sample_fmt", "s16"]),
    "-c:a", "flac",
    "-frame_size", "4096",
  ];
}

/** Sceglie gli args ffmpeg per il bitrate in base al sorgente.
 *
 *  - Lossless (FLAC, WAV, ALAC, PCM, …) → CBR 320 kbps.
 *  - Lossy con bitrate noto → CBR pari al sorgente, clampato a [192, 320].
 *  - Fallback (codec/bitrate ignoti) → VBR q=2 (~190 kbps). */
function pickEncoderArgs(src: SourceInfo): { args: string[]; label: string } {
  const isLossless = src.codec !== null && LOSSLESS_CODECS.has(src.codec);
  if (isLossless) {
    return { args: ["-b:a", "320k"], label: "CBR 320k (lossless source)" };
  }
  if (src.bitrateKbps !== null) {
    const target = Math.max(192, Math.min(320, src.bitrateKbps));
    return {
      args: ["-b:a", `${target}k`],
      label: `CBR ${target}k (source ~${src.bitrateKbps} kbps)`,
    };
  }
  return { args: ["-q:a", "2"], label: "VBR q=2 (~190 kbps, fallback)" };
}

// ---------------------------------------------------------------------------
//  ffmpeg single-file conversion with progress
// ---------------------------------------------------------------------------

function parseTimeFromStderr(line: string): number | null {
  const m = line.match(/time=(\d+):(\d+):(\d+(?:\.\d+)?)/);
  if (!m) return null;
  return Number(m[1]) * 3600 + Number(m[2]) * 60 + Number(m[3]);
}

interface TrackMeta {
  /** Numero traccia da scrivere nel tag ID3 (TRCK) per l'ordinamento. */
  track?: number;
  /** Titolo pulito da scrivere nel tag ID3 (TIT2). */
  title?: string;
  /** Solo FLAC: REPLAYGAIN_TRACK_GAIN in dB (riferimento -18 LUFS). */
  replayGainDb?: number;
  /** Solo FLAC: REPLAYGAIN_ALBUM_GAIN in dB, uguale per tutto l'album. */
  replayGainAlbumDb?: number;
}

/** Loudness integrata (EBU R128) del file, in LUFS; null se ffmpeg non la
 *  dice. Una decodifica intera: pochi secondi per brano.
 *
 *  ⚠️ Serve perche' i FLAC arrivano sul device come sono masterizzati
 *  (-8..-10 LUFS), mentre gli MP3 la Companion li normalizzava a -14: allo
 *  stesso volume i passaggi pieni facevano saturare l'ampli delle cuffie
 *  (provato al banco il 6/12/2026). Il firmware legge il tag e abbassa il
 *  brano al livello degli MP3; l'audio del file non si tocca. */
function misuraLufs(
  path: string,
  durataSec: number | null = null,
  onPercent: (pct: number) => void = () => undefined,
): Promise<number | null> {
  return lufsDaFfmpeg(["-i", path, "-af", "ebur128"], durataSec, onPercent);
}

/** Loudness dell'album intero: i brani in fila, come un brano solo. E' la
 *  definizione di ReplayGain 2 per l'album (R128 sul concatenato, col suo
 *  gating). Ogni ingresso passa a 48 kHz stereo, perche' concat vuole lo
 *  stesso formato e un album puo' mescolare frequenze. Il firmware usa il
 *  guadagno dell'album quando c'e': i brani piano restano piano. */
function misuraLufsAlbum(
  paths: string[],
  durataSec: number | null = null,
  onPercent: (pct: number) => void = () => undefined,
): Promise<number | null> {
  const ingressi = paths.flatMap((p) => ["-i", p]);
  const prep = paths.map((_, i) =>
    `[${i}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[a${i}]`).join(";");
  const fila = paths.map((_, i) => `[a${i}]`).join("");
  return lufsDaFfmpeg([...ingressi, "-filter_complex",
    `${prep};${fila}concat=n=${paths.length}:v=0:a=1,ebur128`], durataSec, onPercent);
}

/** Con la durata, l'avanzamento dal `time=` delle statistiche di ffmpeg: la
 *  misura di un album di FLAC dura decine di secondi, e senza la barra
 *  restava ferma a 0 (13/12/2026). */
function lufsDaFfmpeg(
  args: string[],
  durataSec: number | null = null,
  onPercent: (pct: number) => void = () => undefined,
): Promise<number | null> {
  return new Promise((resolve) => {
    let err = "";
    let coda = "";
    const p = spawn(getFfmpegPathSync(), ["-hide_banner", "-stats", ...args, "-f", "null", "-"]);
    p.stderr.on("data", (d: Buffer) => {
      const t = d.toString();
      err = (err + t).slice(-4000);
      coda = (coda + t).slice(-512);
      const sec = parseTimeFromStderr(coda);
      if (sec !== null && durataSec && durataSec > 0) onPercent(Math.min(100, (sec / durataSec) * 100));
    });
    p.on("error", () => resolve(null));
    p.on("close", () => {
      const i = err.lastIndexOf("Summary:");
      const m = (i >= 0 ? err.slice(i) : "").match(/I:\s+(-?\d+(?:\.\d+)?)\s+LUFS/);
      const v = m ? parseFloat(m[1]) : NaN;
      resolve(Number.isFinite(v) && v > -70 ? v : null);
    });
  });
}

function convertOne(
  inputPath: string,
  outputPath: string,
  durationSec: number | null,
  targetLufs: number,
  encoderArgs: string[],
  meta: TrackMeta,
  onPercent: (pct: number) => void,
  /** `null` = copia il flusso senza ricodificare (sorgente gia' MP3 o FLAC). */
  codifica: { sampleRate: number; channels: number } | null,
  /** Al posto della codifica MP3: la codifica FLAC (argsFlac). */
  argsFlacUscita: string[] | null = null,
): Promise<{ ok: boolean; error?: string }> {
  return new Promise((resolve) => {
    const af = `loudnorm=I=${targetLufs}:TP=-1:LRA=11`;

    /* ⚠️ **La copia non e' "ffmpeg con meno opzioni": e' un'altra cosa.**
       `-c:a copy` rimuxa, cioe' riscrive il contenitore e i tag lasciando il
       flusso audio **identico al byte**. Niente loudnorm (normalizzare vuol
       dire ricodificare), niente resample, niente perdita. I tag si
       riscrivono lo stesso perche' il device ordina l'album per numero di
       traccia, non per nome file. */
    const argsCopia = [
      "-y",
      "-i", inputPath,
      "-vn",
      "-c:a", "copy",
    ];

    const argsCodifica = [
      "-y",
      "-i", inputPath,
      "-vn",                          // ignora video tag (cover art ecc.)
      "-ar", String(codifica?.sampleRate ?? 48000),
      "-ac", String(codifica?.channels ?? 2),
      "-af", af,
      "-c:a", "libmp3lame",
      ...encoderArgs,
    ];

    const flacOut = outputPath.toLowerCase().endsWith(".flac");
    const args = [
      ...(argsFlacUscita !== null ? ["-y", "-i", inputPath, "-vn", ...argsFlacUscita]
        : codifica === null ? argsCopia : argsCodifica),
      // ID3 solo per gli MP3; in un FLAC "track" e "title" diventano i
      // Vorbis comment TRACKNUMBER e TITLE.
      ...(flacOut ? [] : ["-id3v2_version", "3"]),
      // Metadata per il player del firmware: il numero traccia preserva
      // l'ordine dell'album (il device altrimenti ordina per nome file), il
      // titolo riflette il nome pulito. artist/album restano dai tag sorgente
      // (ffmpeg copia i metadata globali per default).
      ...(meta.track != null ? ["-metadata", `track=${meta.track}`] : []),
      ...(meta.title ? ["-metadata", `title=${meta.title}`] : []),
      ...(flacOut && meta.replayGainDb != null
        ? ["-metadata", `REPLAYGAIN_TRACK_GAIN=${meta.replayGainDb.toFixed(2)} dB`] : []),
      ...(flacOut && meta.replayGainAlbumDb != null
        ? ["-metadata", `REPLAYGAIN_ALBUM_GAIN=${meta.replayGainAlbumDb.toFixed(2)} dB`] : []),
      outputPath,
    ];

    const p = spawn(getFfmpegPathSync(), args);
    let stderrBuf = "";
    let stderrTail = "";

    p.stderr.on("data", (d: Buffer) => {
      const s = d.toString();
      stderrBuf += s;
      // Tail per parsing time= (ffmpeg manda ogni riga in chunk separati).
      stderrTail = (stderrTail + s).slice(-2048);
      const t = parseTimeFromStderr(stderrTail);
      if (t !== null && durationSec && durationSec > 0) {
        const pct = Math.min(100, Math.max(0, (t / durationSec) * 100));
        onPercent(pct);
      }
    });

    p.on("error", (e) => resolve({ ok: false, error: e.message }));
    p.on("close", (code) => {
      if (code === 0) {
        onPercent(100);
        resolve({ ok: true });
      } else {
        // Estrai le ultime linee di stderr come messaggio d'errore.
        const lines = stderrBuf.trim().split("\n");
        const tail = lines.slice(-6).join("\n");
        resolve({ ok: false, error: tail || `ffmpeg exit ${code}` });
      }
    });
  });
}

// ---------------------------------------------------------------------------
//  Batch convert + upload
// ---------------------------------------------------------------------------

/** Copia un file sul device mostrando quanto ne e' davvero arrivato.
 *
 *  ⚠️ Si conta cio' che e' scritto sulla card, non cio' che e' letto dal Mac.
 *  Fino al 13/12/2026 si contavano i byte letti: il sistema li accetta nella
 *  sua cache a velocita' di RAM, la barra arrivava presto in fondo e poi
 *  restava ferma finche' la USB di ORION (~0,5-1 MB/s) non aveva finito.
 *  Ora un `datasync` ogni 2 MB: la percentuale e' quella vera, a costo di
 *  qualche attesa in piu'. */
const COPIA_BLOCCO = 512 * 1024;
const COPIA_SYNC = 2 * 1024 * 1024;

async function copiaSulDevice(
  src: string,
  dst: string,
  onBytes: (fatti: number, totali: number) => void,
): Promise<void> {
  const tot = (await stat(src)).size;
  const fin = await open(src, "r");
  const fout = await open(dst, "w");
  try {
    const buf = Buffer.alloc(COPIA_BLOCCO);
    let fatti = 0;
    let daSync = 0;
    onBytes(0, tot);
    for (;;) {
      const { bytesRead } = await fin.read(buf, 0, buf.length, null);
      if (bytesRead === 0) break;
      await fout.write(buf, 0, bytesRead);
      fatti += bytesRead;
      daSync += bytesRead;
      if (daSync >= COPIA_SYNC) {
        await fout.datasync();
        daSync = 0;
        onBytes(fatti, tot);
      }
    }
    await fout.datasync();
    onBytes(fatti, tot);
  } finally {
    await fin.close().catch(() => undefined);
    await fout.close().catch(() => undefined);
  }
}

async function ensureDir(p: string): Promise<void> {
  if (!existsSync(p)) await mkdir(p, { recursive: true });
}

function sanitizeFolder(folder: string): string {
  // Normalizza separatori, blocca path traversal.
  const cleaned = folder.replace(/\\/g, "/").replace(/^\/+|\/+$/g, "").trim();
  if (cleaned === "" || cleaned.includes("..")) return "music";
  return cleaned;
}

function sanitizeFilename(name: string): string {
  // 1) Normalizza NFC: macOS legge i nomi file in NFD (es. "è" = "e" + U+0300).
  //    Sul firmware il font ha solo i codepoint precomposti, quindi senza fold
  //    NFD→NFC l'accento isolato cadeva su '?'. La conversione qui assicura
  //    che il nome scritto sulla SD sia già precomposto.
  // 2) Sostituisce i caratteri vietati da FAT/exFAT (< > : " / \ | ? * e ctrl).
  return name.normalize("NFC").replace(/[<>:"/\\|?*\x00-\x1F]/g, "_");
}

function buildOutputPath(
  targetDir: string,
  job: Mp3JobInput,
  ext: ".mp3" | ".flac" = ".mp3",
): string {
  const parsed = parsePath(job.sourcePath);
  const baseName = sanitizeFilename(
    (job.outputBaseName ?? parsed.name).trim() || parsed.name,
  );
  return join(targetDir, `${baseName}${ext}`);
}

/** Estrae il numero di traccia dal nome file originale (es. "01 Title",
 *  "02.Title", "3 - Title" → 1/2/3). Null se non c'è un numero iniziale. */
function parseLeadingTrackNo(name: string): number | null {
  const m = name.match(/^\s*(\d{1,3})\b/);
  if (!m) return null;
  const n = parseInt(m[1], 10);
  return Number.isFinite(n) && n > 0 ? n : null;
}

/** Titolo "pulito" da scrivere nel tag ID3 (può contenere caratteri vietati
 *  nei filename, qui non sanitizziamo). */
function cleanTitle(job: Mp3JobInput): string {
  const parsed = parsePath(job.sourcePath);
  return (job.outputBaseName ?? parsed.name).trim() || parsed.name;
}

/** Risolve la directory di output:
 *  - device:   <mountPath>/music/<folder>
 *  - locale:   <localOutDir>/<folder>   (default ~/Documents/Orion/music-export/<folder>) */
/** Lo stesso genere (o artista, o album) scritto in un altro modo — "rock"
 *  e "Rock", "Hip  Hop" e "Hip Hop" — non deve diventare una seconda cartella
 *  sul device: si riusa quella che c'e', livello per livello. */
/** Le cartelle che ci sono gia' si riusano col loro nome, e un artista ha
 *  una cartella sola: se e' gia' sotto un altro genere, l'album va li'.
 *  Prima un album dei Dire Straits classificato Pop finiva in
 *  Pop/Dire Straits accanto a Rock/Dire Straits (13/12/2026). Il confronto
 *  ignora maiuscole, accenti, "The " e la punteggiatura (nomeConfronto). */
async function riusaCartelle(base: string, folder: string): Promise<string> {
  const parti = folder.split("/").filter(Boolean);
  if (parti.length >= 3) {
    const gia = await artistaSulDevice(base, parti[1]);
    if (gia) { parti[0] = gia.genre; parti[1] = gia.artist; }
  }
  const out: string[] = [];
  let dir = base;
  for (const parte of parti) {
    let scelta = parte;
    try {
      const e = (await readdir(dir, { withFileTypes: true })).find(
        (d) => d.isDirectory() && nomeConfronto(d.name) === nomeConfronto(parte));
      if (e) scelta = e.name;
    } catch {
      /* cartella che non c'e' ancora: si crea col nome dato */
    }
    out.push(scelta);
    dir = join(dir, scelta);
  }
  return out.join("/");
}

function radiceMusica(req: Mp3ConvertRequest): string {
  if (req.mountPath) return join(req.mountPath, "music");
  if (req.localOutDir && req.localOutDir.trim().length > 0) return req.localOutDir;
  const home = process.env.HOME ?? process.env.USERPROFILE ?? process.cwd();
  return join(home, "Documents", "Orion", "music-export");
}

function resolveTargetDir(req: Mp3ConvertRequest, folder: string): string {
  return join(radiceMusica(req), folder);
}

export async function convertAndUpload(
  req: Mp3ConvertRequest,
  emit: Mp3ProgressEmitter,
): Promise<Mp3ConvertResponse> {
  let folder = sanitizeFolder(req.folder);
  folder = await riusaCartelle(radiceMusica(req), folder);
  const targetDir = resolveTargetDir(req, folder);
  const suonaFlac = await deviceSuonaFlac(req.mountPath);
  await ensureDir(targetDir);
  const lufs = req.targetLufs ?? DEFAULT_LUFS;

  const results: Mp3JobResult[] = new Array(req.jobs.length);

  /* Il guadagno dell'album, misurato prima del giro sui brani che finiranno
     in FLAC (una richiesta e' un album: una cartella, una copertina). Con un
     brano solo non si scrive: sarebbe uguale a quello della traccia. */
  let replayGainAlbumDb: number | undefined;
  if (suonaFlac && req.jobs.length > 1) {
    const daFlac: string[] = [];
    let durata = 0;
    for (const job of req.jobs) {
      const s = await probeSource(job.sourcePath).catch(() => null);
      if (!s || s.codec === null) continue;
      const lossless = LOSSLESS_CODECS.has(s.codec);
      const copia = s.codec === "flac" && flacSuonabile(await leggiStreaminfo(job.sourcePath));
      if (copia || lossless) { daFlac.push(job.sourcePath); durata += s.durationSec ?? 0; }
    }
    if (daFlac.length > 1) {
      emit({ jobIndex: -1, sourcePath: "", phase: "measure", percent: 0 });
      const l = await misuraLufsAlbum(daFlac, durata || null, (pct) =>
        emit({ jobIndex: -1, sourcePath: "", phase: "measure", percent: pct }));
      emit({ jobIndex: -1, sourcePath: "", phase: "measure", percent: 100 });
      if (l !== null) replayGainAlbumDb = -18 - l;
    }
  }

  /* Due nomi uguali nello stesso invio: il secondo prende " (1)". Un file
     che c'e' gia' sul device invece si sostituisce: rimandare un album lo
     aggiorna, non lo raddoppia (13/12/2026). */
  const usati = new Set<string>();
  const nomeUscita = (job: Mp3JobInput, ext: ".mp3" | ".flac"): string => {
    const base = buildOutputPath(targetDir, job, ext);
    let p = base;
    const { dir, name } = parsePath(base);
    for (let k = 1; usati.has(p.toLowerCase()); k++) p = join(dir, `${name} (${k})${ext}`);
    usati.add(p.toLowerCase());
    return p;
  };

  interface Pronto {
    ok: boolean;
    error?: string;
    tmpDir?: string;
    tmpFile?: string;
    outputPath: string;
  }

  /** Probe, misura, conversione in una cartella temporanea del PC: tutto
   *  cio' che non tocca il device. Gira mentre il brano prima si copia. */
  const prepara = async (i: number): Promise<Pronto> => {
    const job = req.jobs[i];
    emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "probe" });
    try {
      await stat(job.sourcePath);
    } catch (e) {
      return { ok: false, error: e instanceof Error ? e.message : String(e), outputPath: "" };
    }

    const source = await probeSource(job.sourcePath);
    const lossless = source.codec !== null && LOSSLESS_CODECS.has(source.codec);
    /* Le tre strade (vedi in testa): copia, FLAC, MP3. */
    const copiaFlac = suonaFlac && source.codec === "flac" &&
      flacSuonabile(await leggiStreaminfo(job.sourcePath));
    const inFlac = suonaFlac && lossless && !copiaFlac;
    const copia = siCopia(source) || copiaFlac;
    const encoder = pickEncoderArgs(source);
    const outputPath = nomeUscita(job, (copiaFlac || inFlac) ? ".flac" : ".mp3");

    /* ReplayGain 2: il guadagno che porta il brano a -18 LUFS. */
    let replayGainDb: number | undefined;
    if (copiaFlac || inFlac) {
      emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "measure", percent: 0 });
      const l = await misuraLufs(job.sourcePath, source.durationSec, (pct) =>
        emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "measure", percent: pct }));
      if (l !== null) replayGainDb = -18 - l;
    }

    /* ⚠️ I canali non si gonfiano: un mono che diventa stereo raddoppia il
       file per niente, e il firmware il mono lo suona. Si taglia solo
       l'eccesso — un 5.1 non lo suonerebbe nessuno. */
    const canali = Math.min(2, Math.max(1, source.channels ?? 2));

    // Numero traccia per preservare l'ordine dell'album nel player del
    // firmware (che ordina per tag traccia, non per nome file): preso dal
    // numero iniziale del nome file originale, altrimenti dalla posizione in
    // coda (1-based), che riflette già l'ordine alfabetico dei sorgenti.
    const trackNo = parseLeadingTrackNo(parsePath(job.sourcePath).name) ?? i + 1;

    /* Tutto passa da una cartella temporanea del PC (dal 13/12/2026, prima
       solo i FLAC): ffmpeg lavora a velocita' di disco e dice il vero, e la
       parte lenta, la USB del device, si conta a byte in copiaSulDevice. */
    const tmpDir = await mkdtemp(join(tmpdir(), "orion-music-"));
    const tmpFile = join(tmpDir, basename(outputPath));
    emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "convert", percent: 0 });
    const r = await convertOne(
      job.sourcePath,
      tmpFile,
      source.durationSec,
      lufs,
      encoder.args,
      { track: trackNo, title: cleanTitle(job), replayGainDb,
        replayGainAlbumDb: (copiaFlac || inFlac) ? replayGainAlbumDb : undefined },
      (pct) => emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "convert", percent: pct }),
      copia ? null : { sampleRate: frequenzaUscita(source), channels: canali },
      inFlac ? argsFlac(source) : null,
    );
    if (!r.ok) {
      await rm(tmpDir, { recursive: true, force: true }).catch(() => undefined);
      return { ok: false, error: r.error, outputPath };
    }
    return { ok: true, tmpDir, tmpFile, outputPath };
  };

  /* Il brano dopo si prepara mentre questo si copia: il PC converte in
     pochi secondi, la USB del device e' il collo di bottiglia. */
  let prossimo: Promise<Pronto> | null = req.jobs.length > 0 ? prepara(0) : null;
  for (let i = 0; i < req.jobs.length; i++) {
    const job = req.jobs[i];
    const pronto = await (prossimo as Promise<Pronto>).catch(
      (e): Pronto => ({ ok: false, error: e instanceof Error ? e.message : String(e), outputPath: "" }));
    prossimo = i + 1 < req.jobs.length ? prepara(i + 1) : null;
    /* senza questo, un errore del prossimo mentre si copia questo sarebbe
       "non gestito" finche' il giro non ci arriva */
    prossimo?.catch(() => undefined);

    let ok = pronto.ok;
    let error = pronto.error;
    if (ok && pronto.tmpFile) {
      try {
        await rm(pronto.outputPath, { force: true });
        await copiaSulDevice(pronto.tmpFile, pronto.outputPath, (fatti, totali) =>
          emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "copy",
                 percent: totali > 0 ? (fatti / totali) * 100 : 100,
                 bytesDone: fatti, bytesTotal: totali }));
      } catch (e) {
        ok = false;
        error = e instanceof Error ? e.message : String(e);
        await rm(pronto.outputPath, { force: true }).catch(() => undefined);
      }
    }
    if (pronto.tmpDir) await rm(pronto.tmpDir, { recursive: true, force: true }).catch(() => undefined);

    if (!ok) {
      emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "error", error });
      results[i] = { sourcePath: job.sourcePath, outputPath: pronto.outputPath, ok: false, error };
      continue;
    }
    emit({ jobIndex: i, sourcePath: job.sourcePath, phase: "done", percent: 100 });
    results[i] = { sourcePath: job.sourcePath, outputPath: pronto.outputPath, ok: true };
  }

  // Album cover → cover.bin (1bpp 200×200) nella root dell'album. La scelta
  // arriva dal picker della UI; default "embedded" per retro-compatibilità.
  // Best-effort: un errore non compromette la conversione audio già fatta.
  let coverWritten = false;
  const coverChoice = req.cover ?? { kind: "embedded" as const };
  try {
    if (coverChoice.kind === "url") {
      coverWritten = (await writeCoverFromUrl(targetDir, coverChoice.url)) !== null;
    } else if (coverChoice.kind === "embedded") {
      const coverPath = await writeAlbumCover(
        targetDir,
        req.jobs.map((j) => j.sourcePath),
      );
      coverWritten = coverPath !== null;
    }
    // kind === "none" → nessuna copertina.
  } catch {
    coverWritten = false;
  }

  return { results, coverWritten };
}

// ---------------------------------------------------------------------------
//  Helper esposto per test / accettare path direttamente (no drag-drop)
// ---------------------------------------------------------------------------

export function looksLikeAudio(p: string): boolean {
  const ext = extname(p).toLowerCase();
  return [".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus", ".wma"].includes(ext);
}

export function defaultBaseName(p: string): string {
  return basename(p, extname(p));
}

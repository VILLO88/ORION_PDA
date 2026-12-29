/**
 * @file  emu_audio.c
 * @brief Sound through SDL2. The microphone is not emulated.
 *
 * Implemented: play_file() for WAV, stop, is_playing, position_ms,
 * duration_ms, set_volume and the short sounds sfx_*.
 *
 * It refuses whatever the device refuses, so an app that plays here plays
 * there too:
 *   - play_file: 16-bit PCM WAV, mono or stereo, up to 48 kHz. MP3 is not
 *     supported here and answers "not found";
 *   - sfx_load: WAV at exactly 48 kHz, 16-bit, at most 5 s; 16 slots, 4
 *     voices, the fifth replaces the one closest to its end;
 *   - one volume for music and effects.
 *
 * Differences that remain: upsampling is linear here and cubic on the
 * device; the ~15 ms of the first sound on the device does not exist here;
 * there is no Bluetooth (is_bluetooth() is always false); files are read
 * whole into memory, while the device streams them.
 *
 * Without an audio device (or with ORION_AUDIO=0) every call answers
 * "not found".
 *
 * The microphone is the PC's (SDL capture), for listen()/read()/level()
 * and the looper; rec_file() is not emulated. ORION_MIC=0 switches it off,
 * ORION_MIC=tone feeds a test tone instead.
 * On macOS the terminal needs the microphone permission, or SDL hears
 * silence. The PC's two devices have two clocks, so a long loop drifts by
 * a little: on the board input and output share one oscillator.
 */
#include "orion_api.h"
#include "orion_fs.h"
#include "orion_looper.h"
#include "orion_music.h"
#include "orion_wave.h"
#include <SDL.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define OUT_RATE    48000
#define SFX_SLOT    16
#define SFX_VOCI    4
#define SFX_MAX_S   5
#define WAV_MAX_MB  64                  /* a safety limit, not a device limit */

typedef struct {
    int16_t *pcm;                       /* stereo, interleaved */
    size_t   frames;
    unsigned rate;
} suono_t;

/* everything the audio thread reads is changed under SDL_LockAudioDevice */
static SDL_AudioDeviceID dev = 0;
static bool   provato = false, ok = false;

static suono_t musica;
static bool    musica_suona = false;
static double  musica_pos   = 0.0;     /* in source frames */
static bool    musica_pausa = false;   /* the queue paused it: kept, silent */
static int     musica_pic_l, musica_pic_r;   /* peaks of the last buffer, 0..32767 */

static suono_t sfx[SFX_SLOT];
static struct { int id; size_t pos; int vol; bool attiva; } voce[SFX_VOCI];

static float volume = 0.2239f;         /* -13 dB */

static int16_t loop_mix[2 * 4096];

static void callback(void *ud, Uint8 *flusso, int byte)
{
    int16_t *out = (int16_t *)flusso;
    const size_t n = (size_t)byte / 4u;
    size_t i;
    int v;

    (void)ud;
    /* the looper first, on silence: it is added below like the effects,
       before the volume, as on the device */
    if (n <= 4096u)
    {
        memset(loop_mix, 0, n * 4u);
        orion_looper_mix(loop_mix, (uint32_t)n);
        orion_wave_mix(loop_mix, (uint32_t)n);
    }
    for (i = 0; i < n; i++)
    {
        float l = 0.0f, r = 0.0f;

        if (musica_suona && !musica_pausa)
        {
            const size_t k = (size_t)musica_pos;

            if (k + 1u >= musica.frames) musica_suona = false;
            else
            {
                const float f = (float)(musica_pos - (double)k);
                const int16_t *p = &musica.pcm[k * 2u];

                l = (float)p[0] + ((float)p[2] - (float)p[0]) * f;
                r = (float)p[1] + ((float)p[3] - (float)p[1]) * f;
                if ((int)fabsf(l) > musica_pic_l) musica_pic_l = (int)fabsf(l);
                if ((int)fabsf(r) > musica_pic_r) musica_pic_r = (int)fabsf(r);
                musica_pos += (double)musica.rate / (double)OUT_RATE;
            }
        }

        for (v = 0; v < SFX_VOCI; v++)
        {
            if (voce[v].attiva)
            {
                const suono_t *s = &sfx[voce[v].id];
                const float g = (float)voce[v].vol / 255.0f;

                l += (float)s->pcm[voce[v].pos * 2u]      * g;
                r += (float)s->pcm[voce[v].pos * 2u + 1u] * g;
                if (++voce[v].pos >= s->frames) voce[v].attiva = false;
            }
        }

        if (n <= 4096u) { l += (float)loop_mix[i * 2u]; r += (float)loop_mix[i * 2u + 1u]; }

        /* saturates like the device mixer */
        l *= volume; r *= volume;
        out[i * 2u]      = (int16_t)((l >  32767.0f) ?  32767.0f : (l < -32768.0f) ? -32768.0f : l);
        out[i * 2u + 1u] = (int16_t)((r >  32767.0f) ?  32767.0f : (r < -32768.0f) ? -32768.0f : r);
    }
}

static bool apri(void)
{
    SDL_AudioSpec voluto, avuto;
    const char *e;

    if (provato) return ok;
    provato = true;

    e = getenv("ORION_AUDIO");
    if ((e != NULL) && (e[0] == '0')) return false;

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) != 0)
    {
        fprintf(stderr, "audio: %s (calls answer \"not found\")\n", SDL_GetError());
        return false;
    }
    SDL_zero(voluto);
    voluto.freq = OUT_RATE; voluto.format = AUDIO_S16SYS;
    voluto.channels = 2;    voluto.samples = 1024; voluto.callback = callback;

    /* allowed_changes = 0: SDL converts, so the callback always gets 48 kHz
       stereo S16, like the SAI. */
    dev = SDL_OpenAudioDevice(NULL, 0, &voluto, &avuto, 0);
    if (dev == 0)
    {
        fprintf(stderr, "audio: %s (calls answer \"not found\")\n", SDL_GetError());
        return false;
    }
    SDL_PauseAudioDevice(dev, 0);
    ok = true;
    return true;
}

static unsigned le32(const unsigned char *p)
{
    return (unsigned)p[0] | ((unsigned)p[1] << 8) |
           ((unsigned)p[2] << 16) | ((unsigned)p[3] << 24);
}
static unsigned le16(const unsigned char *p) { return (unsigned)p[0] | ((unsigned)p[1] << 8); }

/* Reads a whole file through the emulated file system, so the sandbox
   applies. Caller frees. */
static unsigned char *leggi_tutto(const char *path, size_t *n_out)
{
    orion_file_t *f = ORION_FS.open(path, ORION_READ);
    unsigned char *b = NULL;
    size_t cap = 0, n = 0;

    if (f == NULL) return NULL;
    for (;;)
    {
        int letti;

        if ((n + 65536u) > cap)
        {
            unsigned char *nb;

            cap = (cap == 0u) ? 262144u : cap * 2u;
            if (cap > ((size_t)WAV_MAX_MB << 20)) { free(b); (void)ORION_FS.close(f); return NULL; }
            nb = (unsigned char *)realloc(b, cap);
            if (nb == NULL) { free(b); (void)ORION_FS.close(f); return NULL; }
            b = nb;
        }
        letti = ORION_FS.read(f, b + n, 65536);
        if (letti <= 0) break;
        n += (size_t)letti;
    }
    (void)ORION_FS.close(f);
    *n_out = n;
    return b;
}

/* Parses a WAV into 16-bit stereo. Music accepts rates up to 48000,
   effects exactly 48000. On failure returns false and says why on stderr. */
static bool carica_wav(const char *path, bool effetto, suono_t *out)
{
    size_t n = 0, i;
    unsigned char *b = leggi_tutto(path, &n);
    unsigned rate = 0, canali = 0, bps = 0, fmt = 0;
    const unsigned char *dati = NULL;
    size_t dati_n = 0;
    size_t frames, k;

    if (b == NULL) return false;
    if ((n < 44u) || (memcmp(b, "RIFF", 4) != 0) || (memcmp(&b[8], "WAVE", 4) != 0))
    { free(b); return false; }

    /* walk the chunks: ffmpeg puts a LIST before `fmt ` */
    for (i = 12u; (i + 8u) <= n; )
    {
        const unsigned size = le32(&b[i + 4u]);

        if (memcmp(&b[i], "fmt ", 4) == 0 && (i + 24u) <= n)
        {
            fmt = le16(&b[i + 8u]); canali = le16(&b[i + 10u]);
            rate = le32(&b[i + 12u]); bps = le16(&b[i + 22u]);
        }
        else if (memcmp(&b[i], "data", 4) == 0)
        {
            dati = &b[i + 8u];
            dati_n = ((i + 8u + size) > n) ? (n - i - 8u) : size;   /* a cut file plays what is there */
            break;
        }
        i += 8u + size + (size & 1u);
    }
    if ((dati == NULL) || (fmt != 1u) || (bps != 16u) || (canali < 1u) || (canali > 2u) || (rate == 0u))
    { free(b); return false; }

    if (effetto)
    {
        /* no resampling: on the device the mixer runs in an interrupt */
        if (rate != 48000u) { free(b); return false; }
    }
    else if (rate > 48000u)
    {
        fprintf(stderr, "audio: %s is %u Hz: the firmware refuses anything above 48000\n", path, rate);
        free(b); return false;
    }

    frames = dati_n / (canali * 2u);
    if (effetto && (frames > (size_t)SFX_MAX_S * 48000u)) { free(b); return false; }

    out->pcm = (int16_t *)malloc(frames * 4u + 4u);
    if (out->pcm == NULL) { free(b); return false; }
    for (k = 0; k < frames; k++)
    {
        const int16_t l = (int16_t)le16(&dati[k * canali * 2u]);
        const int16_t r = (canali == 2u) ? (int16_t)le16(&dati[k * 4u + 2u]) : l;   /* mono is doubled */

        out->pcm[k * 2u] = l; out->pcm[k * 2u + 1u] = r;
    }
    out->frames = frames; out->rate = rate;
    free(b);
    return true;
}

/* --------------------------------------------------------------- music -- */
static orion_result_t au_play(const char *p)
{
    suono_t nuovo;
    size_t len;

    if (!apri()) return ORION_ERR_NOT_FOUND;

    /* MP3 is not supported here */
    len = strlen(p);
    if ((len >= 4u) && (strcmp(&p[len - 4u], ".wav") != 0) && (strcmp(&p[len - 4u], ".WAV") != 0))
    {
        fprintf(stderr, "audio: only WAV in the emulator (%s)\n", p);
        return ORION_ERR_NOT_FOUND;
    }
    if (!carica_wav(p, false, &nuovo)) return ORION_ERR_NOT_FOUND;

    SDL_LockAudioDevice(dev);
    musica_suona = false;
    free(musica.pcm);
    musica = nuovo; musica_pos = 0.0; musica_suona = true; musica_pausa = false;
    SDL_UnlockAudioDevice(dev);
    return ORION_OK;
}

static orion_result_t au_stop(void)
{
    if (!ok) return ORION_OK;
    SDL_LockAudioDevice(dev);
    musica_suona = false;
    SDL_UnlockAudioDevice(dev);
    return ORION_OK;
}

static bool au_playing(void)
{
    bool r;

    if (!ok) return false;
    SDL_LockAudioDevice(dev); r = musica_suona; SDL_UnlockAudioDevice(dev);
    return r;
}

/* one volume, -95..0 dB */
static orion_result_t au_volume(int v)
{
    if (v < -95) v = -95;
    if (v > 0) v = 0;
    volume = powf(10.0f, (float)v / 20.0f);
    return ORION_OK;
}

static int au_position(void)
{
    int ms = 0;

    if (!ok) return 0;
    SDL_LockAudioDevice(dev);
    if (musica.rate != 0u) ms = (int)(musica_pos * 1000.0 / (double)musica.rate);
    SDL_UnlockAudioDevice(dev);
    return ms;
}

static int au_duration(void)
{
    int ms = 0;

    if (!ok) return 0;
    SDL_LockAudioDevice(dev);
    if (musica.rate != 0u) ms = (int)((double)musica.frames * 1000.0 / (double)musica.rate);
    SDL_UnlockAudioDevice(dev);
    return ms;
}

static orion_result_t au_seek(int ms)         { (void)ms; return ORION_ERR_NOT_FOUND; }
static bool           au_bluetooth(void)      { return false; }

/* -------------------------------------------------------- short sounds -- */
static int au_sfx_load(const char *path)
{
    int slot;

    if (!apri()) return -1;
    for (slot = 0; slot < SFX_SLOT; slot++) if (sfx[slot].pcm == NULL) break;
    if (slot == SFX_SLOT) return -1;
    return carica_wav(path, true, &sfx[slot]) ? slot : -1;
}

static void au_sfx_free(int id)
{
    int v;

    if (!ok || (id < 0) || (id >= SFX_SLOT)) return;
    SDL_LockAudioDevice(dev);
    for (v = 0; v < SFX_VOCI; v++) if (voce[v].attiva && (voce[v].id == id)) voce[v].attiva = false;
    free(sfx[id].pcm); sfx[id].pcm = NULL; sfx[id].frames = 0u;
    SDL_UnlockAudioDevice(dev);
}

static bool au_sfx_play(int id, int vol)
{
    int v, scelta = -1;
    size_t meglio = (size_t)-1;

    if (!ok || (id < 0) || (id >= SFX_SLOT) || (sfx[id].pcm == NULL)) return false;
    if (vol < 0) vol = 0;
    if (vol > 255) vol = 255;

    SDL_LockAudioDevice(dev);
    for (v = 0; v < SFX_VOCI; v++) if (!voce[v].attiva) { scelta = v; break; }
    if (scelta < 0)
    {
        /* the fifth voice replaces the one closest to its end */
        for (v = 0; v < SFX_VOCI; v++)
        {
            const size_t resta = sfx[voce[v].id].frames - voce[v].pos;

            if (resta < meglio) { meglio = resta; scelta = v; }
        }
    }
    voce[scelta].id = id; voce[scelta].pos = 0u; voce[scelta].vol = vol; voce[scelta].attiva = true;
    SDL_UnlockAudioDevice(dev);
    return true;
}

static void au_sfx_stop(void)
{
    int v;

    if (!ok) return;
    SDL_LockAudioDevice(dev);
    for (v = 0; v < SFX_VOCI; v++) voce[v].attiva = false;
    SDL_UnlockAudioDevice(dev);
}

/* the waves (orion_wave.c, the device's own mixer) run in the callback */
bool orion_wave_hw_start(void)  { return apri(); }
void orion_wave_hw_lock(void)   { if (dev != 0) SDL_LockAudioDevice(dev); }
void orion_wave_hw_unlock(void) { if (dev != 0) SDL_UnlockAudioDevice(dev); }

const orion_audio_t ORION_AUDIO = {
    .play_file = au_play, .stop = au_stop, .is_playing = au_playing,
    .set_volume = au_volume, .generate = NULL,
    .position_ms = au_position, .duration_ms = au_duration,
    .seek_ms = au_seek, .is_bluetooth = au_bluetooth,
    .sfx_load = au_sfx_load, .sfx_free = au_sfx_free,
    .sfx_play = au_sfx_play, .sfx_stop = au_sfx_stop,
    .wave_new = orion_wave_new, .wave_free = orion_wave_free, .wave_play = orion_wave_play,
    .wave_set = orion_wave_set, .wave_stop = orion_wave_stop,
};

static orion_result_t mi_rec(const char *p, orion_mic_src_t s) { (void)p; (void)s; return ORION_ERR_NOT_FOUND; }
static orion_result_t mi_stop(void)                 { return ORION_OK; }
static bool           mi_recording(void)            { return false; }
static int            mi_seconds(void)              { return 0; }
static orion_result_t mi_gain(int g)                { (void)g; return ORION_OK; }
/* ------------------------------------------------------- microphone -- */
/* The PC's microphone at 48 kHz mono. listen() decimates it into a ring
   like the device's (2048 samples, the new ones dropped when full); the
   looper gets every sample. */
static SDL_AudioDeviceID cap = 0;
static int      cap_div = 1, cap_rate = 0, cap_level = 0;
static bool     cap_listen = false, cap_looper = false, cap_tono = false;
static int16_t  cap_ring[2048];
static volatile unsigned cap_w = 0, cap_r = 0;
static int32_t  cap_acc = 0;
static int      cap_k = 0;

static void cap_cb(void *ud, Uint8 *flusso, int byte)
{
    const int16_t *p = (const int16_t *)flusso;
    const int n = byte / 2;
    int pk = 0;

    (void)ud;
    /* ORION_MIC=tone: a 220 Hz sawtooth in place of the microphone, for key
       scripts without a person (and with SDL_AUDIODRIVER=dummy) */
    if (cap_tono)
    {
        static unsigned ph = 0;
        int16_t *w = (int16_t *)flusso;
        for (int i = 0; i < n; i++) { w[i] = (int16_t)((int)((ph * 220u) % OUT_RATE) * 16000 / OUT_RATE - 8000); ph++; }
    }
    for (int i = 0; i < n; i++)
    {
        const int a = (p[i] < 0) ? -p[i] : p[i];
        if (a > pk) pk = a;
        if (cap_listen)
        {
            cap_acc += p[i];
            if (++cap_k >= cap_div)
            {
                if (cap_w - cap_r < 2048u) cap_ring[cap_w++ % 2048u] = (int16_t)(cap_acc / cap_div);
                cap_acc = 0; cap_k = 0;
            }
        }
    }
    cap_level = (pk * 1000) / 32768;
    if (cap_looper) orion_looper_input(p, (uint32_t)n);
}

static bool cap_apri(void)
{
    SDL_AudioSpec voluto, avuto;
    const char *e = getenv("ORION_MIC");

    if (cap != 0) return true;
    if ((e != NULL) && (e[0] == '0')) return false;
    cap_tono = (e != NULL) && (strcmp(e, "tone") == 0);
    if (!apri()) return false;
    SDL_zero(voluto);
    voluto.freq = OUT_RATE; voluto.format = AUDIO_S16SYS;
    voluto.channels = 1;    voluto.samples = 512; voluto.callback = cap_cb;
    cap = SDL_OpenAudioDevice(NULL, 1, &voluto, &avuto, 0);
    if (cap == 0)
    {
        fprintf(stderr, "microphone: %s\n", SDL_GetError());
        return false;
    }
    SDL_PauseAudioDevice(cap, 0);
    return true;
}

static void cap_chiudi(void)
{
    if (cap_listen || cap_looper || cap == 0) return;
    SDL_CloseAudioDevice(cap);
    cap = 0;
}

static orion_result_t mi_listen(orion_mic_src_t s, int hz)
{
    (void)s;                          /* one microphone on a PC */
    if ((hz <= 0) || ((OUT_RATE % hz) != 0)) return ORION_ERR_ARG;
    if (!cap_apri()) return ORION_ERR_NOT_FOUND;
    if (cap != 0) SDL_LockAudioDevice(cap);
    cap_div = OUT_RATE / hz; cap_rate = hz;
    cap_w = cap_r = 0; cap_acc = 0; cap_k = 0;
    cap_listen = true;
    SDL_UnlockAudioDevice(cap);
    return ORION_OK;
}
static orion_result_t mi_listen_stop(void)
{
    cap_listen = false; cap_rate = 0;
    cap_chiudi();
    return ORION_OK;
}
static int mi_rate(void)  { return cap_listen ? cap_rate : 0; }
static int mi_level(void) { return cap_listen ? cap_level : -1; }
static int mi_read(int16_t *b, int n)
{
    int k = 0;
    while ((k < n) && (cap_r != cap_w)) b[k++] = cap_ring[cap_r++ % 2048u];
    return k;
}

/* ----------------------------------------------------------- looper -- */
bool looper_hw_start(orion_mic_src_t src)
{
    const bool nuovo = (cap == 0);

    (void)src;
    if (!cap_apri()) return false;
    /* a device just opened pulls a burst of buffers to fill itself: let it
       settle, or the output counter jumps ahead of the microphone */
    if (nuovo) SDL_Delay(400);
    cap_looper = true;
    return true;
}
void looper_hw_short(bool on) { (void)on; }
void looper_hw_stop(void)  { cap_looper = false; cap_chiudi(); }
int  looper_hw_output(void) { return 0; }      /* the PC's speakers count as headphones */
/* the mixer runs in the output callback, under the output device's lock */
void looper_hw_lock(void)   { if (dev != 0) SDL_LockAudioDevice(dev); }
void looper_hw_unlock(void) { if (dev != 0) SDL_UnlockAudioDevice(dev); }

static orion_result_t mi_rec_auto(orion_mic_src_t s);
static void mi_rec_info(orion_rec_info_t *o);

const orion_mic_t ORION_MIC = {
    .rec_file = mi_rec, .rec_stop = mi_stop, .is_recording = mi_recording,
    .rec_seconds = mi_seconds, .set_gain = mi_gain,
    .listen = mi_listen, .listen_stop = mi_listen_stop, .rate = mi_rate,
    .level = mi_level, .read_pcm = mi_read,
    .rec_auto = mi_rec_auto, .rec_info = mi_rec_info,
};

/* ------------------------------------------------- the music queue's player --
 * orion_music.c (the same file as the device) drives these. WAV only, as
 * play_file: the PC has no MP3 decoder here. No spectrum: the app falls back
 * to the levels. */
bool orion_music_hw_start(const char *p) { return au_play(p) == ORION_OK; }
void orion_music_hw_stop(void)  { (void)au_stop(); }
void orion_music_hw_pause(void)
{
    if (!ok) return;
    SDL_LockAudioDevice(dev); musica_pausa = true;  SDL_UnlockAudioDevice(dev);
}
void orion_music_hw_resume(void)
{
    if (!ok) return;
    SDL_LockAudioDevice(dev); musica_pausa = false; SDL_UnlockAudioDevice(dev);
}
bool orion_music_hw_busy(void)   { return au_playing(); }
int  orion_music_hw_pos_ms(void) { return au_position(); }
int  orion_music_hw_len_ms(void) { return au_duration(); }
/* The emulator plays WAV only, which cannot seek here either. */
bool orion_music_hw_seek_ms(int ms) { (void)ms; return false; }
bool orion_music_hw_levels(int *l, int *r)
{
    if (!ok) { *l = *r = 0; return false; }
    SDL_LockAudioDevice(dev);
    *l = musica_pic_l * 1000 / 32767; *r = musica_pic_r * 1000 / 32767;
    musica_pic_l = musica_pic_r = 0;
    SDL_UnlockAudioDevice(dev);
    return (*l | *r) != 0;
}
int  orion_music_hw_spectrum(float *db, int n) { (void)db; (void)n; return 0; }
bool orion_volume_tasto(uint8_t code, bool pressed) { (void)code; (void)pressed; return false; }

/* The recorder is the firmware's: here nothing records. */
static orion_result_t mi_rec_auto(orion_mic_src_t s) { (void)s; return ORION_ERR_NOT_FOUND; }
static void mi_rec_info(orion_rec_info_t *o)
{
    memset(o, 0, sizeof *o);
    o->file = ""; o->status = "no recorder in the emulator"; o->gain = 1;
}

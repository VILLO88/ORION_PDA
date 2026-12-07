/**
 * @file    orion_music.c
 * @brief   The system music queue, and orion.music for the apps.
 *
 * See orion_music.h for why it is in C. The rules:
 *
 *  - THE QUEUE OWNS THE TRACK IT STARTED, AND NOTHING ELSE. If somebody
 *    else starts the player (a file played by an app, the recorder, the
 *    video), the queue lets go (orion_music_ceduto()) and does not start
 *    the next track when that ends: it was not ours.
 *  - A TRACK THAT DOES NOT START STOPS THE QUEUE. Skipping to the next one
 *    would race through a broken album in a second, and the user would see
 *    nothing but the end. The reason stays in error().
 *  - PLAY HELD 2 s IS A FULL STOP, as in the firmware player. The press
 *    only arms; the action is on release (short) or at 2 s (long).
 */
#include "orion_music.h"
#include "orion_api.h"
#include "orion_fs.h"
#include "keyboard.h"
#include "stm32u5xx_hal.h"
#include <string.h>

#define LUNGO_MS  2000U

static char     pool[ORION_MUSIC_POOL];
static uint16_t off[ORION_MUSIC_MAX];
static uint16_t n_tracce;
static uint32_t pool_usato;

static int      corrente = -1;
static int      stato    = ORION_MUSIC_STOPPED;
static char     errore[48];

static uint32_t play_giu_ms;          /* 0 = PLAY not held */
static bool     play_lungo_fatto;

static void ferma_tutto(void)
{
    if (stato != ORION_MUSIC_STOPPED) orion_music_hw_stop();
    stato = ORION_MUSIC_STOPPED;
}

static orion_result_t suona(int i)
{
    if ((i < 0) || (i >= (int)n_tracce)) return ORION_ERR_ARG;
    if (stato != ORION_MUSIC_STOPPED) orion_music_hw_stop();
    corrente = i;
    if (!orion_music_hw_start(&pool[off[i]]))
    {
        stato = ORION_MUSIC_STOPPED;
        strncpy(errore, "cannot play the track", sizeof errore - 1U);
        return ORION_ERR_BUSY;
    }
    errore[0] = '\0';
    stato = ORION_MUSIC_PLAYING;
    return ORION_OK;
}

/* ------------------------------------------------------------- service -- */

void orion_music_service(void)
{
    if ((play_giu_ms != 0U) && !play_lungo_fatto &&
        ((HAL_GetTick() - play_giu_ms) >= LUNGO_MS))
    {
        play_lungo_fatto = true;
        ferma_tutto();
    }

    if ((stato == ORION_MUSIC_PLAYING) && !orion_music_hw_busy())
    {
        /* The track ended by itself: the next one, or the end of the queue.
           The end keeps `corrente`, so the app can still say what played. */
        if ((corrente + 1) < (int)n_tracce) (void)suona(corrente + 1);
        else                                stato = ORION_MUSIC_STOPPED;
    }
}

void orion_music_ceduto(void)
{
    stato = ORION_MUSIC_STOPPED;
}

bool orion_music_attiva(void) { return stato != ORION_MUSIC_STOPPED; }

static void toggle(void)
{
    if (stato == ORION_MUSIC_PLAYING)     { orion_music_hw_pause();  stato = ORION_MUSIC_PAUSED; }
    else if (stato == ORION_MUSIC_PAUSED) { orion_music_hw_resume(); stato = ORION_MUSIC_PLAYING; }
}

static orion_result_t avanti(void)
{
    if (corrente + 1 >= (int)n_tracce) return ORION_ERR_NOT_FOUND;
    return suona(corrente + 1);
}

static orion_result_t indietro(void)
{
    /* As every player: past the first three seconds PLAY- restarts the
       track, within them it goes to the previous one. */
    if ((stato != ORION_MUSIC_STOPPED) && (orion_music_hw_pos_ms() > 3000)) return suona(corrente);
    if (corrente <= 0) return suona(0);
    return suona(corrente - 1);
}

bool orion_music_key(uint8_t code, bool pressed)
{
    if ((code != KEY_PLAY) && (code != KEY_FW) && (code != KEY_RW)) return false;
    /* With nothing in the queue the keys belong to the app (an editor uses
       PLAY to run, a catalogue to select). A release of a PLAY we took is
       ours even if the long press stopped the queue meanwhile. */
    if (!orion_music_attiva() && !((code == KEY_PLAY) && !pressed && (play_giu_ms != 0U)))
        return false;

    if (code == KEY_PLAY)
    {
        if (pressed)
        {
            play_giu_ms = HAL_GetTick();
            if (play_giu_ms == 0U) play_giu_ms = 1U;
            play_lungo_fatto = false;
        }
        else
        {
            if (!play_lungo_fatto) toggle();
            play_giu_ms = 0U;
            play_lungo_fatto = false;
        }
        return true;
    }
    if (pressed)
    {
        if (code == KEY_FW) (void)avanti();
        else                (void)indietro();
    }
    return true;
}

/* ------------------------------------------------------------ the API -- */

static orion_result_t mu_clear(void)
{
    ferma_tutto();
    n_tracce = 0U; pool_usato = 0U; corrente = -1;
    return ORION_OK;
}

static orion_result_t mu_add(const char *path)
{
    if ((path == NULL) || (strncmp(path, "shared/", 7) != 0) || orion_fs_risale(path))
        return ORION_ERR_ARG;
    const uint32_t len = (uint32_t)strlen(path) + 1U;
    if ((n_tracce >= ORION_MUSIC_MAX) || ((pool_usato + len) > ORION_MUSIC_POOL))
        return ORION_ERR_MEMORY;
    memcpy(&pool[pool_usato], path, len);
    off[n_tracce++] = (uint16_t)pool_usato;
    pool_usato += len;
    return ORION_OK;
}

static int         mu_count(void)    { return (int)n_tracce; }
static const char *mu_path(int i)    { return ((i >= 0) && (i < (int)n_tracce)) ? &pool[off[i]] : NULL; }
static orion_result_t mu_play(int i) { return suona(i); }
static void mu_pause(void)  { if (stato == ORION_MUSIC_PLAYING) toggle(); }
static void mu_resume(void) { if (stato == ORION_MUSIC_PAUSED)  toggle(); }
static void mu_toggle(void) { toggle(); }
static void mu_stop(void)   { ferma_tutto(); }
static int  mu_index(void)  { return corrente; }
static int  mu_state(void)  { return stato; }
static int  mu_pos(void)    { return (stato == ORION_MUSIC_STOPPED) ? 0 : orion_music_hw_pos_ms(); }
static int  mu_len(void)    { return (stato == ORION_MUSIC_STOPPED) ? 0 : orion_music_hw_len_ms(); }

static bool mu_levels(int *l, int *r)
{
    if (stato != ORION_MUSIC_PLAYING) { *l = 0; *r = 0; return false; }
    return orion_music_hw_levels(l, r);
}

static int mu_spectrum(float *db, int n)
{
    if ((stato != ORION_MUSIC_PLAYING) || (n <= 0)) return 0;
    return orion_music_hw_spectrum(db, n);
}

static const char *mu_error(void) { return errore; }

static orion_result_t mu_seek(int ms)
{
    if (stato == ORION_MUSIC_STOPPED) return ORION_ERR_NOT_FOUND;
    return orion_music_hw_seek_ms(ms) ? ORION_OK : ORION_ERR_NOT_FOUND;
}

const orion_music_t ORION_MUSIC = {
    .clear = mu_clear, .add = mu_add, .count = mu_count, .path = mu_path,
    .play = mu_play, .pause = mu_pause, .resume = mu_resume, .toggle = mu_toggle,
    .next = avanti, .prev = indietro, .stop = mu_stop,
    .index = mu_index, .state = mu_state,
    .position_ms = mu_pos, .duration_ms = mu_len,
    .levels = mu_levels, .spectrum = mu_spectrum, .error = mu_error,
    .seek_ms = mu_seek,
};

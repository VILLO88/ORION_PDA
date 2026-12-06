/**
 * @file    emu_gps.c
 * @brief   orion.gps on the PC: no GPS, or a pretend one.
 *
 * By default there is no GPS, as on a board with the radio module, and
 * available() is false. ORION_GPS chooses a pretend one, to see an app's
 * screens without going outdoors:
 *
 *   ORION_GPS=fake     a 3D fix after 3 s, ten satellites, a slow walk
 *   ORION_GPS=search   sentences but no fix: satellites appear one by one
 *   ORION_GPS=mute     on, but not a byte: the "check the wire" case
 */
#include "orion_api.h"
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int      modo = -1;            /* -1 not read, 0 none, 1 fake, 2 search, 3 mute */
static bool     acceso = false;
static uint32_t t_on;

static int leggi_modo(void)
{
    if (modo < 0)
    {
        const char *e = getenv("ORION_GPS");
        modo = 0;
        if (e != NULL)
        {
            if (strcmp(e, "fake") == 0)   modo = 1;
            if (strcmp(e, "search") == 0) modo = 2;
            if (strcmp(e, "mute") == 0)   modo = 3;
        }
    }
    return modo;
}

uint32_t HAL_GetTick(void);            /* emu_hw.c: SDL ticks */
static uint32_t ms(void) { return HAL_GetTick(); }

static bool gp_available(void) { return leggi_modo() != 0; }

static orion_result_t gp_on(void)
{
    if (leggi_modo() == 0) return ORION_ERR_NOT_FOUND;
    if (!acceso) { acceso = true; t_on = ms(); }
    return ORION_OK;
}

static void gp_off(void) { acceso = false; }

static const orion_gps_sat_t CIELO[] = {
    { 'G', 5, 44 }, { 'G', 13, 41 }, { 'B', 23, 39 }, { 'G', 20, 37 }, { 'E', 11, 36 },
    { 'B', 37, 33 }, { 'G', 29, 31 }, { 'R', 7, 27 }, { 'E', 4, 24 }, { 'G', 2, 18 },
};
#define N_CIELO ((int)(sizeof CIELO / sizeof CIELO[0]))

static int visibili(void)
{
    const uint32_t s = (ms() - t_on) / 1000u;
    if (modo == 1) return (s < 2u) ? 0 : N_CIELO;
    if (modo == 2) { const int n = (int)(s / 2u); return (n > 6) ? 6 : n; }
    return 0;
}

static void gp_info(orion_gps_info_t *o)
{
    memset(o, 0, sizeof *o);
    o->quiet_ms = -1;
    o->on = acceso;
    if (!acceso) return;

    const uint32_t s = (ms() - t_on) / 1000u;
    o->on_s = (int)s;
    if (modo == 3) return;                      /* not a byte */

    o->bytes     = s * 480u;
    o->sentences = s * 7u;
    o->quiet_ms  = (s == 0u) ? -1 : 300;
    o->in_view   = visibili();
    o->mode      = 1;
    int top = 0, k = 0;
    for (int i = 0; (i < o->in_view) && (k < 4); i++, k++) top += CIELO[i].snr;
    o->signal = (k > 0) ? top / k : 0;

    if ((modo == 1) && (s >= 3u))
    {
        /* a slow walk north-east from Milan's Duomo, about 1 m/s */
        o->fix = true; o->mode = 3; o->pos_ok = true;
        o->lat_e7 = 454641000 + (int32_t)(s * 64u);
        o->lon_e7 =  91919000 + (int32_t)(s * 90u);
        o->pos_age_s = 0;
        o->alt_ok = true; o->alt_dm = 1220;
        o->used = 8;
        o->hdop_ok = true; o->hdop = 94;
        const time_t t = time(NULL);
        const struct tm *u = gmtime(&t);
        o->utc_ok = true;
        o->year = u->tm_year + 1900; o->month = u->tm_mon + 1; o->day = u->tm_mday;
        o->hour = u->tm_hour; o->min = u->tm_min; o->sec = u->tm_sec;
    }
}

static int gp_satellites(orion_gps_sat_t *out, int max)
{
    if (!acceso || (modo == 3)) return 0;
    int n = visibili();
    if (n > max) n = max;
    for (int i = 0; i < n; i++) out[i] = CIELO[i];
    return n;
}

const orion_gps_t ORION_GPS = {
    .available = gp_available, .on = gp_on, .off = gp_off,
    .info = gp_info, .satellites = gp_satellites, .close = gp_off,
};

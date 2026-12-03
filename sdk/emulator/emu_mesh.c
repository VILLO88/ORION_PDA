/**
 * @file  emu_mesh.c
 * @brief orion.mesh on the PC: a simulated Meshtastic network.
 *
 * The device talks to a real node through a system service; here a small
 * network lives in this file, with the same rules an app meets on ORION:
 *
 *   - on() starts the radio, which reads the node's setup for ~1.5 s
 *     ("connecting") before it is "ready";
 *   - seven nodes and two channels, LongFast and Famiglia;
 *   - every 8-16 s somebody writes, on a channel or directly to us;
 *   - what the app sends is "relayed" after 1.2 s; a direct message is
 *     "delivered" after 3 s and answered after 5. Direct messages to LONT
 *     always fail, to see what a failure looks like;
 *   - one text every 2 s, 1..233 bytes, a queue of 8 events that opens at
 *     the first on(), send() or receive().
 *
 *     ORION_MESH=off ./orion-emu app.lua      a unit without the module
 *     ORION_GPS=45.4642,9.1900 ./orion-emu app.lua
 *                                    where the simulated GPS says we are
 *                                    (default: the Colosseum, in Rome); the
 *                                    fix comes 3 s after the radio is ready.
 *                                    A third number is the fix age in s
 *     ORION_GPS_FILE=gps.txt ./orion-emu app.lua
 *                                    the same "lat,lon[,fix_age]" from a
 *                                    file read at every call: edit it while
 *                                    the app runs, to walk or age the fix
 *
 * Messages sent by the app are printed on the console.
 */
#include "orion_api.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint32_t HAL_GetTick(void);                     /* emu_hw.c */

#define IO        0x0DEC0DEDu
#define LONT      0x55667788u
#define CODA      8
#define ATTESE    16

typedef struct { uint32_t num; const char *lungo, *corto; float snr; int hops, batt; } nodo_t;

static const nodo_t NODI[] = {
    { IO,          "ORION emulator",     "ORIO",   0.0f, 0, 101 },
    { 0x0A0B0C0Du, "Matteo Villani",     "MV",     6.5f, 0,  87 },
    { 0x1B2C3D4Eu, "Rifugio Città",      "RIFU",  -3.25f, 1, 64 },
    { 0x22334455u, "Giulia",             "GIU",    9.0f, 0,  92 },
    { 0x33445566u, "Ponte radio Monte",  "PNT",  -11.5f, 2, 101 },
    { 0x44556677u, "Base camp",          "BASE",   2.0f, 1,  40 },
    { LONT,        "Nodo lontanissimo",  "LONT", -17.0f, 3,  15 },
};
#define N_NODI ((int)(sizeof NODI / sizeof NODI[0]))

static const char *const FRASI[] = {
    "ciao a tutti", "qualcuno sente il ponte?", "Sono al rifugio, tutto ok.",
    "meteo: vento forte in quota \xF0\x9F\x8C\xAC\xEF\xB8\x8F", "ok", "batteria al 40%",
    "a che ora si cena?", "arrivo fra 10 minuti",
};
#define N_FRASI ((int)(sizeof FRASI / sizeof FRASI[0]))

static int      stato = ORION_MESH_OFF;
static uint32_t pronto_ms, prossimo_ms, ultimo_tx_ms;
static bool     ha_tx, accesa_da_app, coda_aperta;
static uint32_t prossimo_id = 0x10000001u;

static orion_mesh_event_t coda[CODA];
static int coda_ini, coda_n, persi;

/* events due later: acks and replies */
typedef struct { bool viva; uint32_t quando; orion_mesh_event_t ev; } attesa_t;
static attesa_t attese[ATTESE];

static bool assente(void)
{
    const char *v = getenv("ORION_MESH");
    return (v != NULL) && (strcmp(v, "off") == 0);
}

static void accoda(const orion_mesh_event_t *e)
{
    if (!coda_aperta) return;
    if (coda_n >= CODA) { persi++; return; }
    coda[(coda_ini + coda_n) % CODA] = *e;
    coda_n++;
}

static void piu_tardi(uint32_t ms, const orion_mesh_event_t *e)
{
    for (int i = 0; i < ATTESE; i++)
        if (!attese[i].viva) { attese[i].viva = true; attese[i].quando = HAL_GetTick() + ms; attese[i].ev = *e; return; }
}

static void testo(uint32_t da, uint32_t a, int ch, const char *t)
{
    orion_mesh_event_t e;

    memset(&e, 0, sizeof e);
    e.type = ORION_MESH_EV_TEXT; e.from = da; e.to = a; e.channel = ch; e.id = prossimo_id++;
    e.snr = (float)(rand() % 25 - 15); e.snr_ok = true;
    snprintf(e.text, sizeof e.text, "%s", t);
    accoda(&e);
}

/* The network moves on the app's own calls: there is no service loop here. */
static void avanza(void)
{
    const uint32_t ora = HAL_GetTick();

    if ((stato == ORION_MESH_CONNECTING) && ((int32_t)(ora - pronto_ms) >= 0)) {
        stato = ORION_MESH_READY;
        prossimo_ms = ora + 4000u;
        printf("mesh: ready, %d nodes (simulated)\n", N_NODI);
    }
    if (stato != ORION_MESH_READY) return;

    for (int i = 0; i < ATTESE; i++)
        if (attese[i].viva && ((int32_t)(ora - attese[i].quando) >= 0)) { attese[i].viva = false; accoda(&attese[i].ev); }

    if ((int32_t)(ora - prossimo_ms) >= 0) {
        const nodo_t *n = &NODI[1 + rand() % (N_NODI - 2)];
        const int     r = rand() % 4;
        testo(n->num, (r == 0) ? IO : ORION_MESH_BROADCAST, (r == 1) ? 1 : 0, FRASI[rand() % N_FRASI]);
        prossimo_ms = ora + 8000u + (uint32_t)(rand() % 8000);
    }
}

static void apri(void) { if (!coda_aperta) { coda_aperta = true; coda_ini = coda_n = persi = 0; } }

static bool m_present(void) { return !assente(); }
static int  m_state(void)   { avanza(); return stato; }

static orion_result_t m_on(void)
{
    if (assente()) return ORION_ERR_NOT_FOUND;
    apri();
    if (stato != ORION_MESH_OFF) return ORION_OK;
    stato = ORION_MESH_CONNECTING;
    pronto_ms = HAL_GetTick() + 1500u;
    accesa_da_app = true;
    printf("mesh: radio on (simulated network)\n");
    return ORION_OK;
}

static void copia(const nodo_t *n, orion_mesh_node_t *o)
{
    memset(o, 0, sizeof *o);
    o->num = n->num;
    snprintf(o->long_name, sizeof o->long_name, "%s", n->lungo);
    snprintf(o->short_name, sizeof o->short_name, "%s", n->corto);
    o->snr = n->snr; o->snr_ok = (n->num != IO);
    o->hops = n->hops; o->battery = n->batt;
}

static bool m_me(orion_mesh_node_t *o)
{
    avanza();
    if (stato != ORION_MESH_READY) return false;
    copia(&NODI[0], o);
    return true;
}

static int  m_node_count(void) { avanza(); return (stato == ORION_MESH_READY) ? N_NODI : 0; }

static bool m_node(int i, orion_mesh_node_t *o)
{
    if ((stato != ORION_MESH_READY) || (i < 0) || (i >= N_NODI)) return false;
    copia(&NODI[i], o);
    return true;
}

static const char *m_channel(int i)
{
    if (stato != ORION_MESH_READY) return NULL;
    return (i == 0) ? "LongFast" : (i == 1) ? "Famiglia" : NULL;
}

static orion_result_t m_send(const char *utf8, int n, uint32_t to, int ch, bool ack, uint32_t *id)
{
    const uint32_t ora = HAL_GetTick();
    orion_mesh_event_t e;

    apri();
    avanza();
    if ((utf8 == NULL) || (n <= 0) || (n > ORION_MESH_TEXT_MAX) || (ch < 0) || (ch > 7)) return ORION_ERR_ARG;
    if (stato != ORION_MESH_READY) return ORION_ERR_NOT_FOUND;
    if (ha_tx && ((ora - ultimo_tx_ms) < 2100u)) return ORION_ERR_BUSY;
    ultimo_tx_ms = ora; ha_tx = true;

    if (id != NULL) *id = prossimo_id;
    printf("mesh-> %s%08lx ch%d: %.*s\n", (to == ORION_MESH_BROADCAST) ? "all " : "!",
           (unsigned long)to, ch, n, utf8);

    memset(&e, 0, sizeof e);
    e.type = ORION_MESH_EV_ACK; e.id = prossimo_id; e.to = to;
    e.delivery = ORION_MESH_RELAYED;
    piu_tardi(1200u, &e);
    if (to != ORION_MESH_BROADCAST) {
        if (to == LONT) { e.delivery = ORION_MESH_FAILED; piu_tardi(6000u, &e); }
        else {
            orion_mesh_event_t r;
            if (ack) { e.delivery = ORION_MESH_DELIVERED; piu_tardi(3000u, &e); }
            memset(&r, 0, sizeof r);
            r.type = ORION_MESH_EV_TEXT; r.from = to; r.to = IO; r.id = prossimo_id + 1000u;
            r.snr = 4.0f; r.snr_ok = true;
            snprintf(r.text, sizeof r.text, "got it: %.*s", (n > 40) ? 40 : n, utf8);
            piu_tardi(5000u, &r);
        }
    }
    prossimo_id++;
    return ORION_OK;
}

static bool m_receive(orion_mesh_event_t *o)
{
    apri();
    avanza();
    if (coda_n == 0) return false;
    *o = coda[coda_ini];
    coda_ini = (coda_ini + 1) % CODA;
    coda_n--;
    return true;
}

static int m_lost(void) { return persi; }

static bool m_position(orion_mesh_position_t *p)
{
    static uint32_t letto = 0u;
    double lat = 41.890278, lon = 12.492222;
    long fix_age = 5;
    const char *g = getenv("ORION_GPS");
    const char *gf = getenv("ORION_GPS_FILE");
    const uint32_t ora = HAL_GetTick();

    avanza();
    if ((stato != ORION_MESH_READY) || ((int32_t)(ora - (pronto_ms + 3000u)) < 0)) return false;
    if (g != NULL) sscanf(g, "%lf,%lf,%ld", &lat, &lon, &fix_age);
    /* A file read at every call: edit it while the app runs to walk, or to
       make the fix old ("lat,lon,age_s"). */
    if (gf != NULL) {
        FILE *fp = fopen(gf, "r");
        if (fp != NULL) { if (fscanf(fp, "%lf,%lf,%ld", &lat, &lon, &fix_age) < 2) { } fclose(fp); }
    }
    if (letto == 0u || (ora - letto) > 30000u) letto = ora;    /* polled every 30 s */
    memset(p, 0, sizeof *p);
    p->lat_e7 = (int32_t)(lat * 1e7);
    p->lon_e7 = (int32_t)(lon * 1e7);
    p->alt = 21; p->alt_ok = true;
    p->source = 2;
    p->age_s = (ora - letto) / 1000u;
    p->sats = 8; p->hdop_x100 = 95;
    p->fix_age_s = (int32_t)fix_age;
    return true;
}

static void m_keep_on(void)
{
    if (accesa_da_app) printf("mesh: the app keeps the radio on at close\n");
    accesa_da_app = false;
}

static void m_close(void)
{
    coda_aperta = false;
    if (accesa_da_app) { stato = ORION_MESH_OFF; accesa_da_app = false; printf("mesh: radio off (the app had switched it on)\n"); }
    memset(attese, 0, sizeof attese);
}

const orion_mesh_t ORION_MESH = {
    .present = m_present, .state = m_state, .on = m_on, .me = m_me,
    .node_count = m_node_count, .node = m_node, .channel = m_channel,
    .send = m_send, .receive = m_receive, .lost = m_lost, .close = m_close,
    .position = m_position, .keep_on = m_keep_on,
};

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
 *     ORION_MESH_NODES=80 ./orion-emu app.lua  a big network: the seven plus
 *                                    made-up nodes up to that many (at most
 *                                    120), for the memory of an app on a
 *                                    busy mesh like the board's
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

/* dlat/dlon: metres from us, north and east; heard: seconds ago */
typedef struct { uint32_t num; const char *lungo, *corto; float snr; int hops, batt;
                 int dn, de, heard; } nodo_t;

static const nodo_t NODI[] = {
    { IO,          "ORION emulator",     "ORIO",   0.0f, 0, 101,     0,     0,     0 },
    { 0x0A0B0C0Du, "Matteo Villani",     "MV",     6.5f, 0,  87,   350,  -420,    40 },
    { 0x1B2C3D4Eu, "Rifugio Città",      "RIFU",  -3.25f, 1, 64,  2100,  1800,   600 },
    { 0x22334455u, "Giulia",             "GIU",    9.0f, 0,  92,  -120,   260,    15 },
    { 0x33445566u, "Ponte radio Monte",  "PNT",  -11.5f, 2, 101,  5200, -3900,  1500 },
    { 0x44556677u, "Base camp",          "BASE",   2.0f, 1,  40, -1400,  -900,  5400 },
    { LONT,        "Nodo lontanissimo",  "LONT", -17.0f, 3,  15, 14000,  9000, 30000 },
};
#define N_FISSI ((int)(sizeof NODI / sizeof NODI[0]))
#define N_MAX   120

/* ORION_MESH_NODES: how many nodes the network has, the seven above first */
static int n_nodi(void)
{
    const char *v = getenv("ORION_MESH_NODES");
    int n = v ? atoi(v) : 0;
    if (n <= N_FISSI) return N_FISSI;
    return (n > N_MAX) ? N_MAX : n;
}
#define N_NODI (n_nodi())

/* node i: one of the seven, or a made-up one with full-length names */
static const nodo_t *nodo_i(int i)
{
    static nodo_t extra[N_MAX];
    static char lunghi[N_MAX][40], corti[N_MAX][5];
    if (i < N_FISSI) return &NODI[i];
    nodo_t *n = &extra[i];
    if (n->num == 0u) {
        snprintf(lunghi[i], sizeof lunghi[i], "Nodo di prova numero %03d, lungo", i);
        snprintf(corti[i], sizeof corti[i], "N%03d", i);
        n->num = 0x60000000u + (uint32_t)i;
        n->lungo = lunghi[i]; n->corto = corti[i];
        n->snr = (float)(i % 20) - 8.0f; n->hops = i % 4; n->batt = 20 + i % 80;
        n->dn = (i * 397) % 9000 - 4500; n->de = (i * 613) % 9000 - 4500;
        n->heard = 60 * (i % 90);
    }
    return n;
}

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

/* the history the service keeps (0.8.0): 64 messages, every conversation */
#define STORIA 64
static orion_mesh_msg_t storia[STORIA];
static int      storia_n;
static uint32_t storia_ms[STORIA];
static uint32_t cambio = 1u;
static int      hop = 3;
static bool     ble_on = false, suono = true;

static void ricorda(uint32_t da, uint32_t a, uint32_t id, int ch, bool uscita, const char *t, float snr)
{
    if (storia_n == STORIA) {
        memmove(&storia[0], &storia[1], sizeof storia[0] * (STORIA - 1));
        memmove(&storia_ms[0], &storia_ms[1], sizeof storia_ms[0] * (STORIA - 1));
        storia_n--;
    }
    orion_mesh_msg_t *m = &storia[storia_n];
    memset(m, 0, sizeof *m);
    m->from = da; m->to = a; m->id = id; m->channel = ch; m->outgoing = uscita;
    m->read = uscita; m->snr = snr; m->snr_ok = !uscita;
    snprintf(m->text, sizeof m->text, "%s", t);
    storia_ms[storia_n] = HAL_GetTick();
    storia_n++;
    cambio++;
}

static bool in_conv(const orion_mesh_msg_t *m, uint32_t to, int ch)
{
    if (to == ORION_MESH_BROADCAST) return (m->to == ORION_MESH_BROADCAST) && (m->channel == ch);
    return (m->to != ORION_MESH_BROADCAST) && ((m->from == to) || (m->to == to));
}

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
    ricorda(da, a, e.id, ch, false, t, e.snr);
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
        /* a big network comes with a full history of long messages on the
           primary channel, like a node that has been listening for hours */
        if (N_NODI > N_FISSI && storia_n == 0) {
            char t[234];
            for (int k = 0; k < STORIA; k++) {
                snprintf(t, sizeof t, "Messaggio %02d di prova: una frase lunga come quelle che arrivano davvero "
                         "da una rete affollata, con un po' di testo per riempire i duecento caratteri.", k);
                ricorda(nodo_i(1 + k % (N_NODI - 1))->num, ORION_MESH_BROADCAST, 0x20000000u + (uint32_t)k, 0,
                        false, t, 1.5f);
            }
            cambio++;
        }
    }
    if (stato != ORION_MESH_READY) return;

    for (int i = 0; i < ATTESE; i++)
        if (attese[i].viva && ((int32_t)(ora - attese[i].quando) >= 0)) {
            const orion_mesh_event_t *e = &attese[i].ev;
            attese[i].viva = false;
            if (e->type == ORION_MESH_EV_ACK) {
                for (int k = 0; k < storia_n; k++)
                    if (storia[k].outgoing && (storia[k].id == e->id) && (storia[k].delivery < e->delivery || e->delivery == ORION_MESH_FAILED)) { storia[k].delivery = e->delivery; cambio++; }
            } else if (e->type == ORION_MESH_EV_TEXT) {
                ricorda(e->from, e->to, e->id, e->channel, false, e->text, e->snr);
            }
            accoda(e);
        }

    if ((int32_t)(ora - prossimo_ms) >= 0) {
        const nodo_t *n = nodo_i(1 + rand() % (N_NODI - 2));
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
    o->heard_s = (n->num == IO) ? 0 : n->heard;
    {
        /* around the simulated GPS point (the Colosseum): 1e-7 deg ~ 1.1 cm
           north, ~0.83 cm east at that latitude */
        o->pos_ok = true;
        o->lat_e7 = 418902780 + n->dn * 90;
        o->lon_e7 = 124922220 + n->de * 120;
        o->pos_age_s = n->heard + 30;
        o->pos_err_m = (n->num == 0x33445566u) ? 1400 : 0;
    }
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
    copia(nodo_i(i), o);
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
    {
        char t[ORION_MESH_TEXT_MAX + 1];
        snprintf(t, sizeof t, "%.*s", n, utf8);
        ricorda(IO, to, prossimo_id, ch, true, t, 0.0f);
    }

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

/* --- 0.8.0 --- */
static void m_off(void)
{
    if (stato != ORION_MESH_OFF) printf("mesh: orderly shutdown (10 s on the device)\n");
    stato = ORION_MESH_OFF; accesa_da_app = false; cambio++;
}
static uint32_t m_changed(void) { avanza(); return cambio + (uint32_t)stato; }
static int  m_msg_count(void) { avanza(); return storia_n; }
static bool m_msg(int i, orion_mesh_msg_t *o)
{
    if ((i < 0) || (i >= storia_n)) return false;
    *o = storia[i];
    o->age_s = (HAL_GetTick() - storia_ms[i]) / 1000u;
    return true;
}
static int m_unread(uint32_t to, int ch)
{
    int n = 0;
    for (int i = 0; i < storia_n; i++)
        if (!storia[i].read && ((to == 0u) || in_conv(&storia[i], to, ch))) n++;
    return n;
}
static void m_mark_read(uint32_t to, int ch)
{
    for (int i = 0; i < storia_n; i++)
        if (!storia[i].read && in_conv(&storia[i], to, ch)) { storia[i].read = true; cambio++; }
}
static bool m_radio(orion_mesh_radio_t *r)
{
    memset(r, 0, sizeof *r);
    if (stato != ORION_MESH_READY) return false;
    r->known = true; r->hop = hop; r->tx = true;
    snprintf(r->region, sizeof r->region, "EU_868");
    snprintf(r->preset, sizeof r->preset, "LONG_FAST");
    r->ble_known = true; r->ble_on = ble_on;
    snprintf(r->firmware, sizeof r->firmware, "2.5.20 (simulated)");
    return true;
}
static bool m_set_hop(int h)
{
    if (stato != ORION_MESH_READY) return false;
    hop = h; cambio++; printf("mesh: hop limit %d\n", h); return true;
}
static bool m_set_bluetooth(bool on)
{
    if (stato != ORION_MESH_READY) return false;
    ble_on = on; printf("mesh: node Bluetooth %s, node restarts\n", on ? "on" : "off");
    stato = ORION_MESH_CONNECTING; pronto_ms = HAL_GetTick() + 1500u; cambio++;
    return true;
}
static bool m_sound(int set) { if (set >= 0) suono = (set != 0); return suono; }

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
    .off = m_off, .changed = m_changed, .msg_count = m_msg_count, .msg = m_msg,
    .unread = m_unread, .mark_read = m_mark_read, .radio = m_radio,
    .set_hop = m_set_hop, .set_bluetooth = m_set_bluetooth, .sound = m_sound,
};

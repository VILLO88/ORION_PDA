/**
 * @file    orion_wave.c
 * @brief   Waves made of numbers and played as notes (29/12/2026).
 *
 * The short sounds (sfx_*) are WAV files that go off: always at their own
 * pitch, always to their end. A synth wants the opposite: one cycle of a
 * wave that goes round until the key is let go, at the pitch of the key. So
 * a voice here has a step, a loop and a level that moves without clicks,
 * and is known by a handle, to be bent or stopped later.
 */
#include "orion_wave.h"
#include "orion_mem.h"
#include <stddef.h>
#include <string.h>

#define NW   ORION_WAVE_MAX
#define NV   ORION_WAVE_VOICES
#define FS   48000.0f

typedef struct { int16_t *pcm; uint32_t len; int rate; bool loop; } wave_t;

typedef struct {
    volatile bool on;
    bool     dying;
    int      w;
    uint64_t pos, step;                /* 32.32 frames of the wave */
    float    g, target, dg;            /* level now, where it goes, per frame */
    float    last;
    uint32_t age;
    int      handle;
} voice_t;

static wave_t   W[NW];
static voice_t  V[NV];
static uint32_t age;
static float    residue;               /* what a stolen voice was giving, dying out */

int orion_wave_new(int frames, int rate_hz, bool loop, int16_t **pcm)
{
    if ((frames < 2) || (frames > ORION_WAVE_FRAMES) || (rate_hz < 1000) || (rate_hz > 48000) || (pcm == NULL)) return -1;
    for (int i = 0; i < NW; i++)
    {
        if (W[i].pcm != NULL) continue;
        W[i].pcm = (int16_t *)ORION_MEM.alloc(frames * (int)sizeof(int16_t), ORION_MEM_ANY);
        if (W[i].pcm == NULL) return -1;
        memset(W[i].pcm, 0, (size_t)frames * sizeof(int16_t));
        W[i].len = (uint32_t)frames; W[i].rate = rate_hz; W[i].loop = loop;
        *pcm = W[i].pcm;
        return i;
    }
    return -1;
}

/* under the lock */
static void drop(voice_t *v) { if (v->on) residue += v->last; v->on = false; }

void orion_wave_free(int id)
{
    int16_t *p;
    if ((id < 0) || (id >= NW) || (W[id].pcm == NULL)) return;
    orion_wave_hw_lock();
    for (int i = 0; i < NV; i++) if (V[i].on && (V[i].w == id)) drop(&V[i]);
    p = W[id].pcm; W[id].pcm = NULL;
    orion_wave_hw_unlock();
    ORION_MEM.free(p);
}

/* 0 = neither a frequency nor a pitch in `n` */
static uint64_t step_of(const wave_t *w, const orion_wave_note_t *n)
{
    float s, top = (float)w->len * 0.5f;
    if (n->freq > 0.0f)       s = n->freq * (float)w->len / FS;     /* the wave is one cycle */
    else if (n->pitch > 0.0f) s = n->pitch * (float)w->rate / FS;
    else return 0U;
    if (!w->loop && (top > 64.0f)) top = 64.0f;
    if (s > top) s = top;                                 /* past here a cycle has no two points */
    return (uint64_t)(s * 4294967296.0f) | 1U;
}

static float level(int vol) { return (float)((vol < 0) ? 0 : (vol > 255) ? 255 : vol) * (1.0f / 255.0f); }
static float per_frame(float span, int ms)
{
    if (ms < 1) ms = 1;                                   /* never a jump: it is a click */
    if (ms > 10000) ms = 10000;
    return ((span < 0.0f) ? -span : span) / ((float)ms * (FS * 0.001f)) + 1e-9f;
}

int orion_wave_play(int id, const orion_wave_note_t *n)
{
    voice_t *v = NULL;
    uint64_t st;

    if ((id < 0) || (id >= NW) || (W[id].pcm == NULL) || (n == NULL)) return 0;
    st = step_of(&W[id], n);
    if (st == 0U) return 0;
    if (!orion_wave_hw_start()) return 0;

    orion_wave_hw_lock();
    /* a free voice; else the quietest of those let go; else the oldest */
    for (int i = 0; i < NV; i++) if (!V[i].on) { v = &V[i]; break; }
    if (v == NULL) for (int i = 0; i < NV; i++) if (V[i].dying && ((v == NULL) || (V[i].g < v->g))) v = &V[i];
    if (v == NULL) { v = &V[0]; for (int i = 1; i < NV; i++) if ((int32_t)(V[i].age - v->age) < 0) v = &V[i]; }
    drop(v);
    v->dying = false; v->w = id; v->pos = 0U; v->step = st; v->last = 0.0f;
    v->g = 0.0f; v->target = level(n->volume);
    v->dg = per_frame(v->target, n->attack_ms);
    v->age = ++age;
    /* the index and a count: a handle kept after its voice went to another
       note must not stop that one */
    v->handle = (int)((age & 0xFFFFFFU) * NV) + (int)(v - V) + 1;
    v->on = true;
    orion_wave_hw_unlock();
    return v->handle;
}

static voice_t *find(int handle)
{
    voice_t *v;
    if (handle < 1) return NULL;
    v = &V[(handle - 1) % NV];
    return (v->on && !v->dying && (v->handle == handle)) ? v : NULL;
}

bool orion_wave_set(int handle, const orion_wave_note_t *n)
{
    voice_t *v;
    bool     r = false;
    if (n == NULL) return false;
    orion_wave_hw_lock();
    v = find(handle);
    if (v != NULL)
    {
        const uint64_t st = step_of(&W[v->w], n);
        if (st != 0U) v->step = st;
        if (n->volume >= 0) { v->target = level(n->volume); v->dg = per_frame(v->target - v->g, 5); }
        if (n->release_ms >= 0) { v->target = 0.0f; v->dg = per_frame(v->g, n->release_ms); v->dying = true; }
        r = true;
    }
    orion_wave_hw_unlock();
    return r;
}

void orion_wave_stop(int handle)
{
    const orion_wave_note_t n = { .volume = -1, .release_ms = 5 };
    if (handle > 0) { (void)orion_wave_set(handle, &n); return; }
    orion_wave_hw_lock();
    for (int i = 0; i < NV; i++) if (V[i].on) { V[i].target = 0.0f; V[i].dg = per_frame(V[i].g, 5); V[i].dying = true; }
    orion_wave_hw_unlock();
}

bool orion_wave_active(void)
{
    for (int i = 0; i < NV; i++) if (V[i].on) return true;
    return false;
}

void orion_wave_reset(void)
{
    orion_wave_hw_lock();
    for (int i = 0; i < NV; i++) V[i].on = false;
    residue = 0.0f;
    orion_wave_hw_unlock();
    for (int i = 0; i < NW; i++) { if (W[i].pcm != NULL) ORION_MEM.free(W[i].pcm); W[i].pcm = NULL; }
}

/* ---------------------------------------------------- in the interrupt -- */
#define BLK 64U

void orion_wave_mix(int16_t *out, uint32_t frames)
{
    static float acc[BLK];

    while (frames > 0U)
    {
        const uint32_t n = (frames > BLK) ? BLK : frames;
        bool any = false;

        for (int k = 0; k < NV; k++)
        {
            voice_t *v = &V[k];
            const wave_t *w;
            uint64_t end;

            if (!v->on) continue;
            if (!any) { memset(acc, 0, sizeof acc); any = true; }
            w = &W[v->w];
            end = (uint64_t)w->len << 32;
            for (uint32_t i = 0U; i < n; i++)
            {
                const uint32_t p = (uint32_t)(v->pos >> 32);
                const uint32_t q = (p + 1U < w->len) ? p + 1U : (w->loop ? 0U : p);
                const float    f = (float)((uint32_t)v->pos >> 8) * (1.0f / 16777216.0f);
                const float    a = (float)w->pcm[p];

                if (v->g < v->target)      { v->g += v->dg; if (v->g > v->target) v->g = v->target; }
                else if (v->g > v->target) { v->g -= v->dg; if (v->g < v->target) v->g = v->target; }
                v->last = (a + ((float)w->pcm[q] - a) * f) * v->g;
                acc[i] += v->last;
                v->pos += v->step;
                if (v->pos >= end)
                {
                    if (!w->loop) { drop(v); break; }
                    v->pos -= end;                        /* a step is at most half the wave */
                }
            }
            if (v->dying && (v->g <= 0.0f)) v->on = false;
        }
        if (residue != 0.0f)
        {
            if (!any) { memset(acc, 0, sizeof acc); any = true; }
            for (uint32_t i = 0U; i < n; i++) { residue *= 0.985f; acc[i] += residue; }
            if ((residue < 1.0f) && (residue > -1.0f)) residue = 0.0f;
        }
        if (any)
            for (uint32_t i = 0U; i < n; i++)
                for (uint32_t c = 0U; c < 2U; c++)
                {
                    int32_t s = (int32_t)out[i * 2U + c] + (int32_t)acc[i];
                    if (s >  32767) s =  32767;
                    if (s < -32768) s = -32768;
                    out[i * 2U + c] = (int16_t)s;
                }
        out += n * 2U; frames -= n;
    }
}

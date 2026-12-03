/**
 * @file    orion_looper.c
 * @brief   The loop station: four tracks, one timeline. Why it is built
 *          this way is in orion_looper.h and below.
 *
 * ---------------------------------------------------------------------------
 * One clock
 * ---------------------------------------------------------------------------
 * Time is counted in output frames (out_count, advanced by the mixer). The
 * loop's "phase" is out_count - t0. Each track has an `origin`, the phase
 * of its first sample, and a length that is the master's or a multiple of
 * it: a track plays sample (phase - origin) mod length, so all of them stay
 * in step without anyone keeping them in step.
 *
 * The microphone has its own counter (in_count). On the board both clocks
 * come from the same oscillator, so the two counters advance together and
 * differ by a constant, D, measured as the smallest out_count - in_count
 * seen when a block arrives (blocks arrive late, never early). A sample k
 * of the microphone was heard against phase k + D - latency - t0, where
 * `latency` is the time from mixing a frame to hearing it: that is where it
 * is written, so an overdub lands on the beat that was playing.
 *
 * ---------------------------------------------------------------------------
 * Takes
 * ---------------------------------------------------------------------------
 * A take is a window of phase [a, b) on one track. Pressing record sets a,
 * pressing stop sets b, both as the phase being HEARD at that moment. The
 * microphone's blocks arrive up to 170 ms later, so a take stays open
 * after b until its samples are in, plus FADE samples written with a gain
 * going to zero: on a first recording they land on the start of the loop
 * and make the joint a crossfade instead of a click.
 */
#include "orion_looper.h"
#include <string.h>

#define NT        ORION_LOOP_TRACKS
#define RATE      48000
#define FADE      480            /* 10 ms at the joints                   */
#define MIN_LOOP  (RATE / 2)     /* a loop shorter than the input delay
                                    would play samples not yet written    */
#define ENV_STEP  6000           /* one envelope cell every 125 ms        */
#define ENV_N     160            /* 20 s of envelope                      */
#define MIX_MAX   1024

extern const orion_mem_t ORION_MEM;

typedef struct {
    int16_t          *buf;
    uint32_t          cap;       /* samples                               */
    volatile uint32_t len;       /* 0 = empty                             */
    volatile int32_t  origin;
    volatile int      state;     /* orion_loop_state_t                    */
    volatile int      vol;       /* 0..100                                */
    volatile bool     muted;
    volatile int      level;
    uint8_t           env[ENV_N];
} trk_t;

typedef struct {
    bool     on;
    int      track;
    bool     first;              /* a recording, not an overdub           */
    int32_t  a, b;               /* b = INT32_MAX while open              */
} take_t;

static trk_t             T[NT];
static take_t            takes[2];          /* the one closing, the next   */
static int16_t          *undo_buf;
static int               undo_track = -1;   /* the last take, for undo     */
static bool              undo_first;
static uint32_t          undo_len;
static int32_t           undo_origin;

static bool              aperto;
static volatile uint32_t out_count;
static volatile bool     playing;
static volatile int32_t  t0;
static uint32_t          in_count;
static int32_t           D;
static bool              D_noto;
static int32_t           d_win = INT32_MAX;  /* smallest gap in this window */
static int32_t           d_last;             /* ... in the last full one    */
static uint32_t          d_count;
static int32_t           latency = 2048;
static uint32_t          master;            /* 0 = no loop yet             */
static int32_t           master_origin;
static int               in_level;
/* record() on a track whose first take is still closing: the overdub
   starts when that take is complete, so the undo copy has all of it */
static int               pending = -1;
static int32_t           pending_a;

static int32_t mixbuf[MIX_MAX];
static int16_t tmp[MIX_MAX];

static int32_t phase_now(void) { return (int32_t)(out_count - (uint32_t)t0); }
static int32_t heard_now(void) { return phase_now() - latency; }

static uint32_t wrap(int32_t p, uint32_t len)
{
    int32_t m = p % (int32_t)len;
    return (uint32_t)((m < 0) ? m + (int32_t)len : m);
}

static bool any_content(void)
{
    for (int i = 0; i < NT; i++) if (T[i].len != 0U) return true;
    return false;
}

/* ================================================================= mixer */
void orion_looper_mix(int16_t *stereo, uint32_t frames)
{
    while (frames > 0U)
    {
        const uint32_t n = (frames > MIX_MAX) ? MIX_MAX : frames;

        if (aperto && playing)
        {
            const int32_t ph = phase_now();
            bool          any = false;

            for (int t = 0; t < NT; t++)
            {
                trk_t         *k = &T[t];
                const uint32_t len = k->len;
                int32_t        g, pk = 0;
                uint32_t       i0, done = 0U;

                if ((len == 0U) || k->muted || (k->state == ORION_LOOP_RECORDING)) { k->level = 0; continue; }
                /* the samples in one or two pieces, copied out of the large
                   memory in blocks: scattered reads there cost 488 ns each */
                i0 = wrap(ph - k->origin, len);
                while (done < n)
                {
                    uint32_t run = len - i0;
                    if (run > n - done) run = n - done;
                    memcpy(&tmp[done], &k->buf[i0], run * sizeof(int16_t));
                    done += run;
                    i0 = 0U;
                }
                g = (k->vol * 256) / 100;
                for (uint32_t i = 0U; i < n; i++)
                {
                    const int32_t v = tmp[i];
                    const int32_t a = (v < 0) ? -v : v;
                    if (a > pk) pk = a;
                    if (!any) mixbuf[i] = 0;
                    mixbuf[i] += (v * g) >> 8;
                }
                any = true;
                k->level = (pk * 1000) / 32768;
            }
            if (any)
            {
                for (uint32_t i = 0U; i < n; i++)
                {
                    int32_t l = stereo[2U * i] + mixbuf[i];
                    int32_t r = stereo[2U * i + 1U] + mixbuf[i];
                    /* saturate: a wrapped sum is a pop, the worst sound */
                    stereo[2U * i]      = (int16_t)((l > 32767) ? 32767 : (l < -32768) ? -32768 : l);
                    stereo[2U * i + 1U] = (int16_t)((r > 32767) ? 32767 : (r < -32768) ? -32768 : r);
                }
            }
        }
        out_count += n;
        stereo += 2U * n;
        frames -= n;
    }
}

/* ================================================================= input */
static void env_mark(trk_t *k, uint32_t idx, int32_t v)
{
    const uint32_t c = idx / ENV_STEP;
    const int32_t  a = ((v < 0) ? -v : v) >> 7;      /* 0..255 */

    if ((c < ENV_N) && (a > k->env[c])) k->env[c] = (uint8_t)((a > 255) ? 255 : a);
}

/* A take whose samples are all in. The edges were faded as they were
   written: the start of a first recording fades in, its tail fades out on
   top of it, and the joint of the loop is a crossfade. */
static void start_overdub(take_t *tk, int track, int32_t a)
{
    trk_t *k = &T[track];

    /* the copy for undo, before anything is added */
    memcpy(undo_buf, k->buf, k->len * sizeof(int16_t));
    undo_len    = k->len;
    undo_origin = k->origin;
    undo_first  = false;
    undo_track  = track;
    k->state    = ORION_LOOP_OVERDUB;
    tk->track = track;
    tk->a     = a;
    tk->b     = INT32_MAX;
    tk->first = false;
    tk->on    = true;
}

static void take_done(take_t *tk, int32_t in_end)
{
    trk_t    *k = &T[tk->track];
    const int t = tk->track;

    if (k->state == ORION_LOOP_OVERDUB) k->state = ORION_LOOP_PLAYING;
    tk->on = false;
    if (pending == t)
    {
        /* from where it was asked, or from what has already come in */
        pending = -1;
        start_overdub(tk, t, (pending_a > in_end) ? pending_a : in_end);
    }
}

void orion_looper_input(const int16_t *pcm, uint32_t n)
{
    int32_t d, p0;
    int     pk = 0;

    if (!aperto || (n == 0U)) return;
    looper_hw_lock();
    in_count += n;

    /* D: the smallest gap seen over a window of two seconds. Blocks arrive
       late by a varying amount, never early, so the smallest is the truest;
       a window and not all time, because on a PC microphone and speakers
       have two clocks and the gap drifts (on the board it stays put). It
       only moves while no take is open, so a take is written with one
       offset from end to end. */
    d = (int32_t)(out_count - in_count);
    if (d < d_win) d_win = d;
    d_count += n;
    if (d_count >= 2U * RATE) { d_last = d_win; d_win = INT32_MAX; d_count = 0U; }
    if (!D_noto) { D = d; d_last = d; D_noto = true; }
    else if (!takes[0].on && !takes[1].on) D = (d_win < d_last) ? d_win : d_last;

    for (uint32_t i = 0U; i < n; i++)
    {
        const int32_t v = pcm[i];
        const int32_t a = (v < 0) ? -v : v;
        if (a > pk) pk = a;
    }
    in_level = (pk * 1000) / 32768;

    /* phase heard when the first sample of this block was taken */
    p0 = (int32_t)(in_count - n) + D - latency - t0;

    for (int s = 0; s < 2; s++)
    {
        take_t *tk = &takes[s];
        trk_t  *k;
        int32_t from, to, end;

        if (!tk->on) continue;
        k   = &T[tk->track];
        end = (tk->b == INT32_MAX) ? INT32_MAX : tk->b + FADE;
        from = (p0 > tk->a) ? p0 : tk->a;
        to   = p0 + (int32_t)n;
        if (to > end) to = end;

        for (int32_t p = from; p < to; p++)
        {
            int32_t  v = pcm[p - p0];
            uint32_t idx;

            if (tk->b != INT32_MAX && p >= tk->b)          /* the fading tail */
                v = (v * (tk->b + FADE - p)) / FADE;
            else if (p - tk->a < FADE)                      /* every take fades in */
                v = (v * (p - tk->a)) / FADE;

            if (tk->first && k->len == 0U)
            {
                /* still recording: straight on, the length is not known */
                idx = (uint32_t)(p - k->origin);
                if (idx >= k->cap) continue;
                k->buf[idx] = (int16_t)v;
            }
            else
            {
                int32_t sum;
                idx = wrap(p - k->origin, k->len);
                if (tk->first && p < tk->b) sum = v;        /* fresh take   */
                else sum = k->buf[idx] + v;                 /* overdub/tail */
                k->buf[idx] = (int16_t)((sum > 32767) ? 32767 : (sum < -32768) ? -32768 : sum);
                v = sum;
            }
            env_mark(k, idx, v);
        }
        if ((tk->b != INT32_MAX) && (p0 + (int32_t)n >= end)) take_done(tk, p0 + (int32_t)n);
    }

    /* a first take reaching the end of its memory stops by itself */
    for (int s = 0; s < 2; s++)
    {
        take_t *tk = &takes[s];
        if (tk->on && tk->first && tk->b == INT32_MAX &&
            (heard_now() - tk->a) >= (int32_t)T[tk->track].cap - FADE)
        {
            looper_hw_unlock();
            ORION_LOOPER.stop_record();
            looper_hw_lock();
        }
    }
    looper_hw_unlock();
}

/* ============================================================== commands */
static void lp_close(void);

static orion_result_t lp_open(orion_mic_src_t src, int seconds)
{
    uint32_t cap;

    if (aperto) lp_close();
    if (seconds < 2) seconds = 2;
    if (seconds > 30) seconds = 30;
    cap = (uint32_t)seconds * RATE;

    memset(T, 0, sizeof T);
    memset(takes, 0, sizeof takes);
    for (int i = 0; i < NT; i++)
    {
        T[i].buf = (int16_t *)ORION_MEM.alloc((int)(cap * sizeof(int16_t)), ORION_MEM_ANY);
        T[i].cap = cap;
        T[i].vol = 80;
        if (T[i].buf == NULL) { lp_close(); return ORION_ERR_MEMORY; }
    }
    undo_buf = (int16_t *)ORION_MEM.alloc((int)(cap * sizeof(int16_t)), ORION_MEM_ANY);
    if (undo_buf == NULL) { lp_close(); return ORION_ERR_MEMORY; }

    undo_track = -1;
    pending = -1;
    playing = false;
    master = 0U;
    in_count = 0U;
    D_noto = false;
    d_win = INT32_MAX;
    d_count = 0U;
    in_level = 0;
    aperto = true;
    if (!looper_hw_start(src)) { lp_close(); return ORION_ERR_BUSY; }
    return ORION_OK;
}

static void lp_close(void)
{
    if (aperto) looper_hw_stop();
    looper_hw_lock();
    aperto = false;
    playing = false;
    looper_hw_unlock();
    for (int i = 0; i < NT; i++)
    {
        if (T[i].buf != NULL) ORION_MEM.free(T[i].buf);
        T[i].buf = NULL;
        T[i].len = 0U;
    }
    if (undo_buf != NULL) ORION_MEM.free(undo_buf);
    undo_buf = NULL;
    memset(takes, 0, sizeof takes);
}

void orion_looper_reset(void) { lp_close(); }

static void start_playing(int32_t at_phase)
{
    t0 = (int32_t)out_count - at_phase;
    playing = true;
}

/* Ends the open take, keeping the closing one: at most two at a time. */
static void lp_stop_record(void)
{
    looper_hw_lock();
    pending = -1;                 /* an overdub asked and not started yet */
    for (int s = 0; s < 2; s++)
    {
        take_t *tk = &takes[s];
        trk_t  *k;
        int32_t n;

        if (!tk->on || tk->b != INT32_MAX) continue;
        k = &T[tk->track];
        tk->b = heard_now();
        n = tk->b - tk->a;
        if (tk->first)
        {
            if (master == 0U)
            {
                if (n < MIN_LOOP) n = MIN_LOOP;
                if (n > (int32_t)k->cap) n = (int32_t)k->cap;
                tk->b = tk->a + n;
                master = (uint32_t)n;
                master_origin = tk->a;
                k->len = master;
            }
            else
            {
                /* a whole number of loops, as many as were played over */
                uint32_t m = ((uint32_t)((n > 0) ? n : 1) + master - 1U) / master;
                uint32_t most = k->cap / master;
                if (m > most) m = most;
                if (m == 0U) m = 1U;
                if ((uint32_t)n > m * master) tk->b = tk->a + (int32_t)(m * master);
                /* what was not recorded is silence, not an older take */
                if ((uint32_t)n < m * master)
                    memset(&k->buf[(n > 0) ? n : 0], 0, (m * master - (uint32_t)((n > 0) ? n : 0)) * sizeof(int16_t));
                k->len = m * master;
            }
            k->state = ORION_LOOP_PLAYING;
        }
    }
    looper_hw_unlock();
}

static orion_result_t lp_record(int track)
{
    trk_t  *k;
    take_t *tk = NULL;

    if (!aperto || (track < 0) || (track >= NT)) return ORION_ERR_ARG;
    lp_stop_record();                       /* one take open at a time */
    looper_hw_lock();
    for (int s = 0; s < 2; s++) if (!takes[s].on) { tk = &takes[s]; break; }
    if (tk == NULL) { looper_hw_unlock(); return ORION_ERR_BUSY; }   /* both still closing */
    k = &T[track];
    for (int s = 0; s < 2; s++)
    {
        if (takes[s].on && takes[s].track == track)
        {
            /* still closing: the overdub waits for it */
            pending   = track;
            pending_a = heard_now();
            looper_hw_unlock();
            return ORION_OK;
        }
    }

    if (!playing) start_playing(any_content() ? master_origin : 0);

    tk->track = track;
    tk->a     = heard_now();
    tk->b     = INT32_MAX;
    tk->first = (k->len == 0U);
    if (tk->first)
    {
        k->origin = tk->a;
        k->state  = ORION_LOOP_RECORDING;
        memset(k->env, 0, sizeof k->env);
        undo_first = true;
    }
    else
    {
        start_overdub(tk, track, tk->a);
        looper_hw_unlock();
        return ORION_OK;
    }
    undo_track = track;
    tk->on = true;
    looper_hw_unlock();
    return ORION_OK;
}

static void clear_track(int t)
{
    if (pending == t) pending = -1;
    T[t].len = 0U;
    T[t].state = ORION_LOOP_EMPTY;
    T[t].level = 0;
    memset(T[t].env, 0, sizeof T[t].env);
    for (int s = 0; s < 2; s++) if (takes[s].on && takes[s].track == t) takes[s].on = false;
    if (undo_track == t) undo_track = -1;
}

static void lp_clear(int track)
{
    looper_hw_lock();
    for (int t = 0; t < NT; t++) if ((track < 0) || (track == t)) clear_track(t);
    if (!any_content()) { master = 0U; playing = false; }
    looper_hw_unlock();
}

static orion_result_t lp_undo(void)
{
    int t = undo_track;

    if (!aperto || (t < 0)) return ORION_ERR_NOT_FOUND;
    lp_stop_record();
    looper_hw_lock();
    for (int s = 0; s < 2; s++) if (takes[s].on && takes[s].track == t) takes[s].on = false;
    if (undo_first) clear_track(t);
    else
    {
        memcpy(T[t].buf, undo_buf, undo_len * sizeof(int16_t));
        T[t].len = undo_len;
        T[t].origin = undo_origin;
        T[t].state = ORION_LOOP_PLAYING;
    }
    undo_track = -1;
    if (!any_content()) { master = 0U; playing = false; }
    looper_hw_unlock();
    return ORION_OK;
}

static void lp_play(bool on)
{
    /* a take open when the loop stops ends there, and a first one still
       sets the length of the loop */
    if (!on) lp_stop_record();
    looper_hw_lock();
    if (!on) playing = false;
    else if (any_content()) start_playing(master_origin);
    looper_hw_unlock();
}

static void lp_volume(int track, int v)
{
    if ((track < 0) || (track >= NT)) return;
    T[track].vol = (v < 0) ? 0 : (v > 100) ? 100 : v;
}

static void lp_mute(int track, bool m)
{
    if ((track >= 0) && (track < NT)) T[track].muted = m;
}

static void lp_latency(int frames)
{
    if (frames < 0) frames = 0;
    if (frames > RATE) frames = RATE;
    latency = frames;
}

static void lp_status(orion_loop_status_t *o)
{
    if (o == NULL) return;
    memset(o, 0, sizeof *o);
    looper_hw_lock();
    o->open        = aperto;
    o->playing     = playing;
    o->rate        = RATE;
    o->master      = (int)master;
    o->position    = (master != 0U && playing) ? (int)wrap(heard_now() - master_origin, master) : 0;
    o->elapsed     = (master != 0U && playing) ? heard_now() - master_origin : 0;
    o->recording   = -1;
    o->max_frames  = (int)T[0].cap;
    o->input_level = in_level;
    o->output      = aperto ? looper_hw_output() : 0;
    o->latency     = latency;
    if (pending >= 0) { o->recording = pending; o->recorded = 0; }
    for (int s = 0; s < 2; s++)
    {
        if (takes[s].on && takes[s].b == INT32_MAX)
        {
            o->recording = takes[s].track;
            o->recorded  = heard_now() - takes[s].a;
            if (o->recorded < 0) o->recorded = 0;
        }
    }
    for (int t = 0; t < NT; t++)
    {
        const trk_t *k = &T[t];
        uint32_t     len = k->len;
        orion_loop_track_t *ot = &o->track[t];

        ot->state  = k->state;
        ot->length = (int)len;
        ot->volume = k->vol;
        ot->muted  = k->muted;
        ot->level  = k->level;
        if (len == 0U && k->state == ORION_LOOP_RECORDING) len = (uint32_t)((o->recorded > 0) ? o->recorded : 1);
        for (int w = 0; w < ORION_LOOP_WAVE && len > 0U; w++)
        {
            uint32_t c0 = (uint32_t)(((uint64_t)len * (uint32_t)w) / ORION_LOOP_WAVE) / ENV_STEP;
            uint32_t c1 = (uint32_t)(((uint64_t)len * (uint32_t)(w + 1)) / ORION_LOOP_WAVE) / ENV_STEP;
            uint8_t  m = 0;
            for (uint32_t c = c0; c <= c1 && c < ENV_N; c++) if (k->env[c] > m) m = k->env[c];
            ot->wave[w] = m;
        }
    }
    looper_hw_unlock();
}

const orion_looper_t ORION_LOOPER = {
    .open        = lp_open,
    .close       = lp_close,
    .record      = lp_record,
    .stop_record = lp_stop_record,
    .play        = lp_play,
    .volume      = lp_volume,
    .mute        = lp_mute,
    .undo        = lp_undo,
    .clear       = lp_clear,
    .latency     = lp_latency,
    .status      = lp_status,
};

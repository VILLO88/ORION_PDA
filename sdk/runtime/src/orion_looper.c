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
 *
 * ---------------------------------------------------------------------------
 * The looper 2 (3/12/2026): one loop, layers, a tempo grid
 * ---------------------------------------------------------------------------
 * Pressing a key on time, to the sample, is not possible on a keyboard, and
 * the first version asked exactly that. Now, as on the loop pedals:
 *   - the four tracks are LAYERS of one loop: recording on an empty track
 *     when the loop exists makes a layer as long as the loop, and the app
 *     undoes by muting the newest one;
 *   - with a TEMPO the first recording starts on a bar (after a bar of
 *     count-in) and ends at the end of a bar, or by itself after N bars.
 *     The take's window [a, b) is simply placed in the future: the input
 *     writes only inside it, and the mixer starts playing the track at b
 *     (`play_from`), so nobody has to be on time;
 *   - the metronome is made in the mixer, on the same clock: its beats are
 *     at multiples of `beat_len` from phase 0, which is the loop's start.
 */
#include "orion_looper.h"
#include <string.h>

#include "orion_fs.h"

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
    volatile int32_t  play_from; /* RECORDING: the mixer plays it from here */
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
static int               undo_track = -1;   /* the last take, for undo     */
static bool              undo_first;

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
static int32_t           in_last_p;         /* phase after the last microphone sample written */
/* record() on a track whose first take is still closing: the overdub
   starts when that take is complete, so the undo copy has all of it */
static int               pending = -1;
static int32_t           pending_a;

static int32_t mixbuf[MIX_MAX];
static int16_t tmp[MIX_MAX];

/* the tempo grid and the metronome */
#define CLICK_N   1200           /* 25 ms                                 */
#define ARM_PRE   480            /* auto rec keeps 10 ms before the sound */
static int32_t           beat_len;          /* 0 = free time               */
static int32_t           bar_len;
static int               beats_bar = 4;
static int               bars_fixed;        /* 0 = closed by the key       */
static bool              count_in = true;
static volatile int      click_mode = 1;
static volatile int      click_vol = 60;
static volatile bool     first_open;        /* count-in or first take open */
static int16_t           click_hi[CLICK_N], click_lo[CLICK_N];
static bool              click_ready;
static int               armed = -1;
static int               arm_thr;
static volatile int32_t  stop_at = INT32_MAX;

static void click_build(void)
{
    /* two short tones with a fast decay: 1760 Hz on the first beat, 880 on
       the others. A parabolic sine, no libm in the audio path. */
    for (int i = 0; i < CLICK_N; i++)
    {
        const int32_t env = 32767 - (int32_t)((int64_t)i * 32767 / CLICK_N);
        for (int k = 0; k < 2; k++)
        {
            const int32_t f = k ? 880 : 1760;
            int32_t x = (int32_t)(((int64_t)i * f * 65536 / RATE) & 0xFFFF);   /* 0..65535 = one turn */
            int32_t s;
            x -= 32768;                                                     /* -pi..pi */
            s = (int32_t)(((int64_t)x * (32768 - ((x < 0) ? -x : x))) >> 13); /* ~ sin * 32767 */
            s = (int32_t)(((int64_t)s * env) >> 15);
            (k ? click_lo : click_hi)[i] = (int16_t)(-s / 3);
        }
    }
    click_ready = true;
}

static int32_t floor_div(int32_t a, int32_t b)
{
    int32_t q = a / b;
    if ((a % b != 0) && ((a < 0) != (b < 0))) q--;
    return q;
}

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

        if (aperto && playing && (phase_now() >= stop_at))
        {
            playing = false;                 /* the end of the loop was asked */
            stop_at = INT32_MAX;
        }
        if (aperto && playing)
        {
            const int32_t ph = phase_now();
            bool          any = false;

            for (int t = 0; t < NT; t++)
            {
                trk_t         *k = &T[t];
                const uint32_t len = k->len;
                int32_t        g, pk = 0;
                uint32_t       i0, done = 0U, s0 = 0U;

                if ((len == 0U) || k->muted) { k->level = 0; continue; }
                if (k->state == ORION_LOOP_RECORDING)
                {
                    /* a first take closed in the future: it starts playing at
                       its end, to the sample, from inside this block */
                    const int32_t pf = k->play_from;
                    if (ph + (int32_t)n <= pf) { k->level = 0; continue; }
                    if (ph < pf) s0 = (uint32_t)(pf - ph);
                    else k->state = ORION_LOOP_PLAYING;
                }
                /* the samples in one or two pieces, copied out of the large
                   memory in blocks: scattered reads there cost 488 ns each */
                i0 = wrap(ph + (int32_t)s0 - k->origin, len);
                if (s0 > 0U) { memset(tmp, 0, s0 * sizeof(int16_t)); done = s0; }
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
            /* the metronome, on the beats of the grid */
            if ((beat_len > 0) && click_ready && ((click_mode == 2) || ((click_mode == 1) && first_open)))
            {
                const int32_t g = (click_vol * 256) / 100;
                if (!any) { memset(mixbuf, 0, n * sizeof(int32_t)); any = true; }
                for (uint32_t i = 0U; i < n; i++)
                {
                    const int32_t p   = ph + (int32_t)i;
                    const int32_t b   = floor_div(p, beat_len);
                    const int32_t pos = p - b * beat_len;
                    if (pos < CLICK_N)
                    {
                        const int32_t nb = b - floor_div(b, beats_bar) * beats_bar;
                        mixbuf[i] += ((nb == 0) ? click_hi[pos] : click_lo[pos]) * g >> 8;
                    }
                }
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

    /* No copy for undo since the looper 2 (3/12/2026): every overdub is a
       new layer, undone by muting it, and the fifth buffer the copy took
       went to the length of the loop (14 -> 18 s). An overdub on a track
       that already has sound, which the API still allows, cannot be undone. */
    undo_track  = -1;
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
    if (tk->first) first_open = false;
    tk->on = false;
    if (pending == t)
    {
        /* from where it was asked, or from what has already come in */
        pending = -1;
        start_overdub(tk, t, (pending_a > in_end) ? pending_a : in_end);
    }
}

static void start_first(int track, int32_t a);
static void clear_track(int t);
static void lp_clear(int track);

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

    /* auto rec: the take starts at the first loud sample, 10 ms early */
    if (armed >= 0)
    {
        const int32_t thr = (arm_thr * 32768) / 1000;
        for (uint32_t i = 0U; i < n; i++)
        {
            const int32_t v = pcm[i];
            if (((v < 0) ? -v : v) >= thr)
            {
                int32_t a = p0 + (int32_t)i - ARM_PRE;
                const int t = armed;
                if (a < p0) a = p0;
                armed = -1;
                looper_hw_unlock();
                start_first(t, a);
                looper_hw_lock();
                break;
            }
        }
    }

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
    in_last_p = p0 + (int32_t)n;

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

    undo_track = -1;
    pending = -1;
    playing = false;
    first_open = false;
    armed = -1;
    stop_at = INT32_MAX;
    for (int i = 0; i < NT; i++) T[i].play_from = INT32_MAX;
    if (!click_ready) click_build();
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
            if ((master == 0U) && (bar_len > 0))
            {
                /* on the grid: to the end of the bar being played, at least
                   one, and as many whole bars as the memory holds. A press
                   just AFTER a bar line closes on that line: who closes "on
                   the one" presses a moment late, and rounding up made the
                   loop a bar too long. Half a beat of tolerance. */
                int32_t bars = (n <= 0) ? 0 : n / bar_len;
                const int32_t over = (n <= 0) ? 0 : n - bars * bar_len;
                const int32_t most = (int32_t)k->cap / bar_len;
                if ((bars == 0) || (over > beat_len / 2)) bars++;
                if (bars > most) bars = most;
                n = bars * bar_len;
                tk->b = tk->a + n;
                master = (uint32_t)n;
                master_origin = tk->a;
                k->len = master;
                k->play_from = tk->b;
                /* closed in the past: what came in after b was written past
                   the end; its first FADE samples are faded onto the start
                   here, as the input does with those still to come */
                {
                    const int32_t pend = (in_last_p < tk->b + FADE) ? in_last_p : tk->b + FADE;
                    for (int32_t p = tk->b; p < pend; p++)
                    {
                        const uint32_t src = (uint32_t)(p - k->origin);
                        const uint32_t dst = (uint32_t)(p - tk->b);
                        int32_t        sum;
                        if (src >= k->cap) break;
                        sum = k->buf[dst] + (k->buf[src] * (tk->b + FADE - p)) / FADE;
                        k->buf[dst] = (int16_t)((sum > 32767) ? 32767 : (sum < -32768) ? -32768 : sum);
                    }
                }
                continue;                    /* stays RECORDING: the mixer plays it from b */
            }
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
    armed = -1;                             /* a press while armed: now */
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

    /* the first recording on a tempo grid: in the future, on a bar */
    if ((bar_len > 0) && (master == 0U) && !any_content())
    {
        int32_t a;
        if (!playing)
        {
            /* the count-in is the bar before phase 0 */
            t0 = (int32_t)out_count - latency + (count_in ? bar_len : 0);
            playing = true;
            a = 0;
        }
        else
        {
            a = floor_div(heard_now() + bar_len - 1, bar_len) * bar_len;
        }
        looper_hw_unlock();
        start_first(track, a);
        return ORION_OK;
    }

    if (!playing) start_playing(any_content() ? master_origin : 0);

    tk->track = track;
    tk->a     = heard_now();
    tk->b     = INT32_MAX;
    tk->first = (k->len == 0U);

    /* a first take still closing in the future (on the grid): what follows
       starts where it ends, or the end of the bar would be recorded twice */
    for (int s = 0; s < 2; s++)
        if (takes[s].on && takes[s].first && (takes[s].b != INT32_MAX) && (takes[s].b > tk->a))
            tk->a = takes[s].b;

    /* a new LAYER: an empty track while the loop exists is as long as the
       loop and starts with it; the take adds into silence */
    if (tk->first && (master != 0U))
    {
        if (master > k->cap) { looper_hw_unlock(); return ORION_ERR_MEMORY; }
        memset(k->buf, 0, master * sizeof(int16_t));
        memset(k->env, 0, sizeof k->env);
        k->len       = master;
        k->origin    = master_origin;
        k->play_from = INT32_MAX;
        k->state     = ORION_LOOP_OVERDUB;
        tk->first    = false;
        tk->on       = true;
        undo_track   = track;
        undo_first   = true;               /* undoing it clears it */
        looper_hw_unlock();
        return ORION_OK;
    }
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

/* A first recording on `track` from phase `a` (now, a bar ahead, or the
   first loud sample). With a fixed number of bars it is closed already. */
static void start_first(int track, int32_t a)
{
    take_t *tk = NULL;
    trk_t  *k  = &T[track];

    looper_hw_lock();
    for (int s = 0; s < 2; s++) if (!takes[s].on) { tk = &takes[s]; break; }
    if (tk == NULL) { looper_hw_unlock(); return; }
    if (!playing) start_playing(0);
    tk->track = track;
    tk->a     = a;
    tk->b     = INT32_MAX;
    tk->first = true;
    tk->on    = true;
    k->origin = a;
    k->state  = ORION_LOOP_RECORDING;
    k->play_from = INT32_MAX;
    memset(k->env, 0, sizeof k->env);
    undo_first = true;
    undo_track = track;
    first_open = true;
    if ((bar_len > 0) && (bars_fixed > 0))
    {
        int32_t bars = bars_fixed;
        const int32_t most = (int32_t)k->cap / bar_len;
        if (bars > most) bars = most;
        tk->b    = a + bars * bar_len;
        master   = (uint32_t)(bars * bar_len);
        master_origin = a;
        k->len   = master;
        k->play_from = tk->b;
    }
    looper_hw_unlock();
}

static orion_result_t lp_tempo(int bpm_x10, int beats, int bars, bool ci)
{
    if (any_content() || first_open) return ORION_ERR_BUSY;
    if (bpm_x10 <= 0) { beat_len = 0; bar_len = 0; return ORION_OK; }
    if ((bpm_x10 < 300) || (bpm_x10 > 3000) || (beats < 1) || (beats > 12) || (bars < 0) || (bars > 64))
        return ORION_ERR_ARG;
    beat_len   = (int32_t)(((int64_t)RATE * 600) / bpm_x10);
    beats_bar  = beats;
    bar_len    = beat_len * beats;
    bars_fixed = bars;
    count_in   = ci;
    return ORION_OK;
}

static void lp_click(int mode, int vol)
{
    click_mode = (mode < 0) ? 0 : (mode > 2) ? 2 : mode;
    click_vol  = (vol < 0) ? 0 : (vol > 100) ? 100 : vol;
}

static orion_result_t lp_arm(int track, int thr)
{
    if (!aperto || (track < 0) || (track >= NT)) return ORION_ERR_ARG;
    if ((bar_len > 0) || any_content() || first_open) return ORION_ERR_BUSY;
    looper_hw_lock();
    if (!playing) start_playing(0);
    arm_thr = (thr < 10) ? 10 : (thr > 900) ? 900 : thr;
    armed   = track;
    looper_hw_unlock();
    return ORION_OK;
}

static void lp_stop(bool at_end)
{
    lp_stop_record();
    looper_hw_lock();
    armed = -1;
    if (at_end && playing && (master != 0U))
    {
        const int32_t h = heard_now() - master_origin;
        int32_t       k = floor_div(h, (int32_t)master) + 1;
        stop_at = master_origin + k * (int32_t)master;
    }
    else
    {
        playing = false;
        stop_at = INT32_MAX;
        if (!any_content()) first_open = false;
    }
    looper_hw_unlock();
}

static void env_rebuild(trk_t *k)
{
    memset(k->env, 0, sizeof k->env);
    for (uint32_t i = 0U; i < k->len; i += 64U) env_mark(k, i, k->buf[i]);
}

static orion_result_t lp_merge(int dst, int src)
{
    trk_t *d, *s;
    if ((dst < 0) || (dst >= NT) || (src < 0) || (src >= NT) || (dst == src)) return ORION_ERR_ARG;
    d = &T[dst]; s = &T[src];
    if ((d->len == 0U) || (s->len != d->len) || (s->origin != d->origin)) return ORION_ERR_ARG;
    for (int q = 0; q < 2; q++)
        if (takes[q].on && ((takes[q].track == dst) || (takes[q].track == src))) return ORION_ERR_BUSY;
    /* in blocks, each summed and its source zeroed at once: the mixer, which
       reads both, hears either the two or their sum, never twice */
    for (uint32_t i = 0U; i < d->len; i += MIX_MAX)
    {
        const uint32_t m = (d->len - i > MIX_MAX) ? MIX_MAX : d->len - i;
        const int32_t  gs = s->muted ? 0 : (s->vol * 256) / 100;
        const int32_t  gd = (d->vol > 0) ? d->vol : 1;
        looper_hw_lock();
        for (uint32_t j = 0U; j < m; j++)
        {
            /* the source at its volume, rescaled to the destination's */
            int32_t v = d->buf[i + j] + ((((int32_t)s->buf[i + j] * gs) >> 8) * 100) / gd;
            d->buf[i + j] = (int16_t)((v > 32767) ? 32767 : (v < -32768) ? -32768 : v);
            s->buf[i + j] = 0;
        }
        looper_hw_unlock();
    }
    looper_hw_lock();
    env_rebuild(d);
    clear_track(src);
    looper_hw_unlock();
    return ORION_OK;
}

static void wav_header(uint8_t *h, uint32_t frames)
{
    const uint32_t dati = frames * 2U;
    static const uint8_t base[44] = {
        'R','I','F','F', 0,0,0,0, 'W','A','V','E', 'f','m','t',' ', 16,0,0,0, 1,0, 1,0,
        0x80,0xBB,0,0, 0x00,0x77,0x01,0, 2,0, 16,0, 'd','a','t','a', 0,0,0,0 };
    memcpy(h, base, 44);
    h[4] = (uint8_t)(dati + 36U); h[5] = (uint8_t)((dati + 36U) >> 8); h[6] = (uint8_t)((dati + 36U) >> 16); h[7] = (uint8_t)((dati + 36U) >> 24);
    h[40] = (uint8_t)dati; h[41] = (uint8_t)(dati >> 8); h[42] = (uint8_t)(dati >> 16); h[43] = (uint8_t)(dati >> 24);
}

static orion_result_t lp_save(const char *path)
{
    orion_file_t *f;
    uint8_t       h[44];
    orion_result_t r = ORION_OK;

    if (!aperto || (master == 0U) || (path == NULL) || (ORION_FS.open == NULL)) return ORION_ERR_ARG;
    f = ORION_FS.open(path, ORION_WRITE);
    if (f == NULL) return ORION_ERR_FILE;
    wav_header(h, master);
    if (ORION_FS.write(f, h, 44) != 44) r = ORION_ERR_FILE;
    for (uint32_t i = 0U; (i < master) && (r == ORION_OK); i += MIX_MAX)
    {
        const uint32_t m = (master - i > MIX_MAX) ? MIX_MAX : master - i;
        memset(mixbuf, 0, m * sizeof(int32_t));
        for (int t = 0; t < NT; t++)
        {
            const trk_t *k = &T[t];
            const int32_t g = (k->vol * 256) / 100;
            if ((k->len == 0U) || k->muted || (k->state == ORION_LOOP_RECORDING)) continue;
            /* sample i of the loop, wherever this track starts */
            for (uint32_t j = 0U; j < m; j++)
                mixbuf[j] += (k->buf[wrap((int32_t)(master_origin + (int32_t)(i + j)) - k->origin, k->len)] * g) >> 8;
        }
        for (uint32_t j = 0U; j < m; j++)
            tmp[j] = (int16_t)((mixbuf[j] > 32767) ? 32767 : (mixbuf[j] < -32768) ? -32768 : mixbuf[j]);
        if (ORION_FS.write(f, tmp, (int)(m * 2U)) != (int)(m * 2U)) r = ORION_ERR_FILE;
    }
    if (ORION_FS.close(f) != ORION_OK) r = ORION_ERR_FILE;
    return r;
}

static orion_result_t lp_load(const char *path)
{
    orion_file_t *f;
    uint8_t       h[44];
    uint32_t      frames, got = 0U;
    trk_t        *k = &T[0];

    if (!aperto || (path == NULL) || (ORION_FS.open == NULL)) return ORION_ERR_ARG;
    f = ORION_FS.open(path, ORION_READ);
    if (f == NULL) return ORION_ERR_NOT_FOUND;
    /* only what save() writes: the plain 44-byte header, 48 kHz mono 16 bit */
    if ((ORION_FS.read(f, h, 44) != 44) || (memcmp(h, "RIFF", 4) != 0) || (memcmp(&h[36], "data", 4) != 0) ||
        (h[22] != 1) || (h[24] != 0x80) || (h[25] != 0xBB) || (h[34] != 16))
    {
        (void)ORION_FS.close(f);
        return ORION_ERR_ARG;
    }
    frames = ((uint32_t)h[40] | ((uint32_t)h[41] << 8) | ((uint32_t)h[42] << 16) | ((uint32_t)h[43] << 24)) / 2U;
    if (frames > k->cap) frames = k->cap;
    if (frames < (uint32_t)MIN_LOOP) { (void)ORION_FS.close(f); return ORION_ERR_ARG; }
    lp_stop(false);
    lp_clear(-1);
    while (got < frames)
    {
        const uint32_t m = (frames - got > MIX_MAX) ? MIX_MAX : frames - got;
        if (ORION_FS.read(f, &k->buf[got], (int)(m * 2U)) != (int)(m * 2U)) break;
        got += m;
    }
    (void)ORION_FS.close(f);
    if (got < (uint32_t)MIN_LOOP) return ORION_ERR_FILE;
    looper_hw_lock();
    k->len = got;
    k->origin = 0;
    k->state = ORION_LOOP_PLAYING;
    k->play_from = INT32_MAX;
    master = got;
    master_origin = 0;
    env_rebuild(k);
    looper_hw_unlock();
    return ORION_OK;
}

static void clear_track(int t)
{
    if (pending == t) pending = -1;
    if (armed == t) armed = -1;
    T[t].play_from = INT32_MAX;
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
    if (!any_content()) { master = 0U; playing = false; first_open = false; stop_at = INT32_MAX; }
    looper_hw_unlock();
}

static orion_result_t lp_undo(void)
{
    int t = undo_track;

    if (!aperto || (t < 0)) return ORION_ERR_NOT_FOUND;
    lp_stop_record();
    looper_hw_lock();
    for (int s = 0; s < 2; s++) if (takes[s].on && takes[s].track == t) takes[s].on = false;
    if (undo_first) clear_track(t);       /* a recording or a layer: it goes */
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
    o->bar         = bar_len;
    o->beat        = beat_len;
    o->beats       = beats_bar;
    o->phase       = playing ? heard_now() : 0;
    o->armed       = armed;
    o->stopping    = (stop_at != INT32_MAX);
    if (pending >= 0) { o->recording = pending; o->recorded = 0; }
    /* the take being recorded: a first take whose end is still ahead on the
       grid wins (an overdub already booked for its end has not started) */
    for (int pass = 0; (pass < 2) && (o->recording < 0); pass++)
    {
        for (int s = 0; s < 2; s++)
        {
            const bool first_ahead = takes[s].on && takes[s].first && (takes[s].b != INT32_MAX) && (heard_now() < takes[s].b);
            const bool open_take   = takes[s].on && (takes[s].b == INT32_MAX) && (heard_now() >= takes[s].a - bar_len);
            if ((pass == 0) ? first_ahead : open_take)
            {
                o->recording = takes[s].track;
                o->recorded  = heard_now() - takes[s].a;
                if (o->recorded < 0) o->recorded = 0;
                break;
            }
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
    .tempo       = lp_tempo,
    .click       = lp_click,
    .arm         = lp_arm,
    .stop        = lp_stop,
    .merge       = lp_merge,
    .save        = lp_save,
    .load        = lp_load,
};

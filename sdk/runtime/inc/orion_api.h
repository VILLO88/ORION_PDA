/**
 * @file    orion_api.h
 * @brief   The API of ORION apps.
 *
 * - The app receives a `const orion_api_t *` and links no firmware symbol.
 *   New functions are only ever added at the end of a struct.
 * - No globals, so the emulator can pass its own vtable.
 * - Coordinates in pixels, origin top left, logical screen 536x336.
 * - 1 bit per pixel: ORION_WHITE = 0, ORION_BLACK = 1.
 * - Strings are zero-terminated `const char *`.
 *
 * The firmware owns the main loop and calls the app's update(); the app has
 * no loop of its own. Keep update() around 25 ms, never above ~150 ms. A
 * full screen update takes 75 ms.
 */
#ifndef ORION_API_H
#define ORION_API_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#define ORION_API_VERSION   0x000E00u    /* 0.14.0 gb; 0.13.0 audio.wave_*; 0.12.0 mesh node card, traceroute; 0.11.0 mesh keys, favourites, request_info; 0.10.0 mesh.messages(..., last); 0.9.0 FLAC, music seek; 0.8.0 mesh history and node settings; 0.7.0 gps, video; 0.6.0 music queue, recorder info; 0.5.0 sleep_after, status bar, bitmap; 0.4.0 alarms, looper; 0.3.0 mesh; 0.2.0 gpio, i2c and ble */

#define ORION_SCREEN_W     536
#define ORION_SCREEN_H     336

#define ORION_WHITE        0u
#define ORION_BLACK          1u

/** Result codes. Negative means error, so `if (r < 0)` is enough. */
typedef enum {
    ORION_OK            =  0,
    ORION_ERR_ARG       = -1,
    ORION_ERR_MEMORY   = -2,
    ORION_ERR_FILE      = -3,
    ORION_ERR_NO_SPACE    = -4,
    ORION_ERR_PERMISSION  = -5,
    ORION_ERR_BUSY  = -6,   /* someone else owns the resource */
    ORION_ERR_NOT_FOUND   = -7
} orion_result_t;

/* ==========================================================================
 *  Graphics
 * ==========================================================================
 * The panel is mounted rotated: a vertical strip of the logical screen is a
 * set of whole physical rows. Updating a narrow vertical strip is cheap; a
 * horizontal one costs as much as the whole screen.
 */
typedef struct orion_bitmap orion_bitmap_t;
typedef struct orion_font   orion_font_t;

typedef struct {
    uint8_t  cell_w;      /* glyph width                         */
    uint8_t  cell_h;      /* glyph height                        */
    uint8_t  advance_w;     /* horizontal step between characters  */
    uint8_t  advance_h;     /* step between two lines              */
} orion_font_metrics_t;

typedef struct {
    /* --- drawing --- */
    void (*clear)(uint8_t color);
    void (*pixel)(int x, int y, uint8_t color);
    void (*line)(int x0, int y0, int x1, int y1, uint8_t color);
    void (*rect)(int x, int y, int w, int h, uint8_t color);
    void (*fill_rect)(int x, int y, int w, int h, uint8_t color);

    /**
     * @brief Pattern used by fill_rect() instead of the colour.
     * @param pat 8 bytes (an 8x8 tile, 1 = white), or NULL for solid colour.
     *
     * Patterns are the greys of a 1-bit screen. They are anchored to the
     * screen, not to the shape. A fine checkerboard that scrolls by one
     * pixel flickers: scroll by two.
     */
    void (*set_pattern)(const uint8_t *pat);

    /* --- text --- */
    /** System font: 0 = 5x7, 1 = 8x8, 2 = 6x12. */
    const orion_font_t *(*system_font)(int n);
    void (*set_font)(const orion_font_t *f);
    void (*font_metrics)(const orion_font_t *f, orion_font_metrics_t *out);

    /** `scale` multiplies the glyph pixels. */
    void (*text)(int x, int y, const char *s, uint8_t color, int scale);
    int  (*text_width)(const char *s, int scale);

    /* --- images --- */
    orion_bitmap_t *(*bitmap_load)(const char *path);
    void            (*bitmap_free)(orion_bitmap_t *b);
    void            (*bitmap_draw)(int x, int y, const orion_bitmap_t *b);
    void            (*bitmap_size)(const orion_bitmap_t *b, int *w, int *h);

    /* --- to the screen --- */
    /** Sends the frame to the screen over DMA, without waiting.
     *  @return false if refused because the previous transfer is still
     *          running. Do not ignore it. */
    bool (*present)(void);
    /** Sends only the vertical strip that contains the rectangle (y and h
     *  are ignored). The way to go faster than ~13 full frames a second. */
    bool (*present_area)(int x, int y, int w, int h);

    /** Clipping rectangle for everything drawn from now on. */
    void (*set_clip)(int x, int y, int w, int h);
    void (*clear_clip)(void);

    /* since 0.5.0 */
    /**
     * @brief Draws a 1-bit picture held in memory: rows of ceil(w/8) bytes,
     *        most significant bit on the left.
     * @param len  bytes in `data`; fewer than ceil(w/8) x h draws nothing
     * @param mode ORION_BLIT_INK: 1 = black, 0 = left as it is;
     *             ORION_BLIT_OPAQUE: 1 = black, 0 = white;
     *             ORION_BLIT_PANEL: 1 = white, 0 = black (the panel's and the
     *             Companion's convention: .pdar images, .obm files)
     */
    void (*blit)(int x, int y, int w, int h, const uint8_t *data, size_t len,
                 int mode);
} orion_gfx_t;

#define ORION_BLIT_INK     0
#define ORION_BLIT_OPAQUE  1
#define ORION_BLIT_PANEL   2

/* ==========================================================================
 *  Input
 * ==========================================================================
 * Events, kept in a 32-event queue, so fast typing between two frames is not
 * lost. update() should drain it.
 */
typedef enum {
    ORION_KEY_DOWN = 0,
    ORION_KEY_UP,
} orion_event_kind_t;

/* keys without a character; the others arrive in `ch` */
enum {
    ORION_K_NONE = 0,
    ORION_K_ESC = 0xA0, ORION_K_ENTER, ORION_K_DEL, ORION_K_BACK,
    ORION_K_UP, ORION_K_DOWN, ORION_K_LEFT, ORION_K_RIGHT,
    ORION_K_MENU, ORION_K_SAVE, ORION_K_SEARCH,
    ORION_K_PLAY, ORION_K_NEXT, ORION_K_PREV,
    ORION_K_VOL_UP, ORION_K_VOL_DOWN, ORION_K_MUTE,
    ORION_K_SHIFT, ORION_K_FN
};

typedef struct {
    orion_event_kind_t kind;
    uint8_t  key;        /* one of ORION_K_*, or 0 if it is a character  */
    uint8_t  ch;    /* ASCII, or 0x80..0x87 (accents, £, €)          */
    bool     shift;
    bool     fn;
    uint32_t ms;           /* when it happened, in ms                       */
} orion_event_t;

typedef struct {
    /** @return false when the queue is empty. */
    bool (*read)(orion_event_t *out);
    /** Current state of a key, for polling. */
    bool (*is_down)(uint8_t key);
} orion_input_t;

/* ==========================================================================
 *  Files
 * ==========================================================================
 * Paths are relative to two roots:
 *   data/    the app's own folder, read and write;
 *   shared/  the whole microSD (music, notes, books, recordings).
 * Absolute paths and `..` are refused. This protects against mistakes, it
 * is not a security boundary.
 */
typedef struct orion_file orion_file_t;

typedef enum {
    ORION_READ  = 0,
    ORION_WRITE = 1,      /* truncates if it exists, creates if not */
    ORION_APPEND = 2
} orion_mode_t;

/** A folder entry, with size and date so a listing needs no extra
 *  card accesses. */
typedef struct {
    const char *name;      /**< valid until the next call           */
    bool        is_dir;
    int         size;
    uint32_t    modified;  /**< seconds since 1/1/2000, 0 if unknown */
} orion_entry_t;

typedef struct {
    orion_file_t *(*open)(const char *path, orion_mode_t mode);
    int           (*read)(orion_file_t *f, void *buf, int n);
    int           (*write)(orion_file_t *f, const void *buf, int n);
    orion_result_t   (*close)(orion_file_t *f);
    orion_result_t   (*remove)(const char *path);
    orion_result_t   (*rename)(const char *da, const char *a);
    bool          (*exists)(const char *path);
    int           (*size)(const char *path);

    /** `i` from 0 up; false at the end of the folder. */
    bool (*list)(const char *dir, int i, orion_entry_t *out);

    orion_result_t (*make_dir)(const char *path);

    int         (*read_all)(const char *path, void *buf, int n);
    orion_result_t (*write_all)(const char *path, const void *buf, int n);

    /** Free bytes on the card: check before writing something large. */
    int64_t (*free_space)(void);

    /* since 0.3.0: check `version` before using them */
    /** Moves the read/write position to `pos` bytes from the start.
     *  @return ORION_OK, ORION_ERR_ARG on a closed handle,
     *          ORION_ERR_FILE if the card refuses. */
    orion_result_t (*seek)(orion_file_t *f, uint32_t pos);
    /** The current position, or 0 on a closed handle. */
    uint32_t       (*tell)(orion_file_t *f);
} orion_fs_t;

/* ==========================================================================
 *  App preferences
 * ==========================================================================
 * Key-value pairs that survive power-off, stored in the app's data/ folder.
 */
typedef struct {
    int  (*get_int)(const char *key, int fallback);
    void (*set_int)(const char *key, int value);
    int  (*get_str)(const char *key, char *buf, int n, const char *fallback);
    void (*set_str)(const char *key, const char *value);
} orion_pref_t;

/* ==========================================================================
 *  Audio
 * ==========================================================================
 * The audio chain has one owner at a time. If it is busy the functions
 * return ORION_ERR_BUSY: tell the user.
 */
/* Waves made of the app's own samples, played as notes (since 0.13.0). */
#define ORION_WAVE_MAX     16        /* waves at once                         */
#define ORION_WAVE_VOICES   8        /* notes at once                         */
#define ORION_WAVE_FRAMES  240000    /* the longest wave: 5 s at 48 kHz       */
typedef struct {
    float freq;          /* Hz, the wave being one cycle; 0 = use `pitch`     */
    float pitch;         /* times its own rate, 1 = as made                   */
    int   volume;        /* 0..255; wave_set: -1 = as it is                   */
    int   attack_ms;     /* wave_play: from silence to the volume             */
    int   release_ms;    /* wave_set: to silence in this time and stop, -1 = no */
} orion_wave_note_t;

typedef struct {
    orion_result_t (*play_file)(const char *path);   /* WAV or MP3, up to 48 kHz */
    orion_result_t (*stop)(void);
    bool        (*is_playing)(void);
    orion_result_t (*set_volume)(int db);                 /* -95..0 dB */

    /** 16-bit PCM generated by the app. `fill` is called from an interrupt:
     *  nothing slow and no I/O inside it. */
    orion_result_t (*generate)(int freq_hz, bool stereo,
                          void (*fill)(int16_t *buf, int frame, void *ctx),
                          void *ctx);

    /** Position and length of the current track, in ms. */
    int (*position_ms)(void);
    int (*duration_ms)(void);
    orion_result_t (*seek_ms)(int ms);

    /** True if the output is a Bluetooth device instead of the jack. */
    bool (*is_bluetooth)(void);

    /* ----------------------------------------------------------------------
     * Short sounds
     * ----------------------------------------------------------------------
     * Mixed in the last stage before the output, so they play with or
     * without music, up to four at once. WAV 48 kHz 16 bit, mono or stereo,
     * at most 5 seconds; tools/sound.py converts. One second of sound uses
     * 192 kB of the app's memory.
     */

    /** Loads a short WAV. Returns its id, or -1. */
    int  (*sfx_load)(const char *path);

    /** Frees it; voices playing it stop. */
    void (*sfx_free)(int id);

    /** Plays it, `vol` 0..255. With four voices busy, the one closest to
     *  its end is replaced. */
    bool (*sfx_play)(int id, int vol);

    /** Stops all voices; the sounds stay loaded. */
    void (*sfx_stop)(void);

    /* MP3 decoding and the codec belong to the firmware. The codec runs at
       48 kHz: lower rates are resampled, higher ones refused. */

    /* ---- waves (since 0.13.0) ---- */
    /** A wave of `frames` mono samples at 1000..48000 Hz, to be written at
     *  `*pcm` before playing it. `loop`: it goes round until it is stopped.
     *  Returns its id, or -1. */
    int  (*wave_new)(int frames, int rate_hz, bool loop, int16_t **pcm);
    void (*wave_free)(int id);
    /** Starts a note; returns its handle, or 0. With eight sounding, one
     *  already let go is replaced, or the oldest. */
    int  (*wave_play)(int id, const orion_wave_note_t *note);
    /** Changes a note that is sounding. False if it is over. */
    bool (*wave_set)(int voice, const orion_wave_note_t *note);
    /** Stops a note in 5 ms; 0 = all of them. */
    void (*wave_stop)(int voice);
} orion_audio_t;

/* ==========================================================================
 *  System
 * ========================================================================== */
/** An alarm of an app (since 0.4.0). Local time, like the clock. */
typedef struct {
    char id[32];           /**< the app's name for it                    */
    int  year, month, day, hour, minute;
    char title[48];        /**< what the alarm screen shows              */
} orion_alarm_t;

typedef struct {
    uint32_t (*ms)(void);              /* since power-on                     */
    void     (*date_time)(int *anno, int *mese, int *giorno,
                         int *ora, int *min, int *sec);
    int      (*battery)(void);        /* 0..100, -1 if unknown             */
    bool     (*is_charging)(void);
    const char *(*version)(void);     /* firmware version                  */

    /** Closes the app and returns to the launcher. Does not return. */
    void (*exit)(void);

    /** Closes this app and starts another, passing `arg` (or NULL). Does
     *  not return. */
    void (*launch)(const char *app_id, const char *arg);

    /** The `arg` this app was launched with, or NULL. */
    const char *(*argument)(void);

    /** Shows or hides the system status bar. */
    void (*status_bar)(bool show);

    /** The area the app can draw in, below the status bar. */
    void (*content_area)(int *x, int *y, int *w, int *h);

    /** Writes a line to the USB console (the terminal in the emulator). */
    void (*log)(const char *fmt, ...);

    /**
     * @brief How many times a second update() is called.
     * @param fps 1..60, or 0 = as often as possible (the default).
     *
     * A ceiling: if update() takes longer, frames get longer. The time left
     * over goes to the firmware's own work (audio, recording, panel).
     */
    void (*set_fps)(int fps);

    /** How many times a second update() actually runs. */
    int  (*fps)(void);

    /* since 0.4.0: check `version` before using them */
    /**
     * @brief Programs an alarm: at that minute the device rings and shows
     *        `title`, as for a calendar reminder, also when switched off.
     * @param id names the alarm inside this app; the same id again moves
     *        it. At most 31 bytes, and 32 alarms per app.
     * @return ORION_OK; ORION_ERR_ARG for a date that does not exist or is
     *         not in the future; ORION_ERR_NO_SPACE with 32 alarms already;
     *         ORION_ERR_FILE if the card refuses.
     */
    orion_result_t (*alarm_set)(const char *id, int year, int month, int day,
                                int hour, int minute, const char *title);
    /** Removes an alarm of this app; NULL removes all of them.
     *  @return ORION_OK, also when there was nothing to remove. */
    orion_result_t (*alarm_clear)(const char *id);
    /** This app's alarms, `i` from 0 up; false at the end. Those already
     *  rung or past are not listed. */
    bool (*alarm_get)(int i, orion_alarm_t *out);

    /* since 0.5.0 */
    /**
     * @brief Lets the device sleep (Stop 2, ~2 mA) while this app is open.
     * @param ms after this long without keys and without a present(), the
     *        firmware sleeps a second at a time; update() runs at each
     *        wake-up and a key wakes at once. 0 (the default) = never.
     *
     * For apps that only wait for the user: a reader, a list. Not for an app
     * that animates: its presents keep the timer from running out anyway.
     */
    void (*sleep_after)(int ms);
} orion_sys_t;

/* ==========================================================================
 *  Microphone and recording
 * ==========================================================================
 * Two sources: the internal microphone and the headset's. Asking for the
 * headset when none is plugged in returns ORION_ERR_NOT_FOUND.
 * rec_file() writes a WAV; level() returns a ready-made level; read_pcm()
 * gives the samples in blocks at the rate chosen with listen().
 */
typedef enum {
    ORION_MIC_INTERNAL = 0,
    ORION_MIC_HEADSET  = 1
} orion_mic_src_t;

/** rec_info(): a recording goes on after the app closes, so an app opened
 *  later must be able to find out about it. */
typedef struct {
    bool        recording;
    int         elapsed_ms;
    int         peak;          /* 0..32767, the last sixth of a second     */
    int         lost;          /* buffer halves lost (167 ms holes): must be 0 */
    int         clipped;       /* samples clipped by the sensitivity       */
    int         gain;          /* sensitivity 0..4                         */
    int         source;        /* orion_mic_src_t                          */
    bool        headset;       /* a headset with a microphone is plugged in */
    const char *file;          /* name only, "REC004.WAV"                  */
    const char *status;        /* the firmware's words: "recording", errors */
    int         errors;        /* microSD writes that failed: the file holds nothing */
} orion_rec_info_t;

typedef struct {
    /** Records a 48 kHz mono WAV file. */
    orion_result_t (*rec_file)(const char *path, orion_mic_src_t src);
    orion_result_t (*rec_stop)(void);
    bool           (*is_recording)(void);
    int            (*rec_seconds)(void);

    /** Sensitivity 0..4. */
    orion_result_t (*set_gain)(int step);

    /** Starts listening without writing a file, at `rate_hz` samples per
     *  second. The rate must be 48000 divided by an integer (48000, 24000,
     *  16000, 12000, 9600, 8000, ...); others return ORION_ERR_ARG. The
     *  firmware averages the samples it merges, a simple low-pass filter. */
    orion_result_t (*listen)(orion_mic_src_t src, int rate_hz);
    orion_result_t (*listen_stop)(void);
    int            (*rate)(void);   /**< the rate actually in use */

    /** Input level 0..1000. */
    int (*level)(void);

    /** Samples at the listen() rate, in blocks.
     *  @return frames stored, 0 if none were ready. */
    int (*read_pcm)(int16_t *buf, int frames);

    /* since 0.6.0 */
    /** Records with the system's name, /records/RECnnn.WAV, as the firmware
     *  recorder and the quick menu do. */
    orion_result_t (*rec_auto)(orion_mic_src_t src);
    /** Everything about the recording in progress (or the last one). */
    void (*rec_info)(orion_rec_info_t *out);
} orion_mic_t;

/* ==========================================================================
 *  Memory
 * ==========================================================================
 * For large contiguous blocks (an image, an audio buffer, a table). PSRAM is
 * fast in blocks (30 MB/s with memcpy) and slow for scattered reads (488 ns
 * each); data read at random belongs in the small internal SRAM, so alloc()
 * tells where the block went.
 */
typedef enum {
    ORION_MEM_ANY  = 0,   /* usually PSRAM                      */
    ORION_MEM_FAST = 1    /* internal SRAM, small              */
} orion_mem_kind_t;

typedef struct {
    void  *(*alloc)(int bytes, orion_mem_kind_t kind);
    void   (*free)(void *p);
    bool   (*is_fast)(const void *p);   /**< true = SRAM, false = PSRAM */

    /** Free space, largest block. */
    int    (*free_fast)(void);
    int    (*free_large)(void);
} orion_mem_t;

/* ==========================================================================
 *  Maths
 * ==========================================================================
 * The FPU has square root but no trigonometry. The CORDIC coprocessor does
 * sine and cosine together in a few cycles; the conversions it needs (q1.31,
 * angle / pi) are done here.
 */
typedef struct {
    /** Sine and cosine of an angle in radians, any value (wrapped into
     *  [-pi, pi]). */
    void  (*sincos)(float rad, float *sin, float *cos);

    /** The angle of a vector, like atan2(y, x). */
    float (*atan2)(float y, float x);

    /** sqrt(dx*dx + dy*dy), with the FPU's VSQRT instruction. */
    float (*dist)(float dx, float dy);
} orion_math_t;

/* ==========================================================================
 *  Dialogs
 * ==========================================================================
 * Drawn by the firmware, so they look the same in every app. The call opens
 * the dialog and returns; the answer arrives in the callback. While a dialog
 * is open the app gets no update(). In Lua a coroutine makes them look
 * blocking.
 */
typedef void (*orion_text_cb_t)(const char *testo, void *ctx);  /* NULL = cancelled */
typedef void (*orion_yesno_cb_t)(bool yes, void *ctx);
typedef void (*orion_choice_cb_t)(int index, void *ctx);        /* <0 = cancelled */

typedef struct {
    void (*confirm)(const char *question, orion_yesno_cb_t cb, void *ctx);
    void (*ask_text)(const char *title, const char *initial,
                         orion_text_cb_t cb, void *ctx);
    void (*choose)(const char *title, const char *const *items, int n,
                   orion_choice_cb_t cb, void *ctx);

    /** A message that closes by itself after a few seconds. */
    void (*notice)(const char *testo);
} orion_ui_t;


/* ==========================================================================
 *  Serial port on J4
 * ==========================================================================
 * USART1 on the expansion connector (pin numbers per board revision in
 * the reference at orionpda.org/sdk).
 *
 * open() powers +3V3_EXT (shared with gpio and i2c) first, then enables the
 * pins: a pin driven into an unpowered module would feed it through its
 * protection diode. close() does the reverse, and the firmware calls it when
 * the app exits.
 *
 * Reception is buffered (4 KB, by interrupt): reading once per update()
 * loses nothing while a frame stays under ~350 ms at 115200 baud. Dropped
 * bytes are counted by lost(). write() blocks until sent: 512 bytes at
 * 115200 take 44 ms.
 */
typedef struct {
    /** @param baud 1200..921600. @return ORION_ERR_BUSY if already open. */
    orion_result_t (*open)(int baud);
    void           (*close)(void);
    bool           (*is_open)(void);
    /** @return bytes written, <0 on error. */
    int            (*write)(const void *buf, int n);
    /** Never waits. @return bytes copied, 0 if nothing arrived. */
    int            (*read)(void *buf, int n);
    int            (*available)(void);
    /** Bytes dropped because the buffer was full, since open(). */
    int            (*lost)(void);
} orion_serial_t;

/* ==========================================================================
 *  GPIO on J4
 * ==========================================================================
 * The four free lines, numbered 1..4 by signal name (EXT_GPIO1..4), which
 * does not change between board revisions. +3V3_EXT comes up with the first
 * pin in use. Outputs start low. 3.3 V logic, a few mA per pin. Timing is
 * the app's frame rate: not for bit-banging protocols.
 */
typedef enum {
    ORION_GPIO_OFF         = 0,  /* parked, draws nothing             */
    ORION_GPIO_IN          = 1,
    ORION_GPIO_IN_PULLUP   = 2,  /* internal, ~40 kOhm                */
    ORION_GPIO_IN_PULLDOWN = 3,
    ORION_GPIO_OUT         = 4,  /* push-pull, starts low             */
    ORION_GPIO_OUT_OD      = 5   /* open drain: low or released       */
} orion_gpio_mode_t;

#define ORION_GPIO_PINS 4

typedef struct {
    /** @param pin 1..ORION_GPIO_PINS.
     *  @return ORION_ERR_PERMISSION if the supply did not come up. */
    orion_result_t (*mode)(int pin, orion_gpio_mode_t m);
    /** @return ORION_ERR_PERMISSION if the pin is not an output. */
    orion_result_t (*write)(int pin, bool high);
    /** Pin level, 0 or 1; <0 for a bad or parked pin. */
    int            (*read)(int pin);
    /** All pins off. The firmware calls it when the app exits. */
    void           (*close)(void);
} orion_gpio_t;

/* ==========================================================================
 *  I2C on J4
 * ==========================================================================
 * I2C4, master only, 7-bit addresses, 2.2 kOhm pull-ups on the board. Each
 * call is a complete transaction and blocks: 16 bytes at 100 kHz take
 * ~1.6 ms, nothing waits more than ~25 ms. No answer = ORION_ERR_NOT_FOUND.
 */
typedef struct {
    /** @param khz 10, 100 or 400. Powers +3V3_EXT.
     *  @return ORION_ERR_BUSY if already open, ORION_ERR_ARG on speed. */
    orion_result_t (*open)(int khz);
    void           (*close)(void);
    bool           (*is_open)(void);
    /** @return bytes written, or <0: NOT_FOUND = no ACK, FILE = bus error. */
    int            (*write)(int addr, const void *buf, int n);
    /** @return bytes read, or <0 as above. */
    int            (*read)(int addr, void *buf, int n);
    /** Write then read with a repeated start: the usual register read.
     *  @return bytes read, or <0. */
    int            (*write_read)(int addr, const void *w, int wn,
                                 void *r, int rn);
    /** true if a device ACKs `addr`. */
    bool           (*probe)(int addr);
} orion_i2c_t;

/* ==========================================================================
 *  Bluetooth data
 * ==========================================================================
 * A phone or PC connects to ORION over BLE (Feasycom transparent service
 * 0xFFF0, write 0xFFF2, notify 0xFFF1) or classic SPP, then the two exchange
 * text messages. Each send() is one notification, each write from the other
 * side one receive(). CR, LF and NUL are not allowed; send binary data as
 * base64 or hex. Up to 492 bytes, but a write longer than the link MTU is
 * cut on the phone side: 180 bytes is safe (macOS negotiates 185).
 * While an app holds the channel the Companion cannot transfer files.
 */
#define ORION_BLE_MSG_MAX 492

typedef struct {
    /** Powers the module if needed and routes incoming messages to the app.
     *  @return ORION_ERR_BUSY if a Companion transfer is running,
     *          ORION_ERR_NOT_FOUND if the module does not answer. */
    orion_result_t (*open)(void);
    /** Releases the channel; powers the module off only if open() powered
     *  it and no speaker is connected. */
    void           (*close)(void);
    bool           (*is_open)(void);
    /** A phone or PC is connected. */
    bool           (*is_connected)(void);
    /** Sends one message. @return n; ORION_ERR_ARG on CR/LF/NUL or size,
     *  ORION_ERR_NOT_FOUND if nobody is connected. */
    int            (*send)(const void *buf, int n);
    /** The oldest message, at most `max` bytes (the rest is dropped).
     *  @return its length, 0 if none. */
    int            (*receive)(void *buf, int max);
    /** Messages dropped because the 4 KB queue was full. */
    int            (*lost)(void);
    /** The name the module advertises. */
    const char    *(*name)(void);
} orion_ble_t;

/* ==========================================================================
 *  LoRa radio (Meshtastic)
 * ==========================================================================
 * On boards with a RAK4630 module running the official Meshtastic firmware.
 * The radio belongs to the system: a service is the node's only client, and
 * an app uses the radio through it. present() is false on units without the
 * module.
 *
 * An app receives only what arrives while it uses the radio: the queue
 * opens at the first call of on(), send() or receive() and closes with the
 * app. Texts are UTF-8 as the node delivers them. The queue holds 8 events;
 * when it is full the newest is dropped and lost() counts it.
 * Leaving the app switches the radio off only if on() switched it on.
 */
#define ORION_MESH_TEXT_MAX  233          /* bytes of UTF-8 per message      */
#define ORION_MESH_BROADCAST 0xFFFFFFFFu  /* `to` for a channel message      */

typedef enum {
    ORION_MESH_OFF = 0,
    ORION_MESH_CONNECTING,                /* powered, reading the node's setup */
    ORION_MESH_READY,
    ORION_MESH_NO_ANSWER                  /* powered, the node does not answer */
} orion_mesh_state_t;

typedef struct {
    uint32_t num;
    char     long_name[40];               /* UTF-8                          */
    char     short_name[8];
    float    snr;                         /* dB, valid if snr_ok            */
    bool     snr_ok;
    uint32_t last_heard;                  /* UTC seconds, 0 = unknown       */
    int      hops;                        /* -1 = unknown                   */
    int      battery;                     /* 0..100, 101 = powered, -1 = unknown */
    /* since 0.8.0 */
    int      heard_s;                     /* seconds since heard, -1 = unknown */
    bool     pos_ok;
    int32_t  lat_e7, lon_e7;              /* 1e-7 degrees, if pos_ok        */
    int      pos_age_s;                   /* -1 = unknown                   */
    int      pos_err_m;                   /* rounding of a public position, 0 = exact */
    /* since 0.11.0: whether a direct message can go. Meshtastic 2.5+
       ciphers it with the recipient's public key, and our node refuses it
       at once (error 39) when it does not hold that key. */
    bool     key;                         /* our node holds its public key  */
    bool     mqtt;                        /* heard through the internet     */
    bool     no_dm;                       /* it takes no messages (routers) */
    bool     favorite;                    /* favourite in our node: never evicted */
    /* since 0.12.0, for a node card */
    int      hw_model;                    /* Meshtastic HardwareModel, -1 = unknown */
    int      role;                        /* Config.DeviceConfig.Role, -1 = unknown */
    int      voltage_mv;                  /* 0 = unknown                    */
    int      ch_util_x10;                 /* channel use it sees, 0.1 %; -1 = unknown */
    int      air_util_x10;                /* its own airtime, last hour, 0.1 %; -1 = unknown */
    int      uptime_s;                    /* since it booted, now; -1 = unknown */
} orion_mesh_node_t;

/** The last traceroute (since 0.12.0). `towards` are the relays from us to
 *  `to`, `back` those from `to` to us; 0xFFFFFFFF = a relay that did not say
 *  who it is. snr_towards[i] is how hop i heard the one before (one more
 *  than the relays: the last is `to`); snr_back the same, the last being
 *  us. SNR in dB x4, -128 = unknown. */
#define ORION_MESH_TRACE_MAX 8
typedef struct {
    uint32_t to;
    int      state;                       /* 0 none, 1 waiting, 2 done, 3 failed */
    int      error;                       /* failed: routing error, 0 = no answer */
    int      age_s;                       /* since it was sent              */
    int      n_towards, n_back, n_snr_towards, n_snr_back;
    uint32_t towards[ORION_MESH_TRACE_MAX], back[ORION_MESH_TRACE_MAX];
    int8_t   snr_towards[ORION_MESH_TRACE_MAX + 1], snr_back[ORION_MESH_TRACE_MAX + 1];
} orion_mesh_trace_t;

/** A message of the history the service keeps in RAM (since 0.8.0): the
 *  last 64 of all conversations together, reloaded from the microSD when
 *  the radio turns on. 0 is the oldest. */
typedef struct {
    uint32_t from, to, id;
    int      channel;
    bool     outgoing;                    /* we sent it                     */
    bool     read;
    int      delivery;                    /* outgoing: orion_mesh_delivery_t */
    int      error;                       /* routing error when FAILED      */
    uint32_t utc;                         /* node's time, 0 = unknown       */
    uint32_t age_s;                       /* since ORION stored it          */
    float    snr;
    bool     snr_ok;
    char     text[ORION_MESH_TEXT_MAX * 2 + 1];   /* UTF-8                */
} orion_mesh_msg_t;

/** Our node's settings, as it sent them at the last connection. */
typedef struct {
    bool known;                           /* LoRa config received           */
    char region[16];                      /* "EU_868"; "UNSET" = lost config */
    char preset[20];                      /* "LONG_FAST"                    */
    bool region_unset;                    /* it neither sends nor receives  */
    int  hop;                             /* 1..7                           */
    bool tx;
    bool ble_known, ble_on;               /* the node's Bluetooth           */
    char firmware[24];                    /* "" until the node says         */
} orion_mesh_radio_t;

typedef enum {
    ORION_MESH_EV_TEXT = 1,               /* a message for us or a channel  */
    ORION_MESH_EV_ACK,                    /* news about a message we sent   */
    ORION_MESH_EV_NODE                    /* a node was heard or updated    */
} orion_mesh_ev_type_t;

typedef enum {
    ORION_MESH_SENT = 0,                  /* handed to the node             */
    ORION_MESH_RELAYED,                   /* a neighbour repeated it        */
    ORION_MESH_DELIVERED,                 /* the recipient confirmed        */
    ORION_MESH_FAILED
} orion_mesh_delivery_t;

typedef struct {
    int      type;                        /* orion_mesh_ev_type_t           */
    uint32_t from, to;                    /* TEXT; NODE: `from` is the node */
    uint32_t id;                          /* TEXT and ACK                   */
    int      channel;
    int      delivery;                    /* ACK: orion_mesh_delivery_t     */
    float    snr;
    bool     snr_ok;
    char     text[ORION_MESH_TEXT_MAX + 1];   /* TEXT, UTF-8              */
} orion_mesh_event_t;

/** Where the node's GPS says we are (the GPS is wired to the RAK, ORION
 *  asks the node). */
typedef struct {
    int32_t  lat_e7, lon_e7;              /* 1e-7 degrees                   */
    int32_t  alt;                         /* metres, valid if alt_ok        */
    bool     alt_ok;
    int      source;                      /* 1 fixed, 2 GPS, 3 external, 0 unknown */
    uint32_t age_s;                       /* seconds since ORION read it    */
    int      sats;                        /* -1 = unknown                   */
    int      hdop_x100;                   /* -1 = unknown                   */
    int32_t  fix_age_s;                   /* seconds since the GPS fix, on the
                                             node's clock; -1 = unknown. The
                                             node keeps its last position
                                             across reboots: this says if it
                                             is still where we are */
} orion_mesh_position_t;

typedef struct {
    bool           (*present)(void);
    int            (*state)(void);        /* orion_mesh_state_t             */
    /** Switches the radio on if it is off. BLOCKS about 3 s while the node
     *  boots. @return ORION_ERR_NOT_FOUND without the module. */
    orion_result_t (*on)(void);
    /** Our own node. @return false until the node has said who it is. */
    bool           (*me)(orion_mesh_node_t *out);
    int            (*node_count)(void);
    bool           (*node)(int i, orion_mesh_node_t *out);
    /** Name of channel `i` (0..7), or NULL if the channel is not in use. */
    const char    *(*channel)(int i);
    /** Sends `n` bytes of UTF-8 to a node, or to ORION_MESH_BROADCAST on
     *  `channel`. `ack` asks the recipient to confirm (direct messages).
     *  @return ORION_OK and the packet id in `*id`;
     *          ORION_ERR_ARG empty or over ORION_MESH_TEXT_MAX,
     *          ORION_ERR_BUSY less than 2 s after the last text,
     *          ORION_ERR_NOT_FOUND radio not ready,
     *          ORION_ERR_FILE the node did not take it. */
    orion_result_t (*send)(const char *utf8, int n, uint32_t to, int channel,
                           bool ack, uint32_t *id);
    /** The oldest event. @return false if none. */
    bool           (*receive)(orion_mesh_event_t *out);
    int            (*lost)(void);
    /** Called by the system when the app closes. */
    void           (*close)(void);
    /** Our position from the node's GPS. Calling it keeps ORION asking the
     *  node every 30 s, for 2 s after the last call: call it every frame
     *  while you need it. @return false with the radio off or no fix yet. */
    bool           (*position)(orion_mesh_position_t *out);
    /** Leave the radio on when the app closes. Without it, a radio the app
     *  switched on with on() is shut down at close, which takes ~15 s (the
     *  node saves to flash first). A radio the user switched on is never
     *  touched either way. */
    void           (*keep_on)(void);

    /* since 0.8.0: what the Mesh app needs */
    /** Orderly shutdown: the node saves to flash first. BLOCKS ~10 s. */
    void           (*off)(void);
    /** Bumps when anything shown changes (state, node, message, delivery). */
    uint32_t       (*changed)(void);
    int            (*msg_count)(void);
    bool           (*msg)(int i, orion_mesh_msg_t *out);
    /** Unread in a conversation (to = a node, or BROADCAST + channel);
     *  to = 0: in all of them. */
    int            (*unread)(uint32_t to, int channel);
    void           (*mark_read)(uint32_t to, int channel);
    bool           (*radio)(orion_mesh_radio_t *out);
    /** The node saves and may reboot (~10 s connecting). false = not ready,
     *  settings not read yet, or the write failed. */
    bool           (*set_hop)(int hop);
    bool           (*set_bluetooth)(bool on);
    /** The beep on a message (a system setting). set < 0 reads it. */
    bool           (*sound)(int set);

    /* since 0.11.0 */
    /** Sends our node's info to `to` and asks for its own: how two nodes
     *  get each other's keys. false = not ready. */
    bool           (*request_info)(uint32_t to);
    /** Favourite or not, in our node. false = not ready or not sent. */
    bool           (*favorite)(uint32_t num, bool on);

    /* since 0.12.0 */
    /** Asks `to` for the route both ways. 0 sent, 1 not ready, 2 too soon
     *  (one every 30 s: the firmware turns faster ones down), 3 error. */
    int            (*traceroute)(uint32_t to);
    /** The last traceroute. false = none since the radio went on. */
    bool           (*trace)(orion_mesh_trace_t *out);
} orion_mesh_t;

/* ==========================================================================
 *  Looper (since 0.4.0)
 * ==========================================================================
 * A loop station: four tracks recorded from a microphone, played in a loop
 * together. The first track recorded sets the length of the loop; the
 * others last that long or a whole multiple of it. Recording on a track
 * that has content adds to it (overdub). The engine runs in the firmware,
 * at 48 kHz mono 16 bit, with the tracks in the large memory: Lua only
 * sends commands and draws.
 */
#define ORION_LOOP_TRACKS  4
#define ORION_LOOP_WAVE    32

typedef enum {
    ORION_LOOP_EMPTY = 0,
    ORION_LOOP_RECORDING,      /* first take, not playing yet            */
    ORION_LOOP_PLAYING,
    ORION_LOOP_OVERDUB         /* playing, and what comes in is added    */
} orion_loop_state_t;

typedef struct {
    int     state;             /* orion_loop_state_t                     */
    int     length;            /* frames, 0 when empty                   */
    int     volume;            /* 0..100                                 */
    bool    muted;
    int     level;             /* 0..1000, peak of what it is playing    */
    uint8_t wave[ORION_LOOP_WAVE];   /* envelope over its length, 0..255 */
} orion_loop_track_t;

typedef struct {
    bool    open;
    bool    playing;
    int     rate;              /* 48000                                  */
    int     master;            /* frames of the loop, 0 before the first */
    int     position;          /* frames into the loop                   */
    int     elapsed;           /* frames since the loop's first start, for
                                  tracks two or four loops long          */
    int     recording;         /* track being recorded, -1 none          */
    int     recorded;          /* frames of the take so far              */
    int     max_frames;        /* longest a track can be                 */
    int     input_level;       /* 0..1000                                */
    int     output;            /* 0 headphones, 1 speaker, 2 Bluetooth   */
    int     latency;           /* frames of compensation                 */
    orion_loop_track_t track[ORION_LOOP_TRACKS];
    /* since the looper 2 (3/12/2026) */
    int     bar;               /* frames per bar, 0 = free time            */
    int     beat;              /* frames per beat, 0 = free time           */
    int     beats;             /* beats per bar                            */
    int     phase;             /* the phase being heard: negative during the
                                  count-in, beats at multiples of `beat`   */
    int     armed;             /* track waiting for sound (auto rec), -1   */
    bool    stopping;          /* stop asked at the end of the loop        */
} orion_loop_status_t;

typedef struct {
    /** Takes the microphone and the output, and `seconds` per track of
     *  large memory (x4: the four tracks; since 3/12/2026 no undo copy).
     *  @return ORION_OK, ORION_ERR_MEMORY, ORION_ERR_BUSY (the microphone
     *          or the audio is in use). */
    orion_result_t (*open)(orion_mic_src_t src, int seconds);
    void (*close)(void);
    /** Starts a take on `track`: a recording on an empty track, an overdub
     *  on one with content. Starts the loop if it was stopped. */
    orion_result_t (*record)(int track);
    /** Ends the take. The first one sets the length of the loop. */
    void (*stop_record)(void);
    /** Plays or stops the loop; playing restarts from its beginning. */
    void (*play)(bool on);
    void (*volume)(int track, int volume);       /* 0..100 */
    void (*mute)(int track, bool muted);
    /** Takes back the last take: an overdub is undone, a recording
     *  cleared. @return ORION_ERR_NOT_FOUND with nothing to undo. */
    orion_result_t (*undo)(void);
    void (*clear)(int track);                    /* -1: all */
    /** Frames between what is heard and what the microphone takes. */
    void (*latency)(int frames);
    void (*status)(orion_loop_status_t *out);
    /* ---- since the looper 2 (3/12/2026): one loop, layers, a tempo grid */
    /** Tempo grid: `bpm_x10` tenths of BPM (0 = free time), beats per bar,
     *  and the loop length in bars (0 = the bar in which recording is
     *  closed). With a grid, a first recording starts on a bar (after a
     *  bar of count-in if `count_in`), and closes at the end of a bar. Only
     *  before the first recording. */
    orion_result_t (*tempo)(int bpm_x10, int beats, int bars, bool count_in);
    /** The metronome: 0 off, 1 while the first recording is open (and
     *  during the count-in), 2 always. Volume 0..100. Output only, never
     *  recorded. */
    void (*click)(int mode, int volume);
    /** Auto rec, free time only: the recording on `track` starts at the
     *  first sound louder than `threshold` (0..1000 of full scale). */
    orion_result_t (*arm)(int track, int threshold);
    /** Stops at the end of the loop (true) or now (false). */
    void (*stop)(bool at_end);
    /** Adds layer `src` into `dst` (same length) and empties `src`: the
     *  way to keep overdubbing when the layers run out. */
    orion_result_t (*merge)(int dst, int src);
    /** The loop as heard (layers not muted, with their volume), one pass,
     *  as a 48 kHz mono 16-bit WAV. */
    orion_result_t (*save)(const char *path);
    /** A 48 kHz mono 16-bit WAV as the loop, on track 0: clears the rest. */
    orion_result_t (*load)(const char *path);
} orion_looper_t;

typedef struct orion_pocket orion_pocket_t;   /* not in the public SDK */

/* ==========================================================================
 *  Music: the system queue (since 0.6.0)
 * ==========================================================================
 * The queue lives in the firmware, so the music goes on after the app
 * closes: the next track starts while the user writes a note. PLAY, PLAY-
 * and PLAY+ control it from anywhere while it is active (PLAY held 2 s
 * stops it); with the queue stopped they reach the app as usual.
 * Paths must start with "shared/". Indexes are 0-based here, 1-based in Lua.
 */
typedef enum {
    ORION_MUSIC_STOPPED = 0,
    ORION_MUSIC_PLAYING = 1,
    ORION_MUSIC_PAUSED  = 2
} orion_music_state_t;

typedef struct {
    orion_result_t (*clear)(void);              /* stops and empties       */
    orion_result_t (*add)(const char *path);    /* ORION_ERR_MEMORY when full */
    int            (*count)(void);
    const char    *(*path)(int i);              /* NULL out of range       */
    orion_result_t (*play)(int i);
    void           (*pause)(void);
    void           (*resume)(void);
    void           (*toggle)(void);
    orion_result_t (*next)(void);
    orion_result_t (*prev)(void);               /* past 3 s: restarts the track */
    void           (*stop)(void);
    int            (*index)(void);              /* -1 before the first play */
    int            (*state)(void);              /* orion_music_state_t     */
    int            (*position_ms)(void);
    int            (*duration_ms)(void);
    bool           (*levels)(int *l, int *r);   /* 0..1000; false = silent */
    int            (*spectrum)(float *db, int n); /* bands written, 0 = silent */
    const char    *(*error)(void);              /* why the last play failed */
    /* 0.9.0: jumps inside the current track. ORION_ERR_NOT_FOUND when the
       format cannot (only FLAC can: MP3 and WAV not yet) or nothing plays. */
    orion_result_t (*seek_ms)(int ms);
} orion_music_t;

/* ==========================================================================
 *  GPS (since 0.7.0): the GPS of the display board, read by ORION on boards
 *  without the radio module. With the module the GPS belongs to the node:
 *  there available() is false and the position comes from orion.mesh.
 * ========================================================================== */
typedef struct {
    bool     on;
    int      on_s;          /* seconds since it was switched on               */
    uint32_t bytes;         /* since then: still 0 after a few s is a wire    */
    uint32_t sentences;     /* NMEA sentences with a good checksum            */
    uint32_t errors;        /* bad checksum or too long: a joint, the speed   */
    int      quiet_ms;      /* since the last good sentence, -1 = none yet    */
    bool     fix;           /* the last GGA has a fix                         */
    int      mode;          /* 0 unknown, 1 none, 2 = 2D, 3 = 3D              */
    bool     pos_ok;        /* a fix since switched on: lat/lon are the last  */
    int32_t  lat_e7, lon_e7;/* degrees x 1e7                                  */
    int      pos_age_s;     /* age of that position                           */
    bool     alt_ok;
    int32_t  alt_dm;        /* above sea level, decimetres                    */
    int      used;          /* satellites in the solution                     */
    int      in_view;
    bool     hdop_ok;
    int      hdop;          /* hundredths                                     */
    bool     utc_ok;        /* only while fresh: a stale time is not shown    */
    int      year, month, day, hour, min, sec;
    int      signal;        /* mean dB-Hz of the four strongest, 0 = none     */
} orion_gps_info_t;

typedef struct {
    char sys;               /* 'G' GPS, 'B' BeiDou, 'R' GLONASS, 'E' Galileo, 'Q' QZSS */
    int  prn;
    int  snr;               /* dB-Hz                                          */
} orion_gps_sat_t;

typedef struct {
    bool           (*available)(void);
    /* ~30 mA and no sleep while on: switch it off when not needed. The
       system switches it off anyway when the app closes, if the app did. */
    orion_result_t (*on)(void);
    void           (*off)(void);
    void           (*info)(orion_gps_info_t *out);
    int            (*satellites)(orion_gps_sat_t *out, int max);  /* strongest first */
    void           (*close)(void);   /* app_host, at the app's exit */
} orion_gps_t;

/* ==========================================================================
 *  Video (since 0.7.0): the firmware's player of .bin and .av files.
 *  BLOCKING: play() returns when the file ends or the user presses ESC.
 *  Meanwhile the app does not run, PLAY pauses and the volume keys work.
 *  The video draws on the panel, not in the app's framebuffer: after
 *  play() the app must present() again.
 * ========================================================================== */
typedef struct {
    bool        (*available)(void);
    int         (*play)(const char *path);   /* 0 ended or stopped by ESC, <0 error */
    const char *(*error)(void);               /* why the last play failed     */
    void        (*stats)(int *frames, int *ms, int *skipped, int *gaps);
} orion_video_t;

/* ==========================================================================
 *  .gb games (since 0.14.0): the firmware's emulator, by JB Kopecky.
 *  BLOCKING, like video: play() returns when the user leaves with ESC or
 *  MENU, and the app must present() again. It also returns by itself when
 *  the power button is held or an alarm is due. The saves go next to the
 *  game: .sav (the cartridge's own) and .sta (the instant it was left at,
 *  which `resume` goes back to).
 * ========================================================================== */
typedef struct {
    bool        (*available)(void);
    int         (*play)(const char *path, bool resume);  /* 0 left, <0 error  */
    const char *(*error)(void);               /* why the last play failed     */
    /* of the last play: game frames, time, pictures shown, CPU %, times the sound ran dry */
    void        (*stats)(int *frames, int *ms, int *shown, int *cpu, int *gaps);
    /** The picture: 0 = 2x with the buttons drawn at the sides, 1 = the whole
     *  height (default), 2 = that height stretched to 480 across. The user
     *  changes it with S in a game. Sets it (-1 = no) and returns it. */
    int         (*size)(int n);
} orion_gb_t;

/* ==========================================================================
 *  The vtable
 * ========================================================================== */
typedef struct {
    uint32_t             version;     /* ORION_API_VERSION of the firmware */
    const orion_gfx_t   *gfx;
    const orion_input_t *input;
    const orion_fs_t    *fs;
    const orion_pref_t  *pref;
    const orion_audio_t *audio;
    const orion_mic_t   *mic;
    const orion_mem_t   *mem;
    const orion_sys_t   *sys;
    const orion_ui_t    *ui;
    const orion_math_t  *math;
    const orion_serial_t *serial;   /* NULL without J4 */
    /* since 0.2.0: check `version` before using them */
    const orion_gpio_t   *gpio;     /* NULL without J4 */
    const orion_i2c_t    *i2c;      /* NULL without J4 */
    const orion_ble_t    *ble;      /* NULL without the module */
    /* since 0.3.0 */
    const orion_mesh_t   *mesh;     /* present() says if the module is fitted */
    /* since 0.4.0 */
    const orion_looper_t *looper;
    /* not in the public SDK: always NULL */
    const orion_pocket_t *pocket;
    /* since 0.6.0 */
    const orion_music_t  *music;
    /* since 0.7.0 */
    const orion_gps_t    *gps;
    const orion_video_t  *video;
    /* since 0.14.0 */
    const orion_gb_t     *gb;
} orion_api_t;

/* ==========================================================================
 *  The app contract
 * ==========================================================================
 * In C; in Lua they are three global functions with the same names.
 *
 *   orion_init()     once, at the start. Return < 0 to give up.
 *   orion_update()   every frame.
 *   orion_close()    before the app is unloaded.
 *
 * orion_close() may never be called (battery removed, fault): save data
 * when it changes.
 */
int  orion_init(const orion_api_t *api);
void orion_update(void);
void orion_close(void);

/* ==========================================================================
 *  Firmware side: how the firmware gets the vtable. Not part of the app API.
 * ========================================================================== */
const orion_api_t *orion_api(void);

#endif /* ORION_API_H */

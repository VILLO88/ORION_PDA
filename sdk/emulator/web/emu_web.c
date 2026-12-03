/**
 * @file  emu_web.c
 * @brief The emulator as a WebAssembly module, for pages and apps that embed
 *        it (the Orion Companion's App Store, "Try"). Replaces emu_main.c.
 *
 * Everything below the shell is the desktop emulator unchanged: the same
 * runtime as the device (Lua, orion_api, the fonts), emu_fs.c on the
 * Emscripten file system, and emu_audio.c / emu_hw.c on Emscripten's SDL2,
 * which plays through WebAudio. Only the window and the loop are gone: the
 * page owns the frame clock and the keyboard, and draws emu_fb on a canvas.
 *
 *   emu_web_avvia("apps/x.lua")  start an app from /card (1 = started)
 *   emu_web_tasto(code, giu)     a key down/up, device code (keyboard.h)
 *   emu_web_mod(shift, fn)       modifier state
 *   emu_web_nome(nome)           device code of a named key ("ESC", "MENU"...)
 *   emu_web_passo()              one turn of the loop; 0 = the app has exited
 *   emu_web_fb() / emu_web_sporco()  the 536x336 framebuffer, and whether it
 *                                    changed since the last call
 *   emu_web_esci()               close the app (files, sound, Lua state)
 *
 * The card is /card in the module's file system: the page writes the app's
 * package there before starting it. The system sounds are embedded at
 * /card/sounds at build time (see Makefile, target `web`).
 */
#include <emscripten.h>
#include <SDL.h>
#include <string.h>

#include "emu_lcd.h"
#include "emu_hw.h"
#include "keyboard.h"
#include "app_iface.h"
#include "app_host.h"

extern const app_iface_t app_lua;      /* from app_lua.c */
extern const char *emu_radice;          /* from emu_fs.c */
void orion_fs_chiudi_tutto(void);

static bool registrata = false;
static bool in_corso   = false;

EMSCRIPTEN_KEEPALIVE int emu_web_avvia(const char *app)
{
    if (in_corso) { app_host_esci(); orion_fs_chiudi_tutto(); in_corso = false; }
    emu_radice = "/card";
    if (!registrata) { app_host_registra(&app_lua); registrata = true; }
    memset(emu_fb, 0, sizeof emu_fb);
    emu_da_ridisegnare = true;
    in_corso = app_host_avvia_arg("lua", app);
    return in_corso ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE void emu_web_tasto(int code, int giu)
{
    if ((code > 0) && (code < 256)) emu_accoda((uint8_t)code, giu != 0);
}

EMSCRIPTEN_KEEPALIVE void emu_web_mod(int shift, int fn)
{
    emu_shift = (shift != 0);
    emu_fn    = (fn != 0);
}

/* The keys a PC keyboard does not have, by name: the page maps them to
   whatever it likes (F1..F6 like the desktop emulator, on-screen buttons). */
EMSCRIPTEN_KEEPALIVE int emu_web_nome(const char *n)
{
    static const struct { const char *nome; uint8_t k; } T[] = {
        { "ESC", KEY_ESC },   { "ENTER", KEY_ENTER }, { "BACK", KEY_BACK },
        { "DEL", KEY_DEL },   { "UP", KEY_UP },       { "DOWN", KEY_DOWN },
        { "LEFT", KEY_LEFT }, { "RIGHT", KEY_RIGHT }, { "MENU", KEY_MENU },
        { "SAVE", KEY_SAVE }, { "SEARCH", KEY_SEARCH }, { "PLAY", KEY_PLAY },
        { "RW", KEY_RW },     { "FW", KEY_FW },
    };
    for (size_t i = 0; i < sizeof T / sizeof T[0]; i++)
        if (strcmp(n, T[i].nome) == 0) return T[i].k;
    return 0;
}

EMSCRIPTEN_KEEPALIVE int emu_web_passo(void)
{
    if (!in_corso) return 0;
    app_host_update();                          /* same as the device */
    if (!app_host_attiva()) { in_corso = false; orion_fs_chiudi_tutto(); return 0; }
    return 1;
}

EMSCRIPTEN_KEEPALIVE uint8_t *emu_web_fb(void) { return &emu_fb[0][0]; }

EMSCRIPTEN_KEEPALIVE int emu_web_sporco(void)
{
    const bool s = emu_da_ridisegnare;
    emu_da_ridisegnare = false;
    return s ? 1 : 0;
}

EMSCRIPTEN_KEEPALIVE uint32_t emu_web_frame_interi(void)   { return emu_frame_interi; }
EMSCRIPTEN_KEEPALIVE uint32_t emu_web_frame_parziali(void) { return emu_frame_parziali; }

EMSCRIPTEN_KEEPALIVE void emu_web_esci(void)
{
    if (in_corso) app_host_esci();
    orion_fs_chiudi_tutto();
    in_corso = false;
}

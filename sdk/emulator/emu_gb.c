/**
 * @file    emu_gb.c
 * @brief   orion.gb on the PC: not there. The .gb emulator is the firmware's,
 *          written around its panel and its memory; available() says so.
 */
#include "orion_api.h"

static bool        gb_available(void) { return false; }
static int         gb_play(const char *p, bool r) { (void)p; (void)r; return -1; }
static const char *gb_error(void) { return "no .gb games in the emulator"; }
static void        gb_stats(int *f, int *ms, int *sh, int *cpu, int *g) { *f = *ms = *sh = *cpu = *g = 0; }
static int         gb_size(int n) { (void)n; return 1; }

const orion_gb_t ORION_GB = {
    .available = gb_available, .play = gb_play, .error = gb_error, .stats = gb_stats, .size = gb_size,
};

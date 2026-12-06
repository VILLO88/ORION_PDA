/**
 * @file    emu_video.c
 * @brief   orion.video on the PC: not there.
 *
 * The device's files are panel frames already packed for the Sharp's SPI,
 * meant to go out without a framebuffer. The emulator does not decode them:
 * available() is false and play() says so, and an app can show its list
 * and its messages.
 */
#include "orion_api.h"

static bool        vi_available(void) { return false; }
static int         vi_play(const char *p) { (void)p; return -1; }
static const char *vi_error(void) { return "no video in the emulator"; }
static void        vi_stats(int *f, int *ms, int *sk, int *g) { *f = *ms = *sk = *g = 0; }

const orion_video_t ORION_VIDEO = {
    .available = vi_available, .play = vi_play, .error = vi_error, .stats = vi_stats,
};

/**
 * @file    orion_looper.h
 * @brief   The loop station engine and what it asks of the platform.
 *
 * The engine (orion_looper.c) is the same on the board and in the
 * emulator. It never touches hardware: the platform feeds it microphone
 * samples and calls its mixer from the audio output, and it calls back the
 * platform to start and stop those two.
 *
 * Two contexts, and only two:
 *   - orion_looper_mix() runs in the audio output: the DMA interrupt on the
 *     board, SDL's audio thread in the emulator. It only reads the tracks.
 *   - everything else (commands, orion_looper_input()) runs in the main
 *     loop, or under looper_hw_lock() where the platform has more threads.
 */
#ifndef ORION_LOOPER_H
#define ORION_LOOPER_H

#include <stdint.h>
#include <stdbool.h>
#include "orion_api.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------------------------------------------------------- engine */

extern const orion_looper_t ORION_LOOPER;

/** Microphone samples, mono 48 kHz, in arrival order. Main loop. */
void orion_looper_input(const int16_t *pcm, uint32_t n);

/** Adds the loop to an interleaved stereo buffer. Audio output context. */
void orion_looper_mix(int16_t *stereo, uint32_t frames);

/** The app closed: stop and let go of everything, before its memory is
 *  freed (the mixer reads the tracks). */
void orion_looper_reset(void);

/* -------------------------------------------------------------- platform */

/** Starts the microphone at 48 kHz into orion_looper_input() and makes sure
 *  the audio output runs and calls orion_looper_mix(). */
bool looper_hw_start(orion_mic_src_t src);
/** Before looper_hw_start(): output blocks of 5 ms instead of 21. */
void looper_hw_short(bool on);
void looper_hw_stop(void);
/** Where the sound goes: 0 headphones, 1 speaker, 2 Bluetooth. */
int  looper_hw_output(void);
/** Around commands and input, where the mixer runs on another thread. */
void looper_hw_lock(void);
void looper_hw_unlock(void);

#ifdef __cplusplus
}
#endif
#endif /* ORION_LOOPER_H */

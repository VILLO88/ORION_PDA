/**
 * @file    orion_wave.h
 * @brief   Sounds made of the app's own samples (orion_wave.c): the engine
 *          behind orion.audio.wave_*. The platform calls orion_wave_mix() in
 *          the last stage before the output and gives the three hw functions.
 */
#ifndef ORION_WAVE_H
#define ORION_WAVE_H

#include <stdint.h>
#include <stdbool.h>
#include "orion_api.h"

int  orion_wave_new(int frames, int rate_hz, bool loop, int16_t **pcm);
void orion_wave_free(int id);
int  orion_wave_play(int id, const orion_wave_note_t *n);
bool orion_wave_set(int voice, const orion_wave_note_t *n);
void orion_wave_stop(int voice);

/** Adds the voices to `out` (stereo, 48 kHz), in the output's interrupt. */
void orion_wave_mix(int16_t *out, uint32_t frames);
bool orion_wave_active(void);
/** The app is closing: before its memory goes. */
void orion_wave_reset(void);

/* ---- the platform ---- */
/** The output on, if nobody is using it. False = it cannot be. */
bool orion_wave_hw_start(void);
/** The mixer does not run in between. */
void orion_wave_hw_lock(void);
void orion_wave_hw_unlock(void);

#endif /* ORION_WAVE_H */

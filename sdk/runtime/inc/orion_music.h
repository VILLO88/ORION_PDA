/**
 * @file    orion_music.h
 * @brief   The system music queue: what keeps playing after the app closes.
 *
 * The music app is a Lua script, and a script stops when the user leaves
 * it. The queue cannot live there: whoever goes to the notes with an album
 * playing expects the next track to start. So the queue is here, in C,
 * served by the main loop on every turn (orion_music_service()), and the
 * app only fills it and reads it (orion.music).
 *
 * Paths are app paths starting with "shared/": they mean the same thing
 * for every app and after the app closes. A "data/" path would follow the
 * sandbox of whoever is open when the track starts.
 */
#ifndef ORION_MUSIC_H
#define ORION_MUSIC_H

#include <stdbool.h>
#include <stdint.h>

#define ORION_MUSIC_MAX      200U     /* tracks in the queue                 */
#define ORION_MUSIC_POOL     12288U   /* bytes for the paths, NUL-separated  */

/* ---- Runtime, called by the platform ------------------------------------ */

/** Main loop, every turn, with or without an app open: next track at the
 *  end of one, long press of PLAY. */
void orion_music_service(void);

/** The media keys (PLAY, PLAY-, PLAY+) while the queue is active.
 *  @return true if the key was taken: it must not reach the app or the UI. */
bool orion_music_key(uint8_t code, bool pressed);

/** Somebody else took the player (a file played by an app, a recording,
 *  the video): the queue stops without touching the audio. */
void orion_music_ceduto(void);

/** True from the first track until stop: playing or paused. */
bool orion_music_attiva(void);

/* ---- Platform: the firmware on audio_player, the emulator on SDL --------- */

bool orion_music_hw_start(const char *app_path);
void orion_music_hw_stop(void);
void orion_music_hw_pause(void);
void orion_music_hw_resume(void);
/** A track is loaded: playing or paused, not finished. */
bool orion_music_hw_busy(void);
int  orion_music_hw_pos_ms(void);
int  orion_music_hw_len_ms(void);
/** Jumps to `ms` in the loaded track. false if the format cannot seek. */
bool orion_music_hw_seek_ms(int ms);
/** Levels 0..1000; false when silent. */
bool orion_music_hw_levels(int *l, int *r);
/** dB per band, up to n bands. @return bands written, 0 if silent. */
int  orion_music_hw_spectrum(float *db, int n);

/** Volume keys (VOL-, VOL+, MUTE), global inside apps too.
 *  @return true if the key was taken. */
bool orion_volume_tasto(uint8_t code, bool pressed);

#endif /* ORION_MUSIC_H */

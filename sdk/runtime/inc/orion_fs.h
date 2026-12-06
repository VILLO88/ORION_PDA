/**
 * @file    orion_fs.h
 * @brief   Filesystem hooks for whoever hosts an app.
 */
#ifndef ORION_FS_H
#define ORION_FS_H

#include <stdbool.h>
#include "orion_api.h"

/** The file vtable, implemented by the platform: FatFs on the board,
 *  stdio in the emulator. */
extern const orion_fs_t ORION_FS;

/** Sets the name of the app's data/ folder (for Lua, the script name). */
void orion_fs_set_dati(const char *nome);

/** The name of the app's data/ folder: the app's name, for its alarms. */
const char *orion_fs_dati(void);

/** The platform hears that the alarms file changed: the firmware
 *  recomputes the next reminder, the emulator does nothing. */
void orion_alarms_changed(void);

/** Closes files the app left open. Call whenever an app ends. */
void orion_fs_chiudi_tutto(void);

/** Turns an app path (data/..., shared/...) into a card path. Audio uses
 *  it too, so playing a file cannot escape the sandbox. */
bool orion_fs_traduci(const char *in, char *out, unsigned n, bool per_scrivere);

/** True if a component of `p` is made only of dots and spaces with at least
 *  two dots: `..`, `...`, `. .`. FatFs reads `..` as the folder above and
 *  trims trailing dots and spaces, so these are the only components that
 *  can climb out of the sandbox. A dot pair inside a name
 *  (`03 S.S.S..mp3`, a track on a real card) is harmless: refusing every
 *  `..` substring made such files unreachable for every app. */
static inline bool orion_fs_risale(const char *p)
{
    while (*p != '\0')
    {
        unsigned dots = 0U;
        bool     altro = false;
        for (; (*p != '\0') && (*p != '/') && (*p != '\\'); p++)
        {
            if (*p == '.')      dots++;
            else if (*p != ' ') altro = true;
        }
        if (!altro && (dots >= 2U)) return true;
        if (*p != '\0') p++;
    }
    return false;
}

#endif /* ORION_FS_H */

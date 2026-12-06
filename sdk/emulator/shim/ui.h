/* The device's system UI. The emulator opens an app directly, so only the
   functions app_host.c calls are here. */
#ifndef EMU_UI_H
#define EMU_UI_H
#include <stdbool.h>
void ui_forza_ridisegno(void);
/* The status bar an app can ask for (orion.sys.status_bar): the emulator
   draws a plain one, clock and battery, in the same 30 px. */
void ui_barra_stato_disegna(void);
void ui_barra_stato_servizio(void);
#endif

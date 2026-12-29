# The ORION emulator for the PC.
#
# RUNTIME lists the same files the firmware compiles for the device; only the
# layer underneath (pixels, keys, files, sound) is different, in emu_*.c.

RT  := ../runtime
LUA := $(RT)/lua/src

RUNTIME := \
  $(RT)/src/orion_api.c      \
  $(RT)/src/orion_ui.c       \
  $(RT)/src/orion_mem.c      \
  $(RT)/src/orion_lua.c      \
  $(RT)/src/orion_lua_bind.c \
  $(RT)/src/orion_pref.c     \
  $(RT)/src/orion_looper.c   \
  $(RT)/src/app_lua.c        \
  $(RT)/src/app_host.c       \
  $(RT)/src/orion_music.c    \
  $(RT)/src/orion_wave.c     \
  $(RT)/src/bitmap_fonts.c

EMU := emu_main.c emu_lcd.c emu_hw.c emu_fs.c emu_audio.c emu_math.c emu_serial.c \
       emu_j4.c emu_ble.c emu_mesh.c emu_gps.c emu_video.c emu_gb.c

CFLAGS := -std=gnu11 -O1 -g -Wall \
          -Ishim -I$(RT)/inc -I$(LUA) \
          $(shell sdl2-config --cflags) \
          -DORION_EMULATORE=1
LDFLAGS := $(shell sdl2-config --libs) -lm

# Windows (MSYS2 UCRT64): sdl2-config adds -mwindows, which hides the
# console, and the console is where orion.sys.log and Lua errors go.
ifeq ($(OS),Windows_NT)
LDFLAGS := $(filter-out -mwindows,$(LDFLAGS)) -mconsole
endif

orion-emu: $(EMU) $(RUNTIME) $(wildcard $(LUA)/*.c)
	$(CC) $(CFLAGS) -o $@ $(EMU) $(RUNTIME) $(LUA)/*.c $(LDFLAGS)

# ---------------------------------------------------------------------------
#  The emulator as WebAssembly, for the Orion Companion ("Try" in the App
#  Store) and any page that embeds it. Needs Emscripten (brew install
#  emscripten). One file, web/dist/orion-emu.mjs: an ES module with the wasm
#  and the system sounds inside (SINGLE_FILE), so the host does not have to
#  fetch anything — an Electron page loaded from file:// cannot.
#  Same runtime and emu_*.c as orion-emu; web/emu_web.c replaces emu_main.c.
# ---------------------------------------------------------------------------
EMU_WEB := web/emu_web.c $(filter-out emu_main.c,$(EMU))

web/dist/orion-emu.mjs: $(EMU_WEB) $(RUNTIME) $(wildcard $(LUA)/*.c) $(wildcard card/sounds/*.wav)
	@mkdir -p web/dist
	emcc -std=gnu11 -O2 -I. -Ishim -I$(RT)/inc -I$(LUA) -DORION_EMULATORE=1 \
	  -sUSE_SDL=2 -Wno-unused-command-line-argument \
	  -o $@ $(EMU_WEB) $(RUNTIME) $(LUA)/*.c \
	  --no-entry -sMODULARIZE=1 -sEXPORT_ES6=1 -sEXPORT_NAME=OrionEmu \
	  -sENVIRONMENT=web -sSINGLE_FILE=1 \
	  -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=33554432 -sSTACK_SIZE=1048576 \
	  -sEXPORTED_RUNTIME_METHODS=FS,ccall,cwrap,HEAPU8 \
	  --embed-file card/sounds@/card/sounds

web: web/dist/orion-emu.mjs

clean:
	rm -f orion-emu
	rm -rf orion-emu.dSYM web/dist

check:
	@$(MAKE) -C .. check

.PHONY: clean check web

# The ORION emulator

```
make                                   # from the SDK root, needs SDL2
./emulator/orion-emu emulator/card/apps/bricks.lua
```

On Windows there is a ready-made build:
[orion-emulator-windows.zip](https://github.com/VILLO88/ORION_PDA/releases/download/emulator-windows/orion-emulator-windows.zip).
`README-windows.txt` is the text that goes in the zip, and
`.github/workflows/emulator-windows.yml` (in the ORION repo) builds it.

`card/` stands in for the microSD card: `card/apps/` holds the apps and
`card/sounds/` the sound library. Give one path and the card is the folder
that contains `apps/`; or give the card and the app separately:

```
./orion-emu ./card apps/bricks.lua
```

The emulator compiles the same runtime sources as the device (`runtime/`):
the API, the dialogs, the memory allocator, Lua. Only the layer underneath
(pixels, keys, files, sound) is different, in `emu_*.c`.

What it cannot show you: timing (on the device a full frame takes ~75 ms and
the main loop has real deadlines), the cost of scattered PSRAM reads, MP3,
Bluetooth audio and the microphone. Lua gets 168 KB here instead of 128,
because objects are bigger on a 64-bit PC; measure memory on the device with
`orion.sys.log(collectgarbage("count"))`.

Keys, environment variables and installation on macOS, Linux and Windows are
in the guide at [orionpda.org/sdk](https://orionpda.org/sdk).

## In a web page (WebAssembly)

The same emulator also builds as a WebAssembly module, used by the Orion
Companion ("Try" in the App Store) and usable by any page:

```
brew install emscripten      # once
make -C emulator web         # -> emulator/web/dist/orion-emu.mjs
```

One ES module (~1.8 MB) with the wasm and the system sounds inside, so the
host fetches nothing. `web/emu_web.c` replaces `emu_main.c`: the page owns the
clock and the keyboard and draws the 536x336 framebuffer on a canvas. The
runtime and the other `emu_*.c` files are the same as `orion-emu`; sound goes
through Emscripten's SDL2, i.e. WebAudio.

```js
import OrionEmu from "./orion-emu.mjs";
const M = await OrionEmu({ print: console.log, printErr: console.error });
M.FS.mkdirTree("/card/apps");
M.FS.writeFile("/card/apps/myapp.lua", bytes);          // data: /card/apps/data/myapp/
M.ccall("emu_web_avvia", "number", ["string"], ["apps/myapp.lua"]);
setInterval(() => {
  M._emu_web_passo();                                   // 0 = the app exited
  if (M._emu_web_sporco()) draw(M.HEAPU8.subarray(M._emu_web_fb(), M._emu_web_fb() + 536 * 336));
}, 10);
M._emu_web_tasto(M.ccall("emu_web_nome", "number", ["string"], ["ENTER"]), 1);  // key down
```

A page needs `'wasm-unsafe-eval'` in its Content-Security-Policy `script-src`.

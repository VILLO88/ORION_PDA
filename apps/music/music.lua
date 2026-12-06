-- music.lua: the music player, a system app.
-- category: music
-- name: Music
-- description: Your music in /music, playing on while you do other things
--
-- The same screens as the player that was in the firmware up to V3 0.29
-- (ui_music.c), drawn the same way: the GENRES sidebar with the artists
-- of a genre as a drop-down, the right pane with the artists or albums,
-- the album page, the search and the black player with the cover and the
-- analyser. The folders are the Companion's: /music/<genre>/<artist>/
-- <album>/<track>.mp3, with cover.bin in the album folder.
--
-- THE MUSIC IS NOT IN THIS SCRIPT. ENTER on a track hands the album to the
-- system queue (orion.music, in the firmware) and the queue plays it:
-- leave with ESC and the album goes on behind the notes, an ebook or
-- another app, track after track. PLAY pauses from anywhere, PLAY- and
-- PLAY+ change track, PLAY held for two seconds stops.
--
-- Keys:
--   picker  LEFT/RIGHT the pane, UP/DOWN, ENTER open (a genre opens its
--           artists in the sidebar), SEARCH find, ESC leave
--   album   UP/DOWN, ENTER play from that track, ESC back
--   search  type to filter, BACK delete, ENTER play, ESC back
--   player  ENTER pause, MENU the meter (spectrum or VU), ESC the picker
--
-- Needs API 0.6.0 (orion.music).
--
-- THIS FILE IS ONLY THE LOADER, as for Mesh: the app is data/main.lua
-- (in /apps/data/music/), loaded as bytecode without debug information
-- (main.luac, made on the PC with tools/luacomp) while the source still
-- has the size in main.stamp. Compiled from source it took 74 KB of the
-- 128 KB heap, and starting a track ran out of memory.
-- Editing main.lua? Run tools/luacomp again: with a main.luac whose stamp
-- no longer matches, the loader refuses and says so, instead of compiling
-- the source here and running out of memory later.


local function pieces(path, size)
    local f = orion.fs.open(path, "read")
    return function()
        local s = f and f:read(size or 2048)
        if not s and f then f:close(); f = nil end
        return s
    end
end

-- the module's function, or nil and why. The bytecode is used while the
-- source has the size written in the .stamp next to it (tools/luacomp
-- writes both; so does this loader when it can dump the module itself).
local function load_module(name)
    local src, bin, st = "data/" .. name .. ".lua", "data/" .. name .. ".luac", "data/" .. name .. ".stamp"
    local size = orion.fs.size(src)
    if orion.fs.exists(bin) then
        if size == nil or orion.fs.read_all(st) == tostring(size) then
            local fn = load(pieces(bin), "=" .. name, "b")
            if fn then return fn end
            return nil, name .. ".luac is broken: run tools/luacomp"
        end
        -- The source changed and the bytecode did not follow. Compiling it
        -- here would take far more memory than the bytecode and the app
        -- would run out later, at a random moment: refused, with the fix.
        return nil, name .. ".lua changed: run tools/luacomp"
    end
    if size == nil then return nil, "data/" .. name .. ".lua missing" end
    collectgarbage()
    local fn, why = load(pieces(src), "=" .. name, "t")
    if not fn then return nil, why end
    collectgarbage()                    -- the parser's leftovers, before the dump buffer
    -- the cache is a convenience: when it does not fit or cannot be
    -- written, the app runs anyway (the main module does not fit on the
    -- board: the SDK ships it compiled)
    local ok, code = pcall(string.dump, fn, true)
    if ok then
        local f = orion.fs.open(bin, "write")
        if f then
            f:write(code)
            f:close()
            orion.fs.write_all(st, tostring(size))
        end
    end
    code = nil
    collectgarbage()
    return fn
end

local main, why = load_module("main")
if main then
    main()
else
    function init() orion.sys.status_bar(true) end
    function update()
        local G = orion.gfx
        G.clear(orion.WHITE)
        G.text(10, 50, "Music: " .. tostring(why):sub(1, 38), orion.BLACK, 2)
        G.text(10, 80, tostring(why):find("luacomp", 1, true)
                       and "luacomp main.lua main.luac, on the PC"
                       or "Copy data/music/ from the SDK.", orion.BLACK, 2)
        G.present()
        for ev in orion.input.events() do
            if ev.kind == "down" and ev.key == orion.K.ESC then orion.sys.exit() end
        end
    end
end

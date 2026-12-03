-- code.lua: write and run Lua apps on ORION itself.
-- category: dev
-- name: Code
-- description: Write and run Lua apps
--
-- A file browser and a code editor: open any app in /apps, change it, save
-- it with a syntax check, and run it with PLAY without leaving the editor.
-- The keys are listed at the top of the editor's source.
--
-- This file only loads the editor, which is data/code/editor.lua next to
-- the apps: copy examples/code/ to /apps/data/code/ on the card. The
-- editor is too large to compile at every start: with its debug
-- information it takes about half of the free Lua heap. So it comes also
-- precompiled and stripped of the debug information (string.dump, a third
-- smaller), as editor.luac, with editor.luac.src holding the size of the
-- editor.lua it was made from. When editor.lua changes size, the next
-- start compiles it again and rebuilds the copy. (In the emulator that
-- needs more memory once: ORION_LUA_KB=300.) The price of the stripped
-- copy: an error inside the editor itself has no line number.

local SRC, BIN, TAG = "data/editor.lua", "data/editor.luac", "data/editor.luac.src"

-- load() takes a function that returns the file in pieces, so the source
-- never sits in the heap as one string
local function pieces(path)
    local f = orion.fs.open(path, "read")
    return function()
        local s = f and f:read(2048)
        if not s and f then f:close(); f = nil end
        return s
    end
end

-- the size and not the date: copying to the card changes the date
local size = orion.fs.size(SRC)
if not size then error("data/editor.lua is missing: copy examples/code/ to /apps/data/code/") end

local editor
if orion.fs.read_all(TAG) == tostring(size) then
    editor = load(pieces(BIN), "=code", "b")
end
if not editor then
    local full = assert(load(pieces(SRC), "=editor.lua", "t"))
    local ok, bc = pcall(string.dump, full, true)
    if ok and orion.fs.write_all(BIN, bc) and orion.fs.write_all(TAG, tostring(size)) then
        bc, full = nil, nil
        collectgarbage()
        editor = load(pieces(BIN), "=code", "b")
    else
        orion.sys.log("code: no room to rebuild editor.luac, running the source")
    end
    editor = editor or full
end
collectgarbage()
editor()

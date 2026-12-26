-- mesh.lua: the Meshtastic radio, a system app.
-- category: radio
-- name: Mesh
-- description: Chat on the LoRa mesh: channels, direct messages, nodes, map
--
-- For boards with the radio module (RAK4630 with Meshtastic). The radio is
-- a SYSTEM SERVICE, not this app: once on, it keeps listening while the
-- user writes notes or listens to music, stores the messages and beeps.
-- This app draws what the service holds and composes. Leaving it does not
-- switch the radio off; MENU > Turn radio off does (the node saves to its
-- flash first, about 10 s).
--
-- Views: the chat, which is ONE conversation (a channel, or the direct
-- chat with one node: the same pair ENTER sends to, so what is shown and
-- where a message goes cannot disagree); the destinations (SEARCH): the
-- channels, the direct chats, the nodes heard in the last 2 h or all of
-- them; the node's GPS and a radar map of the nodes around us (MENU).
--
-- Typing: SHIFT for capitals, Fn held for symbols, a vowel held half a
-- second becomes accented, as in the note editor. The draft stays while
-- the app is open.
--
-- Needs API 0.8.0 (orion.mesh history and node settings); keys and
-- favourites want 0.11.0, the node card and the traceroute 0.12.0.
--
-- THIS FILE IS ONLY THE LOADER. The app is data/main.lua, plus map.lua
-- (map and GPS), card.lua (node card and traceroute), settings.lua and
-- hw.txt (the hardware names), all in /apps/data/mesh/; the modules are
-- loaded only while their page is open. 37 KB of source, more than a script may be, and
-- on the board its compiled code alone took half of the 128 KB heap. So
-- each module is compiled once, saved as bytecode without debug
-- information (string.dump(f, true): about a third smaller in memory, no
-- compiling at the next start) and loaded from that file afterwards. The
-- .luac is made again when the source changes size. The main module is
-- too big to be dumped on the board itself, so the SDK ships main.luac
-- made on the PC (tools/luacomp, same Lua as the device). The price:
-- errors from a module have no line numbers.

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
    -- written, the app runs anyway (the Mesh main module does not fit on
    -- the board: the SDK ships it compiled)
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
    main(load_module)
else
    function init() orion.sys.status_bar(true) end
    function update()
        local G = orion.gfx
        G.clear(orion.WHITE)
        G.text(10, 50, "Mesh: " .. tostring(why):sub(1, 38), orion.BLACK, 2)
        G.text(10, 80, tostring(why):find("luacomp", 1, true)
                       and "luacomp main.lua main.luac, on the PC"
                       or "Copy data/mesh/ from the SDK.", orion.BLACK, 2)
        G.present()
        for ev in orion.input.events() do
            if ev.kind == "down" and ev.key == orion.K.ESC then orion.sys.exit() end
        end
    end
end

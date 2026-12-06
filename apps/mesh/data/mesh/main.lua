-- Loaded by ../mesh.lua, which passes its module loader.
local load_module = ...

local G = orion.gfx
local M = orion.mesh
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K

local W, H = 536, 336
local TOP = 32
local ROW = 22
local LIST_Y = TOP + 34
local FOOT_Y = H - 24
local COLS = 42                        -- characters per line at scale 2, with margins
local MSG_LINES = 8                    -- a text is <= 233 bytes: 6 lines of 40
local UTF8_MAX = 233
local COMPOSE_ROWS = 2
local COMPOSE_Y = FOOT_Y - 4 - COMPOSE_ROWS * ROW - 6
local BCAST = -1                       -- 0xFFFFFFFF as a 32-bit Lua integer
local ONLINE_S = 7200                  -- "heard lately", as Meshtastic
local HOLD_MS = 500                    -- vowel held -> accented, as the notes
local SLEEP_S = { 5, 10, 30, 0 }

-- ---------------------------------------------------------------------------
-- state
-- ---------------------------------------------------------------------------
local view = "chat"                    -- chat | where | gps | map
local dest, chan = BCAST, 0            -- the conversation
local draft, cur = "", 0               -- panel bytes: ASCII and 0x80..0x87
local held = nil                       -- {pos, ch, t}: a vowel that may become accented
local scroll = 0
local notice_txt, notice_t = nil, 0
local seen = -1                        -- M.changed() at the last draw
local dirty = true
local all_nodes = false
local sel_key = nil                    -- the destination under the cursor
local list_top = 1
local t_tick = 0
local pos = nil                        -- the node's position, asked every frame on the GPS and map pages

-- accented bytes of the keyboard -> UTF-8, for sending
local TO_UTF8 = { [0x80] = "\xC3\xA0", [0x81] = "\xC3\xA8", [0x82] = "\xC3\xAC", [0x83] = "\xC3\xB2",
                  [0x84] = "\xC3\xB9", [0x85] = "\xC3\xA9", [0x86] = "\xC2\xA3", [0x87] = "\xE2\x82\xAC" }
local ACCENT = { a = 0x80, e = 0x81, i = 0x82, o = 0x83, u = 0x84,
                 A = 0x80, E = 0x81, I = 0x82, O = 0x83, U = 0x84 }

local function utf8_of(s)
    return (s:gsub("[\128-\135]", function(c) return TO_UTF8[c:byte()] end))
end

local function notice(s) notice_txt = s; notice_t = orion.sys.ms(); dirty = true end

local function hex4(num) return string.format("%04x", num & 0xFFFF) end

local function bold(x, y, s, c)
    G.text(x, y, s, c or BLACK, 2); G.text(x + 1, y, s, c or BLACK, 2)
end

local function line_text(y, s, x) G.text(x or 12, y, s, BLACK, 2) end

local function footer(s)
    G.fill_rect(0, FOOT_Y - 4, W, 1, BLACK)
    G.text(10, FOOT_Y, s, BLACK, 2)
end

-- UTF-8 characters of a string, as an array (an emoji is one, drawn as ?)
local function chars(s)
    local t = {}
    for c in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = c end
    return t
end

local function clip(s, n)
    local t = chars(s)
    if #t <= n then return s end
    return table.concat(t, "", 1, n - 1) .. "~"
end

local function pad(s, n)
    local t = chars(s)
    if #t >= n then return table.concat(t, "", 1, n) end
    return s .. string.rep(" ", n - #t)
end

-- "now", "40s", "12m", "3h", "5d", "-"
local function age_text(e)
    if not e then return "-" end
    if e < 30 then return "now" end
    if e < 60 then return e .. "s" end
    if e < 3600 then return (e // 60) .. "m" end
    if e < 86400 then return (e // 3600) .. "h" end
    return (e // 86400) .. "d"
end

local function duration(s)
    if s < 60 then return s .. " s" end
    if s < 3600 then return (s // 60) .. " min" end
    return string.format("%d h %d min", s // 3600, (s // 60) % 60)
end

-- ---------------------------------------------------------------------------
-- nodes and names
-- ---------------------------------------------------------------------------
local nodes, by_num, me_num = {}, {}, 0
local msgs, partners, data_seen = {}, {}, nil   -- see refresh_data()

-- The whole list only where it is shown (the destinations, the map). The
-- chat asks for the nodes it names, one by one: 80 node tables were most
-- of the heap on the board.
local function refresh_nodes(all, with_pos)
    nodes, by_num = {}, {}
    if all then
        -- the map asks for light nodes (API 0.10.0): number, short name,
        -- heard, position; an older firmware sends full ones, which work too
        nodes = M.nodes(with_pos, with_pos) or {}
        for _, n in ipairs(nodes) do by_num[n.num] = n end
    end
    local me = M.me()
    me_num = me and me.num or 0
end

-- a node by number, or nil; false in by_num = asked, not known
local function node(num)
    local n = by_num[num]
    if n == nil then
        n = M.node(num) or false
        by_num[num] = n
    end
    return n or nil
end

local function name(num)
    if num == me_num and num ~= 0 then return "me" end
    local n = node(num)
    if n and n.short_name ~= "" then return n.short_name end
    return "!" .. hex4(num)
end

local channels = {}
local function refresh_channels()
    channels = M.channels() or {}
end

local function channel_name(c)
    for _, ch in ipairs(channels) do
        if ch.index == c then return "#" .. ((ch.name ~= "") and ch.name or tostring(c)) end
    end
    return "#" .. c
end

local function channel_exists(c)
    for _, ch in ipairs(channels) do if ch.index == c then return true end end
    return false
end

local function heard_lately(n) return n.heard and n.heard <= ONLINE_S end

-- ---------------------------------------------------------------------------
-- the chat
-- ---------------------------------------------------------------------------
local function in_conv(m)
    if dest == BCAST then return m.to == BCAST and m.channel == chan end
    return m.to ~= BCAST and (m.from == dest or m.to == dest)
end

-- On a channel nobody answers: the best is hearing a neighbour repeat it.
-- In a direct chat the recipient's node confirms. Words, not [>]/[X]: on
-- the bench [X] was read as "received".
local function mark(m)
    if not m.outgoing then return "" end
    local d = m.delivery
    if d == "failed" then return (m.to == BCAST) and " [nobody]" or " [failed]" end
    if d == "delivered" then return " [delivered]" end
    if d == "relayed" then return (m.to == BCAST) and " [heard]" or " [relayed]" end
    return " [...]"
end

-- word wrap at COLS characters; a word longer than a line is cut
local function wrap(s)
    local t, out, i = chars(s), {}, 1
    while i <= #t and #out < MSG_LINES do
        local j = math.min(i + COLS - 1, #t)
        if j < #t then
            local k = j
            while k > i and t[k + 1] ~= " " and t[k] ~= " " do k = k - 1 end
            if k > i then j = k end
        end
        out[#out + 1] = table.concat(t, "", i, j)
        i = j + 1
        while t[i] == " " do i = i + 1 end
    end
    return out
end

local function composing() return M.state() == "ready" and view == "chat" end

local function visible_rows()
    local bottom = composing() and COMPOSE_Y or (FOOT_Y - 4)
    return (bottom - (LIST_Y + 2)) // ROW
end

-- The lines of the chat, oldest first, built from the NEWEST message back
-- and only until `need` lines are there: the screen shows a dozen, and
-- wrapping every message at every key made heaps of garbage (each text is
-- split into a table of characters).
local function chat_lines(msgs, need)
    local back = {}
    local i = #msgs
    while i >= 1 and #back < need do
        local m = msgs[i]
        if in_conv(m) then
            local who = m.outgoing and "me" or name(m.from)
            local w = wrap(who .. ": " .. m.text .. mark(m))
            for k = #w, 1, -1 do back[#back + 1] = { w[k], k > 1 } end
        end
        i = i - 1
    end
    local lines = {}
    for k = #back, 1, -1 do lines[#lines + 1] = back[k] end
    return lines
end

local function draw_chat(msgs)
    local vis = visible_rows()
    local lines = chat_lines(msgs, vis + scroll + 1)
    if #lines == 0 then
        line_text(LIST_Y, "Nothing here yet.")
        line_text(LIST_Y + ROW, "Messages appear as they arrive,")
        line_text(LIST_Y + 2 * ROW, "also while you use other apps.")
        line_text(LIST_Y + 3 * ROW, "SEARCH: other channels, nodes.")
        return
    end
    -- `need` is one line more than the screen and the scroll: while older
    -- messages exist, max stays above scroll and UP keeps going (the window
    -- of refresh_data grows with it); at the real top it stops
    local max = math.max(0, #lines - vis)
    if scroll > max then scroll = max end
    local last = #lines - scroll
    local first = math.max(1, last - vis + 1)
    local y = LIST_Y + (vis - (last - first + 1)) * ROW
    for i = first, last do
        -- continuation lines are indented: where a message starts shows
        G.text(lines[i][2] and 20 or 8, y, lines[i][1], BLACK, 2)
        y = y + ROW
    end
end

-- Prefix and draft as one stream, cut every COLS bytes (the draft holds
-- one byte per character): the cursor's row and column are a division away.
local function draw_compose()
    G.fill_rect(6, COMPOSE_Y, W - 12, 2, BLACK)
    local prefix = ((dest == BCAST) and channel_name(chan) or name(dest)) .. "> "
    local pchars = chars(prefix)
    local stream = {}
    for _, c in ipairs(pchars) do stream[#stream + 1] = c end
    for i = 1, #draft do stream[#stream + 1] = draft:sub(i, i) end
    local p = #pchars + cur
    local rc = p // COLS
    local r0 = math.max(0, rc - 1)
    for r = 0, COMPOSE_ROWS - 1 do
        local from = (r0 + r) * COLS
        if from > #stream then break end
        local y = COMPOSE_Y + 6 + r * ROW
        G.text(8, y, table.concat(stream, "", from + 1, math.min(#stream, from + COLS)), BLACK, 2)
        if r0 + r == rc then G.fill_rect(8 + (p % COLS) * 12, y, 2, 16, BLACK) end
    end
end

local function insert(ch)
    if #utf8_of(draft) + #utf8_of(ch) > UTF8_MAX then notice("Message full"); return end
    draft = draft:sub(1, cur) .. ch .. draft:sub(cur + 1)
    held = ACCENT[ch] and { pos = cur + 1, ch = ch, t = orion.sys.ms() } or nil
    cur = cur + 1
end

local function backspace()
    if cur == 0 then return end
    draft = draft:sub(1, cur - 1) .. draft:sub(cur + 1)
    cur = cur - 1
end

local function send()
    if draft == "" then return end
    if dest == BCAST and not channel_exists(chan) then chan = 0 end
    -- always asking for an ACK, as the phone apps do: a direct message is
    -- confirmed by the recipient, a channel message by a neighbour repeating it
    local opts = { channel = (dest == BCAST) and chan or 0, ack = true }
    if dest ~= BCAST then opts.to = dest end
    local id, why = M.send(utf8_of(draft), opts)
    if id then
        draft, cur, scroll = "", 0, 0
    elseif why and why:find("too soon") then notice("Wait 2 s, then ENTER")
    elseif why and why:find("bytes") then notice("Too long")
    elseif why == "not ready" then notice("Radio not ready")
    else notice("Send failed") end
end

-- ---------------------------------------------------------------------------
-- destinations: channels, direct chats, nodes
-- ---------------------------------------------------------------------------
local entries, n_chan, n_dm = {}, 0, 0

local function entry_key(e) return e.kind .. ":" .. (e.num or e.chan) end

local function build_list(partners)
    entries = {}
    for _, ch in ipairs(channels) do entries[#entries + 1] = { kind = "chan", chan = ch.index } end
    n_chan = #entries
    local seen_dm = {}
    local function add_dm(num)
        if num == 0 or num == me_num or seen_dm[num] then return end
        seen_dm[num] = true
        entries[#entries + 1] = { kind = "dm", num = num }
    end
    -- the one we are about to start, before it has a message
    if dest ~= BCAST then add_dm(dest) end
    for _, num in ipairs(partners) do add_dm(num) end
    n_dm = #entries - n_chan
    -- nodes: fewer hops first, unknown last, then by name. Not by age: the
    -- row under the cursor would keep jumping.
    local ns = {}
    for _, n in ipairs(nodes) do
        if n.num ~= me_num and not seen_dm[n.num] and (all_nodes or heard_lately(n)) then ns[#ns + 1] = n end
    end
    table.sort(ns, function(a, b)
        local ha, hb = a.hops or 99, b.hops or 99
        if ha ~= hb then return ha < hb end
        if a.short_name ~= b.short_name then return a.short_name < b.short_name end
        return (a.num & 0xFFFFFFFF) < (b.num & 0xFFFFFFFF)
    end)
    for _, n in ipairs(ns) do entries[#entries + 1] = { kind = "node", num = n.num } end
end

local function sel_index()
    for i, e in ipairs(entries) do if entry_key(e) == sel_key then return i end end
    return math.min(1, #entries)
end

-- an envelope and a count at the right end of a row
local function envelope(right, y, n, c)
    local t = tostring(n)
    local x = right - G.text_width(t, 2) - 20
    G.rect(x, y + 3, 15, 10, c)
    G.line(x, y + 3, x + 7, y + 8, c)
    G.line(x + 14, y + 3, x + 7, y + 8, c)
    G.text(x + 20, y, t, c, 2)
end

local function draw_where()
    local vis = visible_rows()
    local si = sel_index()
    if si < list_top then list_top = math.max(1, si) end
    if si >= list_top + vis then list_top = si - vis + 1 end
    for r = 0, vis - 1 do
        local i = list_top + r
        local e = entries[i]
        if not e then break end
        local y = LIST_Y + r * ROW
        local on = (i == si)
        local c = on and WHITE or BLACK
        local here, unread, s = false, 0, ""
        if on then G.fill_rect(6, y - 2, W - 12, ROW, BLACK) end
        if e.kind == "chan" then
            here = (dest == BCAST and e.chan == chan)
            unread = M.unread(nil, e.chan)
            s = pad(channel_name(e.chan), 22) .. " " .. pad((e.chan == 0) and "primary" or "", 7)
        else
            local n = node(e.num)
            local et = age_text(n and n.heard)
            if e.kind == "dm" then
                here = (dest == e.num)
                unread = M.unread(e.num)
                s = "@" .. pad(name(e.num), 5) .. " " .. pad(n and n.long_name or "", 17) .. " " .. string.format("%4s", et)
            else
                local hp = (n.hops == 0) and "direct" or (n.hops and (n.hops .. " hop")) or "- hop"
                local sn = (n.snr and n.hops == 0) and string.format("%+.0fdB", n.snr) or ""
                -- no name yet: shown as Meshtastic does, by its id
                s = pad(n.short_name ~= "" and n.short_name or hex4(n.num), 4) .. " "
                    .. pad(n.long_name ~= "" and n.long_name or n.id, 16) .. " "
                    .. string.format("%4s", et) .. " " .. pad(hp, 6) .. " " .. sn
            end
        end
        if here then s = s .. " <" end
        G.text(10, y, s, c, 2)
        if unread > 0 then envelope(W - 12, y, unread, c) end
        -- a line under the last channel and under the last direct chat
        if i == n_chan or (n_dm > 0 and i == n_chan + n_dm) then G.fill_rect(6, y + ROW - 3, W - 12, 1, c) end
    end
    if #entries == n_chan + n_dm then
        local r = #entries - list_top + 1
        if r < vis then
            line_text(LIST_Y + r * ROW, all_nodes and "(the node knows no other node)"
                                                   or "(no node heard in the last 2 h)", 10)
        end
    end
end

-- ---------------------------------------------------------------------------
-- GPS page and map: a module in data/, loaded the first time they open.
-- The app as one file is over the 32 KB a script may be, and most users
-- never open the map: it costs no heap until then.
-- ---------------------------------------------------------------------------
local mapmod = nil

local function map_module()
    if mapmod == nil then
        -- compiling the module needs room: the copies of what the service
        -- holds go first, refresh_data() reads them again afterwards
        nodes, by_num, channels, msgs, partners, data_seen = {}, {}, {}, {}, {}, nil
        collectgarbage()
        local fn, why = load_module("map")
        if not fn then
            -- "cannot open" when the file is not installed, or "not enough memory"
            mapmod = false
            notice("Map: " .. tostring(why):sub(1, 24))
        else
            mapmod = fn()({
                G = G, M = M, ROW = ROW, LIST_Y = LIST_Y, FOOT_Y = FOOT_Y, ONLINE_S = ONLINE_S,
                line_text = line_text, age_text = age_text, duration = duration, pad = pad, name = name,
                heard_lately = heard_lately,
                nodes = function() return nodes end,
                me = function() return me_num end,
                all = function() return all_nodes end,
                set_all = function(v) all_nodes = v end,
                gps_view = function() view = "gps" end,
            })
        end
    end
    return mapmod or nil
end

-- ---------------------------------------------------------------------------
-- screen
-- ---------------------------------------------------------------------------
local function waiting(what)
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    bold(16, TOP + 8, what)
    G.text(16, TOP + 40, "the screen waits until this ends", BLACK, 2)
    G.present()
end

local function radio_toggle()
    if M.state() == "off" then
        waiting("Starting the radio...")
        local ok = M.on()
        -- the radio is the user's, not this app's: it stays on at exit
        M.keep_on()
        if not ok then notice("Could not start the radio") end
    else
        waiting("Shutting the node down...")
        M.off()
    end
    scroll = 0
    dirty = true
end

-- What the service holds, read again only when it says something changed
-- (not at every draw: typing redraws at every key). On the board 80 nodes
-- and 64 messages are ~60 KB of the 128 of the heap, so the old copy is
-- dropped and collected BEFORE the new one is built: two at once ran out
-- of memory on the first MESH board (5/12/2026).
-- Only what the view on screen needs: the messages of the conversation
-- open (filtered by the firmware), the direct partners for the list, the
-- positions for the map.

local function refresh_data()
    -- The chat asks the firmware only for the newest messages it can show,
    -- a window that grows in steps of 16 as the user scrolls up (API
    -- 0.10.0: messages(from, to, channel, last)). Each message is at least
    -- one line, so `rows` messages always fill `rows` lines.
    local window = 0
    if view == "chat" then window = ((visible_rows() + scroll + 4) // 16 + 1) * 16 end
    local key = M.changed() .. view .. dest .. ":" .. chan .. ":" .. window
    if key == data_seen then return end
    nodes, by_num, channels, msgs, partners = {}, {}, {}, {}, {}
    collectgarbage()
    refresh_nodes(view == "where" or view == "map", view == "map")
    refresh_channels()
    if view == "chat" then
        msgs = M.messages(1, (dest ~= BCAST) and dest or nil, chan, window) or {}
        -- a firmware older than 0.10.0 ignores `last` and sends them all:
        -- keep the window anyway, so the rest is garbage at once
        if #msgs > window then
            local t = {}
            for i = #msgs - window + 1, #msgs do t[#t + 1] = msgs[i] end
            msgs = t
            collectgarbage()
        end
    elseif view == "where" then partners = M.conversations() or {} end
    data_seen = key
end

local function draw()
    local st = M.state()
    -- The map module is loaded BEFORE the data: it drops what is held to
    -- make room, and loaded after the nodes it threw them away and had them
    -- read again on top of itself. Leaving the map and the GPS page, it is
    -- dropped: its room goes back to the chat.
    local mm = (view == "gps" or view == "map") and map_module() or nil
    if mm == nil and mapmod then mapmod = nil; collectgarbage() end
    refresh_data()
    seen = M.changed()

    if dest == BCAST and not channel_exists(chan) and #channels > 0 then chan = channels[1].index end
    local p = (view == "gps" or view == "map") and pos or nil
    if view == "map" and mm then mm.prepare(p) end

    G.clear(WHITE)
    G.set_font(G.system_font(2))
    local y = TOP + 4
    local title
    if view == "chat" and st == "ready" then
        if dest == BCAST then title = channel_name(chan)
        else
            local n = node(dest)
            title = clip("@" .. name(dest) .. ((n and n.long_name ~= "") and (" " .. n.long_name) or ""), 23)
        end
    elseif view == "where" and st == "ready" then title = "WHERE"
    elseif view == "map" and st == "ready" then title = "MAP"
    else title = ((view == "gps") and "GPS " or "MESH") .. "  " .. st:upper() end
    bold(10, y, title)

    if view == "chat" and st == "ready" then
        if M.unread(dest ~= BCAST and dest or nil, chan) > 0 then
            M.mark_read(dest ~= BCAST and dest or nil, chan)
            -- our own marking is not news, and the copy we hold is still good
            seen = M.changed()
            data_seen = seen .. view .. dest .. ":" .. chan
        end
    end

    -- right of the title: a notice first, then what is worth knowing
    local right
    local radio = (st == "ready") and M.radio() or nil
    if notice_txt then right = notice_txt
    elseif radio and radio.region_unset then right = "NO REGION SET"
    elseif st == "ready" then
        local u = #utf8_of(draft)
        if composing() and u > UTF8_MAX - 40 then right = (UTF8_MAX - u) .. " left"
        elseif view == "map" and p and mm then right = mm.ring()
        elseif view == "where" and all_nodes then
            local k = 0
            for _, n in ipairs(nodes) do if n.num ~= me_num then k = k + 1 end end
            right = k .. " known"
        else
            right = M.heard(ONLINE_S) .. " heard 2h"
        end
    end
    if right then
        local w = G.text_width(right, 2)
        G.text(W - 10 - w, y, right, BLACK, 2)
        if view == "chat" and st == "ready" then
            local elsewhere = M.unread()
            if elsewhere > 0 then envelope(W - 10 - w - 16, y, elsewhere, BLACK) end
        end
    end
    G.fill_rect(6, y + ROW, W - 12, 2, BLACK)

    if view == "gps" then if mm then mm.gps(p) end
    elseif view == "map" then if mm then mm.map(p) end
    elseif st == "off" then
        line_text(LIST_Y, "Radio off.")
        line_text(LIST_Y + ROW, "ENTER turns it on (about 3 s).")
        line_text(LIST_Y + 2 * ROW, "With it on the battery lasts days,")
        line_text(LIST_Y + 3 * ROW, "not weeks: turn it off when idle.")
    elseif st == "connecting" then line_text(LIST_Y, "Connecting to the node...")
    elseif st == "no answer" then
        line_text(LIST_Y, "The node does not answer.")
        line_text(LIST_Y + ROW, "Not configured? See docs.")
    elseif view == "chat" then
        draw_chat(msgs)
        draw_compose()
    else
        build_list(partners)
        draw_where()
    end

    local f
    if view == "gps" then f = (st == "off") and "ENTER radio on   ESC chat" or "SEARCH map   ESC chat   MENU options"
    elseif view == "map" then
        f = (st == "off") and "ENTER radio on   ESC chat"
            or (all_nodes and "UP/DN zoom  LEFT heard 2h  SEARCH GPS" or "UP/DN zoom  RIGHT all nodes  SEARCH GPS")
    elseif st == "off" then f = "ENTER radio on   ESC back"
    elseif st ~= "ready" then f = "MENU radio off   ESC back"
    elseif view == "chat" then f = "ENTER send  SEARCH where  MENU options"
    elseif all_nodes then f = "ENTER open  LEFT heard 2h  SEARCH chat"
    else f = "ENTER open  RIGHT all nodes  SEARCH chat" end
    footer(f)
    G.present()
end

-- ---------------------------------------------------------------------------
-- menus
-- ---------------------------------------------------------------------------
local function sleep_index() return orion.pref.get("sleep", 2) end

local function apply_sleep()
    local s = SLEEP_S[sleep_index()] or 10
    orion.sys.sleep_after(s * 1000)
end

local function settings_menu()
    local r = M.radio()
    local s = SLEEP_S[sleep_index()]
    local bt = (not r or r.bluetooth == nil) and "[?] Node Bluetooth" or (r.bluetooth and "[x] Node Bluetooth" or "[ ] Node Bluetooth")
    local opts = {
        (M.sound() and "[x]" or "[ ]") .. " Sound on message",
        "Sleep after: " .. ((s == 0) and "never" or (s .. " s")),
        bt,
        "Hop limit: " .. ((r and r.known) and tostring(r.hop) or "?"),
    }
    local i = orion.ui.choose("Settings", opts)
    if i == 1 then
        M.sound(not M.sound())
    elseif i == 2 then
        local o = {}
        for k, v in ipairs(SLEEP_S) do
            o[k] = ((k == sleep_index()) and "[x] " or "[ ] ") .. ((v == 0) and "never" or (v .. " s"))
        end
        local k = orion.ui.choose("Sleep after no key for", o)
        if k then orion.pref.set("sleep", k); apply_sleep() end
    elseif i == 3 then
        -- the node saves and reboots by itself (~10 s of "connecting")
        if M.state() ~= "ready" then notice("Turn the radio on first")
        elseif not r or r.bluetooth == nil then notice("Node settings not read yet")
        elseif not M.set_bluetooth(not r.bluetooth) then notice("Could not send")
        else notice(r.bluetooth and "Node BT off, restarting" or "Node BT on, restarting") end
    elseif i == 4 then
        if M.state() ~= "ready" then notice("Turn the radio on first")
        elseif not r or not r.known then notice("Node settings not read yet")
        else
            local o = {}
            for h = 1, 7 do o[h] = ((h == r.hop) and "[x] " or "[ ] ") .. h .. ((h == 3) and "  (default)" or "") end
            local h = orion.ui.choose("Hop limit: times our packets repeat", o)
            if h and h ~= r.hop then
                notice(M.set_hop(h) and ("Hop limit " .. h .. " sent") or "Could not send")
            end
        end
    end
    dirty = true
end

local function main_menu()
    local opts = { (M.state() == "off") and "Turn radio on" or "Turn radio off", "Map & GPS", "Settings..." }
    if dest ~= BCAST then opts[4] = "Back to the channel" end
    local i = orion.ui.choose("Mesh", opts)
    if i == 1 then radio_toggle()
    elseif i == 2 then view = "map"
    elseif i == 3 then settings_menu()
    elseif i == 4 then dest = BCAST end
    dirty = true
end

-- ---------------------------------------------------------------------------
-- keys
-- ---------------------------------------------------------------------------
local function key_chat(ev)
    local k = ev.key
    if k == K.SEARCH then view = "where"; sel_key = (dest == BCAST) and ("chan:" .. chan) or ("dm:" .. dest); return end
    if k == K.ENTER then send(); return end
    if k == K.UP then scroll = scroll + 1; return end           -- clamped when drawn
    if k == K.DOWN then if scroll > 0 then scroll = scroll - 1 end; return end
    if k == K.LEFT then if cur > 0 then cur = cur - 1 end; return end
    if k == K.RIGHT then if cur < #draft then cur = cur + 1 end; return end
    if k == K.BACK or k == K.DEL then backspace(); return end
    if ev.ch then insert(ev.ch) end
end

local function key_where(ev)
    local k = ev.key
    if k == K.SEARCH then view = "chat"; return end
    if k == K.RIGHT or k == K.LEFT then all_nodes = (k == K.RIGHT); return end
    local si = sel_index()
    if k == K.ENTER then
        local e = entries[si]
        if not e then return end
        if e.kind == "chan" then dest, chan = BCAST, e.chan else dest = e.num end
        view, scroll = "chat", 0
        return
    end
    if k == K.UP and si > 1 then sel_key = entry_key(entries[si - 1])
    elseif k == K.DOWN and si < #entries then sel_key = entry_key(entries[si + 1]) end
end

local function on_key(ev)
    notice_txt = nil
    dirty = true
    if ev.key == K.ESC then
        if view ~= "chat" then view = "chat"; return end
        orion.sys.exit()           -- the draft is lost, the radio stays as it is
        return
    end
    if ev.key == K.MENU then main_menu(); return end
    if M.state() ~= "ready" then
        if ev.key == K.ENTER and M.state() == "off" then radio_toggle() end
        return
    end
    if view == "chat" then key_chat(ev)
    elseif view == "where" then key_where(ev)
    elseif view == "gps" then if ev.key == K.SEARCH then view = "map" end
    elseif map_module() then map_module().key(ev) end
end

-- ---------------------------------------------------------------------------
function init()
    orion.sys.set_fps(10)
    orion.sys.status_bar(true)
    if not M or not M.changed then
        G.clear(WHITE)
        G.set_font(G.system_font(2))
        bold(10, TOP + 4, "MESH")
        G.text(12, LIST_Y, M and "This app needs firmware API 0.8.0." or "This board has no radio module.", BLACK, 2)
        footer("ESC back")
        G.present()
        return
    end
    if not M.present() then
        view = "none"
    end
    apply_sleep()
end

function update()
    if not M or not M.changed or view == "none" then
        for ev in orion.input.events() do
            if ev.kind == "down" and ev.key == K.ESC then orion.sys.exit() end
        end
        if view == "none" then
            if dirty then
                dirty = false
                G.clear(WHITE)
                G.set_font(G.system_font(2))
                bold(10, TOP + 4, "MESH")
                G.text(12, LIST_Y, "This board has no radio module.", BLACK, 2)
                G.text(12, LIST_Y + ROW, "Its GPS is in the GPS app.", BLACK, 2)
                footer("ESC back")
                G.present()
            end
        end
        return
    end

    for ev in orion.input.events() do
        if ev.kind == "down" then on_key(ev)
        elseif held and ev.ch == held.ch then held = nil end
    end

    local now = orion.sys.ms()
    -- a vowel held: the plain one went in at once, it becomes accented
    if held and now - held.t >= HOLD_MS then
        local acc = ACCENT[held.ch]
        if draft:sub(held.pos, held.pos) == held.ch and #utf8_of(draft) < UTF8_MAX then
            draft = draft:sub(1, held.pos - 1) .. string.char(acc) .. draft:sub(held.pos + 1)
            dirty = true
        end
        held = nil
    end
    if notice_txt and now - notice_t > 3000 then notice_txt = nil; dirty = true end
    -- the service changes by itself: a message, a node, the end of a config
    if M.changed() ~= seen then dirty = true end
    -- the GPS page and the map keep the node asked: position() polls the
    -- node every 30 s for 2 s after the last call, so it is called every
    -- frame; they redraw for the ages once a second / every 30 s
    if view == "gps" or view == "map" then pos = M.position() end
    if view == "gps" and now - t_tick >= 1000 then t_tick = now; dirty = true end
    if view == "map" and now - t_tick >= 30000 then t_tick = now; dirty = true end
    if dirty then dirty = false; draw() end
end

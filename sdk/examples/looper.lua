-- looper.lua: a four-track loop station.
-- category: music
-- name: Looper
-- description: Four-track loop station
--
-- Record a phrase from the microphone, it plays back in a loop, play over
-- it on the other tracks. The first recording sets the length of the loop;
-- the others last as long, or two or four times as long.
--
-- Keys:
--   1 2 3 4   on an empty track: record; again: close the loop and play
--             on a track that plays: overdub (add to it); again: stop adding
--   UP/DOWN   choose the track, ENTER = the number key of that track
--   LEFT/RIGHT  its volume      M  mute it      DEL  clear it
--   U or SHIFT+BACK  undo the last take
--   SPACE     play / stop       MENU  microphone, delay, clear all, help
--   H         the help page
--   ESC       quit (the loops are lost)
--
-- Use wired headphones. With the speaker the internal microphone hears the
-- loop and records it again (feedback); with Bluetooth the loop reaches
-- your ears a quarter of a second late, and what you play over it lands
-- late too.
--
-- The engine runs in the firmware (orion.looper, API 0.4.0): 48 kHz mono,
-- the tracks in the large memory, mixed in the audio interrupt. This app
-- only sends commands and draws.

local G = orion.gfx
local L = orion.looper
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local min, max, fl = math.min, math.max, math.floor
local F_SMALL, F_BIG, W, H

local HEAD_H, FOOT_H = 28, 26
local SIDE_W = 150                      -- the counter
local TL_X0 = SIDE_W + 46               -- the timeline: waveforms and playhead
local TL_X1                              -- right edge
local ROW_Y0, ROW_H = HEAD_H + 8, 64
local SECONDS = 14                      -- per track

local st = {}                           -- status, filled in place
local sel = 1
local source = "internal"
local err_msg                           -- why the looper could not open
local full = true                       -- the whole screen must be sent
local full_ms, side_ms = 0, 0
local shown_x                           -- playhead column on the panel
local prev_sig, prev_side = "", ""
local help_top                          -- first line of the help page, nil = closed
local help_full = true

-- The help page. orion.ui.notice() shows one line for two seconds: the
-- explanation did not fit and could not be read (3/12/2026). Each line is
-- at most 42 characters, what scale 2 fits on the panel.
local HELP = {
    "HOW TO MAKE A LOOP",
    "1  Plug in wired headphones.",
    "2  Press 1: it records from the mic.",
    "3  Press 1 again: the loop closes and",
    "   plays. Its length is set now.",
    "4  Press 2, 3 or 4 to record on top,",
    "   as long as the loop, or 2 or 4 times.",
    "5  Press the number of a playing track",
    "   to add to it; press again to stop.",
    "",
    "KEYS",
    "1-4         record, close, add to it",
    "UP/DOWN     choose a track",
    "ENTER       the number key of that track",
    "LEFT/RIGHT  volume of the track",
    "M           mute the track",
    "DEL         clear the track",
    "U           undo the last take",
    "SPACE       play / stop",
    "MENU        mic, delay, clear all, help",
    "H           this page",
    "ESC         quit (the loops are lost)",
    "",
    "GOOD TO KNOW",
    "On the speaker the mic hears the loop",
    "and records it again: use headphones.",
    "Bluetooth plays ~0.25 s late, and what",
    "you play over it lands late too.",
    "Takes land late or early? MENU > Delay",
    "correction moves them (default 45 ms).",
    "Headset mic (MENU > Microphone): from",
    "firmware V3 0.17. Not tried on the",
    "board yet: if it stays silent, use the",
    "internal one.",
}

local function draw_help()
    local top_y, row_h = HEAD_H + 8, 22
    local rows = (H - FOOT_H - top_y) // row_h
    G.clear(WHITE)
    G.fill_rect(0, 0, W, HEAD_H, BLACK)
    G.text(10, 2, "LOOPER  -  HOW IT WORKS", WHITE, 2)
    for i = 0, rows - 1 do
        local s = HELP[help_top + i + 1]
        if s then
            local titolo = (s ~= "") and (s == s:upper()) and not s:match("^%d")
            G.text(10, top_y + i * row_h, s, BLACK, 2)
            if titolo then G.text(11, top_y + i * row_h, s, BLACK, 2) end
        end
    end
    local last = max(0, #HELP - rows)
    local pos = (last == 0) and "" or string.format("%d/%d", help_top + 1, last + 1)
    G.fill_rect(0, H - FOOT_H, W, FOOT_H, BLACK)
    G.text(10, H - FOOT_H + 6, "UP/DOWN scroll   ESC back", WHITE, 2)
    G.text(W - 10 - G.text_width(pos, 2), H - FOOT_H + 6, pos, WHITE, 2)
    return rows
end

local function help_update()
    local rows = (H - FOOT_H - (HEAD_H + 8)) // 22
    local last = max(0, #HELP - rows)
    for ev in orion.input.events() do
        if ev.kind == "down" then
            local k = ev.key
            if k == K.UP then help_top = max(0, help_top - 1); help_full = true
            elseif k == K.DOWN then help_top = min(last, help_top + 1); help_full = true
            elseif k == K.LEFT then help_top = max(0, help_top - rows); help_full = true
            elseif k == K.RIGHT then help_top = min(last, help_top + rows); help_full = true
            elseif k == K.ESC or k == K.MENU or k == K.ENTER or ev.ch == "h" or ev.ch == "H" then
                help_top = nil; full = true
                return
            end
        end
    end
    if help_full then
        draw_help()
        if G.present() then help_full = false end
    end
end

-- ----------------------------------------------------------------- greys --
local BAYER = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 }
local GREY = {}
for l = 0, 16 do
    local p = {}
    for r = 0, 7 do
        local b = 0
        for x = 0, 7 do
            if BAYER[(r % 4) * 4 + (x % 4) + 1] < l then b = b | (0x80 >> x) end
        end
        p[r + 1] = b
    end
    GREY[l] = p
end
local function grey(l, x, y, w, h) G.set_pattern(GREY[l]); G.fill_rect(x, y, w, h, BLACK); G.set_pattern(nil) end

local function secs(frames) return string.format("%.1f", frames / 48000) end

local function open_looper()
    local ok, why = L.open(source, SECONDS)
    err_msg = (not ok) and tostring(why) or nil
    L.latency(orion.pref.get("latency", 45))
    full = true
end

-- ---------------------------------------------------------------- layout --
-- The timeline spans the longest track; shorter ones are drawn repeated,
-- which is how they sound.
local function span()
    local m = st.master or 0
    for i = 1, 4 do
        local t = st.tracks and st.tracks[i]
        if t and t.length > m then m = t.length end
    end
    return m
end

local function playhead_x()
    local m = span()
    if m == 0 or not st.playing then return nil end
    local e = st.elapsed % m
    return TL_X0 + fl(e * (TL_X1 - TL_X0) / m)
end

local function row_y(i) return ROW_Y0 + (i - 1) * ROW_H end

-- ------------------------------------------------------------------ draw --
local function draw_header()
    G.fill_rect(0, 0, W, HEAD_H, BLACK)
    G.set_font(F_BIG)
    G.text(10, 2, "LOOPER", WHITE, 2)
    G.set_font(F_SMALL)
    local s = ((source == "headset") and "HEADSET MIC" or "INTERNAL MIC") .. "  " .. (st.output or ""):upper()
    G.text(W - 10 - G.text_width(s, 2), 7, s, WHITE, 2)
end

local function badge(text, y, inv)
    G.set_font(F_SMALL)
    local w = G.text_width(text, 2) + 16
    local x = (SIDE_W - w) // 2
    if inv then G.fill_rect(x, y, w, 22, BLACK) else G.rect(x, y, w, 22, BLACK) end
    G.text(x + 8, y + 4, text, inv and WHITE or BLACK, 2)
end

-- The counter: what the loop is doing, how long it is, where it is.
local function draw_side()
    local cx = SIDE_W // 2
    G.fill_rect(0, HEAD_H, SIDE_W, H - HEAD_H - FOOT_H, WHITE)
    local rec = st.recording or 0
    local first = rec > 0 and st.tracks[rec].state == "recording"
    local label = (rec > 0) and ((first and "REC " or "DUB ") .. rec) or (st.playing and "PLAYING" or "STOPPED")
    badge(label, HEAD_H + 10, rec > 0 or st.playing)

    G.set_font(F_BIG)
    local big, small, frac
    if first then
        big, small = secs(st.recorded), "max " .. secs(st.max) .. " s"
        frac = st.recorded / st.max
    elseif (st.master or 0) > 0 then
        big, small = secs(st.position), "of " .. secs(st.master) .. " s"
        frac = st.position / st.master
    else
        big, small, frac = "0.0", "no loop yet", 0
    end
    G.text(cx - G.text_width(big, 4) // 2, HEAD_H + 44, big, BLACK, 4)
    G.set_font(F_SMALL)
    G.text(cx - G.text_width(small, 2) // 2, HEAD_H + 96, small, BLACK, 2)

    -- a bar that fills as the loop goes round, a tick every second
    local bx, by, bw, bh = 14, HEAD_H + 122, SIDE_W - 28, 20
    grey(13, bx, by, bw, bh)
    G.fill_rect(bx, by, fl(bw * max(0, min(1, frac))), bh, BLACK)
    G.rect(bx, by, bw, bh, BLACK)
    local len = first and st.max or (st.master or 0)
    if len > 0 then
        local n = len // 48000
        for s = 1, n do
            local x = bx + fl(bw * s * 48000 / len)
            if x < bx + bw then G.fill_rect(x, by + bh, 1, (s % 4 == 0) and 6 or 3, BLACK) end
        end
    end

    -- the microphone level, in decibels: something must move when you play
    G.set_font(F_SMALL)
    G.text(14, H - FOOT_H - 52, "INPUT", BLACK, 2)
    local lv = st.input or 0
    local seg = (lv > 0) and fl((20 * math.log(lv / 1000, 10) + 54) / 4.5) or 0
    seg = max(0, min(12, seg))
    for k = 0, 11 do
        local x = 14 + k * 10
        if k < seg then G.fill_rect(x, H - FOOT_H - 32, 8, 14, BLACK)
        else G.rect(x, H - FOOT_H - 32, 8, 14, BLACK) end
    end
    G.fill_rect(SIDE_W - 1, HEAD_H, 1, H - HEAD_H - FOOT_H, BLACK)
end

local function draw_track(i)
    local t = st.tracks[i]
    local y = row_y(i)
    local on = (i == sel)
    -- the label: number, and what the track is doing
    local lx = SIDE_W + 6
    if on then G.fill_rect(lx, y, 34, ROW_H - 6, BLACK) else G.rect(lx, y, 34, ROW_H - 6, BLACK) end
    local fg = on and WHITE or BLACK
    G.set_font(F_BIG)
    G.text(lx + 11, y + 4, tostring(i), fg, 2)
    local iy = y + 34
    if t.state == "recording" or t.state == "overdub" then
        G.fill_rect(lx + 11, iy, 12, 12, fg)                -- a dot: recording
        if t.state == "overdub" then G.fill_rect(lx + 14, iy + 3, 6, 6, on and BLACK or WHITE) end
    elseif t.muted then
        G.set_font(F_SMALL); G.text(lx + 12, iy, "M", fg, 2)
    elseif t.state == "playing" then
        for k = 0, 5 do G.fill_rect(lx + 12 + k, iy + k, 1, 12 - 2 * k, fg) end   -- play
    end

    -- the waveform, mirrored around the middle of the row, repeated over
    -- the timeline when the track is shorter than it
    local x0, x1 = TL_X0, TL_X1
    local mid = y + (ROW_H - 6) // 2
    local hh = (ROW_H - 10) // 2
    G.fill_rect(x0, y, x1 - x0, ROW_H - 6, WHITE)
    local m = span()
    if t.state ~= "empty" then grey(12, x0, mid, x1 - x0, 1) end
    local len = (t.state == "recording") and max(st.recorded, 1) or t.length
    if len > 0 and m > 0 then
        local lvl = t.muted and 9 or (on and 0 or 4)
        for x = x0, x1 - 1, 2 do
            local f = ((x - x0) * m // (x1 - x0)) % len
            local a = t.wave[f * 32 // len + 1] or 0
            local h = a * hh // 255
            if h > 0 then grey(lvl, x, mid - h, 2, 2 * h) end
        end
    elseif t.state == "empty" then
        G.set_font(F_SMALL)
        G.text(x0 + 8, mid - 7, "empty - press " .. i .. " to record", BLACK, 2)
    end
    -- the volume, a thin bar under the row
    grey(13, x0, y + ROW_H - 5, x1 - x0, 3)
    G.fill_rect(x0, y + ROW_H - 5, (x1 - x0) * t.volume // 100, 3, BLACK)
    -- loop boundaries of a track longer than the master
    if (st.master or 0) > 0 and m > st.master then
        for k = 1, m // st.master - 1 do
            local bx = x0 + fl(k * st.master * (x1 - x0) / m)
            for yy = y, y + ROW_H - 8, 4 do G.fill_rect(bx, yy, 1, 2, BLACK) end
        end
    end
end

local function draw_playhead()
    local x = playhead_x()
    if not x then return end
    G.fill_rect(x - 1, ROW_Y0 - 4, 3, 4 * ROW_H - 2, BLACK)
    G.fill_rect(x - 4, ROW_Y0 - 6, 9, 3, BLACK)
end

local function draw_footer()
    G.fill_rect(0, H - FOOT_H, W, FOOT_H, BLACK)
    G.set_font(F_SMALL)
    local help = "1-4 REC/DUB  SPACE PLAY  U UNDO  M MUTE"
    G.text((W - G.text_width(help, 2)) // 2, H - FOOT_H + 6, help, WHITE, 2)
end

local function draw_warning()
    local msg
    if err_msg then msg = "Cannot open: " .. err_msg
    elseif st.output == "speaker" and source == "internal" then msg = "Speaker on: plug in headphones"
    elseif st.output == "bluetooth" then msg = "Bluetooth is late: use wired"
    end
    if not msg then return end
    G.set_font(F_SMALL)
    local w = G.text_width(msg, 2) + 20
    local x, y = TL_X0 + (TL_X1 - TL_X0 - w) // 2, H - FOOT_H - 26
    G.fill_rect(x, y, w, 22, BLACK)
    G.text(x + 10, y + 4, msg, WHITE, 2)
end

local function draw_all()
    -- a white rectangle and not clear(): clear() ignores the clip, and the
    -- strips below are drawn clipped
    G.fill_rect(0, 0, W, H, WHITE)
    draw_header()
    draw_side()
    for i = 1, 4 do draw_track(i) end
    draw_playhead()
    draw_warning()
    draw_footer()
end

-- Three things change on screen, at three paces. The tracks (states,
-- volumes, a waveform growing): the whole screen, at most 4 times a second.
-- The counter on the left: its own 150 columns, ~8 times a second. The
-- playhead: a few columns, every frame. A full frame takes 75 ms of the
-- panel; sending one for every flicker of the input meter would leave the
-- playhead no time to move.
local function tracks_sig()
    local p = { tostring(st.playing), st.master or 0, sel, st.output or "", err_msg or "" }
    for i = 1, 4 do
        local t = st.tracks[i]
        p[#p + 1] = t.state .. t.length .. t.volume .. tostring(t.muted)
        if t.state == "recording" or t.state == "overdub" then
            p[#p + 1] = (st.recorded or 0) // 12000 .. ":" .. t.wave[1] + t.wave[16] + t.wave[32]
        end
    end
    return table.concat(p, ",")
end

local function side_sig()
    local lv = st.input or 0
    local seg = (lv > 0) and fl((20 * math.log(lv / 1000, 10) + 54) / 4.5) or 0
    return table.concat({ st.recording or 0, tostring(st.playing), (st.position or 0) // 4800,
                          (st.recorded or 0) // 4800, seg }, ",")
end

-- --------------------------------------------------------------- actions --
local function press(i)
    local t = st.tracks[i]
    sel = i
    if st.recording == i then
        L.stop_record()                     -- closes the loop, or ends the overdub
    else
        local ok, why = L.record(i)         -- record if empty, overdub if not
        if not ok then orion.ui.notice(tostring(why)); full = true end
    end
    if t.state == "empty" and (st.master or 0) == 0 then full = true end
end

local function menu()
    local labels = {
        "Microphone: " .. ((source == "internal") and "internal" or "headset"),
        "Delay correction: " .. (orion.pref.get("latency", 45)) .. " ms",
        "Clear all tracks",
        "How it works",
    }
    local c = orion.ui.choose("Looper", labels)
    full = true
    if c == 1 then
        local s = orion.ui.choose("Microphone", { "Internal", "Headset (TRRS jack)" })
        if s then
            local want = (s == 2) and "headset" or "internal"
            if want ~= source then
                if (st.master or 0) > 0 and not orion.ui.confirm("Changing microphone clears the loops. Go on?") then return end
                source = want
                L.close()
                open_looper()
            end
        end
    elseif c == 2 then
        local v = tonumber(orion.ui.ask_text("Delay correction in ms (0-200)", tostring(orion.pref.get("latency", 45))))
        if v then
            v = max(0, min(200, fl(v)))
            orion.pref.set("latency", v)
            L.latency(v)
        end
    elseif c == 3 then
        if orion.ui.confirm("Clear all four tracks?") then L.clear() end
    elseif c == 4 then
        help_top, help_full = 0, true
    end
end

-- ------------------------------------------------------------- lifecycle --
function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    TL_X1 = W - 8
    F_SMALL, F_BIG = G.system_font(0), G.system_font(2)
    orion.sys.set_fps(30)
    source = orion.pref.get("source", "internal")
    if not L then err_msg = "this firmware has no looper"; return end
    open_looper()
end

function update()
    if help_top then help_update(); return end
    local K_ = K
    for ev in orion.input.events() do
        if ev.kind == "down" then
            local k = ev.key
            if k == K_.ESC then
                if (st.master or 0) == 0 or orion.ui.confirm("Quit? The loops are lost.") then
                    if L then L.close() end
                    orion.pref.set("source", source)
                    orion.sys.exit()
                    return
                end
                full = true
            elseif not L or err_msg then
                if k == K_.MENU then menu() end
            elseif ev.ch and ev.ch:match("^[1-4]$") then press(tonumber(ev.ch))
            elseif k == K_.ENTER then press(sel)
            elseif k == K_.UP then sel = (sel + 2) % 4 + 1
            elseif k == K_.DOWN then sel = sel % 4 + 1
            elseif k == K_.LEFT or k == K_.RIGHT then
                local v = st.tracks[sel].volume + ((k == K_.RIGHT) and 10 or -10)
                L.volume(sel, max(0, min(100, v)))
            elseif ev.ch == " " then L.play(not st.playing)
            elseif ev.ch == "m" or ev.ch == "M" then L.mute(sel, not st.tracks[sel].muted)
            elseif ev.ch == "u" or ev.ch == "U" or (k == K_.BACK and ev.shift) then
                if not L.undo() then orion.ui.notice("Nothing to undo"); full = true end
            elseif k == K_.DEL or k == K_.BACK then
                if st.tracks[sel].state ~= "empty" and orion.ui.confirm("Clear track " .. sel .. "?") then L.clear(sel) end
                full = true
            elseif k == K_.MENU then menu()
            elseif ev.ch == "h" or ev.ch == "H" then help_top, help_full = 0, true
            end
        end
    end

    if L then L.status(st) end
    if not st.tracks then
        st.tracks = {}
        for i = 1, 4 do st.tracks[i] = { state = "empty", length = 0, volume = 0, muted = false, level = 0, wave = {} } end
    end

    local now = orion.sys.ms()
    local tsig = tracks_sig()
    if tsig ~= prev_sig and now - full_ms >= 250 then full = true end

    if full then
        draw_all()
        if G.present() then
            full, full_ms, prev_sig = false, now, tsig
            prev_side, side_ms = side_sig(), now
            shown_x = playhead_x()
        end
        return
    end

    local ssig = side_sig()
    if ssig ~= prev_side and now - side_ms >= 120 then
        G.set_clip(0, 0, SIDE_W, H)
        draw_all()
        G.clear_clip()
        if G.present_area(0, 0, SIDE_W, H) then prev_side, side_ms = ssig, now end
        return
    end

    -- the playhead, on its own columns: old and new position
    local x = playhead_x()
    if x ~= shown_x then
        local a = min(x or shown_x, shown_x or x) - 6
        local b = max(x or shown_x, shown_x or x) + 7
        a, b = max(a, TL_X0 - 2), min(b, W)
        G.set_clip(a, 0, b - a, H)
        draw_all()
        G.clear_clip()
        if G.present_area(a, 0, b - a, H) then shown_x = x end
    end
end

function close()
    if L then L.close() end
end

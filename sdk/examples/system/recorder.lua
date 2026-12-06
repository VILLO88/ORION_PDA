-- recorder.lua: the voice recorder, a system app.
-- category: music
-- name: Recorder
-- description: Record from the microphone, listen to /records
--
-- The same screens as the recorder that was in the firmware up to V3 0.29
-- (ui_recorder.c), drawn the same way:
--   the list   a grid of cells on a grey screen: NEW RECORDING across the
--              top, under it the recordings two per row, newest first,
--              with length and date. ENTER on one plays it (through the
--              music queue: PLAY pauses from anywhere), ENTER again
--              pauses; ESC stops it, a second ESC leaves. DEL deletes
--              after asking, R renames.
--   recording  full screen on black: the large time, the file, the
--              microphone and its sensitivity, and the vertical level
--              meter on the right. ENTER stops (and asks for a name),
--              UP/DOWN change the sensitivity, ESC leaves WITHOUT
--              stopping: the recording goes on in the background, a dot
--              in the status bar says so, and reopening the app comes
--              back here.
--
-- THE RECORDING IS NOT IN THIS SCRIPT: the firmware writes the WAV
-- (48 kHz, mono, 16 bit) with a 166 ms margin. What the app reads is
-- orion.mic.rec_info(). AUDIO GAPS counts the 167 ms holes in the file
-- when something held the device too long; it must stay at zero.
--
-- The level meter is the current level of the last sixth of a second,
-- five times a second, with the peak held above it for half a second per
-- step: the held peak alone is a meter that only falls slowly.
--
-- Needs API 0.6.0 (rec_auto, rec_info, orion.music).

local G = orion.gfx
local MIC = orion.mic
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K

local W, H = 536, 336
local CY = 32                          -- below the system status bar
local FOOT_Y = H - 24
local DIR = "shared/records"

-- the firmware's own words for the five steps (mic_recorder.c)
local SENS = { "molto bassa", "bassa", "media", "alta", "molto alta" }

-- Meter scale, thirteen steps of 4 dB from -48 dBFS to 0: 32767 x
-- 10^(dB/20). Linear would be useless: speech at half a metre is around
-- -21 dBFS, a bar stuck at the bottom.
local VU = { 130, 207, 328, 519, 823, 1304, 2067, 3277, 5193, 8231, 13045, 20675, 32767 }
local VU_W = 48
local VU_X = W - 24 - VU_W             -- 464
local VU_CLIP_Y, VU_CLIP_H = CY + 2, 22
local VU_TOP, SEG_H, SEG_GAP = CY + 34, 12, 4
local VU_BOT = VU_TOP + #VU * (SEG_H + SEG_GAP)
local TIME_X, TIME_W = 28, 264

-- the list grid
local COLS, MARG, GAP_X, GAP_Y = 2, 8, 8, 6
local CELL_W = (W - 2 * MARG - GAP_X) // COLS          -- 256
local CELL_H = 48
local ACT_Y = CY + 6
local LIST_Y = ACT_Y + CELL_H + GAP_Y                  -- 92
local ROWS = 4                                          -- 3 while one plays
local BOTTOM_Y = LIST_Y + ROWS * (CELL_H + GAP_Y) - GAP_Y  -- 302
local CHECKER = { 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55 }

-- ------------------------------------------------------------------ state --
local view = "list"                    -- "list" or "rec"
local files = {}                       -- { name, size, modified }
local sel, top = 0, 0                  -- sel 0 = NEW RECORDING, n = file n
local dirty = true
local msg = ""                         -- why the last start failed
local hold, hold_ms, clip_seen = 0, 0, false
local shown_sec, t_vu, shown = -1, 0, ""

if not (MIC and MIC.rec_info and orion.music) then
    function init() end
    function update()
        G.clear(WHITE)
        G.text(14, 60, "This app needs firmware API 0.6.0.", BLACK, 2)
        G.present()
        for ev in orion.input.events() do
            if ev.kind == "down" and ev.key == K.ESC then orion.sys.exit() end
        end
    end
    return
end

-- ---------------------------------------------------------------- helpers --
local function bold(x, y, s, c) G.text(x, y, s, c, 2); G.text(x + 1, y, s, c, 2) end

local function centered(cx, y, s, c, sc)
    sc = sc or 2
    G.text(math.max(0, cx - G.text_width(s, sc) // 2), y, s, c, sc)
end

-- black cell; unselected it is white inside with a thick left edge
local function cell(x, y, w, h, is_sel)
    G.fill_rect(x, y, w, h, BLACK)
    if is_sel then return WHITE end
    G.fill_rect(x + 8, y + 2, w - 10, h - 4, WHITE)
    return BLACK
end

local function dot(cx, cy, r, c)
    for dy = -r, r do
        local dx = math.floor(math.sqrt(r * r - dy * dy))
        G.fill_rect(cx - dx, cy + dy, 2 * dx + 1, 1, c)
    end
end

-- 48 kHz mono 16 bit: 96000 bytes a second after the 44-byte header
local function seconds_of(size) return math.max(0, (size - 44) // 96000) end

-- `modified` is seconds since 1 January 2000
local function date_of(t)
    if not t or t <= 0 then return "00/00 00:00" end
    local days, rem = t // 86400, t % 86400
    local y = 2000
    while true do
        local len = (y % 4 == 0) and 366 or 365
        if days < len then break end
        days = days - len; y = y + 1
    end
    local md = { 31, (y % 4 == 0) and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    local m = 1
    while days >= md[m] do days = days - md[m]; m = m + 1 end
    return string.format("%02d/%02d %02d:%02d", days + 1, m, rem // 3600, rem % 3600 // 60)
end

local function scan()
    files = {}
    orion.fs.make_dir(DIR)
    for e in orion.fs.list(DIR) do
        local n = e.name
        if not e.is_dir and n:sub(1, 1) ~= "." and n:lower():sub(-4) == ".wav" then
            files[#files + 1] = { name = n, size = e.size, modified = e.modified }
        end
    end
    table.sort(files, function(a, b)
        if a.modified ~= b.modified then return a.modified > b.modified end
        return a.name > b.name
    end)
    if sel > #files then sel = #files end
end

local function select_file(name)
    for i, f in ipairs(files) do if f.name == name then sel = i end end
end

-- the recording playing or paused, by name, or nil
local function playing()
    local p = orion.music.info()
    if p.state == "stopped" or not p.path then return nil, p end
    if p.path:sub(1, #DIR + 1) ~= DIR .. "/" then return nil, p end
    return p.path:sub(#DIR + 2), p
end

-- --------------------------------------------------------------- the list --
local function file_cell(pos, is_sel, is_playing, f)
    local x = MARG + (pos % COLS) * (CELL_W + GAP_X)
    local y = LIST_Y + (pos // COLS) * (CELL_H + GAP_Y)
    local fg = cell(x, y, CELL_W, CELL_H, is_sel)
    local tx = x + 16
    if is_playing then
        for i = 0, 7 do G.fill_rect(tx + i, y + 6 + i // 2, 1, 16 - i, fg) end
        tx = tx + 14
    end
    local name = f.name:gsub("%.[wW][aA][vV]$", "")
    bold(tx, y + 7, name:sub(1, (x + CELL_W - 6 - tx) // 12), fg)
    local d = seconds_of(f.size)
    G.text(x + 16, y + 27, string.format("%d:%02d  %s", d // 60, d % 60, date_of(f.modified)), fg, 2)
end

local function draw_list()
    G.set_font(G.system_font(0))
    G.clear(WHITE)
    local pl, p = playing()
    local rows = pl and (ROWS - 1) or ROWS
    local visible = rows * COLS

    G.set_pattern(CHECKER)
    G.fill_rect(0, CY, W, BOTTOM_Y + 4 - CY, BLACK)
    G.set_pattern(nil)

    -- the action: fixed on top, outside the scrolling
    local aw = W - 2 * MARG
    local fg = cell(MARG, ACT_Y, aw, CELL_H, sel == 0)
    dot(MARG + 26, ACT_Y + 14, 7, fg)
    bold(MARG + 44, ACT_Y + 7, "NEW RECORDING", fg)
    local line
    if msg ~= "" then line = "can't start: " .. msg
    elseif #files == 0 then line = "nothing recorded yet"
    else line = #files .. " recording" .. ((#files == 1) and "" or "s") .. " in /records" end
    G.text(MARG + 44, ACT_Y + 27, line:sub(1, (aw - 52) // 12), fg, 2)

    if #files > 0 then
        if sel > 0 then
            local r = (sel - 1) // COLS
            if r < top // COLS then top = r * COLS end
            if r >= top // COLS + rows then top = (r - rows + 1) * COLS end
        end
        if #files <= visible then top = 0 end
        top = top - top % COLS
        for i = 0, visible - 1 do
            local idx = top + i + 1
            local f = files[idx]
            if not f then break end
            file_cell(i, sel == idx, pl == f.name, f)
        end
        -- more above or below: without a sign a cut list looks finished
        if top > 0 then G.fill_rect(W // 2 - 14, LIST_Y - 5, 28, 3, BLACK) end
        if top + visible < #files then
            G.fill_rect(W // 2 - 14, LIST_Y + rows * (CELL_H + GAP_Y) - GAP_Y + 1, 28, 3, BLACK)
        end
    end

    if pl then
        local x, w = MARG, W - 2 * MARG
        local y = BOTTOM_Y - CELL_H
        local bx, by, pbw, pbh = x + 16, y + 28, w - 26, 14
        cell(x, y, w, CELL_H, false)
        local s = ((p.state == "paused") and "PAUSED" or "PLAYING") .. "  " .. pl
        bold(bx, y + 7, s:sub(1, (w - 26) // 12), BLACK)
        G.fill_rect(bx, by, pbw, 2, BLACK)
        G.fill_rect(bx, by + pbh - 2, pbw, 2, BLACK)
        G.fill_rect(bx, by, 2, pbh, BLACK)
        G.fill_rect(bx + pbw - 2, by, 2, pbh, BLACK)
        if p.len > 0 then
            G.fill_rect(bx + 4, by + 4, math.min(pbw - 8, (pbw - 8) * p.pos // p.len), pbh - 8, BLACK)
        end
        G.text(10, FOOT_Y, "ENTER pause / resume   ESC stop", BLACK, 2)
    else
        G.text(10, FOOT_Y, "ENTER record / play   ESC back", BLACK, 2)
    end
    G.present()
end

-- ---------------------------------------------------------- the recording --
local function steps_for(peak)
    local n = 0
    while n < #VU and peak >= VU[n + 1] do n = n + 1 end
    return n
end

local function render_time(info)
    local s = info.ms // 1000
    G.fill_rect(TIME_X, CY + 60, TIME_W, 60, BLACK)
    G.text(TIME_X, CY + 66, string.format("%02d:%02d", math.min(99, s // 60), s % 60), WHITE, 5)
end

local function render_vu(info)
    local lit = steps_for(info.peak)
    G.fill_rect(VU_X, CY, VU_W, H - CY, BLACK)
    if info.clipped > 0 then clip_seen = true end
    if clip_seen then
        G.fill_rect(VU_X, VU_CLIP_Y, VU_W, VU_CLIP_H, WHITE)
        centered(VU_X + VU_W // 2, VU_CLIP_Y + 4, "CLIP", BLACK)
    end
    for i = 0, #VU - 1 do
        local y = VU_TOP + (#VU - 1 - i) * (SEG_H + SEG_GAP)
        if i < lit then
            G.fill_rect(VU_X, y, VU_W, SEG_H, WHITE)
        else
            G.fill_rect(VU_X, y + SEG_H // 2 - 1, 6, 2, WHITE)
            G.fill_rect(VU_X + VU_W - 6, y + SEG_H // 2 - 1, 6, 2, WHITE)
        end
    end
    if hold > 0 and hold <= #VU then
        G.fill_rect(VU_X, VU_TOP + (#VU - hold) * (SEG_H + SEG_GAP) - SEG_GAP + 1, VU_W, 2, WHITE)
    end
    centered(VU_X + VU_W // 2, VU_BOT + 4, "LEVEL", WHITE)
    centered(VU_X + VU_W // 2, VU_BOT + 20, "-48/0dB", WHITE)
end

local function draw_rec()
    local info = MIC.rec_info()
    G.set_font(G.system_font(0))
    G.clear(WHITE)
    G.fill_rect(0, CY, W, H - CY, BLACK)
    dot(TIME_X + 8, CY + 18, 8, WHITE)
    G.text(TIME_X + 26, CY + 11, "RECORDING", WHITE, 2)
    render_time(info)
    G.text(TIME_X, CY + 140, (info.file ~= "") and info.file or "(unnamed)", WHITE, 2)
    G.text(TIME_X, CY + 172, info.source .. " mic, sensitivity: " .. (SENS[info.gain + 1] or "?"), WHITE, 2)
    if (info.errors or 0) > 0 then G.text(TIME_X, CY + 204, "SD WRITE ERROR", WHITE, 2) end
    if info.lost > 0 then G.text(TIME_X, CY + 228, "AUDIO GAPS: " .. info.lost, WHITE, 2) end
    render_vu(info)
    G.text(10, FOOT_Y, "ENTER stop  ESC leave  UP/DN sens", WHITE, 2)
    if G.present() then
        shown_sec = info.ms // 1000
        shown = info.lost .. ":" .. (info.errors or 0)
    end
end

-- Two narrow strips, one per frame: the time once a second, the meter five
-- times a second. The rest of the panel stays as it is.
local function tick_rec()
    local info = MIC.rec_info()
    local now = orion.sys.ms()
    local lit = steps_for(info.peak)
    if lit > hold then hold, hold_ms = lit, now
    elseif now - hold_ms >= 500 and hold > 0 then hold, hold_ms = hold - 1, now end
    if not info.recording then return end
    -- a new gap or write error: the whole screen, so it shows at once
    if info.lost .. ":" .. (info.errors or 0) ~= shown then dirty = true; return end
    local sec = info.ms // 1000
    if sec ~= shown_sec then
        render_time(info)
        if G.present_area(TIME_X, CY + 56, TIME_W, 88) then shown_sec = sec end
        return
    end
    if now - t_vu >= 200 then
        render_vu(info)
        if G.present_area(VU_X, CY, VU_W, H - CY) then t_vu = now end
    end
end

local function start()
    local src = "internal"
    if MIC.rec_info().headset then
        local c = orion.ui.choose("Microphone", { "Internal", "Headset" })
        if not c then return end
        if c == 2 then src = "headset" end
    end
    -- Nothing plays during a recording: the music stops here, as in the
    -- firmware recorder, instead of refusing to record.
    orion.music.stop()
    hold, hold_ms, clip_seen, msg = 0, orion.sys.ms(), false, ""
    local ok = MIC.rec_auto(src)
    if ok then view = "rec"
    else msg = MIC.rec_info().status end
    dirty = true
end

-- asks a name; an empty one keeps the automatic name, as ESC
local function rename(name, question, initial)
    while true do
        local n = orion.ui.ask_text(question, initial or "")
        if not n or n == "" then return name end
        n = n:gsub("[/\\:*?\"<>|]", "_")
        local to = n .. (name:match("%.[^.]+$") or ".wav")
        if to == name then return name end
        -- two files with one name would mean losing one without a word
        if not orion.fs.exists(DIR .. "/" .. to) then
            if orion.fs.rename(DIR .. "/" .. name, DIR .. "/" .. to) then return to end
            msg = "RENAME FAILED"
            return name
        end
        orion.ui.notice("NAME ALREADY USED")
        initial = n
    end
end

local function stop()
    local info = MIC.rec_info()
    MIC.rec_stop()
    view = "list"
    scan()
    select_file(info.file)
    -- the list first, with the file just recorded selected behind the dialog
    draw_list()
    if info.file ~= "" then
        local name = rename(info.file, "NAME THIS RECORDING", "")
        scan()
        select_file(name)
    end
    dirty = true
end

local function play_selected()
    local f = files[sel]
    if not f then return end
    local pl, p = playing()
    if pl == f.name then orion.music.toggle() return end
    local ok, why = orion.music.set_queue({ DIR .. "/" .. f.name }, 1)
    if not ok then msg = tostring(why) end
end

-- ------------------------------------------------------------------- keys --
local function key_list(ev)
    local k = ev.key
    if k == K.ESC then
        -- one ESC at a time: first the playback stops, then the app closes
        if playing() then orion.music.stop() else orion.sys.exit() end
        return
    end
    msg = ""
    local n = #files
    if k == K.UP and sel > 0 then
        sel = (sel > COLS) and (sel - COLS) or 0
    elseif k == K.DOWN and sel < n then
        if sel == 0 then sel = 1
        elseif sel + COLS <= n then sel = sel + COLS
        elseif (n - 1) // COLS > (sel - 1) // COLS then sel = n end
    elseif k == K.LEFT and sel > 0 and (sel - 1) % COLS ~= 0 then sel = sel - 1
    elseif k == K.RIGHT and sel > 0 and (sel - 1) % COLS + 1 < COLS and sel < n then sel = sel + 1
    elseif k == K.ENTER then
        if sel == 0 then start() else play_selected() end
    elseif k == K.DEL and sel > 0 then
        local f = files[sel]
        if orion.ui.confirm("Delete " .. f.name .. "?") then
            if playing() == f.name then orion.music.stop() end
            orion.fs.remove(DIR .. "/" .. f.name)
            scan()
        end
    elseif (ev.ch == "r" or ev.ch == "R") and sel > 0 then
        local f = files[sel]
        local name = rename(f.name, "RENAME RECORDING", (f.name:gsub("%.[^.]+$", "")))
        scan(); select_file(name)
    end
end

local function key_rec(ev)
    local k = ev.key
    local info = MIC.rec_info()
    if k == K.ENTER then
        if info.recording then stop() else view = "list"; scan() end
    elseif k == K.ESC then
        -- leaving does not stop: the recording goes on behind
        orion.sys.exit()
    elseif k == K.UP and info.gain < 4 then MIC.set_gain(info.gain + 1)
    elseif k == K.DOWN and info.gain > 0 then MIC.set_gain(info.gain - 1)
    end
end

-- -------------------------------------------------------------- lifecycle --
function init()
    orion.sys.set_fps(10)
    orion.sys.status_bar(true)
    orion.sys.sleep_after(5000)       -- the list; a recording is never asleep
    G.set_font(G.system_font(0))       -- the firmware UI font (5x7)
    scan()
    if MIC.rec_info().recording then view = "rec" end
end

local t_list = 0

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            if view == "rec" then key_rec(ev) else key_list(ev) end
            dirty = true
        end
    end
    if view == "rec" then
        if dirty then dirty = false; draw_rec() else tick_rec() end
        -- stopped from the quick menu or the console while this was open
        if not MIC.rec_info().recording and shown_sec >= 0 then
            view = "list"; scan(); shown_sec = -1; dirty = true
        end
    else
        -- a playback moves the bar: twice a second while it plays; the
        -- list alone is not redrawn (a present counts as activity, and a
        -- list redrawn every second would never let the device sleep)
        local now = orion.sys.ms()
        if now - t_list >= 500 then
            t_list = now
            local pl, p = playing()
            local key = pl and (pl .. p.state .. (p.pos // 500)) or ""
            if key ~= shown then shown = key; dirty = true end
        end
        if dirty then dirty = false; draw_list() end
    end
end

-- calendar.lua: the calendar, a system app.
-- category: office
-- name: Calendar
-- description: Month, day and event views, with your own appointments and alarms
--
-- Shows /calendar/calendar.cal, the file the Companion writes from the
-- calendars of the Mac (or from an .ics), together with the appointments
-- made on ORION. Three views:
--   MONTH  a 7x6 grid, up to three dots per day. Arrows move the day,
--          FN then LEFT/RIGHT jump a month, T goes back to today,
--          ENTER opens the day, N a new appointment, ESC leaves.
--   DAY    one line per event (start time, title, a bell when it has an
--          alarm). UP/DOWN choose, LEFT/RIGHT change day, ENTER opens the
--          event, N a new appointment, ESC back.
--   EVENT  everything about it, written large. UP/DOWN browse the day;
--          on an appointment made here E edits it and DEL deletes it.
--
-- APPOINTMENTS MADE ON ORION live in /calendar/orion.tsv, a file of their
-- own: calendar.cal is the Companion's and is replaced at every sync. One
-- line each, tab separated: id, start (local minutes from 2000), length in
-- minutes, all day (0/1), alarm (minutes before, -1 none), title, place.
-- They are not synced to the Mac yet. Their alarm is an orion.sys.alarm:
-- it rings through the PMIC clock, with this app closed or the device
-- off, like a calendar reminder. An all-day appointment rings relative to
-- 09:00 of its day.
--
-- NO CALENDAR ARITHMETIC HERE: recurrences, time zones and summer time are
-- resolved by the PC, the file holds single occurrences in local time.
-- What is left is comparing numbers. The reminders 30 minutes before are
-- the firmware's (they ring with this app closed, or the device off).
--
-- THE FILE IS KEPT OPEN, NOT LOADED. Events are sorted by start, so a day
-- or a month is a contiguous stretch found with a binary search: about ten
-- 16-byte reads on 2000 events.
--
-- Format (the one the Companion writes), little endian:
--   header 32 B: "ORCAL1\0\0", version u16, flags u16, events u32,
--                text offset u32, generated u32 (local minutes from 2000),
--                UTC offset i16, first day u16, last day u16, reserved
--   event 16 B:  start u32 (local minutes from 2000), duration u16
--                (0xFFFF = to the end of the day), flags u8 (1 all day,
--                2 continues from the day before, 4 cancelled), calendar u8,
--                text offset u32, title length u8, place length u8
--                (the place follows the title), reserved u16
--   calendars:   16 names of 32 bytes
--   texts:       UTF-8, no terminators
--
-- Needs API 0.5.0 for the status bar and the sleep, 0.4.0 for the alarms;
-- on an older firmware it runs, without them.

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local unpack = string.unpack

local W, H = 536, 336
local PATH = "shared/calendar/calendar.cal"
local LOCAL_PATH = "shared/calendar/orion.tsv"
local TOP = 32                       -- below the system status bar
-- The firmware screen had the grid at +40 with 38 px rows; text at scale 2
-- is 24 px tall here, so the grid starts at +45 and rows are 37 (ends at 299).
local GX, GY, CW, CH = 4, TOP + 45, 76, 37
local ROW_H, ROWS = 26, 9
local FOOT_Y = H - 24
local DAY_MAX = 40                   -- events of one day kept in memory
local REC, HDR, TAB = 16, 32, 16 * 32
local F_ALLDAY, F_CONT, F_CANCEL = 1, 2, 4

local MONTHS = { "JANUARY", "FEBRUARY", "MARCH", "APRIL", "MAY", "JUNE", "JULY",
                 "AUGUST", "SEPTEMBER", "OCTOBER", "NOVEMBER", "DECEMBER" }
local DOWS  = { "MO", "TU", "WE", "TH", "FR", "SA", "SU" }
local DOWSL = { "MONDAY", "TUESDAY", "WEDNESDAY", "THURSDAY", "FRIDAY",
                "SATURDAY", "SUNDAY" }

-- ------------------------------------------------------------------ state --
local file, nev, text_off, generated, names
local status                         -- nil = ok, or a line to show
local clock_ok, today, sel
local month_g0, month_nd, counts = 0, 30, {}
local view = "month"                 -- "month", "day", "event"
local fn = false
local list, list_tot, row, top = {}, 0, 1, 1
local dirty = true
local locals = {}                    -- appointments made on ORION

local ALARMS = { -1, 0, 5, 10, 15, 30, 60, 120, 1440 }
local ALARM_NAMES = { "No alarm", "At the start", "5 min before", "10 min before",
                      "15 min before", "30 min before", "1 hour before",
                      "2 hours before", "1 day before" }
local DURS = { 15, 30, 60, 90, 120, 180, 240 }
local DUR_NAMES = { "15 min", "30 min", "1 hour", "1 h 30", "2 hours", "3 hours", "4 hours" }

-- ------------------------------------------------------------ day numbers --
-- Days from 1 January 2000, as in the file; 2000-2099 only, so the century
-- rule never applies.
local function leap(y) return y % 4 == 0 end

local function days_in(y, m)
    local d = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if m == 2 and leap(y) then return 29 end
    return d[m]
end

local CUM = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 }

local function day_of(y, m, d)
    if y < 2000 then y = 2000 elseif y > 2099 then y = 2099 end
    local n = y - 2000
    local g = 365 * n + (n + 3) // 4 + CUM[m] + d - 1
    if m > 2 and leap(y) then g = g + 1 end
    return g
end

local function date_of(g)
    local y = 2000
    while true do
        local len = leap(y) and 366 or 365
        if g < len or y >= 2099 then break end
        g = g - len; y = y + 1
    end
    local m = 1
    while m < 12 and g >= days_in(y, m) do g = g - days_in(y, m); m = m + 1 end
    return y, m, g + 1
end

-- 1 January 2000 was a Saturday: with Monday = 1 that is 6.
local function dow(g) return (g + 5) % 7 + 1 end

-- ------------------------------------------------------------------- text --
-- The longest whole-character prefix of `s` that fits `px` at scale 2.
-- Whole characters: a cut inside a UTF-8 sequence leaves a byte the font
-- takes for an accented letter of the keyboard's private range.
local function char_len(c)
    if c < 0x80 or c <= 0x87 then return 1
    elseif c >= 0xC2 and c <= 0xDF then return 2
    elseif c >= 0xE0 and c <= 0xEF then return 3
    elseif c >= 0xF0 and c <= 0xF4 then return 4 end
    return 1
end

local function whole(s)              -- drops a sequence cut at the end
    local i, good = 1, 0
    while i <= #s do
        local n = char_len(s:byte(i))
        if i + n - 1 > #s then break end
        i = i + n; good = i - 1
    end
    return s:sub(1, good)
end

local function fit(s, px)
    if G.text_width(s, 2) <= px then return s end
    local out, i = "", 1
    while i <= #s do
        local n = char_len(s:byte(i))
        local try = out .. s:sub(i, i + n - 1)
        if G.text_width(try .. "..", 2) > px then break end
        out = try; i = i + n
    end
    return out .. ".."
end

-- The longest line of `s` fitting `px`, broken on a space when there is one.
local function wrap(s, px)
    s = s:gsub("^ +", "")
    if G.text_width(s, 2) <= px then return s, "" end
    local cut, i, line = nil, 1, ""
    while i <= #s do
        local n = char_len(s:byte(i))
        local try = s:sub(1, i + n - 1)
        if G.text_width(try, 2) > px then break end
        line = try
        if s:sub(i, i) == " " then cut = i end
        i = i + n
    end
    if cut then return s:sub(1, cut - 1), s:sub(cut + 1) end
    return line, s:sub(#line + 1)
end

local function centered(s, y)
    G.text((W - G.text_width(s, 2)) // 2, y, s, BLACK, 2)
end

local function hhmm(min) return string.format("%02d:%02d", min // 60, min % 60) end

-- ------------------------------------------------------- the appointments --
local function load_locals()
    locals = {}
    local s = orion.fs.read_all(LOCAL_PATH)
    if not s then return end
    for line in s:gmatch("[^\n]+") do
        local id, st, du, ad, al, ti, pl = line:match("^([^\t]*)\t(%-?%d+)\t(%d+)\t(%d)\t(%-?%d+)\t([^\t]*)\t?([^\t]*)")
        if id and id ~= "" then
            locals[#locals + 1] = { id = id, start = tonumber(st), dur = tonumber(du),
                                    allday = ad == "1", alarm = tonumber(al),
                                    title = ti, place = pl or "" }
        end
    end
end

local function save_locals()
    table.sort(locals, function(a, b) return a.start < b.start end)
    local out = {}
    for i, e in ipairs(locals) do
        out[i] = table.concat({ e.id, e.start, e.dur, e.allday and 1 or 0, e.alarm,
                                e.title, e.place }, "\t")
    end
    orion.fs.make_dir("shared/calendar")
    return orion.fs.write_all(LOCAL_PATH, table.concat(out, "\n") .. "\n")
end

-- the minute the alarm of `e` rings (local minutes from 2000), or nil
local function alarm_minute(e)
    if not e.alarm or e.alarm < 0 then return nil end
    local base = e.allday and ((e.start // 1440) * 1440 + 9 * 60) or e.start
    return base - e.alarm
end

local function now_minute()
    local y, m, d, hh, mm = orion.sys.date_time()
    if y < 2024 then return nil end
    return day_of(y, m, d) * 1440 + hh * 60 + mm
end

-- programs (or clears) the alarm of `e`; returns nil and why when it
-- could not be set
local function program_alarm(e)
    if not orion.sys.alarm then return nil, "this firmware has no alarms" end
    local t = alarm_minute(e)
    if not t then orion.sys.alarm_clear(e.id); return true end
    local y, m, d = date_of(t // 1440)
    return orion.sys.alarm(e.id, y, m, d, (t % 1440) // 60, t % 60, e.title)
end

-- the alarms kept by the firmware against the file, which may have been
-- changed on a computer: one each for the appointments still to ring
local function reconcile_alarms()
    if not orion.sys.alarms then return end
    local now = now_minute()
    local want = {}
    for _, e in ipairs(locals) do
        local t = alarm_minute(e)
        if t and (not now or t > now) then want[e.id] = e end
    end
    local have = {}
    for _, a in ipairs(orion.sys.alarms()) do
        if want[a.id] then have[a.id] = true else orion.sys.alarm_clear(a.id) end
    end
    for id, e in pairs(want) do if not have[id] then program_alarm(e) end end
end

local function new_id()
    local n = 0
    for _, e in ipairs(locals) do n = math.max(n, tonumber(e.id:match("%d+") or 0) or 0) end
    return "e" .. (n + 1)
end

-- ------------------------------------------------------------------- file --
local function close_file()
    if file then file:close() end
    file = nil
end

local function open_file()
    close_file()
    nev = 0
    local f = orion.fs.open(PATH, "read")
    if not f then status = "No calendar on the card"; return end
    local h = f:read(HDR)
    if not h or #h < HDR then f:close(); status = "calendar file is broken"; return end
    if h:sub(1, 8) ~= "ORCAL1\0\0" then f:close(); status = "not a .cal file"; return end
    local ver, _, n, toff, gen = unpack("<I2I2I4I4I4", h, 9)
    -- A file NEWER than this app is not read "as far as possible": fields
    -- may have moved, and appointments at the wrong time are worse than none.
    if ver > 1 then f:close(); status = "calendar newer than this app"; return end
    if n > 2000 or toff ~= HDR + n * REC + TAB then
        f:close(); status = "calendar file is broken"; return
    end
    f:seek(HDR + n * REC)
    local t = f:read(TAB)
    if not t or #t < TAB then f:close(); status = "calendar file is broken"; return end
    names = {}
    for i = 0, 15 do
        local s = t:sub(i * 32 + 1, i * 32 + 32)
        names[i] = whole((s:gsub("%z.*$", "")))
    end
    file, nev, text_off, generated, status = f, n, toff, gen, nil
end

local function start_of(i)           -- start of event i (0-based), or nil
    if not file then return nil end
    file:seek(HDR + i * REC)
    local r = file:read(4)
    if not r or #r < 4 then return nil end
    return (unpack("<I4", r))
end

-- First event starting at or after `minute`.
local function search(minute)
    local lo, hi = 0, nev
    while lo < hi do
        local mid = (lo + hi) // 2
        local s = start_of(mid)
        if not s then return nev end
        if s < minute then lo = mid + 1 else hi = mid end
    end
    return lo
end

local function read_event(i)
    file:seek(HDR + i * REC)
    local r = file:read(REC)
    if not r or #r < REC then return nil end
    local st, dur, fl, cal, off, lt, ll = unpack("<I4I2BBI4BB", r)
    local title, place = "", ""
    if lt + ll > 0 then
        file:seek(text_off + off)
        local t = file:read(lt + ll) or ""
        title = whole(t:sub(1, lt))
        place = whole(t:sub(lt + 1, lt + ll))
    end
    return { start = st, dur = dur, flags = fl, cal = (cal < 16) and cal or 0,
             title = title, place = place }
end

-- Dots of the month containing `sel`.
local function count_month()
    local y, m = date_of(sel)
    month_g0, month_nd = day_of(y, m, 1), days_in(y, m)
    counts = {}
    for _, e in ipairs(locals) do
        local k = e.start // 1440 - month_g0 + 1
        if k >= 1 and k <= month_nd then counts[k] = (counts[k] or 0) + 1 end
    end
    if not file then return end
    local stop = (month_g0 + month_nd) * 1440
    local i = search(month_g0 * 1440)
    -- The guard is not paranoia: an unsorted file would loop for ever.
    local guard = 0
    while i < nev and guard < 1000 do
        local s = start_of(i)
        if not s or s >= stop then break end
        local k = s // 1440 - month_g0 + 1
        counts[k] = (counts[k] or 0) + 1
        i, guard = i + 1, guard + 1
    end
end

-- The events of `sel`, once per day and not per frame: three reads each.
local function load_day()
    list, list_tot, row, top = {}, 0, 1, 1
    local from = sel * 1440
    for _, e in ipairs(locals) do
        if e.start >= from and e.start < from + 1440 then
            list[#list + 1] = { start = e.start, dur = e.allday and 0xFFFF or e.dur,
                                flags = e.allday and F_ALLDAY or 0, cal = -1,
                                title = e.title, place = e.place, mine = e }
            list_tot = list_tot + 1
        end
    end
    if file then
        local i = search(from)
        while i < nev do
            local s = start_of(i)
            if not s or s >= from + 1440 then break end
            if #list < DAY_MAX then
                local e = read_event(i)
                if e then list[#list + 1] = e end
            end
            list_tot, i = list_tot + 1, i + 1
        end
    end
    -- all-day first, then by start: the two sources merged
    table.sort(list, function(a, b)
        local aa, bb = a.flags & F_ALLDAY ~= 0, b.flags & F_ALLDAY ~= 0
        if aa ~= bb then return aa end
        if a.start ~= b.start then return a.start < b.start end
        return a.title < b.title
    end)
end

local function go(g)
    if g < 0 then g = 0 elseif g > 36524 then g = 36524 end
    sel = g
    -- The month only when it changed: moving within it moves no dot.
    local y, m = date_of(sel)
    if day_of(y, m, 1) ~= month_g0 then count_month() end
    if view ~= "month" then load_day() end
    dirty = true
end

-- ------------------------------------------------------------------- draw --
local function box(x, y, w, h, filled)
    if filled then G.fill_rect(x, y, w, h, BLACK); return WHITE end
    G.fill_rect(x, y, w, 2, BLACK); G.fill_rect(x, y + h - 2, w, 2, BLACK)
    G.fill_rect(x, y, 2, h, BLACK); G.fill_rect(x + w - 2, y, 2, h, BLACK)
    return BLACK
end

local function notice_box(l1, l2)
    local y = TOP + 112
    G.fill_rect(60, y, W - 120, 66, WHITE)
    box(60, y, W - 120, 66, false)
    centered(l1, y + 14)
    centered(l2, y + 40)
end

local function bell(x, y, c)
    G.fill_rect(x + 3, y, 4, 2, c)
    G.fill_rect(x + 2, y + 2, 6, 6, c)
    G.fill_rect(x, y + 8, 10, 2, c)
    G.fill_rect(x + 4, y + 11, 2, 2, c)
end

local function draw_month()
    local y, m = date_of(month_g0)
    -- Title and initials share the 40 px above the grid: the SDK font is
    -- taller than the firmware UI's, so both sit 2-4 px higher than in C.
    centered(MONTHS[m] .. " " .. y, TOP)
    -- When it was synced: the day only. With the time it would touch the
    -- longest month title; the exact minute is in the console (cal).
    if file then
        local _, gm, gd = date_of(generated // 1440)
        local s = string.format("sync %02d/%02d", gd, gm)
        G.text(W - G.text_width(s, 2) - 8, TOP, s, BLACK, 2)
    end
    for c = 1, 7 do
        local s = DOWS[c]
        G.text(GX + (c - 1) * CW + (CW - G.text_width(s, 2)) // 2, TOP + 21, s, BLACK, 2)
    end
    local first = dow(month_g0) - 1
    for d = 1, month_nd do
        local cell = first + d - 1
        local g = month_g0 + d - 1
        local x = GX + (cell % 7) * CW
        local yy = GY + (cell // 7) * CH
        local fg = BLACK
        if g == sel then fg = box(x, yy, CW, CH, true)
        elseif clock_ok and g == today then box(x, yy, CW, CH, false) end
        G.text(x + 7, yy + 6, tostring(d), fg, 2)
        local q = math.min(counts[d] or 0, 3)
        for k = 0, q - 1 do G.fill_rect(x + 9 + k * 11, yy + CH - 14, 6, 6, fg) end
    end
    if status and #locals == 0 then notice_box(status, "N adds an appointment")
    elseif not clock_ok then notice_box("Clock not set", "connect the Companion") end
    G.text(10, FOOT_Y, fn and "FN: <> month" or "ENTER open  N new  FN+<> month  T today",
           BLACK, 2)
end

local function day_title(withyear)
    local y, m, d = date_of(sel)
    local s = DOWSL[dow(sel)] .. " " .. d .. " " .. MONTHS[m]
    if withyear then s = s .. " " .. y end
    return s
end

local function draw_day()
    centered(day_title(false), TOP + 4)
    G.fill_rect(6, TOP + 22, W - 12, 1, BLACK)
    if #list == 0 then centered("no events - N adds one", TOP + 110) end
    for r = 0, ROWS - 1 do
        local i = top + r
        local e = list[i]
        if not e then break end
        local y = TOP + 28 + r * ROW_H
        local fg = BLACK
        if i == row then G.fill_rect(4, y, W - 8, ROW_H - 2, BLACK); fg = WHITE end
        -- An event continuing from the day before has no start on this day:
        -- 00:00 would suggest it began at midnight.
        local t
        if e.flags & F_ALLDAY ~= 0 then t = "ALL"
        elseif e.flags & F_CONT ~= 0 then t = "..."
        else t = hhmm(e.start % 1440) end
        G.text(10, y + 5, t, fg, 2)
        local tx = 86
        if e.mine and e.mine.alarm >= 0 then bell(tx, y + 6, fg); tx = tx + 16 end
        G.text(tx, y + 5, fit(e.title, W - tx - 10), fg, 2)
    end
    local foot = "ENTER details  N new  <> day  ESC back"
    if list_tot > #list then
        foot = string.format("ENTER details  ESC back  +%d more", list_tot - #list)
    end
    G.text(10, FOOT_Y, foot, BLACK, 2)
end

local function draw_event()
    local e = list[row]
    if not e then view = "day"; draw_day(); return end
    local y, rest = TOP + 6, e.title
    for _ = 1, 3 do
        if rest == "" then break end
        local line
        line, rest = wrap(rest, W - 24)
        G.text(12, y, line, BLACK, 2)
        y = y + 20
    end
    y = y + 6
    G.fill_rect(12, y, W - 24, 1, BLACK)
    y = y + 12
    local function line(s) G.text(12, y, fit(s, W - 24), BLACK, 2); y = y + 28 end
    line(day_title(true))
    if e.flags & F_ALLDAY ~= 0 then
        line("All day")
    else
        local stop = (e.start + e.dur) % 1440
        local until_ = string.format("%02d:%02d", stop == 0 and 24 or stop // 60, stop % 60)
        if e.flags & F_CONT ~= 0 then line("until " .. until_ .. ", from the day before")
        else line(hhmm(e.start % 1440) .. " - " .. until_) end
    end
    if e.place ~= "" then line("at " .. e.place) end
    if e.mine then
        local a = e.mine.alarm
        local name = "No alarm"
        for i, v in ipairs(ALARMS) do if v == a then name = ALARM_NAMES[i] end end
        if a == 0 and e.mine.allday then name = "At 09:00" end
        if a >= 0 and e.mine.allday and a > 0 then name = name .. " 09:00" end
        line("Alarm: " .. name)
        line("[ORION]")
    elseif names and names[e.cal] and names[e.cal] ~= "" then
        line("[" .. names[e.cal] .. "]")
    end
    if e.flags & F_CANCEL ~= 0 then line("CANCELLED") end
    local n = string.format("%d/%d", row, #list)
    G.text(W - G.text_width(n, 2) - 10, FOOT_Y, n, BLACK, 2)
    G.text(10, FOOT_Y, e.mine and "E edit  DEL delete  ^v  ESC" or "^ v next   ESC back", BLACK, 2)
end

local function draw()
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    if view == "event" then draw_event()
    elseif view == "day" then draw_day()
    else draw_month() end
    G.present()
end

-- ------------------------------------------------------------- the form --
local function parse_date(s)
    local d, m, y = s:match("^%s*(%d%d?)[/%.%-](%d%d?)[/%.%-](%d%d%d?%d?)%s*$")
    if not d then
        d, m = s:match("^%s*(%d%d?)[/%.%-](%d%d?)%s*$")
        y = select(1, date_of(sel))
    end
    d, m, y = tonumber(d), tonumber(m), tonumber(y)
    if not d then return nil end
    if y < 100 then y = y + 2000 end
    if y < 2000 or y > 2099 or m < 1 or m > 12 or d < 1 or d > days_in(y, m) then return nil end
    return day_of(y, m, d)
end

-- "9", "930", "09:30", "9.30": minutes of the day; "" = all day
local function parse_time(s)
    s = s:gsub("%s", "")
    if s == "" then return false end
    local h, mi = s:match("^(%d%d?)[:%.]?(%d%d)$")
    if not h then h = s:match("^(%d%d?)$"); mi = "0" end
    h, mi = tonumber(h), tonumber(mi)
    if not h or h > 23 or mi > 59 then return nil end
    return h * 60 + mi
end

local function clean(s) return (s:gsub("[\t\r\n]", " ")) end

-- New appointment (old = nil) or edit of one made here. A question at a
-- time with the system dialogs; ESC on any of them cancels everything.
local function edit(old)
    local title = orion.ui.ask_text("Appointment", old and old.title or "")
    if not title or title:match("^%s*$") then dirty = true; return end
    title = clean(title)

    local day0 = old and (old.start // 1440) or sel
    local dy, dm, dd = date_of(day0)
    local g
    local init_d = string.format("%02d/%02d/%04d", dd, dm, dy)
    while true do
        local s = orion.ui.ask_text("Date (DD/MM/YYYY)", init_d)
        if not s then dirty = true; return end
        g = parse_date(s)
        if g then break end
        orion.ui.notice("Not a date: " .. s)
        init_d = s
    end

    local t
    local init_t = (old and not old.allday) and hhmm(old.start % 1440) or ""
    while true do
        local s = orion.ui.ask_text("Time HH:MM (empty = all day)", init_t)
        if not s then dirty = true; return end
        t = parse_time(s)
        if t ~= nil then break end
        orion.ui.notice("Not a time: " .. s)
        init_t = s
    end
    local allday = (t == false)

    local dur = old and old.dur or 60
    if not allday then
        local c = orion.ui.choose("How long", DUR_NAMES)
        if not c then dirty = true; return end
        dur = DURS[c]
    end

    local names = {}
    for i, n in ipairs(ALARM_NAMES) do names[i] = n end
    if allday then
        names[2] = "At 09:00"
        for i = 3, #names do names[i] = names[i] .. " 09:00" end
    end
    local c = orion.ui.choose("Alarm", names)
    if not c then dirty = true; return end
    local alarm = ALARMS[c]

    local place = orion.ui.ask_text("Place (optional)", old and old.place or "")
    if not place then dirty = true; return end

    local e = old or { id = new_id() }
    e.title, e.place = title, clean(place)
    e.start = g * 1440 + (allday and 0 or t)
    e.dur, e.allday, e.alarm = allday and 0 or dur, allday, alarm
    if not old then locals[#locals + 1] = e end
    if not save_locals() then orion.ui.notice("Cannot write the card") end

    local ok, why = program_alarm(e)
    if alarm >= 0 and not ok then
        orion.ui.notice("Alarm not set: " .. tostring(why))
    elseif alarm >= 0 then
        local at = alarm_minute(e)
        orion.ui.notice(string.format("Alarm at %s", hhmm(at % 1440)))
    end
    month_g0 = -1                    -- recount the dots
    view = "day"
    go(g)
    for i, x in ipairs(list) do if x.mine == e then row = i end end
    if row >= top + ROWS then top = row - ROWS + 1 end
end

local function delete(e)
    if not orion.ui.confirm("Delete " .. fit(e.title, 220) .. "?") then dirty = true; return end
    for i, x in ipairs(locals) do if x == e then table.remove(locals, i); break end end
    if orion.sys.alarm_clear then orion.sys.alarm_clear(e.id) end
    save_locals()
    month_g0 = -1
    view = "day"
    go(sel)
end

-- ------------------------------------------------------------------- keys --
local function month_jump(delta)
    local y, m, d = date_of(sel)
    m = m + delta
    if m < 1 then m = 12; y = math.max(2000, y - 1)
    elseif m > 12 then m = 1; y = math.min(2099, y + 1) end
    go(day_of(y, m, math.min(d, days_in(y, m))))
end

local function key(ev)
    local k = ev.key
    if view == "event" then
        local e = list[row]
        if e and e.mine and (ev.ch == "e" or ev.ch == "E") then edit(e.mine); return end
        if e and e.mine and k == K.DEL then delete(e.mine); return end
        if k == K.ESC then view = "day"
        elseif k == K.UP and row > 1 then row = row - 1
        elseif k == K.DOWN and row < #list then row = row + 1 end
        dirty = true
        return
    end
    if ev.ch == "n" or ev.ch == "N" then edit(nil); return end
    if view == "day" then
        if k == K.ESC then view = "month"
        elseif k == K.ENTER then if #list > 0 then view = "event" end
        elseif k == K.UP then
            if row > 1 then row = row - 1 end
            if row < top then top = row end
        elseif k == K.DOWN then
            if row < #list then row = row + 1 end
            if row >= top + ROWS then top = row - ROWS + 1 end
        elseif k == K.LEFT then go(sel - 1)
        elseif k == K.RIGHT then go(sel + 1) end
        dirty = true
        return
    end
    -- month
    if k == K.FN then fn = not fn; dirty = true; return end
    -- ESC always works: with FN on it only clears it, so a modifier pressed
    -- by mistake never traps anyone in the screen.
    if k == K.ESC then
        if fn then fn = false; dirty = true else orion.sys.exit() end
        return
    end
    if fn or ev.fn then
        fn = false
        if k == K.LEFT then month_jump(-1) elseif k == K.RIGHT then month_jump(1) end
        dirty = true
        return
    end
    if k == K.LEFT then go(sel - 1)
    elseif k == K.RIGHT then go(sel + 1)
    elseif k == K.UP then go(sel - 7)
    elseif k == K.DOWN then go(sel + 7)
    elseif k == K.ENTER then view = "day"; load_day(); dirty = true
    elseif ev.ch == "t" or ev.ch == "T" then go(today) end
end

-- -------------------------------------------------------------- lifecycle --
function init()
    orion.sys.set_fps(10)
    orion.sys.status_bar(true)
    orion.sys.sleep_after(5000)      -- as the firmware screen: still after 5 s
    open_file()
    load_locals()
    reconcile_alarms()
    -- After the battery is disconnected the PMIC clock restarts from 2017:
    -- a calendar marking the wrong day is worse than an empty one, so with
    -- no credible clock it goes where the data is.
    local y, m, d = orion.sys.date_time()
    clock_ok = y >= 2024
    if clock_ok then today = day_of(y, m, d)
    elseif file then
        file:seek(26)                -- first day covered
        local h = file:read(2)
        today = h and (unpack("<I2", h)) or 0
    else today = 0 end
    sel = today
    count_month()
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then key(ev) end
    end
    if dirty then dirty = false; draw() end
end

function close()
    close_file()
end

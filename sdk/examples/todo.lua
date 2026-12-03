-- todo.lua: a to-do list with lists and alarms.
-- category: office
-- name: To-do
-- description: Lists with alarms
--
-- Two columns: the lists on the left (All, Alarms, then yours: Personal,
-- Family, Work, Projects to start with), the tasks on the right. LEFT and
-- RIGHT move between them.
--
-- Tasks: type to add one to the list shown ("!" in front for priority),
-- ENTER ticks it off, SHIFT+ENTER sets an alarm, SHIFT+UP/DOWN moves it,
-- DEL or BACK deletes it, MENU for the rest. Lists: MENU makes, renames,
-- moves and deletes them.
--
-- Alarms ring like calendar reminders: at that minute ORION sounds the
-- alarm and shows the task, also when it is switched off (orion.sys.alarm,
-- firmware with API 0.4.0). The emulator keeps them but does not ring:
-- there the app itself beeps if it is open at that minute.
--
-- Saved at every change in data/todo.md, as Markdown: a heading per list
-- and "- [ ] task (alarm 2026-11-28 09:30) ^t3" per task, so the same file
-- opens in Obsidian.

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local min, max = math.min, math.max
local F_SMALL, F_BIG, W, H

local FILE = "data/todo.md"
local HEAD_H, FOOT_H = 30, 26
local SIDE_W = 172             -- the lists
local LIST_X = SIDE_W + 12     -- the tasks, after the shaded edge
local ROW_H, SROW_H = 44, 30
local ROWS, SROWS

-- ----------------------------------------------------------------- greys --
-- 17 greys from a 4x4 ordered dither, level 0 black to 16 white: the
-- shading at the edges, the shadows and the bars.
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

-- each list gets a pattern, so it can be told apart in "All" and "Alarms"
local SWATCH = { "black", GREY[5], "hlines", "vlines", "grid", GREY[10], "gray", GREY[13] }

-- ------------------------------------------------------------------ dates --
-- Minutes since 1/1/2000, local time, like the clock.
local function days(y, m, d)
    y = y - ((m <= 2) and 1 or 0)
    local era = y // 400
    local yoe = y - era * 400
    local doy = (153 * (m + ((m > 2) and -3 or 9)) + 2) // 5 + d - 1
    return era * 146097 + yoe * 365 + yoe // 4 - yoe // 100 + doy - 730425
end
local function civil(z)
    z = z + 730425                  -- back to the epoch of the algorithm
    local era = z // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp + ((mp < 10) and 3 or -9)
    return yoe + era * 400 + ((m <= 2) and 1 or 0), m, d
end
local function now_min()
    local y, mo, d, h, mi = orion.sys.date_time()
    return days(y, mo, d) * 1440 + h * 60 + mi
end
local WD = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local function hm(t) return string.format("%02d:%02d", t % 1440 // 60, t % 60) end
local function day_name(dd, today)
    if dd == today then return "Today" end
    if dd == today + 1 then return "Tomorrow" end
    local _, m, d = civil(dd)
    if dd > today and dd < today + 7 then return WD[(dd + 5) % 7 + 1] .. " " .. d end
    return d .. " " .. MON[m]
end

-- ------------------------------------------------------------------- data --
local lists = {}               -- { name, tasks = { {text, done, prio, alarm, uid} } }
local next_uid = 1
local view = 3                 -- 1 All, 2 Alarms, 3.. lists[view - 2]
local focus = "tasks"          -- or "side"
local sel, top, stop = 1, 1, 1
local hide_done = false
local dirty = true
local RINGS                    -- the system rings alarms (not the emulator)
local HAS_ALARMS               -- this firmware has orion.sys.alarm
local alert                    -- a task whose alarm is due, in the emulator
local last_min = -1

local function load_data()
    lists, next_uid = {}, 1
    local s = orion.fs.read_all(FILE)
    local cur
    for line in ((s or "") .. "\n"):gmatch("(.-)\r?\n") do
        local h = line:match("^##%s+(.-)%s*$")
        if h then
            cur = { name = h, tasks = {} }
            lists[#lists + 1] = cur
        else
            local mark, text = line:match("^%s*[-*] %[([ xX])%]%s?(.*)$")
            if mark then
                if not cur then cur = { name = "Personal", tasks = {} }; lists[#lists + 1] = cur end
                local t = { done = mark ~= " " }
                local uid = text:match("%s%^t(%d+)%s*$")
                if uid then t.uid = tonumber(uid); text = text:gsub("%s%^t%d+%s*$", "") end
                local y, mo, d, hh, mi = text:match("%s%(alarm (%d+)-(%d+)-(%d+) (%d+):(%d+)%)")
                if y then
                    t.alarm = days(tonumber(y), tonumber(mo), tonumber(d)) * 1440 + tonumber(hh) * 60 + tonumber(mi)
                    text = text:gsub("%s%(alarm [^)]*%)", "")
                end
                if text:sub(1, 2) == "! " then t.prio, text = true, text:sub(3) end
                t.text = text
                cur.tasks[#cur.tasks + 1] = t
            end
        end
    end
    -- no headings yet (a new file, or one from the first version of this
    -- app): the four starting lists, the old tasks in Personal
    if not (s or ""):find("\n?##%s") then
        for _, n in ipairs({ "Personal", "Family", "Work", "Projects" }) do
            if not (lists[1] and lists[1].name == n) then lists[#lists + 1] = { name = n, tasks = {} } end
        end
    end
    for _, l in ipairs(lists) do
        for _, t in ipairs(l.tasks) do if t.uid and t.uid >= next_uid then next_uid = t.uid + 1 end end
    end
    for _, l in ipairs(lists) do
        for _, t in ipairs(l.tasks) do if not t.uid then t.uid = next_uid; next_uid = next_uid + 1 end end
    end
end

local function save()
    local out = { "# To-do" }
    for _, l in ipairs(lists) do
        out[#out + 1] = ""
        out[#out + 1] = "## " .. l.name
        for _, t in ipairs(l.tasks) do
            local a = ""
            if t.alarm then
                local y, mo, d = civil(t.alarm // 1440)
                a = string.format(" (alarm %04d-%02d-%02d %s)", y, mo, d, hm(t.alarm))
            end
            out[#out + 1] = "- [" .. (t.done and "x" or " ") .. "] " .. (t.prio and "! " or "")
                            .. t.text .. a .. " ^t" .. t.uid
        end
    end
    local ok, err = orion.fs.write_all(FILE, table.concat(out, "\n") .. "\n")
    if not ok then orion.ui.notice("NOT SAVED: " .. tostring(err)) end
    dirty = true
end

-- The system's copy of a task's alarm follows the task: set while it is
-- open and in the future, removed otherwise.
local function sync_alarm(t)
    if not HAS_ALARMS then return true end
    local id = "t" .. t.uid
    if t.alarm and not t.done and t.alarm > now_min() then
        local y, mo, d = civil(t.alarm // 1440)
        return orion.sys.alarm(id, y, mo, d, t.alarm % 1440 // 60, t.alarm % 60, t.text:sub(1, 47))
    end
    orion.sys.alarm_clear(id)
    return true
end

local function sync_all()
    if not HAS_ALARMS then return end
    local live, want = {}, {}
    for _, a in ipairs(orion.sys.alarms()) do live[a.id] = days(a.year, a.month, a.day) * 1440 + a.hour * 60 + a.minute end
    local now = now_min()
    for _, l in ipairs(lists) do
        for _, t in ipairs(l.tasks) do
            local id = "t" .. t.uid
            if t.alarm and not t.done and t.alarm > now then
                want[id] = true
                if live[id] ~= t.alarm then sync_alarm(t) end
            end
        end
    end
    for id in pairs(live) do if not want[id] then orion.sys.alarm_clear(id) end end
end

-- ------------------------------------------------------------------ views --
local function entries()       -- the left column
    local e = { { name = "All", kind = "all" }, { name = "Alarms", kind = "alarms" } }
    for i, l in ipairs(lists) do e[#e + 1] = { name = l.name, kind = "list", list = l, idx = i } end
    return e
end

-- the tasks shown, as { list, task, index in list }
local function shown()
    local out = {}
    if view == 2 then
        for _, l in ipairs(lists) do
            for i, t in ipairs(l.tasks) do if t.alarm and not t.done then out[#out + 1] = { l, t, i } end end
        end
        table.sort(out, function(a, b) return a[2].alarm < b[2].alarm end)
        return out
    end
    for li, l in ipairs(lists) do
        if view == 1 or view == li + 2 then
            for i, t in ipairs(l.tasks) do
                if not (hide_done and t.done) then out[#out + 1] = { l, t, i } end
            end
        end
    end
    return out
end

local function list_of_view() return lists[view - 2] or lists[1] end

local function counts(l)
    local open = 0
    for _, t in ipairs(l.tasks) do if not t.done then open = open + 1 end end
    return open, #l.tasks
end

local function swatch(x, y, idx, fg)
    local p = SWATCH[(idx - 1) % #SWATCH + 1]
    G.fill_rect(x, y, 14, 14, WHITE)
    G.set_pattern(p); G.fill_rect(x + 1, y + 1, 12, 12, BLACK); G.set_pattern(nil)
    G.rect(x, y, 14, 14, fg)
end

local function bell(x, y, c)
    G.fill_rect(x + 3, y, 4, 2, c)
    G.fill_rect(x + 2, y + 2, 6, 6, c)
    G.fill_rect(x, y + 8, 10, 2, c)
    G.fill_rect(x + 4, y + 11, 2, 2, c)
end

local function cut(s, n) return (#s <= n) and s or (s:sub(1, n - 3) .. "...") end

-- ------------------------------------------------------------------- draw --
local function draw_side(e)
    if view < stop then stop = view end
    if view >= stop + SROWS then stop = view - SROWS + 1 end
    G.set_font(F_BIG)
    for r = 0, SROWS - 1 do
        local i = stop + r
        local it = e[i]
        if not it then break end
        local y = HEAD_H + 8 + r * SROW_H
        local cur = (i == view)
        local on = cur and focus == "side"
        local fg = on and WHITE or BLACK
        if on then G.fill_rect(4, y - 2, SIDE_W - 8, SROW_H - 2, BLACK)
        elseif cur then G.rect(4, y - 2, SIDE_W - 8, SROW_H - 2, BLACK); G.rect(5, y - 1, SIDE_W - 10, SROW_H - 4, BLACK) end
        if it.kind == "all" then
            for k = 0, 2 do G.fill_rect(10, y + 3 + k * 5, 14, 3, fg) end
        elseif it.kind == "alarms" then
            bell(12, y + 2, fg)
        else
            swatch(10, y + 3, it.idx, fg)
        end
        G.text(32, y, cut(it.name, 9), fg, 2)
        local n = 0
        if it.kind == "list" then n = counts(it.list)
        else for _, l in ipairs(lists) do for _, t in ipairs(l.tasks) do
            if not t.done and (it.kind == "all" or t.alarm) then n = n + 1 end end end end
        if n > 0 then
            G.set_font(F_SMALL)
            local s = tostring(n)
            G.text(SIDE_W - 12 - G.text_width(s, 2), y + 5, s, fg, 2)
            G.set_font(F_BIG)
        end
    end
    -- progress of what is shown, with a dithered bar
    local done, total = 0, 0
    for _, it in ipairs(shown()) do total = total + 1; if it[2].done then done = done + 1 end end
    local by = H - FOOT_H - 26
    G.set_font(F_SMALL)
    G.text(10, by - 2, done .. "/" .. total, BLACK, 2)
    local bx, bw = 64, SIDE_W - 76
    grey(12, bx, by, bw, 12)
    G.rect(bx, by, bw, 12, BLACK)
    if total > 0 then G.fill_rect(bx, by, bw * done // total, 12, BLACK) end
end

local function meta(it, x, y, fg, now)
    local t = it[2]
    G.set_font(F_SMALL)
    if t.alarm then
        local late = t.alarm <= now and not t.done
        local s = day_name(t.alarm // 1440, now // 1440) .. " " .. hm(t.alarm)
        if late then
            -- past and not done: an inverted tag, the one thing to notice
            local w = G.text_width("LATE " .. s, 2) + 20
            G.fill_rect(x - 2, y - 2, w, 18, fg)
            bell(x + 2, y + 1, fg == BLACK and WHITE or BLACK)
            G.text(x + 16, y, "LATE " .. s, fg == BLACK and WHITE or BLACK, 2)
            x = x + w + 8
        else
            bell(x + 2, y + 1, fg)
            G.text(x + 16, y, s, fg, 2)
            x = x + G.text_width(s, 2) + 26
        end
    end
    if view <= 2 then
        for i, l in ipairs(lists) do
            if l == it[1] then swatch(x, y, i, fg); G.text(x + 18, y, cut(l.name, 9), fg, 2) end
        end
    end
end

local function draw_tasks(list)
    local w = W - LIST_X
    if sel > #list then sel = #list end
    if sel < 1 then sel = 1 end
    if sel < top then top = sel end
    if sel >= top + ROWS then top = sel - ROWS + 1 end
    local now = now_min()
    local maxc = (w - 70) // 12
    for r = 0, ROWS - 1 do
        local it = list[top + r]
        if not it then break end
        local t = it[2]
        local y = HEAD_H + 6 + r * ROW_H
        local on = (top + r == sel) and focus == "tasks"
        local fg = on and WHITE or BLACK
        if on then G.fill_rect(LIST_X, y - 2, w, ROW_H - 2, BLACK)
        elseif r > 0 then grey(12, LIST_X + 30, y - 3, w - 40, 1) end
        -- the box: empty, or ticked on a grey ground
        local bx, by = LIST_X + 6, y + 4
        if t.done then grey(on and 4 or 10, bx, by, 20, 20) else G.fill_rect(bx, by, 20, 20, on and BLACK or WHITE) end
        G.rect(bx, by, 20, 20, fg); G.rect(bx + 1, by + 1, 18, 18, fg)
        if t.done then
            for k = 0, 2 do
                G.line(bx + 4, by + 10 + k, bx + 8, by + 14 + k, fg)
                G.line(bx + 8, by + 14 + k, bx + 16, by + 5 + k, fg)
            end
        end
        local x = LIST_X + 36
        G.set_font(F_BIG)
        local text = cut(t.text, maxc - (t.prio and 2 or 0))
        if t.prio then
            G.fill_rect(x, y, 14, 22, fg)
            G.text(x + 1, y - 1, "!", on and BLACK or WHITE, 2)
            x = x + 20
        end
        G.text(x, y - 1, text, fg, 2)
        if t.done then G.fill_rect(x - 2, y + 10, G.text_width(text, 2) + 4, 2, fg) end
        meta(it, LIST_X + 36, y + 25, fg, now)
    end
    if #list == 0 then
        -- an empty list: a grey disc with a tick, and what to do
        local cx, cy, r = LIST_X + w // 2, HEAD_H + 92, 38
        for dy = -r, r do
            local dx = math.floor(math.sqrt(r * r - dy * dy))
            grey(9, cx - dx, cy + dy, 2 * dx, 1)
        end
        for k = 0, 5 do
            G.line(cx - 16, cy + k - 2, cx - 4, cy + 10 + k - 2, BLACK)
            G.line(cx - 4, cy + 10 + k - 2, cx + 18, cy - 12 + k - 2, BLACK)
        end
        G.set_font(F_BIG)
        local msg = (view == 2) and "No alarms set" or "Nothing to do"
        G.text(cx - G.text_width(msg, 2) // 2, cy + 52, msg, BLACK, 2)
        G.set_font(F_SMALL)
        local hint = (view == 2) and "SHIFT+ENTER on a task" or "Type to add a task"
        G.text(cx - G.text_width(hint, 2) // 2, cy + 84, hint, BLACK, 2)
    end
    if top > 1 then G.set_font(F_SMALL); G.text(W - 14, HEAD_H + 4, "^", BLACK, 2) end
    if top + ROWS <= #list then G.set_font(F_SMALL); G.text(W - 14, H - FOOT_H - 20, "v", BLACK, 2) end
end

local function draw_header()
    G.fill_rect(0, 0, W, HEAD_H, BLACK)
    -- a soft edge under the header, black to white
    for k = 0, 5 do grey(2 + k * 2, 0, HEAD_H + k, W, 1) end
    G.set_font(F_BIG)
    G.text(10, 3, "TO-DO", WHITE, 2)
    local y, mo, d, h, mi = orion.sys.date_time()
    local s = WD[(days(y, mo, d) + 5) % 7 + 1]:upper() .. " " .. d .. " " .. MON[mo]:upper()
              .. "  " .. string.format("%02d:%02d", h, mi)
    G.set_font(F_SMALL)
    G.text(W - 10 - G.text_width(s, 2), 8, s, WHITE, 2)
    local e = entries()
    local title = e[view] and e[view].name:upper() or ""
    G.text(108, 8, title, WHITE, 2)
end

local function draw()
    local e = entries()
    if view > #e then view = #e end
    local list = shown()
    G.clear(WHITE)
    -- the edge between the columns: grey to white, like a shadow
    for k = 0, 7 do grey(6 + k, SIDE_W + k, HEAD_H, 1, H - HEAD_H - FOOT_H) end
    G.fill_rect(SIDE_W - 1, HEAD_H, 1, H - HEAD_H - FOOT_H, BLACK)
    draw_side(e)
    draw_tasks(list)
    draw_header()
    G.fill_rect(0, H - FOOT_H, W, FOOT_H, BLACK)
    G.set_font(F_SMALL)
    local help = (focus == "side") and "UP/DN LIST   RIGHT TASKS   MENU LISTS"
                                    or "ENTER DONE  SHIFT+ENTER ALARM  MENU"
    G.text((W - G.text_width(help, 2)) // 2, H - FOOT_H + 6, help, WHITE, 2)
end

-- ----------------------------------------------------------- alarm picker --
-- A card over the dimmed list: day, hour, minute, chosen with the arrows.
local pick                     -- { task, day, h, m, field }

local function pick_open(t)
    local now = now_min()
    local a = t.alarm
    if not a or a <= now then
        -- next full hour after the next one; after 21:00, tomorrow at 9
        a = (now // 60 + 2) * 60
        if now % 1440 >= 21 * 60 then a = (now // 1440 + 1) * 1440 + 9 * 60 end
    end
    pick = { task = t, day = a // 1440, h = a % 1440 // 60, m = a % 60 // 5 * 5, field = 1 }
end

local function pick_time() return pick.day * 1440 + pick.h * 60 + pick.m end

local function draw_pick()
    G.set_pattern("gray"); G.fill_rect(0, 0, W, H, BLACK); G.set_pattern(nil)
    local cw, ch = 420, 236
    local x, y = (W - cw) // 2, (H - ch) // 2
    grey(4, x + 8, y + 8, cw, ch)                    -- the shadow
    G.fill_rect(x, y, cw, ch, WHITE)
    G.rect(x, y, cw, ch, BLACK); G.rect(x + 1, y + 1, cw - 2, ch - 2, BLACK)
    G.fill_rect(x, y, cw, 30, BLACK)
    bell(x + 12, y + 9, WHITE)
    G.set_font(F_BIG)
    G.text(x + 32, y + 3, "ALARM", WHITE, 2)
    G.set_font(F_SMALL)
    G.text(x + 14, y + 40, cut(pick.task.text, 33), BLACK, 2)
    local now = now_min()
    local fields = { day_name(pick.day, now // 1440), string.format("%02d", pick.h), string.format("%02d", pick.m) }
    local fx = { x + 16, x + 220, x + 316 }
    local fw = { 188, 72, 72 }
    G.set_font(F_BIG)
    for i = 1, 3 do
        local on = (i == pick.field)
        local bx, by = fx[i], y + 70
        grey(8, bx + 4, by + 4, fw[i], 52)
        G.fill_rect(bx, by, fw[i], 52, on and BLACK or WHITE)
        G.rect(bx, by, fw[i], 52, BLACK)
        local s = fields[i]
        local sc = (i == 1) and 2 or 3
        G.text(bx + (fw[i] - G.text_width(s, sc)) // 2, by + ((sc == 3) and 8 or 14), s, on and WHITE or BLACK, sc)
        if on then   -- small arrows above and below
            local ax = bx + fw[i] // 2
            for k = 0, 4 do G.fill_rect(ax - k, by - 9 + k, 2 * k + 1, 1, BLACK); G.fill_rect(ax - k, by + 60 - k, 2 * k + 1, 1, BLACK) end
        end
    end
    G.text(x + 302, y + 80, ":", BLACK, 3)
    local left = pick_time() - now
    G.set_font(F_SMALL)
    local s = (left <= 0) and "That time has passed"
              or ("Rings in " .. ((left >= 1440) and (left // 1440 .. " d ") or "") ..
                  ((left % 1440 >= 60) and (left % 1440 // 60 .. " h ") or "") .. (left % 60) .. " min")
    G.text(x + 16, y + 146, s, BLACK, 2)
    G.text(x + 16, y + 172, "1 +1 HOUR   2 AT 20   3 TOMORROW", BLACK, 2)
    G.fill_rect(x, y + ch - 28, cw, 28, BLACK)
    G.text(x + 14, y + ch - 22, "ENTER SET   DEL REMOVE   ESC", WHITE, 2)
end

local function pick_key(ev)
    local k = ev.key
    local now = now_min()
    if k == K.ESC then pick = nil
    elseif k == K.LEFT then pick.field = (pick.field + 1) % 3 + 1
    elseif k == K.RIGHT then pick.field = pick.field % 3 + 1
    elseif k == K.UP or k == K.DOWN then
        local d = (k == K.UP) and 1 or -1
        if pick.field == 1 then pick.day = max(now // 1440, pick.day + d)
        elseif pick.field == 2 then pick.h = (pick.h + d) % 24
        else pick.m = (pick.m + (ev.shift and 1 or 5) * d) % 60 end   -- SHIFT: one minute
    elseif ev.ch == "1" or ev.ch == "2" or ev.ch == "3" then
        local a = (ev.ch == "1") and (now + 60) or (ev.ch == "2") and (now // 1440 * 1440 + 20 * 60)
                  or ((now // 1440 + 1) * 1440 + 9 * 60)
        if a <= now then a = a + 1440 end
        pick.day, pick.h, pick.m = a // 1440, a % 1440 // 60, a % 60
    elseif k == K.DEL or k == K.BACK then
        pick.task.alarm = nil
        sync_alarm(pick.task); save()
        pick = nil
    elseif k == K.ENTER then
        if pick_time() <= now then orion.ui.notice("Pick a time in the future"); dirty = true; return end
        local t = pick.task
        t.alarm = pick_time()
        local ok, err = sync_alarm(t)
        save()
        pick = nil
        if not ok then orion.ui.notice(tostring(err))
        elseif not HAS_ALARMS then orion.ui.notice("This firmware does not ring alarms")
        else orion.ui.notice("Alarm: " .. day_name(t.alarm // 1440, now // 1440) .. " " .. hm(t.alarm)) end
    end
    dirty = true
end

-- ---------------------------------------------------------------- actions --
local function current()
    local l = shown()
    local it = l[sel]
    return it, l
end

local function add(first)
    local s = orion.ui.ask_text("New task in " .. list_of_view().name, first or "")
    dirty = true
    if not s then return end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then return end
    local t = { text = s, done = false, uid = next_uid }
    next_uid = next_uid + 1
    if s:sub(1, 1) == "!" then t.prio, t.text = true, s:sub(2):match("^%s*(.-)$") end
    local l = list_of_view()
    -- after the open tasks, before the completed ones
    local pos = #l.tasks + 1
    for i, x in ipairs(l.tasks) do if x.done then pos = i; break end end
    table.insert(l.tasks, pos, t)
    if view == 2 then view = 3 end
    save()
    for k, it in ipairs(shown()) do if it[2] == t then sel = k end end
    focus = "tasks"
end

local function toggle()
    local it = current()
    if not it then add(); return end
    local t = it[2]
    t.done = not t.done
    sync_alarm(t)
    save()
end

local function move(d)
    local it = current()
    if not it or view <= 2 then return end
    local l, i = it[1], it[3]
    local j = i + d
    if j < 1 or j > #l.tasks then return end
    l.tasks[i], l.tasks[j] = l.tasks[j], l.tasks[i]
    sel = sel + d
    save()
end

local function delete()
    local it = current()
    if not it then return end
    local ok = orion.ui.confirm("Delete \"" .. cut(it[2].text, 20) .. "\"?")
    dirty = true
    if not ok then return end
    it[2].done = true
    sync_alarm(it[2])
    table.remove(it[1].tasks, it[3])
    save()
end

local function menu(title, items)
    local labels = {}
    for i = 1, #items, 2 do labels[#labels + 1] = items[i] end
    local c = orion.ui.choose(title, labels)
    dirty = true
    if c then items[2 * c]() end
end

local function list_menu()
    local e = entries()[view]
    local items = {
        "New list", function()
            local n = orion.ui.ask_text("Name of the list", "")
            n = n and n:match("^%s*(.-)%s*$")
            if n and n ~= "" then lists[#lists + 1] = { name = n, tasks = {} }; view = #lists + 2; save() end
        end,
    }
    if e.kind == "list" then
        local l, i = e.list, e.idx
        for _, v in ipairs({
            "Rename list", function()
                local n = orion.ui.ask_text("Rename list", l.name)
                n = n and n:match("^%s*(.-)%s*$")
                if n and n ~= "" then l.name = n; save() end
            end,
            "Move list up", function()
                if i > 1 then lists[i], lists[i - 1] = lists[i - 1], lists[i]; view = view - 1; save() end
            end,
            "Move list down", function()
                if i < #lists then lists[i], lists[i + 1] = lists[i + 1], lists[i]; view = view + 1; save() end
            end,
            "Delete list", function()
                if #lists == 1 then orion.ui.notice("The last list stays"); return end
                local q = (#l.tasks > 0) and ("Delete " .. l.name .. " and its " .. #l.tasks .. " tasks?")
                          or ("Delete " .. l.name .. "?")
                if orion.ui.confirm(q) then
                    for _, t in ipairs(l.tasks) do t.done = true; sync_alarm(t) end
                    table.remove(lists, i)
                    view = math.min(view, #lists + 2)
                    save()
                end
            end,
        }) do items[#items + 1] = v end
    end
    items[#items + 1] = hide_done and "Show completed" or "Hide completed"
    items[#items + 1] = function() hide_done = not hide_done; orion.pref.set("hide_done", hide_done and 1 or 0) end
    menu("Lists", items)
end

local function task_menu()
    local it = current()
    local items = {}
    local function add_item(l, f) items[#items + 1] = l; items[#items + 1] = f end
    if it then
        local t = it[2]
        add_item(t.alarm and "Change alarm..." or "Set alarm...", function() pick_open(t) end)
        if t.alarm then add_item("Remove alarm", function() t.alarm = nil; sync_alarm(t); save() end) end
        add_item("Edit text", function()
            local s = orion.ui.ask_text("Edit task", t.text)
            if s and s:match("%S") then t.text = s; sync_alarm(t); save() end
        end)
        add_item(t.prio and "Remove priority" or "Mark as priority", function() t.prio = not t.prio; save() end)
        add_item("Move to list...", function()
            local names = {}
            for _, l in ipairs(lists) do names[#names + 1] = l.name end
            local c = orion.ui.choose("Move to", names)
            if c and lists[c] ~= it[1] then
                table.remove(it[1].tasks, it[3])
                table.insert(lists[c].tasks, t)
                save()
            end
        end)
        add_item("Delete", delete)
    end
    add_item("New task", function() add() end)
    local done = 0
    for _, x in ipairs(shown()) do if x[2].done then done = done + 1 end end
    if done > 0 then
        add_item("Clear completed (" .. done .. ")", function()
            if not orion.ui.confirm("Delete " .. done .. " completed tasks?") then return end
            for _, l in ipairs(lists) do
                if view == 1 or l == lists[view - 2] then
                    local keep = {}
                    for _, x in ipairs(l.tasks) do if not x.done then keep[#keep + 1] = x end end
                    l.tasks = keep
                end
            end
            save()
        end)
    end
    menu("Task", items)
end

-- In the emulator, or on a firmware without alarms, nobody else rings:
-- the app does it while it is open.
local beep
local function check_alarms()
    local now = now_min()
    if now == last_min then return end
    last_min = now
    dirty = true                        -- the clock in the header
    if RINGS or alert then return end
    for _, l in ipairs(lists) do
        for _, t in ipairs(l.tasks) do
            if t.alarm == now and not t.done then
                alert = t
                if beep == nil then beep = orion.audio.sfx_load("shared/sounds/alarm.wav") or false end
                if beep then orion.audio.sfx_play(beep, 255) end
                return
            end
        end
    end
end

local function draw_alert()
    G.set_pattern("gray"); G.fill_rect(0, 0, W, H, BLACK); G.set_pattern(nil)
    local cw, ch = 440, 150
    local x, y = (W - cw) // 2, (H - ch) // 2
    grey(4, x + 8, y + 8, cw, ch)
    G.fill_rect(x, y, cw, ch, BLACK)
    bell(x + 20, y + 22, WHITE)
    G.set_font(F_BIG)
    G.text(x + 40, y + 14, "ALARM  " .. hm(alert.alarm), WHITE, 3)
    G.text(x + 20, y + 64, cut(alert.text, 34), WHITE, 2)
    G.set_font(F_SMALL)
    G.text(x + 20, y + 110, "ENTER: DONE   ANY OTHER KEY: CLOSE", WHITE, 2)
end

-- -------------------------------------------------------------- lifecycle --
function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    ROWS = (H - HEAD_H - FOOT_H - 8) // ROW_H
    SROWS = (H - HEAD_H - FOOT_H - 40) // SROW_H
    F_SMALL, F_BIG = G.system_font(0), G.system_font(2)
    orion.sys.set_fps(10)
    hide_done = orion.pref.get("hide_done", 0) == 1
    HAS_ALARMS = orion.sys.alarm ~= nil
    RINGS = HAS_ALARMS and not orion.sys.version():lower():find("emulat")
    load_data()
    view = math.min(orion.pref.get("view", 3), #lists + 2)
    sync_all()
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            local k = ev.key
            dirty = true
            if alert then
                if k == K.ENTER then alert.done = true; sync_alarm(alert); save() end
                alert = nil
            elseif pick then pick_key(ev)
            elseif k == K.ESC then orion.sys.exit(); return
            elseif focus == "side" then
                local n = #entries()
                if k == K.UP then view = (view - 2) % n + 1; sel, top = 1, 1
                elseif k == K.DOWN then view = view % n + 1; sel, top = 1, 1
                elseif k == K.RIGHT or k == K.ENTER then focus = "tasks"
                elseif k == K.MENU then list_menu()
                elseif ev.ch and ev.ch:match("%S") then add(ev.ch) end
                if orion.pref.get("view", 3) ~= view then orion.pref.set("view", view) end
            else
                if k == K.LEFT then focus = "side"
                elseif k == K.UP then if ev.shift then move(-1) else sel = sel - 1 end
                elseif k == K.DOWN then if ev.shift then move(1) else sel = sel + 1 end
                elseif k == K.ENTER then
                    local it = current()
                    if ev.shift and it then pick_open(it[2]) else toggle() end
                elseif k == K.DEL or k == K.BACK then delete()
                elseif k == K.MENU then task_menu()
                elseif ev.ch and ev.ch:match("%S") then add(ev.ch) end
            end
        end
    end
    check_alarms()
    if not dirty then return end
    -- everything drawn first, then one present: a second one in the same
    -- frame would find the panel busy
    draw()
    if alert then draw_alert() elseif pick then draw_pick() end
    if G.present() then dirty = false end
end

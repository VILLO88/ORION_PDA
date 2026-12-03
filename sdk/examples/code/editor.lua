-- editor.lua: the editor of code.lua, loaded by it. On the card this file
-- is /apps/data/code/editor.lua; code.lua compiles it once and keeps a
-- stripped copy, editor.luac, which it rebuilds when this file changes.
--
-- Files: ENTER opens, ESC goes up, MENU makes a new app, renames, deletes.
-- Editor: arrows move, Fn+arrows jump (line start/end, page up/down),
-- SHIFT+UP/DOWN select lines, SHIFT+LEFT/RIGHT indent them, SHIFT+BACK
-- undoes. ENTER keeps the indentation and adds a level after then, do,
-- function and {. SAVE checks the syntax and saves, PLAY runs the app,
-- SEARCH finds, the >> and << keys find again. MENU has the rest.
--
-- The text lives in the large memory (PSRAM) as a gap buffer, not in Lua
-- strings: the Lua heap is ~95 KB and a 30 KB source split into lines
-- would take most of it. Tabs become four spaces and line ends LF.
--
-- PLAY runs the app inside the editor, with data/ pointing to the app's
-- own folder. ESC in the app, or SHIFT+ESC in any app, comes back; an
-- error comes back on the line that failed.

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local min, max = math.min, math.max
local F_SMALL, F_BIG, W, H
local HEAD_H, FOOT_H = 28, 26

local mode = "browse"          -- "browse", "edit", "run"
local dirty_full = true
local dx0, dx1                 -- columns to send when not the whole screen

local function full() dirty_full = true end
local function cols(a, b)
    a, b = max(a, 0), min(b, W)
    if b > a then dx0 = dx0 and min(dx0, a) or a; dx1 = dx1 and max(dx1, b) or b end
end

local function bar(y, h, left, right)
    G.fill_rect(0, y, W, h, BLACK)
    G.set_font(F_BIG)
    if left then G.text(8, y + 2, left, WHITE, 2) end
    G.set_font(F_SMALL)
    if right then G.text(W - 8 - G.text_width(right, 2), y + 7, right, WHITE, 2) end
end
local function footer(t) bar(H - FOOT_H, FOOT_H); G.text((W - G.text_width(t, 2)) // 2, H - FOOT_H + 6, t, WHITE, 2) end

-- "shared/" is the card's root, with the slash: "shared" alone is refused
local ROOT = "shared/"
local function base(p) return p:match("([^/]+)$") or p end
local function up(p) local d = p:match("^(.*)/[^/]+$"); return (not d or d == "shared") and ROOT or d end
local function join(d, n) return (d:sub(-1) == "/") and (d .. n) or (d .. "/" .. n) end

-- ================================================================= text ===
local CAP = 256 * 1024
local blk                      -- the block
local g0, g1 = 0, CAP          -- the gap, in bytes of the block
local starts = { 0 }           -- where each line starts, 0-based

local function tlen() return CAP - (g1 - g0) end

local function sub(p, n)
    local out = {}
    while n > 0 do
        local ph, run
        if p < g0 then ph, run = p, min(n, g0 - p) else ph, run = p + g1 - g0, n end
        run = min(run, 4096)
        out[#out + 1] = blk:read(ph, run)
        p, n = p + run, n - run
    end
    return table.concat(out)
end

local function move_gap(p)
    while p < g0 do
        local n = min(4096, g0 - p)
        blk:write(g1 - n, blk:read(g0 - n, n)); g0, g1 = g0 - n, g1 - n
    end
    while p > g0 do
        local n = min(4096, p - g0)
        blk:write(g0, blk:read(g1, n)); g0, g1 = g0 + n, g1 + n
    end
end

local function reindex()
    starts = { 0 }
    move_gap(tlen())
    local p, len = 0, g0
    while p < len do
        local n = min(4096, len - p)
        local s, i = blk:read(p, n), 0
        while true do
            i = s:find("\n", i + 1, true)
            if not i then break end
            starts[#starts + 1] = p + i
        end
        p = p + n
    end
end

local function nlines() return #starts end
local function llen(i) return (starts[i + 1] and starts[i + 1] - 1 or tlen()) - starts[i] end
local function line(i) return sub(starts[i], llen(i)) end

-- ================================================================ editor ==
local path, modified = nil, false
local cy, cx, want = 1, 1, 1
local top, left = 1, 0
local anchor                   -- first line of a selection
local big = false
local CW, LH, GUT, ROWS, NCOL
local undo = {}
local clip                     -- lines cut or copied, a string
local last_find = ""
local status, status_until
local shown_pos, last_key = "", 0

local KW = {}
for w in ("and break do else elseif end false for function goto if in local nil not or repeat return then true until while"):gmatch("%a+") do KW[w] = true end

local function metrics()
    local s = big and 2 or 1
    CW, LH, GUT = 6 * s, 13 * s, 30
    ROWS = (H - HEAD_H - FOOT_H - 4) // LH
    NCOL = (W - GUT - 4) // CW
end
local function say(t) status, status_until = t, orion.sys.ms() + 2500; full() end
local function colx(c) return GUT + (c - 1 - left) * CW end
local function pos() return starts[cy] + cx - 1 end

-- Every change: replace n bytes at p with s, and keep what was there for
-- undo. Typing in a row joins one undo step, so undo takes back a word.
local function replace(p, n, s, kind, no_undo)
    local old = sub(p, n)
    move_gap(p)
    g1 = g1 + n
    blk:write(g0, s)
    g0 = g0 + #s
    if not no_undo then
        local u, now = undo[#undo], orion.sys.ms()
        if kind == "type" and n == 0 and u and u.kind == "type" and u.p + u.n == p and now - u.t < 2000 then
            u.n, u.t = u.n + #s, now
        elseif kind == "bs" and #s == 0 and u and u.kind == "bs" and p + n == u.p and now - u.t < 2000 then
            u.p, u.old, u.t = p, old .. u.old, now
        else
            undo[#undo + 1] = { p = p, old = old, n = #s, kind = kind, cy = cy, cx = cx, t = now }
            if #undo > 100 then table.remove(undo, 1) end
        end
    end
    if old:find("\n", 1, true) or s:find("\n", 1, true) then
        reindex(); full()
    else
        for i = cy + 1, #starts do starts[i] = starts[i] + #s - n end
    end
    if not modified then modified = true; full() end
end

-- the cursor from a byte position
local function goto_pos(p)
    local lo, hi = 1, #starts
    while lo < hi do
        local m = (lo + hi + 1) // 2
        if starts[m] <= p then lo = m else hi = m - 1 end
    end
    cy, cx = lo, p - starts[lo] + 1
end

local function do_undo()
    local u = table.remove(undo)
    if not u then say("Nothing to undo"); return end
    goto_pos(u.p)
    replace(u.p, u.n, u.old, nil, true)
    cy, cx = u.cy, u.cx
    full()
end

local function sel()
    if not anchor then return cy, cy end
    return min(anchor, cy), max(anchor, cy)
end

-- the bytes of lines a..b, without the last newline
local function span(a, b) local s = starts[a]; return s, starts[b] + llen(b) - s end

-- Keyword spans and where a comment starts, skipping strings.
local function scan_line(s)
    local spans, p = {}, 1
    while true do
        local i = s:find("[%a_\"'%-]", p)
        if not i then return spans end
        local c = s:sub(i, i)
        if c == "-" then
            if s:sub(i + 1, i + 1) == "-" then return spans, i end
            p = i + 1
        elseif c == "\"" or c == "'" then
            local j = i + 1
            while j <= #s do
                local d = s:sub(j, j)
                if d == "\\" then j = j + 1 elseif d == c then break end
                j = j + 1
            end
            p = j + 1
        else
            local w = s:match("^[%a_][%w_]*", i)
            if KW[w] then spans[#spans + 1] = i; spans[#spans + 1] = i + #w - 1 end
            p = i + #w
        end
    end
end

local function draw_edit()
    G.clear(WHITE)
    bar(0, HEAD_H, (modified and "*" or "") .. base(path), cy .. ":" .. cx)
    local s0, s1 = sel()
    if not anchor then s0 = nil end
    local scale = big and 2 or 1
    local y0 = HEAD_H + 3
    G.fill_rect(GUT - 3, HEAD_H, 1, H - HEAD_H - FOOT_H, BLACK)
    G.set_font(F_BIG)
    for r = 0, ROWS - 1 do
        local n = top + r
        if n > nlines() then break end
        local y = y0 + r * LH
        local num = tostring(n % 1000)
        local insel = s0 and n >= s0 and n <= s1
        if insel then G.fill_rect(0, y - 1, GUT - 4, LH, BLACK) end
        G.text(GUT - 5 - 6 * #num, y + (LH - 13) // 2, num, insel and WHITE or BLACK, 1)
        local s = line(n)
        local vis = s:sub(left + 1, left + NCOL)
        if vis ~= "" then
            G.text(GUT, y, vis, BLACK, scale)
            -- bold keywords: the text again one pixel to the right
            local spans, c0 = scan_line(s)
            for k = 1, #spans, 2 do
                local a, b = max(spans[k], left + 1), min(spans[k + 1], left + NCOL)
                if b >= a then G.text(colx(a) + 1, y, s:sub(a, b), BLACK, scale) end
            end
            -- comments: a dotted rule underneath
            if c0 and c0 <= left + NCOL then
                local a = max(c0, left + 1)
                G.set_pattern("vlines")
                G.fill_rect(colx(a), y + LH - 2, (min(#s, left + NCOL) - a + 1) * CW, 1, BLACK)
                G.set_pattern(nil)
            end
        end
        if #s > left + NCOL then G.fill_rect(W - 3, y + 2, 2, LH - 5, BLACK) end
    end
    if cy >= top and cy < top + ROWS then G.fill_rect(colx(cx) - 1, y0 + (cy - top) * LH - 1, 2, LH, BLACK) end
    if status and orion.sys.ms() < status_until then footer(status)
    else status = nil; footer(big and "SAVE  PLAY RUN  MENU" or "SAVE   PLAY RUN   SEARCH FIND   MENU MORE") end
end

local function follow()
    cy = max(1, min(cy, nlines()))
    cx = max(1, min(cx, llen(cy) + 1))
    local t, l = top, left
    if cy < top then top = cy end
    if cy >= top + ROWS then top = cy - ROWS + 1 end
    if cx - 1 < left then left = max(0, cx - 9) end
    if cx - 1 >= left + NCOL then left = cx - NCOL + 8 end
    if t ~= top or l ~= left then full() end
end

local function insert(ch)
    local ws = cx
    local s = line(cy)
    while ws > 1 and s:sub(ws - 1, ws - 1):match("[%w_]") do ws = ws - 1 end
    replace(pos(), 0, ch, "type")
    cx = cx + #ch
    cols(colx(ws) - 2, colx(llen(cy) + 2))
end

local function newline()
    local s = line(cy)
    local before = s:sub(1, cx - 1)
    local ind = before:match("^ *")
    local t = before:gsub("%-%-.*$", ""):gsub("%s+$", "")
    if t:match("%f[%w]then$") or t:match("%f[%w]do$") or t:match("%f[%w]else$") or t:match("%f[%w]repeat$")
       or t:match("function%s*[%w_.:]*%s*%b()$") or t:match("[{(]$") then
        ind = ind .. "    "
    end
    local sp = #s:sub(cx):match("^ *")     -- spaces after the cursor go
    replace(pos(), sp, "\n" .. ind, "line")
    cy, cx = cy + 1, #ind + 1
end

local function backspace()
    if cx > 1 then
        local s = line(cy)
        local n = s:sub(1, cx - 1):match("^ +$") and (cx - 2) % 4 + 1 or 1   -- a level of four
        replace(pos() - n, n, "", "bs")
        cx = cx - n
        cols(colx(cx) - 2, colx(#s + 2))
    elseif cy > 1 then
        local p = pos()
        cy = cy - 1
        replace(p - 1, 1, "", "bs")
        goto_pos(p - 1)
    end
end

local function del_fwd()
    if pos() < tlen() then
        local s = llen(cy)
        replace(pos(), 1, "", "del")
        cols(colx(cx) - 2, colx(s + 2))
    end
end

-- Indent, unindent or comment the selected lines (or the cursor's).
local function each_line(f, kind)
    local a, b = sel()
    local p, n = span(a, b)
    local out = {}
    for l in (sub(p, n) .. "\n"):gmatch("(.-)\n") do out[#out + 1] = f(l) end
    local before = llen(cy)
    replace(p, n, table.concat(out, "\n"), kind)
    cx = max(1, cx + llen(cy) - before)
    full()
end

local function comment()
    local a, b = sel()
    local p, n = span(a, b)
    local all = true
    for l in (sub(p, n) .. "\n"):gmatch("(.-)\n") do if l:match("%S") and not l:match("^%s*%-%-") then all = false end end
    each_line(function(l)
        if all then return (l:gsub("^(%s*)%-%- ?", "%1", 1)) end
        return l:match("%S") and (l:gsub("^(%s*)", "%1-- ", 1)) or l
    end, "comment")
end

local function copy(cut)
    local a, b = sel()
    local p, n = span(a, b)
    clip = sub(p, n) .. "\n"
    if cut then
        if b < nlines() then n = n + 1 elseif a > 1 then p, n = p - 1, n + 1 end
        replace(p, n, "", "cut")
        cy, cx = min(a, nlines()), 1
    end
    anchor = nil
    local k = b - a + 1
    say((cut and "Cut " or "Copied ") .. k .. " line" .. (k > 1 and "s" or ""))
end

local function paste()
    if not clip then say("Nothing to paste"); return end
    local p = starts[cy]
    replace(p, 0, clip, "paste")
    goto_pos(p + #clip)
end

local function find(term, back)
    if not term or term == "" then return end
    last_find = term
    local n = nlines()
    local function last_before(s, lim)
        local p, j = 1, nil
        while true do
            local q = s:find(term, p, true)
            if not q or q >= lim then return j end
            j, p = q, q + 1
        end
    end
    local s = line(cy)
    local j = back and last_before(s, cx) or s:find(term, cx + 1, true)
    if j then cx = j; full(); return end
    for k = 1, n do
        local i = back and (cy - 1 - k) % n + 1 or (cy - 1 + k) % n + 1
        s = line(i)
        j = back and last_before(s, #s + 2) or s:find(term, 1, true)
        if j then cy, cx = i, j; full(); return end
    end
    say("Not found: " .. term)
end

-- load() reads the source in pieces from the block: no copy in the heap
local function reader()
    move_gap(tlen())
    local p, len = 0, g0
    return function()
        if p >= len then return nil end
        local n = min(2048, len - p)
        local s = blk:read(p, n)
        p = p + n
        return s
    end
end

local function check()
    if not path:match("%.lua$") then return true end
    local f, err = load(reader(), "=" .. base(path), "t", {})
    if f then return true end
    local ln = tonumber(err:match(":(%d+):"))
    if ln then cy, cx = min(ln, nlines()), 1 end
    return false, err
end

local function save()
    local ok, err = check()
    full()
    if not ok and not orion.ui.confirm("Line " .. (err:match(":(%d+):") or "?") .. " has an error. Save anyway?") then
        say(err:sub(1, 44)); return false
    end
    -- a temporary file first: if the card fills up, the old version survives
    move_gap(tlen())
    local tmp = path .. ".tmp"
    local wrote = (g0 == 0) and (orion.fs.write_all(tmp, "") and 0) or blk:save(tmp, 0, g0)
    -- on the device rename refuses an existing destination: remove first
    if wrote == g0 and orion.fs.exists(path) then orion.fs.remove(path) end
    if wrote ~= g0 or not orion.fs.rename(tmp, path) then
        orion.fs.remove(tmp)
        say("NOT SAVED (card full?)"); return false
    end
    modified = false
    say("Saved, " .. nlines() .. " lines")
    return true
end

local function open_file(p)
    local size = orion.fs.size(p) or 0
    if size > CAP // 2 then orion.ui.notice("Too large for the editor"); full(); return end
    if not blk then
        blk = orion.mem.alloc(CAP)
        if not blk then orion.ui.notice("No large memory free"); full(); return end
    end
    -- loaded at the end of the block, then copied to the front a piece at
    -- a time with tabs and CRs replaced
    g0, g1 = 0, CAP - size
    if size > 0 and blk:load(p, g1, size) ~= size then orion.ui.notice("Cannot read the file"); full(); return end
    while g1 < CAP do
        local n = min(4096, CAP - g1)
        local s = blk:read(g1, n):gsub("\r", ""):gsub("\t", "    ")
        g1 = g1 + n
        blk:write(g0, s); g0 = g0 + #s
    end
    reindex()
    path, modified, undo, anchor = p, false, {}, nil
    cy, cx, top, left, want = 1, 1, 1, 0, 1
    if orion.pref.get("last", "") == p then cy = orion.pref.get("line", 1); top = max(1, cy - 5) end
    orion.pref.set("last", p)
    mode = "edit"
    follow(); full()
end

-- ================================================================ files ===
local dir = "shared/apps"
local entries, bsel, btop = {}, 1, 1
local TEXT = { lua = 1, txt = 1, md = 1, tsv = 1, csv = 1, json = 1, ini = 1, cfg = 1, log = 1 }

local function scan()
    entries = {}
    local ok, it = pcall(orion.fs.list, dir)
    if not ok or not it then dir = ROOT; it = orion.fs.list(dir) end
    for e in it do
        local ext = (e.name:match("%.(%w+)$") or ""):lower()
        if e.is_dir or TEXT[ext] then entries[#entries + 1] = { name = e.name, dir = e.is_dir, size = e.size } end
    end
    table.sort(entries, function(a, b)
        if a.dir ~= b.dir then return a.dir end
        return a.name:lower() < b.name:lower()
    end)
    if dir ~= ROOT then table.insert(entries, 1, { name = "..", dir = true, up = true }) end
    bsel = max(1, min(bsel, #entries))
    full()
end

local function close_file()
    if modified then
        local c = orion.ui.choose("Unsaved changes", { "Save", "Discard", "Cancel" })
        full()
        if c == 1 then if not save() then return end elseif c ~= 2 then return end
    end
    orion.pref.set("line", cy)
    undo, clip = {}, nil
    collectgarbage()
    mode = "browse"
    scan()
    for i, e in ipairs(entries) do if join(dir, e.name) == path then bsel = i end end
end

local function draw_browse()
    G.clear(WHITE)
    bar(0, HEAD_H, "CODE", "/" .. dir:sub(8))
    local rows = (H - HEAD_H - FOOT_H - 6) // 28
    if bsel < btop then btop = bsel end
    if bsel >= btop + rows then btop = bsel - rows + 1 end
    G.set_font(F_BIG)
    for r = 0, rows - 1 do
        local e = entries[btop + r]
        if not e then break end
        local y = HEAD_H + 4 + r * 28
        local fg = (btop + r == bsel) and WHITE or BLACK
        if fg == WHITE then G.fill_rect(0, y - 1, W, 28, BLACK) end
        if e.dir then G.fill_rect(12, y + 5, 8, 3, fg); G.rect(12, y + 7, 20, 14, fg)
        else G.rect(14, y + 3, 16, 20, fg); for k = 0, 2 do G.fill_rect(17, y + 8 + 4 * k, 10 - 3 * (k // 2), 1, fg) end end
        G.text(42, y + 1, e.name .. ((e.dir and not e.up) and "/" or ""), fg, 2)
        if not e.dir then
            local s = e.size < 1024 and (e.size .. " B") or string.format("%.1f KB", e.size / 1024)
            G.set_font(F_SMALL); G.text(W - 30 - G.text_width(s, 2), y + 6, s, fg, 2); G.set_font(F_BIG)
        end
    end
    if btop > 1 then G.text(W - 16, HEAD_H + 2, "^", BLACK, 1) end
    if btop + rows <= #entries then G.text(W - 16, H - FOOT_H - 14, "v", BLACK, 1) end
    if #entries == 0 then G.text(40, 120, "Empty. MENU > New app", BLACK, 2) end
    footer("ENTER OPEN   ESC UP   MENU NEW/RENAME")
end

-- ================================================================== run ===
local child, child_quit

local function child_env(name)
    local home = "shared/apps/data/" .. name
    orion.fs.make_dir("shared/apps/data"); orion.fs.make_dir(home)
    local function map(p)
        if type(p) == "string" and (p == "data" or p:sub(1, 5) == "data/") then return home .. p:sub(5) end
        return p
    end
    local function wrap(t, names)
        local w = setmetatable({}, { __index = t })
        for n in names:gmatch("%S+") do
            local f = t[n]
            w[n] = function(a, b, ...) return f(map(a), n == "rename" and map(b) or b, ...) end
        end
        return w
    end
    local o = setmetatable({
        fs = wrap(orion.fs, "read_all write_all open exists size remove rename make_dir list"),
        gfx = wrap(orion.gfx, "image"),
        audio = wrap(orion.audio, "sfx_load play_file"),
        sys = setmetatable({ exit = function() child_quit = true end }, { __index = orion.sys }),
    }, { __index = orion })
    return setmetatable({ orion = o }, { __index = _G })
end

local function stop_child(err)
    if child and child.close and not err then pcall(child.close) end
    child = nil
    pcall(orion.audio.stop); pcall(orion.audio.sfx_stop); pcall(orion.mic.listen_stop)
    if orion.mic.is_recording() then pcall(orion.mic.rec_stop) end
    for _, m in ipairs({ "serial", "gpio", "i2c", "ble" }) do
        if orion[m] and orion[m].close then pcall(orion[m].close) end
    end
    G.set_pattern(nil); G.clear_clip(); orion.sys.set_fps(30)
    collectgarbage()
    mode = "edit"
    if err then
        err = tostring(err)
        if err:find("not enough memory") then err = "Out of memory: start it from the launcher" end
        local ln = tonumber(err:match(":(%d+):"))
        if ln and err:find(base(path), 1, true) then cy, cx = min(ln, nlines()), 1; follow() end
        orion.sys.log("run: " .. err)
        say(err:sub(1, 44))
    end
    full()
end

local function start()
    child_quit = false
    collectgarbage()
    local env = child_env((base(path):gsub("%.lua$", "")))
    local f, err = load(reader(), "=" .. base(path), "t", env)
    if not f then stop_child(err); return end
    local ok, e = pcall(f)
    if not ok then stop_child(e); return end
    child, mode = env, "run"
    G.set_font(F_SMALL)
    if child.init then ok, e = pcall(child.init); if not ok then stop_child(e) end end
end

-- The app shares the editor's Lua heap: running out of it must bring the
-- editor back, not close it.
local function run()
    if not path:match("%.lua$") then say("Only .lua files run"); return end
    if modified and not save() then return end
    local ok, e = pcall(start)
    if not ok then child = nil; stop_child(e) end
end

local function update_run()
    if orion.input.is_down(K.SHIFT) and orion.input.is_down(K.ESC) then
        for _ in orion.input.events() do end
        stop_child(); return
    end
    if child.update then
        local ok, e = pcall(child.update)
        if not ok then stop_child(e); return end
    end
    if child_quit then stop_child() end
end

-- ================================================================ menus ===
local TEMPLATE = [[
-- %s.lua: what it does, in one line.
-- category: other

local W, H
local drawn = false

function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    orion.sys.set_fps(30)
    orion.gfx.set_font(orion.gfx.system_font(2))
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" and ev.key == orion.K.ESC then
            orion.sys.exit()
            return
        end
    end
    if not drawn then
        orion.gfx.clear(orion.WHITE)
        orion.gfx.text(20, 20, "Hello, ORION", orion.BLACK, 3)
        drawn = orion.gfx.present()   -- false while the panel is busy
    end
end
]]

local function menu(title, list)
    local labels = {}
    for i = 1, #list, 2 do labels[#labels + 1] = list[i] end
    local c = orion.ui.choose(title, labels)
    full()
    if c then list[2 * c]() end
end

local function ask(q, init)
    local n = orion.ui.ask_text(q, init or "")
    full()
    n = n and n:match("^%s*(.-)%s*$")
    if not n or n == "" or n:find("[/\\:*?\"<>|]") then return nil end
    return n
end

local function browse_menu()
    local e = entries[bsel]
    local l = { "New app", function()
        local n = ask("Name of the app")
        if not n then return end
        n = n:gsub("%.lua$", "")
        local p = join(dir, n .. ".lua")
        if #n > 27 then say("At most 27 characters")
        elseif orion.fs.exists(p) then say("It exists already")
        else orion.fs.write_all(p, string.format(TEMPLATE, n)); open_file(p) end
    end, "New folder", function()
        local n = ask("Folder name")
        if n then orion.fs.make_dir(join(dir, n)); scan() end
    end }
    if e and not e.up then
        local p = join(dir, e.name)
        l[#l + 1] = "Rename"; l[#l + 1] = function()
            local n = ask("New name", e.name)
            if n and n ~= e.name and not orion.fs.exists(join(dir, n)) then orion.fs.rename(p, join(dir, n)); scan() end
        end
        l[#l + 1] = "Delete"; l[#l + 1] = function()
            if orion.ui.confirm("Delete " .. e.name .. "? There is no trash.") then
                if not orion.fs.remove(p) then say("Not deleted (folders must be empty)") end
                scan()
            end
        end
    end
    menu("Files", l)
end

local function edit_menu()
    local a, b = sel()
    local what = (b > a) and ((b - a + 1) .. " lines") or "line"
    local l = {
        "Undo", do_undo, "Run (PLAY)", run, "Save", save,
        "Cut " .. what, function() copy(true) end,
        "Copy " .. what, function() copy(false) end,
    }
    if clip then l[#l + 1] = "Paste above"; l[#l + 1] = paste end
    for _, v in ipairs({
        "Comment / uncomment", comment,
        "Go to line", function()
            local n = tonumber(ask("Go to line (1-" .. nlines() .. ")"))
            if n then cy, cx, anchor = n, 1, nil end
        end,
        "Check syntax", function() local ok, err = check(); say(ok and "No syntax errors" or err:sub(1, 44)) end,
        big and "Small text" or "Large text", function()
            big = not big; orion.pref.set("big", big and 1 or 0); metrics()
        end,
        "Size", function()
            orion.ui.notice(string.format("%d lines, %.1f KB. Lua %d KB", nlines(), tlen() / 1024, collectgarbage("count") // 1))
        end,
        "Close file", close_file,
    }) do l[#l + 1] = v end
    menu(base(path), l)
    if mode == "edit" then follow() end
end

-- ============================================================= lifecycle ==
function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    F_SMALL, F_BIG = G.system_font(0), G.system_font(2)
    orion.sys.set_fps(30)
    big = orion.pref.get("big", 0) == 1
    metrics()
    local last = orion.pref.get("last", "")
    if last ~= "" then dir = up(last) end
    scan()
    for i, e in ipairs(entries) do if join(dir, e.name) == last then bsel = i end end
end

local function key_browse(ev)
    local k, e = ev.key, entries[bsel]
    if k == K.ESC then
        if dir == ROOT then orion.sys.exit(); return end
        dir, bsel = up(dir), 1; scan()
    elseif k == K.UP or k == K.DOWN then bsel = max(1, min(#entries, bsel + (k == K.UP and -1 or 1))); full()
    elseif k == K.ENTER and e then
        if e.up then dir, bsel = up(dir), 1; scan()
        elseif e.dir then dir, bsel = join(dir, e.name), 1; scan()
        else open_file(join(dir, e.name)) end
    elseif k == K.MENU then browse_menu()
    end
end

local function key_edit(ev)
    local k = ev.key
    local oc, ol = cx, cy
    local keep = false
    if k == K.ESC then close_file(); return
    elseif k == K.UP or k == K.DOWN then
        local d = (k == K.UP) and -1 or 1
        if ev.shift then anchor, keep = anchor or cy, true; full() end
        if ev.fn then d = d * (ROWS - 1); full() end
        cy = max(1, min(nlines(), cy + d))
        cx = min(want, llen(cy) + 1)
    elseif k == K.LEFT or k == K.RIGHT then
        if ev.shift then
            each_line((k == K.RIGHT) and function(l) return "    " .. l end
                                     or function(l) return (l:gsub("^ ? ? ? ?", "", 1)) end, "indent")
            keep = anchor ~= nil
        elseif ev.fn then
            if k == K.RIGHT then cx = llen(cy) + 1
            else local i = #line(cy):match("^ *") + 1; cx = (cx ~= i) and i or 1 end
        elseif k == K.LEFT then
            if cx > 1 then cx = cx - 1 elseif cy > 1 then cy = cy - 1; cx = llen(cy) + 1 end
        elseif cx <= llen(cy) then cx = cx + 1
        elseif cy < nlines() then cy, cx = cy + 1, 1 end
        want = cx
    elseif k == K.ENTER then newline(); want = cx
    elseif k == K.BACK then if ev.shift then do_undo() else backspace() end; want = cx
    elseif k == K.DEL then del_fwd()
    elseif k == K.SAVE then save()
    elseif k == K.PLAY then run(); return
    elseif k == K.SEARCH then find(ask("Find", last_find), false)
    elseif k == K.NEXT then find(last_find, false)
    elseif k == K.PREV then find(last_find, true)
    elseif k == K.MENU then edit_menu(); keep = true
    elseif ev.ch then insert(ev.ch); want = cx
    else return end
    if not keep and anchor then anchor = nil; full() end
    if mode ~= "edit" then return end
    follow()
    if ol ~= cy or oc ~= cx then cols(colx(oc) - 2, colx(oc) + 2); cols(colx(cx) - 2, colx(cx) + 2) end
end

function update()
    if mode == "run" then update_run(); return end
    for ev in orion.input.events() do
        if ev.kind == "down" then
            last_key = orion.sys.ms()
            if mode == "browse" then key_browse(ev) else key_edit(ev) end
            if mode == "run" then return end
        end
    end
    local now = orion.sys.ms()
    if mode == "edit" then
        if status and now >= status_until then full() end
        -- the position in the header catches up once the cursor stops, so
        -- moving does not add the header's columns to every update
        if not dirty_full and not dx0 and shown_pos ~= cy .. ":" .. cx and now - last_key > 300 then cols(W - 130, W) end
    end
    if not dirty_full and not dx0 then return end
    if mode == "browse" then draw_browse() else draw_edit() end
    local ok, hdr
    if dirty_full then ok, hdr = G.present(), true
    else ok = G.present_area(dx0, 0, dx1 - dx0, H); hdr = dx0 <= W - 130 and dx1 >= W end
    if ok then
        if hdr then shown_pos = cy .. ":" .. cx end
        dirty_full, dx0, dx1 = false, nil, nil
    end
end

function close()
    if mode == "run" then stop_child() end
    if mode ~= "browse" then orion.pref.set("line", cy) end
end

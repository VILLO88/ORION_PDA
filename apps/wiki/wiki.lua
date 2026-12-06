-- wiki.lua: Wikipedia offline, in the ORION Wiki format.
-- category: utility
--
-- The data is made on a computer by the Companion (Wikipedia page) from a
-- Kiwix ZIM and goes on the card under wiki/<name>/. The format, and why it is
-- built that way, is in wiki/FORMATO.md.
--
-- SEARCH: type a title, the list follows; UP/DOWN pick, ENTER opens.
-- MENU: the articles near where you are, from the GPS (orion.mesh), nearest
-- first, with distance and direction; the list follows you as you walk, and
-- says when the node's position is an old one.
-- READING: LEFT/RIGHT turn the page, UP/DOWN move between the links on
-- the page, ENTER follows one, ESC goes back, SEARCH searches again.
--
-- Everything is read from the card a piece at a time: a page is one seek
-- and one 3 KB read, so a 200 KB article costs no memory. Needs seek, i.e.
-- API 0.3.0.

local KEY = 24          -- bytes of a search key (FORMATO.md)
local REC = 32          -- bytes of a titles.idx record
local TOP = 128         -- records per titles.top entry
local CHUNK = 3072      -- bytes read for one page

local X0, Y0, W, H = 0, 0, 536, 336
local S = 2             -- text scale
local CW, LH            -- character width and line height, in pixels
local COLS, ROWS        -- characters per line, lines per page

local dir               -- "shared/wiki/<name>/"
local info = {}
local f_idx, f_dat, f_txt, txt_n = nil, nil, nil, -1
local top, ntop = nil, 0

local mode = "search"   -- "search", "read", "near", "msg"
local query, results, sel = "", {}, 1
local msg = nil

-- the article on screen
local art = nil         -- {id, title, off, len, file}
local pages, pkind, page = {}, {}, 1
local lines = {}        -- the page laid out: {segs, kind}
local links, focus = {}, 0
local history = {}
local back = "search"   -- where ESC goes from the first article: search or near
local dirty = true

-- near me
local near, nsel = nil, 1   -- nil = no search yet; {id, title, d, dir} nearest first
local near_top = 1          -- first row on screen
local near_t0 = 0           -- when we started waiting for a fix
local near_pos = nil        -- the position the list was made for
local near_label = ""       -- header text on the right, redrawn when it changes
local radio_ours = false    -- the radio was switched on by this app
local need_search = false   -- one search per frame, however many keys came

local u32 = function(s, i) return (string.unpack("<I4", s, i)) end

-- ---------------------------------------------------------------- data

local function read_info(d)
    local s = orion.fs.read_all(d .. "info.txt")
    if not s then return nil end
    local t = {}
    for k, v in s:gmatch("([%w_]+)=([^\n]*)") do t[k] = v end
    return t
end

local function find_dataset()
    local found = {}
    for e in orion.fs.list("shared/wiki") do
        if e.is_dir then
            local t = read_info("shared/wiki/" .. e.name .. "/")
            if t and t.format == "1" then
                found[#found + 1] = { name = e.name, info = t }
            end
        end
    end
    if #found == 0 then return nil end
    local pick = 1
    if #found > 1 then
        local items = {}
        for i, f in ipairs(found) do items[i] = (f.info.name or f.name) .. "  (" .. f.name .. ")" end
        pick = orion.ui.choose("Which Wikipedia", items) or 1
    end
    return "shared/wiki/" .. found[pick].name .. "/", found[pick].info
end

local function open_dataset()
    local d, t = find_dataset()
    if not d then return false, "No data in wiki/ on the card: make it with the Companion." end
    dir, info = d, t
    local n = orion.fs.size(dir .. "titles.top")
    if not n or n == 0 then return false, "titles.top is missing" end
    top = orion.mem.alloc(n)
    if not top then return false, "not enough memory for titles.top" end
    top:load(dir .. "titles.top")
    ntop = n // KEY
    f_idx = orion.fs.open(dir .. "titles.idx", "read")
    f_dat = orion.fs.open(dir .. "titles.dat", "read")
    if not (f_idx and f_dat) then return false, "cannot open the index" end
    if not f_idx:seek(0) then return false, "this firmware has no seek: update it" end
    return true
end

-- The search key, as the Companion's chiave() makes it (src/main/wiki/testo.ts). Typed accented vowels
-- arrive as single bytes 0x80..0x85 (input.md).
local ACC = { [0x80] = "a", [0x81] = "e", [0x82] = "i", [0x83] = "o", [0x84] = "u", [0x85] = "e" }
local UTF = { ["\xc3\xa0"] = "a", ["\xc3\xa8"] = "e", ["\xc3\xa9"] = "e", ["\xc3\xac"] = "i",
              ["\xc3\xb2"] = "o", ["\xc3\xb9"] = "u" }

local function norm(s)
    s = s:gsub("\xc3[\xa0-\xbf]", function(c) return UTF[c] or " " end)
    s = s:gsub("[\x80-\x87]", function(c) return ACC[c:byte()] or " " end)
    s = s:lower():gsub("[^a-z0-9]+", " "):gsub("^ +", ""):gsub(" +$", "")
    return s:sub(1, KEY)
end

local function pad(k) return k .. string.rep("\0", KEY - #k) end

local function record(i)
    f_idx:seek(i * REC)
    local r = f_idx:read(REC)
    if not r or #r < REC then return nil end
    return r:sub(1, KEY), u32(r, KEY + 1), u32(r, KEY + 5)
end

local function title_at(off)
    f_dat:seek(off)
    local s = f_dat:read(256)
    if not s then return "?" end
    return s:sub(2, 1 + s:byte(1))
end

-- First record whose key is >= q: binary search on titles.top (in PSRAM),
-- then one 4 KB read of the right group of 128.
local function first_ge(q)
    local p = pad(q)
    local lo, hi = 0, ntop - 1
    while lo < hi do
        local mid = (lo + hi + 1) // 2
        if top:read(mid * KEY, KEY) <= p then lo = mid else hi = mid - 1 end
    end
    f_idx:seek(lo * TOP * REC)
    local g = f_idx:read(TOP * REC) or ""
    local n = #g // REC
    for i = 0, n - 1 do
        if g:sub(i * REC + 1, i * REC + KEY) >= p then return lo * TOP + i end
    end
    return lo * TOP + n
end

local function search()
    results, sel = {}, 1
    local q = norm(query)
    if q == "" then return end
    local i = first_ge(q)
    local seen = {}
    while #results < 9 do
        local k, id, toff = record(i)
        if not k then break end
        if k:sub(1, #q) ~= q and #results > 0 then break end
        if not seen[id] then
            seen[id] = true
            results[#results + 1] = { id = id, title = title_at(toff) }
        end
        i = i + 1
    end
end

-- -------------------------------------------------------------- article

-- Characters, not bytes: UTF-8 continuation bytes do not count.
local function width(s)
    local n = 0
    for i = 1, #s do
        local b = s:byte(i)
        if b < 0x80 or b >= 0xC0 then n = n + 1 end
    end
    return n
end

-- Where article `id` is: offset, length, file. art.idx is opened for the
-- lookup and closed: the app keeps three files open, the limit is four.
local function art_loc(id)
    local f = orion.fs.open(dir .. "art.idx", "read")
    if not f then return nil end
    f:seek(id * 12)
    local r = f:read(12)
    f:close()
    if not r or #r < 12 then return nil end
    return string.unpack("<I4I4I2", r)
end

local function ensure_txt(file)
    if file ~= txt_n then
        if f_txt then f_txt:close() end
        f_txt = orion.fs.open(dir .. string.format("text.%03d", file), "read")
        txt_n = f_txt and file or -1
    end
    return f_txt ~= nil
end

-- The first line of an article is "\1" "1" title "\n". `max` bytes are
-- read: 300 for an article (the offset of its text comes back too), less
-- for a list of titles, where every byte read is garbage at once.
local function head_of(off, len, max)
    max = max or 300
    f_txt:seek(off)
    local h = f_txt:read(len < max and len or max) or ""
    local e = h:find("\n", 1, true) or 0
    return (h:sub(1, 2) == "\0011") and h:sub(3, e - 1) or "?", e
end

local function open_article(id)
    local off, len, file = art_loc(id)
    if not off or not ensure_txt(file) then return false end
    local title, e = head_of(off, len)
    art = { id = id, off = off, len = len, title = title }
    pages, pkind, page, focus = { e }, { 0 }, 1, 0
    return true
end

-- Lays out one page from byte `start` of the article. A line is one
-- string plus its links as a flat list {from, to, article, number, ...} in
-- columns: a table per word would cost ~20 KB a page, and the Lua heap has
-- ~95 KB in all. Returns the lines, where the next page starts, and 1 if it
-- starts inside a list item (its lines are indented).
local function layout(start, cont)
    local rem = art.len - start
    if rem <= 0 then return {}, art.len, 0 end
    f_txt:seek(art.off + start)
    local c = f_txt:read(rem < CHUNK and rem or CHUNK) or ""
    local n, eof = #c, rem <= CHUNK
    local out, parts, lk, lw, head = {}, {}, {}, 0, 0
    local ind = (cont == 1) and 2 or 0
    local pind = ind                      -- indent of the paragraph's next lines
    local gap = true                      -- the text had a space before this piece

    local function newline()
        out[#out + 1] = { t = table.concat(parts), l = lk, h = head, i = ind }
        parts, lk, lw, ind = {}, {}, 0, pind
        return #out >= ROWS
    end
    -- false if the page filled up before `w` could go on it
    local function add(w, link)
        local ww = width(w)
        local sp = (lw > 0 and gap) and 1 or 0
        -- a comma or full stop glued to the word before may use the one
        -- column of margin rather than start a line by itself
        local room = COLS - ind + ((sp == 0 and ww <= 1) and 1 or 0)
        if lw > 0 and lw + sp + ww > room then
            if newline() then return false end
            sp = 0
        end
        if sp == 1 then parts[#parts + 1] = " " end
        if link then
            local m = #lk
            -- each link is {from, to, article, number}: the last one is
            -- lk[m-3] .. lk[m]
            if m > 0 and lk[m - 1] == link and lk[m - 2] + 1 >= lw then
                lk[m - 2] = lw + sp + ww          -- the same link goes on
            else
                lk[m + 1], lk[m + 2], lk[m + 3], lk[m + 4] = lw + sp, lw + sp + ww, link, 0
            end
        end
        parts[#parts + 1] = w
        lw = lw + sp + ww
        gap = false
        return true
    end

    local i = 1
    while i <= n do
        local b = c:byte(i)
        local at = start + i - 1          -- where this piece starts in the article
        local more = (pind > 0) and 1 or 0
        if b == 10 then                   -- end of paragraph
            if lw > 0 then
                pind = 0
                if newline() then return out, at + 1, 0 end
            end
            head, ind, pind, gap = 0, 0, 0, true
            i = i + 1
        elseif b == 1 and lw == 0 then    -- section heading
            if #out > 0 then
                out[#out + 1] = { t = "", l = {}, h = 0, i = 0 }
                if #out >= ROWS then return out, at, 0 end
            end
            head = c:byte(i + 1) - 48
            i = i + 2
        elseif b == 2 and lw == 0 then    -- list item: "- " and indented lines
            parts[1], lw, pind, gap = "-", 1, 2, true
            i = i + 1
        elseif b == 3 then                -- link: text \4 number \5
            local j = c:find("\4", i + 1, true)
            local k = j and c:find("\5", j + 1, true)
            if not k then break end       -- cut by the read: the next page has it
            local id = tonumber(c:sub(j + 1, k - 1))
            local first = true
            for w in c:sub(i + 1, j - 1):gmatch("%S+") do
                if not first then gap = true end
                if not add(w, id) then return out, at, more end
                first = false
            end
            i = k + 1
        elseif b == 32 then
            gap = true
            i = i + 1
        else
            local j = c:find("[ \n\1\2\3]", i) or (n + 1)
            if j > n and not eof then break end      -- a word cut by the read
            if not add(c:sub(i, j - 1), nil) then return out, at, more end
            i = j
        end
    end
    if lw > 0 then newline() end
    return out, start + i - 1, (pind > 0) and 1 or 0
end

-- The page, and its links numbered in reading order (the 4th number of
-- each link in a line), so the focused one is a comparison.
local function build_page()
    local nxt, k
    lines = nil
    lines, nxt, k = layout(pages[page], pkind[page])
    if nxt > pages[page] and nxt < art.len then pages[page + 1], pkind[page + 1] = nxt, k end
    links, focus = {}, 0
    for _, l in ipairs(lines) do
        for j = 1, #l.l, 4 do
            links[#links + 1] = l.l[j + 2]
            l.l[j + 3] = #links
        end
    end
end

local function go(id)
    if art then history[#history + 1] = { id = art.id, pages = pages, pkind = pkind, page = page } end
    if #history > 30 then table.remove(history, 1) end
    if open_article(id) then mode = "read"; build_page() else msg = "Cannot open the article"; mode = "msg" end
    dirty = true
end

-- -------------------------------------------------------------- near me

-- geo.idx: 16 bytes per article with coordinates, sorted by cell (0.01
-- degree, FORMATO.md), then lat, lon. The cells of one row are consecutive
-- in the file, so a square of cells is one binary search per row and a
-- sequential read.
local GEO = 16

local function geo_first(f, n, cell)
    local lo, hi = 0, n
    while lo < hi do
        local mid = (lo + hi) // 2
        f:seek(mid * GEO)
        if string.unpack("<I4", f:read(4)) < cell then lo = mid + 1 else hi = mid end
    end
    return lo
end

local NEAR_MAX = 30     -- results kept: the scan holds only these, however
                        -- many articles a city centre has (the heap is 128 KB)
local MOVE_M = 75       -- walk this far and the list is made again
local OLD_S = 300       -- a fix older than this is said on screen
local DIRS = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }

-- The best NEAR_MAX, nearest first, in four arrays of numbers made once:
-- the scan must not allocate. A table per candidate (the first version)
-- made hundreds of small blocks while the file is read in 256-byte pieces,
-- and the first-fit heap of the board (128 KB, 16 bytes of header a block)
-- ended up with no hole for the next read: "not enough memory" on the
-- device, 23/11/2026. Scanning by rows of cells, the "best" change often.
local bd, bid, bdx, bdy = {}, {}, {}, {}
for i = 1, NEAR_MAX do bd[i], bid[i], bdx[i], bdy[i] = 0, 0, 0, 0 end
local bn = 0

local function keep_best(d, id, dx, dy)
    if bn >= NEAR_MAX and d >= bd[bn] then return end
    local i = (bn >= NEAR_MAX) and bn or bn + 1      -- full: the farthest drops out
    if bn < NEAR_MAX then bn = bn + 1 end
    while i > 1 and bd[i - 1] > d do
        bd[i], bid[i], bdx[i], bdy[i] = bd[i - 1], bid[i - 1], bdx[i - 1], bdy[i - 1]
        i = i - 1
    end
    bd[i], bid[i], bdx[i], bdy[i] = d, id, dx, dy
end

-- Metres east and north from (la6, lo6) to (la, lo), millionths of a degree.
-- On the integer differences: Lua numbers here are 32-bit floats.
local function offset(la6, lo6, la, lo)
    local kx = 0.111195 * math.cos(la6 / 1e6 * math.pi / 180)
    return (lo - lo6) * kx, (la - la6) * 0.111195
end

-- The articles in the square of cells within `r` of the position.
local function geo_square(f, n, la6, lo6, r)
    local row = (la6 + 90000000) // 10000
    local col = (lo6 + 180000000) // 10000
    for dr = -r, r do
        local first, last = (row + dr) * 36000 + col - r, (row + dr) * 36000 + col + r
        local i = geo_first(f, n, first)
        f:seek(i * GEO)
        local done = false
        while not done and i < n do
            local chunk = f:read(16 * GEO)
            if not chunk then break end
            for k = 0, #chunk // GEO - 1 do
                local c, la, lo, id = string.unpack("<I4i4i4I4", chunk, k * GEO + 1)
                if c > last then done = true; break end
                local dx, dy = offset(la6, lo6, la, lo)
                keep_best(math.sqrt(dx * dx + dy * dy), id, dx, dy)
                i = i + 1
            end
        end
        collectgarbage("step")             -- the pieces read: freed row by row
    end
end

-- Compass direction from here to there: no compass on board, it is the
-- bearing from north, which a map or the sun gives.
local function bearing(dx, dy)
    local deg = math.atan(dx, dy) * 180 / math.pi
    if deg < 0 then deg = deg + 360 end
    return DIRS[(math.floor((deg + 22.5) / 45) % 8) + 1]
end

local function e6(pos)
    return math.floor(pos.lat * 1e6 + 0.5), math.floor(pos.lon * 1e6 + 0.5)
end

-- Nearest first: squares of ~1, 3, 10 and 30 km until NEAR_MAX are found.
local function find_near(pos)
    local f = orion.fs.open(dir .. "geo.idx", "read")
    if not f then return {} end
    local n = (orion.fs.size(dir .. "geo.idx") or 0) // GEO
    local la6, lo6 = e6(pos)
    for _, r in ipairs({ 1, 3, 10, 30 }) do
        bn = 0
        geo_square(f, n, la6, lo6, r)
        if bn >= NEAR_MAX then break end
    end
    f:close()
    local out = {}
    for i = 1, bn do
        local off, len, file = art_loc(bid[i])
        if off and ensure_txt(file) then
            out[#out + 1] = { id = bid[i], title = (head_of(off, len, 160)), d = bd[i], dir = bearing(bdx[i], bdy[i]) }
        end
        collectgarbage("step")
    end
    return out
end

local function distance(m)
    if m < 1000 then return string.format("%d m", math.floor(m + 0.5)) end
    return string.format("%.1f km", m / 1000)
end

local function age_text(s)
    if s < 120 then return string.format("%d s", s) end
    if s < 7200 then return string.format("%d min", s // 60) end
    return string.format("%d h", s // 3600)
end

local function start_near()
    mode, near, nsel, near_top, near_pos = "near", nil, 1, 1, nil
    near_t0 = orion.sys.ms()
    dirty = true
end

-- The list again for a new position, keeping the selected article if it is
-- still in it.
local function remake_near(p)
    local keep = near and near[nsel] and near[nsel].id
    near_pos, near, nsel, near_top = p, find_near(p), 1, 1
    for i, r in ipairs(near) do if r.id == keep then nsel = i end end
    -- What the search read is all garbage now, and the first-fit heap of
    -- the board needs the room in one piece to draw the list: once per list.
    collectgarbage("collect")
    dirty = true
end

-- Called every frame in near mode: asking for the position keeps ORION
-- polling the node (every 30 s), the list is made at the first fix and made
-- again when we have walked MOVE_M.
local near_sec = -1
local function near_service()
    if not near then
        local sec = (orion.sys.ms() - near_t0) // 1000
        if sec ~= near_sec then near_sec = sec; dirty = true end     -- the seconds counter
    end
    if not orion.mesh or not orion.mesh.present() or orion.mesh.state() ~= "ready" then return end
    local p = orion.mesh.position()
    if not p then return end
    if not near then remake_near(p); return end
    local la6, lo6 = e6(near_pos)
    local la, lo = e6(p)
    local dx, dy = offset(la6, lo6, la, lo)
    if dx * dx + dy * dy >= MOVE_M * MOVE_M then remake_near(p); return end
    near_pos.fix_age, near_pos.sats = p.fix_age, p.sats
    local l = (p.sats and (p.sats .. " sats") or "")
    if p.fix_age and p.fix_age >= 60 then l = l .. "  fix " .. age_text(p.fix_age) end
    if l ~= near_label then near_label = l; dirty = true end
end

-- Quitting: a radio this app switched on would be shut down at close, and
-- that takes ~15 s (the node saves first). Ask, instead of a silent wait.
local function quit()
    if radio_ours and orion.mesh and orion.mesh.state() ~= "off" then
        local i = orion.ui.choose("The radio is on", { "Turn it off (~15 s)", "Leave it on" })
        if not i then dirty = true; return end
        if i == 2 and orion.mesh.keep_on then
            orion.mesh.keep_on()
        else
            orion.gfx.clear(orion.WHITE)
            orion.gfx.text(X0 + 10, Y0 + 2 * LH, "Turning the radio off...", orion.BLACK, S)
            orion.gfx.text(X0 + 10, Y0 + 3 * LH, "the node saves first, ~15 s", orion.BLACK, S)
            orion.gfx.present()
        end
    end
    orion.sys.exit()
end

-- ----------------------------------------------------------------- draw

local function header(t, right)
    orion.gfx.fill_rect(X0, Y0, W, LH + 4, orion.BLACK)
    orion.gfx.text(X0 + 6, Y0 + 2, t, orion.WHITE, S)
    if right then
        orion.gfx.text(X0 + W - 6 - orion.gfx.text_width(right, S), Y0 + 2, right, orion.WHITE, S)
    end
end

local function footer(t)
    orion.gfx.text(X0 + 6, Y0 + H - LH, t, orion.BLACK, S)
end

local function cut(s, n)
    if width(s) <= n then return s end
    local out, w = {}, 0
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        w = w + 1
        if w > n - 2 then break end
        out[#out + 1] = ch
    end
    return table.concat(out) .. ".."
end

local function draw_search()
    header(cut(info.name or "Wikipedia", COLS - 9), "SEARCH")
    local y = Y0 + LH + 10
    orion.gfx.rect(X0 + 4, y - 2, W - 8, LH + 4, orion.BLACK)
    orion.gfx.text(X0 + 10, y, query .. "_", orion.BLACK, S)
    y = y + LH + 8
    for i, r in ipairs(results) do
        if i == sel then
            orion.gfx.fill_rect(X0 + 4, y - 1, W - 8, LH, orion.BLACK)
            orion.gfx.text(X0 + 10, y, cut(r.title, COLS - 1), orion.WHITE, S)
        else
            orion.gfx.text(X0 + 10, y, cut(r.title, COLS - 1), orion.BLACK, S)
        end
        y = y + LH
    end
    if #results == 0 then
        orion.gfx.text(X0 + 10, y, query == "" and "Type a title." or "Nothing found.", orion.BLACK, S)
        orion.gfx.text(X0 + 10, y + LH, (info.articles or "?") .. " articles", orion.BLACK, S)
        orion.gfx.text(X0 + 10, y + 2 * LH, info.license or "", orion.BLACK, S)
    end
    footer("ENTER open  MENU near me  ESC quit")
end

-- One text call per line; links are underlined, the focused one inverted.
local function sub_cols(t, from, to)
    local out, col = {}, 0
    for ch in t:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if col >= from and col < to then out[#out + 1] = ch end
        col = col + 1
    end
    return table.concat(out)
end

local function draw_read()
    header(cut(art.title, COLS - 7), tostring(page))
    local y = Y0 + LH + 8
    for _, l in ipairs(lines) do
        local x = X0 + 6 + l.i * CW
        orion.gfx.text(x, y, l.t, orion.BLACK, S)
        if l.h > 0 then orion.gfx.text(x + 1, y, l.t, orion.BLACK, S) end
        for j = 1, #l.l, 4 do
            local a, b, num = l.l[j], l.l[j + 1], l.l[j + 3]
            if num == focus then
                orion.gfx.fill_rect(x + a * CW, y - 1, (b - a) * CW, LH, orion.BLACK)
                orion.gfx.text(x + a * CW, y, sub_cols(l.t, a, b), orion.WHITE, S)
            else
                orion.gfx.fill_rect(x + a * CW, y + LH - 3, (b - a) * CW, 1, orion.BLACK)
            end
        end
        y = y + LH
    end
    footer(#links > 0 and "UP/DN link ENTER go L/R page ESC" or "LEFT/RIGHT page  SEARCH  ESC back")
end

local function draw_near()
    header("Near me", near and near_label or nil)
    local y = Y0 + LH + 10
    local function line(t) orion.gfx.text(X0 + 10, y, cut(t, COLS - 1), orion.BLACK, S); y = y + LH end
    if not orion.mesh or not orion.mesh.present() then
        line("No GPS on this unit: the LoRa")
        line("module has it, and it is not fitted.")
        footer("ESC back")
    elseif orion.mesh.state() == "off" and not near then
        line("The GPS is powered with the radio.")
        line("ENTER switches the radio on.")
        footer("ENTER radio on  ESC back")
    elseif not near then
        line(orion.mesh.state() == "ready" and "Waiting for the GPS fix..." or "Starting the radio...")
        line(string.format("%d s", (orion.sys.ms() - near_t0) // 1000))
        line("Outdoors, with sky, the first fix")
        line("takes from one to a few minutes.")
        footer("ESC back")
    elseif #near == 0 then
        line("No article within 30 km.")
        footer("MENU again  ESC back")
    else
        local rows = ROWS
        if near_pos and near_pos.fix_age and near_pos.fix_age >= OLD_S then
            -- The node's last position, kept across a reboot or from before
            -- going indoors: say it rather than pretend it is here.
            line("Last fix " .. age_text(near_pos.fix_age) .. " ago: maybe not here")
            rows = rows - 1
        end
        if nsel < near_top then near_top = nsel end
        if nsel >= near_top + rows then near_top = nsel - rows + 1 end
        for i = near_top, math.min(#near, near_top + rows - 1) do
            local r = near[i]
            local dist = distance(r.d) .. " " .. r.dir
            local t = cut(r.title, COLS - 2 - #dist)
            local fg = orion.BLACK
            if i == nsel then
                orion.gfx.fill_rect(X0 + 4, y - 1, W - 8, LH, orion.BLACK)
                fg = orion.WHITE
            end
            orion.gfx.text(X0 + 10, y, t, fg, S)
            orion.gfx.text(X0 + W - 10 - orion.gfx.text_width(dist, S), y, dist, fg, S)
            y = y + LH
        end
        footer(string.format("%d/%d  ENTER open  MENU again", nsel, #near))
    end
end

local function draw()
    orion.gfx.clear(orion.WHITE)
    if mode == "search" then draw_search()
    elseif mode == "read" then draw_read()
    elseif mode == "near" then draw_near()
    else
        header("Wikipedia")
        orion.gfx.text(X0 + 10, Y0 + 2 * LH, cut(msg or "", COLS - 1), orion.BLACK, S)
        footer("ESC quit")
    end
    orion.gfx.present()
    dirty = false
end

-- ---------------------------------------------------------------- input

local function key_search(ev)
    local k = ev.key
    if k == orion.K.ESC then quit(); return
    elseif k == orion.K.UP then if sel > 1 then sel = sel - 1 end
    elseif k == orion.K.DOWN then if sel < #results then sel = sel + 1 end
    elseif k == orion.K.ENTER then
        local r = results[sel]
        if r then history, art, back = {}, nil, "search"; go(r.id) end
    elseif k == orion.K.MENU then
        start_near()
        return
    elseif k == orion.K.BACK or k == orion.K.DEL then
        query = query:sub(1, -2)
        need_search = true
    elseif ev.ch and #query < 40 then
        query = query .. ev.ch
        need_search = true
    else
        return
    end
    dirty = true
end

local function key_near(ev)
    local k = ev.key
    if k == orion.K.ESC then mode = "search"
    elseif k == orion.K.MENU then start_near()
    elseif k == orion.K.UP then if nsel > 1 then nsel = nsel - 1 end
    elseif k == orion.K.DOWN then if near and nsel < #near then nsel = nsel + 1 end
    elseif k == orion.K.ENTER then
        if orion.mesh and orion.mesh.present() and orion.mesh.state() == "off" then
            draw()                         -- the screen says what is coming: on() blocks ~3 s
            if orion.mesh.on() then radio_ours = true end
            near_t0 = orion.sys.ms()
        elseif near and near[nsel] then
            history, art, back = {}, nil, "near"
            go(near[nsel].id)
        end
    else
        return
    end
    dirty = true
end

local function key_read(ev)
    local k = ev.key
    if k == orion.K.RIGHT or ev.ch == " " then
        if pages[page + 1] then page = page + 1; build_page() end
    elseif k == orion.K.LEFT then
        if page > 1 then page = page - 1; build_page() end
    elseif k == orion.K.DOWN then
        if focus < #links then focus = focus + 1
        elseif pages[page + 1] then page = page + 1; build_page() end
    elseif k == orion.K.UP then
        if focus > 1 then focus = focus - 1
        elseif focus == 1 then focus = 0 end
    elseif k == orion.K.ENTER then
        local id = links[focus]
        if id then go(id) end
    elseif k == orion.K.ESC then
        local h = table.remove(history)
        if h and open_article(h.id) then
            pages, pkind, page = h.pages, h.pkind, h.page
            build_page()
        else
            mode, art = back, nil
        end
    elseif k == orion.K.SEARCH then
        mode = "search"
    else
        return
    end
    dirty = true
end

-- ------------------------------------------------------------ lifecycle

function init()
    X0, Y0, W, H = orion.sys.content_area()
    orion.gfx.set_font(orion.gfx.system_font(2))
    local m = orion.gfx.font_metrics()
    CW, LH = m.advance_w * S, m.advance_h * S
    COLS = (W - 12) // CW
    ROWS = (H - 2 * LH - 12) // LH
    local ok, err = open_dataset()
    if not ok then mode, msg = "msg", err end
    dirty = true
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            if mode == "search" then key_search(ev)
            elseif mode == "read" then key_read(ev)
            elseif mode == "near" then key_near(ev)
            elseif ev.key == orion.K.ESC then quit() end
        end
    end
    if need_search then search(); need_search = false end
    if mode == "near" then near_service() end
    -- A full collection after each change: a page or a search leaves ~13 KB
    -- of short-lived strings, and the incremental collector does not keep up
    -- with a heap this small. A few ms, after the frame is on the panel.
    if dirty then draw(); collectgarbage("collect") end
end

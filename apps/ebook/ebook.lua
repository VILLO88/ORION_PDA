-- ebook.lua: the ebook reader, a system app.
-- category: office
-- name: Ebook
-- description: Read the books in /books
--
-- Reads the .pdar files the Companion makes (Ebook page) from /books on the
-- card. UP/DOWN choose a book, ENTER opens it; in a book LEFT/RIGHT (or
-- UP/DOWN) turn the page, SHIFT+LEFT/RIGHT jump ten pages, ENTER says which
-- page you are on, ESC goes back to the list. DEL in the list deletes a book
-- after asking.
--
-- Needs API 0.5.0: the system status bar on top, sleep 1.5 s after the last
-- key (as the firmware reader did), and gfx.blit for the pictures.
--
-- The page you are on is kept next to the book, in <book>.pdar.pos (four
-- bytes, little endian): the same file the firmware reader used, so a book
-- opens at the same page in both.
--
-- THE BOOK IS ALREADY LAID OUT. The Companion decided every line break for
-- a font, a scale and margins, and wrote the scale into the file. Drawing
-- with other numbers does not make the text smaller, it overflows the page:
-- metrics() below is the Companion's metricsForScale() again.
--
-- Format (OrionCompanion/src/main/pdar/format.ts): a 32-byte header, then
-- pages, each "FF FE" + u32 size + tokens:
--   01/02/03/07/08 u16 text   text, bold, italic, inline code, code line
--   04 u8 level u16 text      heading
--   05 / 06                   new line / new paragraph
--   10 u16 w u16 h bitmap     image, 1 bit per pixel, bit 1 = white

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local unpack, pack = string.unpack, string.pack

local W, H = 536, 336
local DIR = "shared/books"
local BAR_H = 32          -- the system status bar: the layout leaves it free
local TOP = BAR_H + 2     -- first text row, as in the firmware reader
local BOTTOM = 8
local MAX_PAGES = 4096

local F_UI, F_BOOK

-- ------------------------------------------------------------------ state --
local mode = "list"       -- "list" or "read"
local books, sel, first = {}, 1, 1
local ROW_H, ROWS = 26, 11
local dirty = true

local file, book_path, page, scale, m
-- Where every page starts: 4 bytes a page in a block of orion.mem, not a
-- Lua table. A table of 1080 numbers grows by doubling and took tens of KB
-- of the 95 KB heap, and the pages (an image is 12 KB, and is held twice
-- while it is drawn) ran out next to it.
local index, npages = nil, 0
local function page_offset(i) return unpack("<I4", index:read(i * 4, 4)) end
local msg                 -- a line of error in the list

-- ---------------------------------------------------------------- helpers --
local function metrics(s)
    if s == 1 then return { scale = 1, left = 58, right = 58, adv = 14 } end
    return { scale = 2, left = 16, right = 8, adv = 24 }
end

local function fit(t, n)
    if #t <= n then return t end
    return t:sub(1, n - 2) .. ".."
end

local function title_of(name)
    return (name:gsub("%.[pP][dD][aA][rR]$", ""))
end

-- The list's title, on a band under the status bar.
local function heading(t)
    G.set_font(F_UI)
    G.fill_rect(0, BAR_H, W, 26, BLACK)
    G.text(10, BAR_H + 4, t, WHITE, 2)
end

-- ------------------------------------------------------------------- list --
local function scan()
    books = {}
    for e in orion.fs.list(DIR) do
        local n = e.name
        if not e.is_dir and n:sub(1, 1) ~= "." and n:lower():match("%.pdar$") then
            books[#books + 1] = n
        end
    end
    table.sort(books, function(a, b) return a:lower() < b:lower() end)
    if sel > #books then sel = math.max(1, #books) end
end

local function draw_list()
    G.clear(WHITE)
    heading("BOOKS")
    G.set_font(F_UI)
    local y0 = BAR_H + 32
    ROWS = (H - y0 - 4) // ROW_H
    if #books == 0 then
        G.text(14, y0, "No .pdar in /books.", BLACK, 2)
        G.text(14, y0 + 30, "Make them with the Companion,", BLACK, 2)
        G.text(14, y0 + 56, "Ebook page.", BLACK, 2)
    else
        if sel < first then first = sel end
        if sel >= first + ROWS then first = sel - ROWS + 1 end
        for i = 0, ROWS - 1 do
            local k = first + i
            if k > #books then break end
            local y = y0 + i * ROW_H
            local fg = BLACK
            if k == sel then
                G.fill_rect(4, y - 2, W - 8, ROW_H - 2, BLACK)
                fg = WHITE
            end
            G.text(14, y, fit(title_of(books[k]), 42), fg, 2)
        end
    end
    if msg then
        G.fill_rect(0, H - 28, W, 28, WHITE)
        G.text(14, H - 26, fit(msg, 42), BLACK, 2)
    end
    G.present()
end

-- --------------------------------------------------------------- bookmark --
local function pos_path() return book_path .. ".pos" end

local function bookmark_load()
    local s = orion.fs.read_all(pos_path())
    if s and #s >= 4 then return (unpack("<I4", s)) end
    return 0
end

local function bookmark_save()
    if book_path and page then orion.fs.write_all(pos_path(), string.pack("<I4", page)) end
end

-- ----------------------------------------------------------------- reader --
local function close_book()
    bookmark_save()
    if file then file:close() end
    if index then index:free() end
    file, index, npages = nil, nil, 0
end

-- Header, then a pass over the page markers to know where every page
-- starts. Six bytes read and one seek per page: on a long book this is the
-- slow part of opening, as in the firmware.
local function open_book(name)
    book_path = DIR .. "/" .. name
    local f, why = orion.fs.open(book_path, "read")
    if not f then return nil, why end
    local hd = f:read(32)
    if not hd or #hd < 32 or hd:sub(1, 4) ~= "PDAR" then f:close(); return nil, "not a .pdar" end
    local ver, _, count, _, body = unpack("<I2I2I4I4I4", hd, 5)
    if ver ~= 1 or count == 0 or body < 32 then f:close(); return nil, "unknown .pdar version" end
    scale = hd:byte(25)
    if scale ~= 1 then scale = 2 end         -- 0 = old file = scale 2
    m = metrics(scale)

    local t0 = orion.sys.ms()
    if count > MAX_PAGES then count = MAX_PAGES end
    if index then index:free() end
    index = orion.mem.alloc(count * 4)
    if not index then f:close(); return nil, "no memory for the page index" end
    npages = 0
    local pos = body
    -- the offsets go to the block 256 at a time: one string per page would
    -- be garbage the collector has to chase while the index is built
    local chunk = {}
    for i = 1, count do
        if not f:seek(pos) then break end
        local h6 = f:read(6)
        if not h6 or #h6 < 6 or h6:byte(1) ~= 0xFF or h6:byte(2) ~= 0xFE then break end
        chunk[#chunk + 1] = pack("<I4", pos)
        npages = i
        pos = pos + 6 + unpack("<I4", h6, 3)
        if #chunk == 256 then
            index:write((npages - 256) * 4, table.concat(chunk)); chunk = {}
        end
    end
    if #chunk > 0 then index:write((npages - #chunk) * 4, table.concat(chunk)) end
    chunk = nil
    if npages == 0 then f:close(); index:free(); index = nil; return nil, "no pages" end
    orion.sys.log(string.format("ebook: %d pages indexed in %d ms", npages, orion.sys.ms() - t0))
    file = f
    page = bookmark_load()
    if page >= npages then page = 0 end
    return true
end

local function draw_page()
    local t0 = orion.sys.ms()
    G.clear(WHITE)

    -- the page before, and its image, are garbage by now: freed before
    -- this one is read, not whenever the collector gets round to it
    collectgarbage()
    file:seek(page_offset(page))
    local h6 = file:read(6)
    local size = unpack("<I4", h6, 3)
    local d = (size > 0) and file:read(size) or ""

    G.set_font(F_BOOK)
    local s, adv, left = m.scale, m.adv, m.left
    local x, y = left, TOP
    local ymax = H - BOTTOM
    local p, n = 1, #d
    while p <= n do
        local t = d:byte(p); p = p + 1
        if t == 0x00 then break
        elseif t == 0x01 or t == 0x03 or t == 0x07 or t == 0x08 or t == 0x02 then
            local len = unpack("<I2", d, p); p = p + 2
            local txt = d:sub(p, p + len - 1); p = p + len
            if y + adv > ymax then break end
            G.text(x, y, txt, BLACK, s)
            if t == 0x02 then                  -- pseudo bold: twice, 1 px apart
                G.text(x + 1, y, txt, BLACK, s)
                x = x + 1
            end
            x = x + G.text_width(txt, s)
            if t == 0x08 then x = left; y = y + adv end
        elseif t == 0x04 then
            local lvl = d:byte(p)
            local len = unpack("<I2", d, p + 1); p = p + 3
            local txt = d:sub(p, p + len - 1); p = p + len
            local hs = (lvl <= 1) and (s + 1) or s
            local hh = 12 * hs
            if y + hh > ymax then break end
            if x ~= left then x = left; y = y + adv end
            G.text(x, y, txt, BLACK, hs)
            G.fill_rect(x, y + hh, G.text_width(txt, hs), 2, BLACK)
            x = left; y = y + hh + 4
        elseif t == 0x05 then x = left; y = y + adv
        elseif t == 0x06 then x = left; y = y + 2 * adv
        elseif t == 0x10 then
            local w, h = unpack("<I2I2", d, p); p = p + 4
            local rb = (w + 7) // 8
            if x ~= left then x = left; y = y + adv end
            if y + h > ymax then break end
            local x0 = ((W - w) // 2) & ~7
            -- 1 = white in the file, as on the panel: copied as it is
            G.blit(x0, y, w, h, d:sub(p, p + rb * h - 1), orion.BLIT_PANEL)
            p = p + rb * h
            x = left; y = y + h + 4
        else
            break                               -- unknown token: stop this page
        end
    end
    d = nil
    G.present()
    orion.sys.log(string.format("ebook: page %d drawn in %d ms, heap %d KB", page + 1,
                                orion.sys.ms() - t0, math.floor(collectgarbage("count"))))
end

local function turn(delta)
    local np = page + delta
    if np < 0 then np = 0 end
    if np > npages - 1 then np = npages - 1 end
    if np ~= page then page = np; dirty = true end
end

-- -------------------------------------------------------------- lifecycle --
function init()
    F_UI = G.system_font(0)
    F_BOOK = G.system_font(2)
    orion.sys.set_fps(10)
    orion.sys.status_bar(true)
    orion.sys.sleep_after(1500)   -- nothing moves on a page: sleep (~2 mA)
    scan()
end

local function key_list(ev)
    if ev.key == K.UP and sel > 1 then sel = sel - 1; dirty = true
    elseif ev.key == K.DOWN and sel < #books then sel = sel + 1; dirty = true
    elseif ev.key == K.ESC then orion.sys.exit()
    elseif ev.key == K.ENTER and books[sel] then
        local ok, why = open_book(books[sel])
        if ok then mode = "read"; msg = nil else msg = "Cannot open: " .. tostring(why) end
        dirty = true
    elseif ev.key == K.DEL and books[sel] then
        local name = books[sel]
        if orion.ui.confirm("Delete " .. fit(title_of(name), 24) .. "?") then
            orion.fs.remove(DIR .. "/" .. name)
            orion.fs.remove(DIR .. "/" .. name .. ".pos")
            scan()
        end
        dirty = true
    end
end

local function key_read(ev)
    local step = ev.shift and 10 or 1
    if ev.key == K.RIGHT or ev.key == K.DOWN then turn(step)
    elseif ev.key == K.LEFT or ev.key == K.UP then turn(-step)
    elseif ev.key == K.ENTER then
        orion.ui.notice(string.format("Page %d of %d", page + 1, npages))
    elseif ev.key == K.ESC then
        close_book(); mode = "list"; dirty = true
    end
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            if mode == "list" then key_list(ev) else key_read(ev) end
        end
    end
    if dirty then
        dirty = false
        if mode == "list" then draw_list() else
            draw_page()
            bookmark_save()
        end
    end
end

function close()
    close_book()
end

-- music/main.lua: the Music app itself; ../music.lua loads it.
--
-- Kept apart because the app compiled from source took 74 KB of the Lua
-- heap on its own, and the player (cover, queue, meters) ran out next to
-- it. As stripped bytecode (main.luac, made with tools/luacomp) it takes
-- about a third less. See music.lua for what the app does.

local G = orion.gfx
local M = orion.music
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local unpack = string.unpack

local W, H = 536, 336
local CY = 32                          -- below the system status bar
local FOOT_Y = H - 24
local ROOT = "shared/music"
local COVER = 200
local COVER_B = (COVER // 8) * COVER

if not M then
    function init() end
    function update()
        G.clear(WHITE)
        G.text(14, 60, "This app needs firmware API 0.6.0", BLACK, 2)
        G.text(14, 90, "(orion.music). ESC to leave.", BLACK, 2)
        G.present()
        for ev in orion.input.events() do
            if ev.kind == "down" and ev.key == K.ESC then orion.sys.exit() end
        end
    end
    return
end

-- ------------------------------------------------------------------ state --
local view = "picker"                  -- "picker", "album", "search", "player"
local genres = {}                      -- { name, artists = {..}, open }
local side = {}                        -- sidebar rows: { g, a } (a nil = genre)
local side_sel, side_top = 1, 1
local focus = "side"                   -- "side" or "list"
local sel_g, sel_a                     -- the genre / artist shown on the right
local albums = {}                      -- albums of sel_a
local rp_sel, rp_top = 1, 1
local alb = {}                         -- the album page: genre, artist, name, tracks
local tr_sel, tr_top = 1, 1
local query, found, s_sel, s_top, s_cur = "", {}, 1, 1, 0
local dirty = true

-- ---------------------------------------------------------------- helpers --
-- What the firmware player plays: MP3, FLAC (firmware 0.9.0) and WAV
local function is_mp3(n)
    local e = n:lower()
    return e:sub(-4) == ".mp3" or e:sub(-4) == ".wav" or e:sub(-5) == ".flac"
end
local function strip(n) return (n:gsub("%.[Ff][Ll][Aa][Cc]$", ""):gsub("%.[MmWw][PpAa][3Vv]$", "")) end
local function base(p) return p:match("([^/]+)$") or p end
local function parent(p) return p:match("^(.*)/[^/]+$") or p end

-- the firmware cut: max characters, the last two ".."
local function trunc(s, n)
    if #s <= n then return s end
    if n < 3 then return s:sub(1, n) end
    return s:sub(1, n - 2) .. ".."
end

-- cut on real pixels
local function fit(s, px, scale)
    if G.text_width(s, scale) <= px then return s end
    local i = #s
    while i > 1 and G.text_width(s:sub(1, i) .. "..", scale) > px do i = i - 1 end
    return s:sub(1, i) .. ".."
end

local function bold(x, y, s, c, sc)
    G.text(x, y, s, c, sc)
    G.text(x + 1, y, s, c, sc)
end

local function frame(x, y, w, h, t, c)
    G.fill_rect(x, y, w, t, c)
    G.fill_rect(x, y + h - t, w, t, c)
    G.fill_rect(x, y, t, h, c)
    G.fill_rect(x + w - t, y, t, h, c)
end

local function sort_names(t)
    table.sort(t, function(a, b) return a:lower() < b:lower() end)
end

local function subdirs(d)
    local t = {}
    for e in orion.fs.list(d) do
        if e.is_dir and e.name:sub(1, 1) ~= "." then t[#t + 1] = e.name end
    end
    sort_names(t)
    return t
end

local function footer(s, c) G.text(10, FOOT_Y, s, c or BLACK, 2) end

-- The ID3 track number (TRCK), or 0xFFFF when there is none: those go last.
-- Only the tag is read, frame by frame: never the picture inside it.
-- FLAC: TRACKNUMBER in the Vorbis comment block. Metadata blocks are a
-- 4-byte header (last flag + type, 24-bit big-endian length); the comment
-- block is little-endian inside. Pictures and seek tables are skipped.
local function flac_track_no(f)
    local pos = 4
    for _ = 1, 16 do
        local h = f:read(4)
        if not h or #h < 4 then break end
        local tipo, len = h:byte(1) & 0x7F, (h:byte(2) << 16) | (h:byte(3) << 8) | h:byte(4)
        pos = pos + 4
        if tipo == 4 and len <= 8192 then
            local b = f:read(len) or ""
            local vl = (#b >= 4) and unpack("<I4", b, 1) or 0
            local q = 5 + vl
            local n = (#b >= q + 3) and unpack("<I4", b, q) or 0
            q = q + 4
            for _ = 1, math.min(n, 64) do
                if q + 3 > #b then break end
                local cl = unpack("<I4", b, q)
                local c = b:sub(q + 4, q + 3 + cl)
                q = q + 4 + cl
                local v = c:match("^[Tt][Rr][Aa][Cc][Kk][Nn][Uu][Mm][Bb][Ee][Rr]=(%d+)")
                if v then return tonumber(v) end
            end
            return 0xFFFF
        end
        if (h:byte(1) & 0x80) ~= 0 then break end
        pos = pos + len
        f:seek(pos)
    end
    return 0xFFFF
end

local function track_no(path)
    local f = orion.fs.open(path, "read")
    if not f then return 0xFFFF end
    local h = f:read(10)
    local res = 0xFFFF
    if h and #h >= 4 and h:sub(1, 4) == "fLaC" then
        f:seek(4)
        res = flac_track_no(f)
    elseif h and #h == 10 and h:sub(1, 3) == "ID3" then
        local ver = h:byte(4)
        local size = ((h:byte(7) & 0x7F) << 21) | ((h:byte(8) & 0x7F) << 14) |
                     ((h:byte(9) & 0x7F) << 7) | (h:byte(10) & 0x7F)
        local fhl = (ver == 2) and 6 or 10
        local pos = 0
        while pos + fhl <= size do
            local fh = f:read(fhl)
            if not fh or #fh < fhl or fh:byte(1) == 0 then break end
            local id, fsize
            if ver == 2 then
                id = fh:sub(1, 3); fsize = (fh:byte(4) << 16) | (fh:byte(5) << 8) | fh:byte(6)
            elseif ver == 4 then
                id = fh:sub(1, 4)
                fsize = ((fh:byte(5) & 0x7F) << 21) | ((fh:byte(6) & 0x7F) << 14) |
                        ((fh:byte(7) & 0x7F) << 7) | (fh:byte(8) & 0x7F)
            else
                id = fh:sub(1, 4); fsize = unpack(">I4", fh, 5)
            end
            pos = pos + fhl
            if id == "TRCK" or id == "TRK" then
                if fsize >= 2 and fsize <= 32 then
                    local n = (f:read(fsize) or ""):sub(2):gsub("%z", ""):match("^(%d+)")
                    if n then res = tonumber(n) end
                end
                break
            end
            pos = pos + fsize
            f:seek(10 + pos)
        end
    end
    f:close()
    return res
end

-- ------------------------------------------------------------- the picker --
local function rebuild_side()
    side = {}
    for gi, g in ipairs(genres) do
        side[#side + 1] = { g = gi }
        if g.open then
            for ai = 1, #g.artists do side[#side + 1] = { g = gi, a = ai } end
        end
    end
    if side_sel > #side then side_sel = math.max(1, #side) end
    side_top = 1
end

local function scan_genres()
    genres = {}
    for _, n in ipairs(subdirs(ROOT)) do
        genres[#genres + 1] = { name = n, artists = subdirs(ROOT .. "/" .. n), open = false }
    end
    rebuild_side()
    sel_g, sel_a = (#genres > 0) and 1 or nil, nil
end

-- the right pane mirrors the sidebar row
local function sel_from_side()
    local e = side[side_sel]
    if not e then return end
    sel_g, sel_a = e.g, e.a
    albums = {}
    if e.a then
        local g = genres[e.g]
        albums = subdirs(ROOT .. "/" .. g.name .. "/" .. g.artists[e.a])
    end
    rp_sel, rp_top = 1, 1
end

local function rp_items()
    if not sel_g then return {} end
    if sel_a then return albums end
    return genres[sel_g].artists
end

local function draw_picker()
    G.set_font(G.system_font(0))
    G.clear(WHITE)
    local sb_x, sb_w = 8, 152
    local rp_x = sb_x + sb_w + 12
    local y0 = CY + 4

    bold(sb_x, y0, "GENRES", BLACK, 2)
    local sy0, srh, srows = y0 + 26, 20, 13
    if #side == 0 then
        G.text(sb_x, sy0, "(empty)", BLACK, 2)
    else
        if side_sel < side_top then side_top = side_sel end
        if side_sel >= side_top + srows then side_top = side_sel - srows + 1 end
        for i = 0, srows - 1 do
            local idx = side_top + i
            local e = side[idx]
            if not e then break end
            local y = sy0 + i * srh
            local fg = BLACK
            if focus == "side" and idx == side_sel then
                G.fill_rect(sb_x - 4, y - 2, sb_w + 4, srh - 2, BLACK)
                fg = WHITE
            end
            local g = genres[e.g]
            if not e.a then
                local mark = (#g.artists == 0) and " " or (g.open and "-" or "+")
                bold(sb_x, y, mark .. trunc(g.name, 11), fg, 2)
            else
                G.text(sb_x, y, "  " .. trunc(g.artists[e.a], 9), fg, 2)
            end
        end
    end

    -- the search box (SEARCH opens the search)
    local sx, sy, sw, sh = rp_x, y0, W - rp_x - 8, 22
    frame(sx, sy, sw, sh, 1, BLACK)
    G.text(sx + 8, sy + 4, "Search tracks...", BLACK, 2)
    G.text(sx + sw - 8 - G.text_width("SEARCH", 2), sy + 4, "SEARCH", BLACK, 2)

    -- breadcrumb
    local bc_y = sy + sh + 8
    bold(rp_x, bc_y, "MUSIC", BLACK, 2)
    if sel_g then
        local g = genres[sel_g]
        local rest = " > " .. g.name
        if sel_a then rest = rest .. " > " .. g.artists[sel_a] end
        G.text(rp_x + 60, bc_y, rest, BLACK, 2)
    end

    -- artists of the genre, or albums of the artist
    local ty0, trh, trows = bc_y + 24, 30, 7
    local list = rp_items()
    if #list == 0 then
        G.text(rp_x + 8, ty0 + 30, sel_a and "(no albums)" or "(no artists)", BLACK, 2)
    else
        if rp_sel > #list then rp_sel = #list end
        if rp_sel < rp_top then rp_top = rp_sel end
        if rp_sel >= rp_top + trows then rp_top = rp_sel - trows + 1 end
        local maxc = math.min(39, (W - (rp_x + 8) - 10) // 12)
        for i = 0, trows - 1 do
            local idx = rp_top + i
            local nm = list[idx]
            if not nm then break end
            local y = ty0 + i * trh
            local fg = BLACK
            local sel = (focus == "list" and idx == rp_sel)
            if sel then
                G.fill_rect(rp_x, y - 2, W - rp_x - 4, trh - 2, BLACK)
                fg = WHITE
            end
            bold(rp_x + 8, y + 6, trunc(nm, maxc), fg, 2)
            if not sel then G.fill_rect(rp_x + 4, y + trh - 3, W - rp_x - 12, 1, BLACK) end
        end
    end
    footer("<> pane  ENTER open  SEARCH find  ESC back")
    G.present()
end

-- ---------------------------------------------------------- the album page --
local function open_album(gi, ai, name)
    local g = genres[gi]
    alb = { genre = g.name, artist = g.artists[ai], name = name, tracks = {} }
    alb.dir = ROOT .. "/" .. alb.genre .. "/" .. alb.artist .. "/" .. name
    for e in orion.fs.list(alb.dir) do
        local n = e.name
        if not e.is_dir and n:sub(1, 1) ~= "." and is_mp3(n) then
            alb.tracks[#alb.tracks + 1] = { title = strip(n), file = n, no = track_no(alb.dir .. "/" .. n) }
        end
    end
    table.sort(alb.tracks, function(a, b)
        if a.no ~= b.no then return a.no < b.no end
        return a.title:lower() < b.title:lower()
    end)
    tr_sel, tr_top = 1, 1
    view = "album"
end

local function draw_album()
    G.set_font(G.system_font(0))
    G.clear(WHITE)
    local y0, hh = CY + 6, 70
    local t = alb.name
    if #t > 26 then t = t:sub(1, 24) .. ".." end
    bold(8, y0, t, BLACK, 3)
    G.text(10, y0 + 30, alb.artist .. " / " .. alb.genre, BLACK, 2)
    local n = #alb.tracks
    local cnt = n .. ((n == 1) and " track" or " tracks")
    G.text(W - G.text_width(cnt, 2) - 10, y0 + 30, cnt, BLACK, 2)
    G.fill_rect(8, y0 + hh - 6, W - 16, 2, BLACK)
    G.fill_rect(8, y0 + hh - 2, W - 16, 1, BLACK)

    local ty0, trh, trows = y0 + hh + 8, 32, 6
    if n == 0 then
        G.text(16, ty0 + 40, "(no tracks)", BLACK, 2)
    else
        if tr_sel < tr_top then tr_top = tr_sel end
        if tr_sel >= tr_top + trows then tr_top = tr_sel - trows + 1 end
        local maxc = math.min(39, (W - 48 - 14) // 12)
        for i = 0, trows - 1 do
            local idx = tr_top + i
            local tr = alb.tracks[idx]
            if not tr then break end
            local y = ty0 + i * trh
            local fg = BLACK
            local sel = (idx == tr_sel)
            if sel then G.fill_rect(4, y - 2, W - 8, trh - 2, BLACK); fg = WHITE end
            G.text(12, y + 6, string.format("%2d.", idx), fg, 2)
            bold(48, y + 6, trunc(tr.title, maxc), fg, 2)
            if not sel then G.fill_rect(12, y + trh - 3, W - 24, 1, BLACK) end
        end
    end
    footer("ENTER play   SEARCH find   ESC back")
    G.present()
end

-- ---------------------------------------------------------------- playing --
local function play(paths, start)
    local ok, why = M.set_queue(paths, start)
    if ok then view = "player"
    else orion.ui.notice("Cannot play: " .. tostring(why)) end
    dirty = true
end

local function play_album()
    local paths = {}
    for i, tr in ipairs(alb.tracks) do paths[i] = alb.dir .. "/" .. tr.file end
    if #paths > 0 then play(paths, tr_sel) end
end

local function now_playing()
    local i = M.info()
    if i.state == "stopped" or not i.path then return nil end
    return i
end

-- ------------------------------------------------------------- the search --
-- genre -> artist -> album -> tracks, at most 50 matches, sorted by title:
-- as the firmware, again at every key typed.
local function rescan()
    found, s_sel, s_top = {}, 1, 1
    if query == "" then return end
    local q = query:lower()
    for _, g in ipairs(genres) do
        for _, a in ipairs(g.artists) do
            local ad = ROOT .. "/" .. g.name .. "/" .. a
            for _, al in ipairs(subdirs(ad)) do
                local d = ad .. "/" .. al
                for e in orion.fs.list(d) do
                    if #found >= 50 then break end
                    local n = e.name
                    if not e.is_dir and n:sub(1, 1) ~= "." and is_mp3(n)
                       and strip(n):lower():find(q, 1, true) then
                        found[#found + 1] = { title = strip(n), path = d .. "/" .. n,
                                              artist = a, album = al }
                    end
                end
                if #found >= 50 then break end
            end
        end
    end
    table.sort(found, function(x, y) return x.title:lower() < y.title:lower() end)
end

local function note_icon(x, y, c)
    G.fill_rect(x + 8, y + 1, 2, 14, c)
    G.fill_rect(x + 10, y + 1, 4, 2, c)
    G.fill_rect(x + 12, y + 2, 2, 4, c)
    G.fill_rect(x + 1, y + 13, 8, 5, c)
    G.fill_rect(x, y + 14, 2, 3, c)
    G.fill_rect(x + 8, y + 14, 2, 3, c)
end

local function draw_search()
    G.set_font(G.system_font(0))
    G.clear(WHITE)
    local y0, sx, sw, sh = CY + 4, 8, W - 16, 30
    frame(sx, y0, sw, sh, 2, BLACK)
    bold(sx + 10, y0 + 8, "SEARCH:", BLACK, 2)
    local bx = sx + 100
    G.text(bx, y0 + 8, (#query > 0) and query or "(type to filter)", BLACK, 2)
    G.fill_rect(bx + s_cur * 12, y0 + 6, 2, 18, BLACK)
    local cnt
    if #query == 0 then cnt = "type to search"
    elseif #found == 0 then cnt = "no matches"
    else cnt = #found .. ((#found == 1) and " match" or " matches") end
    G.text(sx, y0 + sh + 6, cnt, BLACK, 2)

    local ry0, rrh, rrows = y0 + sh + 30, 42, 5
    if #found > 0 then
        if s_sel < s_top then s_top = s_sel end
        if s_sel >= s_top + rrows then s_top = s_sel - rrows + 1 end
        for i = 0, rrows - 1 do
            local idx = s_top + i
            local r = found[idx]
            if not r then break end
            local y = ry0 + i * rrh
            local fg = BLACK
            local sel = (idx == s_sel)
            if sel then G.fill_rect(sx, y - 2, sw, rrh - 2, BLACK); fg = WHITE end
            note_icon(sx + 6, y + 4, fg)
            bold(sx + 26, y + 2, trunc(r.title, 30), fg, 2)
            G.text(sx + 26, y + 22, fit(r.artist .. " / " .. r.album, W - (sx + 26) - 12, 2), fg, 2)
            if not sel then G.fill_rect(sx + 6, y + rrh - 3, sw - 12, 1, BLACK) end
        end
    end
    footer("TYPE filter  BACK del  ENTER play  ESC")
    G.present()
end

-- ------------------------------------------------------------- the player --
local LX = 20
local COV_X, COV_Y = W - COVER - 16, CY + 18
local TEXT_R = COV_X - 16
local BAR_W = TEXT_R - LX
local bar_y = CY + 204

local SPEC_X0, SPEC_PASSO, SPEC_BAR_W = 20, 21, 17
local SEG_P, SEG_H, SPEC_FONDO = 4, 3, H - 6
local SPEC_TOP_MIN = CY + 18 + COVER + 14
local VU_SEG, VU_X0, VU_PASSO, VU_SEG_W, VU_FRA = 40, 40, 12, 9, 10

local np_cover_dir, np_cover
local lit, hold, hold_ms, fb_lit, fb_hold = {}, {}, {}, {}, {}
local vis = orion.pref.get("vis", 0)   -- 0 spectrum, 1 VU
local shown_key = ""
local t_spec, t_prog = 0, 0

local function spec_top() return math.max(SPEC_TOP_MIN, bar_y + 28) end
local function nseg()
    return math.min(24, math.max(0, SPEC_FONDO - spec_top()) // SEG_P)
end
local function vu_h()
    local h = math.max(0, (SPEC_FONDO - spec_top() - VU_FRA) // 2)
    return math.min(24, h)
end

local function mmss(ms)
    local s = ms // 1000
    return string.format("%02d:%02d", math.min(99, s // 60), s % 60)
end

local function render_progress(i)
    G.fill_rect(LX, bar_y - 26, BAR_W, 50, BLACK)
    local e, t = mmss(i.pos), mmss(i.len)
    G.text(LX, bar_y - 24, e, WHITE, 2)
    G.text(LX + BAR_W - G.text_width(t, 2), bar_y - 24, t, WHITE, 2)
    frame(LX, bar_y, BAR_W, 14, 2, WHITE)
    if i.len > 0 then
        G.fill_rect(LX + 4, bar_y + 4, math.min(BAR_W - 8, (BAR_W - 8) * i.pos // i.len), 6, WHITE)
    end
end

local function render_spec()
    local n, top = nseg(), spec_top()
    local basey = top + n * SEG_P
    G.fill_rect(SPEC_X0, top, 24 * SPEC_PASSO, basey - top, BLACK)
    for b = 1, 24 do
        local x = SPEC_X0 + (b - 1) * SPEC_PASSO
        local l, hd = lit[b] or 0, hold[b] or 0
        for s = 0, n - 1 do
            local y = basey - (s + 1) * SEG_P
            if s < l or (hd > 0 and s == hd - 1) then
                G.fill_rect(x, y, SPEC_BAR_W, SEG_H, WHITE)
            else
                G.fill_rect(x + 2, y + 1, SPEC_BAR_W - 4, 1, WHITE)
            end
        end
        fb_lit[b], fb_hold[b] = l, hd
    end
end

local function render_vu()
    local h, top = vu_h(), spec_top()
    local ty = (h > 14) and (h - 14) // 2 or 0
    G.fill_rect(SPEC_X0, top, 24 * SPEC_PASSO, 2 * h + VU_FRA, BLACK)
    for ch = 1, 2 do
        local y = top + (ch - 1) * (h + VU_FRA)
        G.text(SPEC_X0, y + ty, (ch == 1) and "L" or "R", WHITE, 2)
        local l, hd = lit[ch] or 0, hold[ch] or 0
        for s = 0, VU_SEG - 1 do
            local x = VU_X0 + s * VU_PASSO
            if s < l or (hd > 0 and s == hd - 1) then G.fill_rect(x, y, VU_SEG_W, h, WHITE)
            else G.fill_rect(x, y + h - 2, VU_SEG_W, 2, WHITE) end
        end
        fb_lit[ch], fb_hold[ch] = l, hd
    end
    local sy = top + h + 2
    for t = 1, VU_SEG // 5 do
        local x = VU_X0 + t * 5 * VU_PASSO - VU_PASSO + VU_SEG_W // 2
        local zero = (t == VU_SEG // 5)
        G.fill_rect(x, zero and sy or sy + 2, zero and 3 or 1, zero and VU_FRA - 4 or VU_FRA - 8, WHITE)
    end
end

local function reset_meter()
    lit, hold, hold_ms, fb_lit, fb_hold = {}, {}, {}, {}, {}
end

local function draw_player_full(i)
    G.set_font(G.system_font(0))   -- a dialog may have changed it
    G.fill_rect(0, CY, W, H - CY, BLACK)
    -- "NOW PLAYING" and the play triangle
    for k = 0, 13 do
        local half = (k <= 6) and k or (13 - k)
        G.fill_rect(LX, CY + 9 + k, half + 1, 1, WHITE)
    end
    G.text(LX + 26, CY + 10, "NOW PLAYING", WHITE, 2)

    -- title: at most two lines at scale 3, cut at a word
    local t = strip(base(i.path))
    local maxc = (TEXT_R - LX) // 18
    local l1, l2 = t, nil
    if #t > maxc then
        local split
        for k = 1, math.min(#t, maxc + 1) do if t:sub(k, k) == " " then split = k end end
        if split and split > 1 then l1, l2 = t:sub(1, split - 1), t:sub(split + 1)
        else l1, l2 = t:sub(1, maxc), t:sub(maxc + 1) end
        l2 = trunc(l2, maxc)
    end
    local y = CY + 40
    bold(LX, y, l1, WHITE, 3); y = y + 24
    if l2 then bold(LX, y, l2, WHITE, 3); y = y + 24 end
    y = y + 14

    local d = parent(i.path)
    local subc = (TEXT_R - LX) // 12
    if d:sub(1, #ROOT + 1) == ROOT .. "/" then
        G.text(LX, y, trunc(base(parent(d)), subc), WHITE, 2); y = y + 26
        G.text(LX, y, trunc(base(d), subc), WHITE, 2); y = y + 26
    end
    G.text(LX, y, i.index .. " / " .. i.count, WHITE, 2); y = y + 26
    bar_y = y + 36

    if d ~= np_cover_dir then
        np_cover_dir = d
        np_cover = nil
        collectgarbage()               -- room for the 5000 bytes, in one piece
        local f = orion.fs.open(d .. "/cover.bin", "read")
        if f then
            local s = f:read(COVER_B)
            f:close()
            if s and #s == COVER_B then np_cover = s end
        end
    end
    if np_cover then
        frame(COV_X - 7, COV_Y - 7, COVER + 14, COVER + 14, 2, WHITE)
        G.blit(COV_X, COV_Y, COVER, COVER, np_cover, orion.BLIT_PANEL)
    end
    render_progress(i)
    if vis == 1 then render_vu() else render_spec() end
end

-- the meter's turn, ten a second: instant rise, a soft fall, held peaks,
-- and to the panel only the columns that changed
local function meter_tick()
    local now = orion.sys.ms()
    if vis == 1 then
        local lv = { M.levels() }
        local lo, hi = nil, nil
        for ch = 1, 2 do
            local v = lv[ch] or 0
            local n = 0
            if v > 0 then
                local db = 20 * math.log(v / 1000, 10)
                n = math.max(0, math.min(VU_SEG, math.floor((db + 48) / 1.2)))
            end
            local l = lit[ch] or 0
            if n >= l then l = n elseif l > n + 2 then l = l - 2 else l = n end
            lit[ch] = l
            local hd = hold[ch] or 0
            if l >= hd then hold[ch] = l; hold_ms[ch] = now
            elseif now - (hold_ms[ch] or 0) >= 1000 then hold[ch] = hd - 1 end
            if lit[ch] ~= fb_lit[ch] or hold[ch] ~= fb_hold[ch] then
                local a = math.min(lit[ch], fb_lit[ch] or 0, hold[ch], fb_hold[ch] or 0)
                local b = math.max(lit[ch], fb_lit[ch] or 0, hold[ch], fb_hold[ch] or 0)
                lo = math.min(lo or a, a); hi = math.max(hi or b, b)
            end
        end
        if not lo then return end
        render_vu()
        lo = math.max(0, lo - 1); hi = math.min(VU_SEG - 1, hi)
        if not G.present_area(VU_X0 + lo * VU_PASSO, spec_top(), (hi - lo) * VU_PASSO + VU_SEG_W,
                              2 * vu_h() + VU_FRA) then
            fb_lit = {}                -- not sent: send it all next turn
        end
    else
        local db = M.spectrum()
        local n = nseg()
        local lo, hi
        for b = 1, 24 do
            local v = 0
            if db and db[b] then
                local f = (db[b] + 0.75 * (b - 1) + 48) / 48
                if f > 0 then v = math.min(n, math.floor(f * n + 0.5)) end
            end
            local l = lit[b] or 0
            if v >= l then l = v elseif l > v + 2 then l = l - 2 else l = v end
            lit[b] = l
            local hd = hold[b] or 0
            if l >= hd then hold[b] = l; hold_ms[b] = now
            elseif now - (hold_ms[b] or 0) >= 500 then hold[b] = hd - 1 end
            if lit[b] ~= fb_lit[b] or hold[b] ~= fb_hold[b] then
                lo = lo or b; hi = b
            end
        end
        if not lo then return end
        render_spec()
        if not G.present_area(SPEC_X0 + (lo - 1) * SPEC_PASSO, spec_top(),
                              (hi - lo) * SPEC_PASSO + SPEC_BAR_W, n * SEG_P) then
            fb_lit = {}                -- not sent: send it all next turn
        end
    end
end

local function draw_player()
    local i = now_playing()
    if not i then view = "picker"; dirty = true; return end
    -- the whole screen when the track changes; otherwise the bar once a
    -- second and the meter ten times a second, each on its own strip
    local key = i.path .. i.index
    local now = orion.sys.ms()
    if dirty or key ~= shown_key then
        draw_player_full(i)
        if G.present() then shown_key = key; dirty = false; t_prog = now end
        return
    end
    if now - t_prog >= 1000 then
        t_prog = now
        render_progress(i)
        if G.present_area(LX, bar_y - 26, BAR_W + 2, 50) then return end
    end
    if now - t_spec >= 95 then t_spec = now; meter_tick() end
end

-- ------------------------------------------------------------------- keys --
local function key_picker(k)
    if k == K.SEARCH then
        query, found, s_cur = "", {}, 0
        view = "search"
        return
    end
    if k == K.ESC then orion.sys.exit() return end
    local list = rp_items()
    if focus == "side" then
        if k == K.RIGHT then if #list > 0 then focus = "list" end
        elseif #side == 0 then return
        elseif k == K.UP then
            if side_sel > 1 then side_sel = side_sel - 1; sel_from_side() end
        elseif k == K.DOWN then
            if side_sel < #side then side_sel = side_sel + 1; sel_from_side() end
        elseif k == K.ENTER then
            local e = side[side_sel]
            if not e.a then
                local g = genres[e.g]
                if #g.artists > 0 then g.open = not g.open; rebuild_side(); sel_from_side() end
            elseif #list > 0 then focus = "list" end
        end
    else
        if k == K.LEFT then focus = "side"
        elseif #list == 0 then focus = "side"
        elseif k == K.UP then if rp_sel > 1 then rp_sel = rp_sel - 1 end
        elseif k == K.DOWN then if rp_sel < #list then rp_sel = rp_sel + 1 end
        elseif k == K.ENTER then
            if sel_a then
                open_album(sel_g, sel_a, albums[rp_sel])
            else
                -- an artist: open its drop-down and show its albums
                local g, a = sel_g, rp_sel
                genres[g].open = true
                rebuild_side()
                for n, e in ipairs(side) do if e.g == g and e.a == a then side_sel = n end end
                sel_from_side()
            end
        end
    end
end

local function key_album(k)
    if k == K.SEARCH then query, found, s_cur = "", {}, 0; view = "search"
    elseif k == K.ESC then view = "picker"
    elseif #alb.tracks == 0 then return
    elseif k == K.UP then if tr_sel > 1 then tr_sel = tr_sel - 1 end
    elseif k == K.DOWN then if tr_sel < #alb.tracks then tr_sel = tr_sel + 1 end
    elseif k == K.ENTER then play_album() end
end

local function key_search(ev)
    local k = ev.key
    if ev.ch then
        if #query < 31 then
            query = query:sub(1, s_cur) .. ev.ch:lower() .. query:sub(s_cur + 1)
            s_cur = s_cur + 1
            rescan()
        end
    elseif k == K.ESC then view = "picker"
    elseif k == K.ENTER then
        local r = found[s_sel]
        if r then play({ r.path }, 1) end
    elseif k == K.BACK or k == K.DEL then
        if s_cur > 0 then
            query = query:sub(1, s_cur - 1) .. query:sub(s_cur + 1)
            s_cur = s_cur - 1
            rescan()
        end
    elseif k == K.UP then if s_sel > 1 then s_sel = s_sel - 1 end
    elseif k == K.DOWN then if s_sel < #found then s_sel = s_sel + 1 end
    elseif k == K.LEFT then if s_cur > 0 then s_cur = s_cur - 1 end
    elseif k == K.RIGHT then if s_cur < #query then s_cur = s_cur + 1 end end
end

-- LEFT/RIGHT 10 s, UP/DOWN a minute, as in the video player. Only FLAC can
-- seek (and only on firmware 0.9.0): otherwise say so, a key that does
-- nothing looks broken.
local function salta(ms)
    local i = M.info()
    if not M.seek then orion.ui.notice("Update the firmware to seek"); return end
    local dove = math.max(0, (i.pos or 0) + ms)
    if (i.len or 0) > 0 then dove = math.min(dove, i.len - 1000) end
    if not M.seek(dove) then orion.ui.notice("Seek: FLAC tracks only") end
end

local function key_player(k)
    if k == K.ESC then view = "picker"
    elseif k == K.ENTER then M.toggle()
    elseif k == K.LEFT then salta(-10000)
    elseif k == K.RIGHT then salta(10000)
    elseif k == K.DOWN then salta(-60000)
    elseif k == K.UP then salta(60000)
    elseif k == K.MENU then
        local c = orion.ui.choose("Visualizer", (vis == 1) and { "[ ] Spectrum", "[x] VU meter" }
                                              or { "[x] Spectrum", "[ ] VU meter" })
        if c then
            local v = c - 1
            if v ~= vis then vis = v; orion.pref.set("vis", v); reset_meter() end
        end
    end
end

-- -------------------------------------------------------------- lifecycle --
function init()
    orion.sys.set_fps(20)
    orion.sys.status_bar(true)
    orion.sys.sleep_after(5000)
    G.set_font(G.system_font(0))       -- the firmware UI font (5x7)
    scan_genres()
    -- reopened with a track playing: straight to the player, as the home did
    if now_playing() then view = "player" end
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            local before = view
            if view == "player" then key_player(ev.key)
            elseif view == "search" then key_search(ev)
            elseif view == "album" then key_album(ev.key)
            else key_picker(ev.key) end
            if view == "player" and before ~= "player" then reset_meter() end
            dirty = true
        end
    end
    if view == "player" then
        draw_player()
    elseif dirty then
        dirty = false
        if view == "album" then draw_album()
        elseif view == "search" then draw_search()
        else draw_picker() end
    end
end

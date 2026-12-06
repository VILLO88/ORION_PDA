-- map.lua: the GPS page and the radar map of the Mesh app, loaded from
-- data/ the first time one of them opens (mesh.lua, map_module()).
-- The node's GPS is wired to the RAK: ORION sees what Meshtastic hands over
-- (orion.mesh.position()). The map has no map data on purpose: on a 1-bit
-- panel the useful part is WHERE the others are from us. We sit in the
-- middle, north is up (there is no compass), two rings give the scale.

return function(E)
local G, M = E.G, E.M
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local ROW, LIST_Y, FOOT_Y, ONLINE_S = E.ROW, E.LIST_Y, E.FOOT_Y, E.ONLINE_S
local line_text, age_text, duration, pad, name = E.line_text, E.age_text, E.duration, E.pad, E.name
local heard_lately = E.heard_lately
local W = 536
local map_scale, map_auto = 3, true

local function degrees(e7, pos, neg)
    local a = (e7 < 0) and -e7 or e7
    return string.format("%d.%07d %s", a // 10000000, a % 10000000, (e7 < 0) and neg or pos)
end

local function draw_gps(p)
    local st = M.state()
    if st == "off" then
        line_text(LIST_Y, "Radio off. The GPS is powered")
        line_text(LIST_Y + ROW, "with the radio: ENTER turns it on.")
        return
    end
    if st ~= "ready" then
        line_text(LIST_Y, (st == "connecting") and "Connecting to the node..." or "The node does not answer.")
        return
    end
    if not p then
        line_text(LIST_Y, "No position yet: the GPS is")
        line_text(LIST_Y + ROW, "searching, or does not see the sky.")
        line_text(LIST_Y + 2 * ROW, "Asked every 30 s.")
        return
    end
    local lat_e7 = p.lat_e7 or math.floor(p.lat * 1e7 + 0.5)
    local lon_e7 = p.lon_e7 or math.floor(p.lon * 1e7 + 0.5)
    line_text(LIST_Y, degrees(lat_e7, "N", "S") .. "  " .. degrees(lon_e7, "E", "W"))
    line_text(LIST_Y + ROW, string.format("Altitude %-8s Source %s", p.alt and (p.alt .. " m") or "-", p.source))
    line_text(LIST_Y + 2 * ROW, "Read " .. duration(p.age) .. " ago, asked every 30 s")
    if p.fix_age then
        line_text(LIST_Y + 3 * ROW, "Fix " .. duration(p.fix_age) .. " old, on the node's clock")
    end
    G.fill_rect(6, LIST_Y + 5 * ROW + 4, W - 12, 1, BLACK)
    if p.sats or p.hdop then
        line_text(LIST_Y + 6 * ROW, string.format("Satellites %-5s %s", p.sats or "-",
                  p.hdop and string.format("HDOP %.2f", p.hdop) or "DOP -"))
        line_text(LIST_Y + 7 * ROW, "From our position broadcast")
    else
        line_text(LIST_Y + 6 * ROW, "Satellites: the node does not send them,")
        line_text(LIST_Y + 7 * ROW, "or has not broadcast its position yet.")
    end
end

local SCALE = { 250, 500, 1000, 2000, 5000, 10000, 20000, 50000, 100000, 200000, 500000 }
local MAP_TOP, MAP_BOT = LIST_Y - 2, FOOT_Y - 8
local MAP_R = (MAP_BOT - MAP_TOP) // 2 - 2
local MAP_CX, MAP_CY = 12 + MAP_R, (MAP_TOP + MAP_BOT) // 2
local MAP_X1 = MAP_CX + MAP_R + 14
local M_PER_E7 = 0.011132              -- metres per 1e-7 degree of latitude
local points = {}

local function metres(m)
    if m < 1000 then return math.floor(m) .. "m" end
    if m < 10000 then return string.format("%.1fkm", m / 1000) end
    return (m // 1000) .. "km"
end

local function direction(e, n)
    local D = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }
    local a = math.deg(math.atan(e, n))
    if a < 0 then a = a + 360 end
    return D[(math.floor((a + 22.5) / 45) % 8) + 1]
end

-- flat projection around us: at LoRa distances the error is far below the
-- rounding of the positions themselves
local NUM, NORTH, EAST, ERR, OLD, D = 1, 2, 3, 4, 5, 6   -- the fields of a point

local function map_prepare(p)
    points = {}
    if not p then return end
    local lat0 = p.lat_e7 or math.floor(p.lat * 1e7 + 0.5)
    local lon0 = p.lon_e7 or math.floor(p.lon * 1e7 + 0.5)
    local coslat = math.cos(math.rad(p.lat))
    for _, n in ipairs(E.nodes()) do
        if n.num ~= E.me() and n.lat_e7 and (E.all() or heard_lately(n)) then
            -- a point is an array, not a table with field names: half the
            -- memory, and 80 of them sit next to the module and the nodes
            -- (NUM, NORTH, EAST, ERR, OLD, D below)
            local north = (n.lat_e7 - lat0) * M_PER_E7
            local east = (n.lon_e7 - lon0) * M_PER_E7 * coslat
            points[#points + 1] = { n.num, north, east, n.pos_err or 0,
                                    (not n.pos_age) or n.pos_age > ONLINE_S,
                                    math.sqrt(east * east + north * north) }
        end
    end
    table.sort(points, function(a, b) return a[D] < b[D] end)
    if map_auto then
        -- the six nearest fit; 1 km at least, the GPS wanders
        local lim = (#points == 0) and 0 or points[math.min(#points, 6)][D] * 1.15
        map_scale = #SCALE
        for k = 1, #SCALE do if SCALE[k] >= lim then map_scale = k; break end end
        if map_scale < 3 then map_scale = 3 end
    end
end

local function dot(x, y)
    if x < 0 or y < MAP_TOP or x >= MAP_X1 - 6 or y >= MAP_BOT then return end
    G.pixel(x, y, BLACK)
end

local function circle(cx, cy, r, step)
    local x, y, e, k = r, 0, 1 - r, 0
    while x >= y do
        if step <= 1 or k % step == 0 then
            dot(cx + x, cy + y); dot(cx - x, cy + y); dot(cx + x, cy - y); dot(cx - x, cy - y)
            dot(cx + y, cy + x); dot(cx - y, cy + x); dot(cx + y, cy - x); dot(cx - y, cy - x)
        end
        k = k + 1; y = y + 1
        if e < 0 then e = e + 2 * y + 1 else x = x - 1; e = e + 2 * (y - x) + 1 end
    end
end

local function draw_map(p)
    local st = M.state()
    if st ~= "ready" then draw_gps(p); return end
    if not p then
        line_text(LIST_Y, "No position of ours yet: the GPS")
        line_text(LIST_Y + ROW, "needs the sky. The map shows the")
        line_text(LIST_Y + 2 * ROW, "nodes around us once it has a fix.")
        return
    end
    local R, sc, cx, cy = MAP_R, SCALE[map_scale], MAP_CX, MAP_CY
    circle(cx, cy, R, 1)
    circle(cx, cy, R // 2, 4)
    G.fill_rect(cx - 1, cy - R, 3, 7, BLACK)
    G.text(cx + 5, cy - R + 4, "N", BLACK, 2)
    G.fill_rect(cx - 6, cy, 13, 1, BLACK)
    G.fill_rect(cx, cy - 6, 1, 13, BLACK)
    circle(cx, cy, 3, 1)
    local taken = { { cx + 4, cy - R + 3, cx + 18, cy - R + 20 }, { cx - 8, cy - 8, cx + 8, cy + 8 } }
    -- farthest first: the near ones are drawn last and win the labels
    for i = #points, 1, -1 do
        local q = points[i]
        if q[D] > sc then
            local ux, uy = q[EAST] / q[D], q[NORTH] / q[D]
            for k = -8, 2 do
                local x, y = cx + math.floor(ux * (R + k)), cy - math.floor(uy * (R + k))
                dot(x, y); dot(x + 1, y); dot(x, y + 1)
            end
        else
            local x = cx + math.floor(q[EAST] * R / sc)
            local y = cy - math.floor(q[NORTH] * R / sc)
            local er = q[ERR] * R / sc
            if er >= 6 and er <= 2 * R then circle(x, y, math.floor(er), 3) end
            if q[OLD] then circle(x, y, 3, 1) else G.fill_rect(x - 3, y - 3, 7, 7, BLACK) end
            local nm = name(q[NUM])
            local w = G.text_width(nm, 2)
            local r = { x + 6, y - 18, x + 8 + w, y - 2 }
            if r[3] >= MAP_X1 - 6 then r[3] = x - 6; r[1] = x - 8 - w end
            if r[2] < MAP_TOP then r[2] = y + 2; r[4] = y + 18 end
            local free = r[1] >= 0 and r[4] < MAP_BOT
            for _, o in ipairs(taken) do
                if free and r[1] < o[3] and o[1] < r[3] and r[2] < o[4] and o[2] < r[4] then free = false end
            end
            if free and #taken < 24 then
                taken[#taken + 1] = r
                G.fill_rect(r[1], r[2], r[3] - r[1], 16, WHITE)
                G.text(r[1] + 1, r[2], nm, BLACK, 2)
            end
        end
    end
    G.fill_rect(MAP_X1 - 6, MAP_TOP, 1, MAP_BOT - MAP_TOP, BLACK)
    local us
    if p.source == "fixed" then us = "us: fixed position"
    elseif p.fix_age then us = (p.fix_age < 30) and "us: fix now" or ("us: fix " .. age_text(p.fix_age) .. " old")
    else us = "us: fix of unknown age" end
    G.text(MAP_X1, LIST_Y, us, BLACK, 2)
    local rows = (MAP_BOT - LIST_Y) // ROW - 1
    if #points == 0 then
        G.text(MAP_X1, LIST_Y + ROW, E.all() and "no node sent" or "no node heard", BLACK, 2)
        G.text(MAP_X1, LIST_Y + 2 * ROW, E.all() and "a position" or "in 2 h with a", BLACK, 2)
        if not E.all() then G.text(MAP_X1, LIST_Y + 3 * ROW, "position", BLACK, 2) end
    end
    for i = 1, math.min(#points, rows) do
        local q = points[i]
        local s
        if i == rows and #points > rows then s = "+" .. (#points - i + 1) .. " more"
        else
            -- "~" = rounded position, "old" = old: how much to trust the number
            s = string.format("%s %6s %-2s%s", pad(name(q[NUM]), 4), metres(q[D]), direction(q[EAST], q[NORTH]),
                              q[OLD] and " old" or (q[ERR] >= 200 and " ~" or ""))
        end
        G.text(MAP_X1, LIST_Y + i * ROW, s, BLACK, 2)
    end
end

local function key(ev)
    local k = ev.key
    if k == K.SEARCH then E.gps_view(); return end
    if k == K.RIGHT or k == K.LEFT then E.set_all(k == K.RIGHT); return end
    if k == K.ENTER then map_auto = true; return end
    if k == K.UP and map_scale > 1 then map_scale = map_scale - 1; map_auto = false
    elseif k == K.DOWN and map_scale < #SCALE then map_scale = map_scale + 1; map_auto = false end
end

local function ring()
    return "ring " .. metres(SCALE[map_scale]) .. (map_auto and " auto" or "  ENTER auto")
end

return { gps = draw_gps, map = draw_map, prepare = map_prepare, key = key, ring = ring }
end

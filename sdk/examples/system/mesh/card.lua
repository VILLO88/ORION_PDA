-- card.lua: the node card of the Mesh app, and its traceroute. Loaded from
-- data/ when a card opens (mesh.lua, card_module()), dropped when it closes:
-- its room goes back to the chat.
--
-- What our node knows of one node: names, hardware and role, battery,
-- channel use, uptime, hops, signal, distance and direction from us, the
-- key and the flags; T asks for the route both ways (traceroute), and the
-- last answer is drawn under it. Needs API 0.12.0 for the hardware and the
-- traceroute; with 0.11.0 the card shows what there is.

return function(E)
local G, M = E.G, E.M
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K
local ROW, LIST_Y, FOOT_Y = E.ROW, E.LIST_Y, E.FOOT_Y
local line_text, age_text, duration, name = E.line_text, E.age_text, E.duration, E.name
local W = 536
local M_PER_E7 = 0.011132              -- metres per 1e-7 degree of latitude

-- The roles of Config.DeviceConfig.Role, in words a user understands
local ROLE = { [0] = "client", "client, quiet", "router", "router+client", "repeater",
               "tracker", "sensor", "TAK", "client, hidden", "lost & found",
               "TAK tracker", "router, late", "client, base" }

-- the hardware name from data/hw.txt ("9 RAK4631" per line): read when a
-- card opens, so the 140 names never sit in memory
local function hw_name(n)
    if n == nil then return nil end
    local f = orion.fs.open("data/hw.txt", "read")
    if not f then return "model " .. n end
    local want, rest = tostring(n) .. " ", ""
    local found
    while not found do
        local s = f:read(512)
        if not s then break end
        s = rest .. s
        local last = 1
        for a, line, b in s:gmatch("()([^\n]*)\n()") do
            if line:sub(1, #want) == want then found = line:sub(#want + 1); break end
            last = b
        end
        rest = s:sub(last)
    end
    f:close()
    return found or ("model " .. n)
end

local num_shown, card, hw, dist_txt
local trace                              -- M.trace(), when it is about this node

local function metres(m)
    if m < 1000 then return math.floor(m) .. " m" end
    if m < 10000 then return string.format("%.1f km", m / 1000) end
    return (m // 1000) .. " km"
end

local function direction(e, n)
    local D = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }
    local a = math.deg(math.atan(e, n))
    if a < 0 then a = a + 360 end
    return D[(math.floor((a + 22.5) / 45) % 8) + 1]
end

local function prepare(num)
    if num ~= num_shown then num_shown = num; hw = nil end
    card = M.node(num)
    if card and hw == nil and card.hw_model then hw = hw_name(card.hw_model) end
    dist_txt = nil
    local p = M.position and M.position()
    if card and card.lat_e7 and p then
        local lat0 = p.lat_e7 or math.floor(p.lat * 1e7 + 0.5)
        local lon0 = p.lon_e7 or math.floor(p.lon * 1e7 + 0.5)
        local north = (card.lat_e7 - lat0) * M_PER_E7
        local east = (card.lon_e7 - lon0) * M_PER_E7 * math.cos(math.rad(p.lat))
        dist_txt = metres(math.sqrt(north * north + east * east)) .. " " .. direction(east, north)
        if (card.pos_err or 0) > 0 then dist_txt = dist_txt .. " +/-" .. metres(card.pos_err) end
    end
    trace = nil
    if M.trace then
        local t = M.trace()
        if t and t.to == num then trace = t end
    end
end

local function snr(x) return x and string.format("%+.0f", x) or "?" end

-- one way of a traceroute on as many lines as it takes: "A > B -5 > C +3"
local function route_lines(label, way, y, ymax)
    local s = label
    for i, h in ipairs(way) do
        local nm = (h.num == -1 or h.num == 0xFFFFFFFF) and "?" or name(h.num)
        -- the first is where the packet starts: nobody heard it, no SNR
        s = s .. ((i == 1) and nm or (" > " .. nm .. " " .. snr(h.snr)))
    end
    -- 42 columns at scale 2: break on the arrows
    while #s > 0 and y <= ymax do
        local cut = #s
        if cut > 42 then
            cut = 42
            local k = s:sub(1, 42):match("^.*() > ")
            if k and k > 10 then cut = k end
        end
        line_text(y, s:sub(1, cut))
        s = "  " .. s:sub(cut + 1):gsub("^ > ", "> ")
        if s == "  " then s = "" end
        y = y + ROW
    end
    return y
end

local function draw()
    local n = card
    local y = LIST_Y
    if not n then line_text(y, "This node is no longer known."); return end
    -- two columns of facts, a line each
    local L, R = {}, {}
    L[#L + 1] = string.format("!%08x", n.num & 0xFFFFFFFF)
    L[#L + 1] = hw and hw:sub(1, 22) or "hardware ?"
    L[#L + 1] = "role " .. ((n.role and ROLE[n.role]) or "?")
    L[#L + 1] = n.hops and ((n.hops == 0) and "direct" or (n.hops == 1) and "1 hop" or (n.hops .. " hops")) or "hops ?"
    L[#L + 1] = "heard " .. (n.heard and age_text(n.heard) or "?")
    R[#R + 1] = n.battery and ((n.battery > 100) and "powered" or ("battery " .. n.battery .. "%")) or "battery ?"
    if n.voltage_mv then R[#R] = R[#R] .. string.format(" %.2fV", n.voltage_mv / 1000) end
    R[#R + 1] = n.ch_util and string.format("channel %.0f%%", n.ch_util) or "channel ?"
    if n.air_util then R[#R] = R[#R] .. string.format(" tx %.1f%%", n.air_util) end
    R[#R + 1] = n.uptime and ("up " .. duration(n.uptime)) or "up ?"
    R[#R + 1] = (n.snr and n.hops == 0) and string.format("SNR %+.1f dB", n.snr) or ""
    R[#R + 1] = dist_txt or (n.lat_e7 and "no position of ours" or "no position")
    for i = 1, 5 do
        G.text(12, y, L[i] or "", BLACK, 2)
        G.text(284, y, R[i] or "", BLACK, 2)
        y = y + ROW
    end
    local flags = {}
    if n.favorite then flags[#flags + 1] = "favourite" end
    if n.key == false then flags[#flags + 1] = "no key" end
    if n.no_dm then flags[#flags + 1] = "takes no messages" end
    if n.mqtt then flags[#flags + 1] = "via internet" end
    if #flags > 0 then line_text(y, table.concat(flags, ", ")); y = y + ROW end
    G.fill_rect(12, y + 2, W - 24, 1, BLACK)
    y = y + 8
    -- the traceroute
    local ymax = FOOT_Y - ROW - 4
    if not M.traceroute then line_text(y, "Traceroute needs firmware 0.12.0."); return end
    local t = trace
    if not t then line_text(y, "T: ask for the route to this node."); return end
    if t.state == "waiting" then
        line_text(y, "Route asked " .. t.age .. " s ago, waiting...")
    elseif t.state == "failed" then
        local why = (t.error == 0 or t.error == nil) and "no answer in 60 s"
            or (t.error == 8) and "it did not answer"
            or (t.error == 5) and "nobody confirmed"
            or (t.error == 9) and "radio busy (duty cycle)"
            or (t.error == 38) and "too many requests"
            or ("error " .. t.error)
        line_text(y, "Route: " .. why .. ".")
        if (t.error or 0) == 0 then line_text(y + ROW, "It may be out of reach, or asleep.") end
    else
        local way = { { num = E.me() } }
        for _, h in ipairs(t.towards) do way[#way + 1] = h end
        y = route_lines("to:   ", way, y, ymax)
        if t.back then
            local back = { { num = n.num } }
            for _, h in ipairs(t.back) do back[#back + 1] = h end
            route_lines("back: ", back, y, ymax)
        elseif y <= ymax then
            line_text(y, "back: not told (old firmware)")
        end
    end
end

local function footer_text()
    if not M.traceroute then return "ENTER chat  F favourite  ESC back" end
    return "ENTER chat  T route  F favourite  K keys"
end

-- true when the card handled the key
local function key(ev)
    local c = ev.ch and ev.ch:lower()
    if c == "t" and M.traceroute then
        local ok, why = M.traceroute(num_shown)
        E.notice(ok and "Route asked" or (why == "too soon") and "One every 30 s" or "Radio not ready")
        return true
    end
    if c == "k" and M.request_info then
        E.notice(M.request_info(num_shown) and "Keys asked, wait" or "Radio not ready")
        return true
    end
    return false
end

-- the title's right side
local function right()
    if not card then return "" end
    local s = card.short_name ~= "" and card.short_name or string.format("%04x", card.num & 0xFFFF)
    return s
end

return { prepare = prepare, draw = draw, key = key, footer = footer_text, right = right,
         title = function() return card and card.long_name ~= "" and card.long_name or "NODE" end,
         waiting = function() return trace and trace.state == "waiting" end }
end

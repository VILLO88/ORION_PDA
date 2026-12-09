-- gps.lua: the GPS of the display board, a system app.
-- category: radio
-- version: 1.1.0
-- name: GPS
-- description: Fix, satellites and position, from the GPS or the radio node
--
-- The same GPS chip sits on every display board, but who reads it depends on
-- the board variant, set once when the board is prepared (`hw rak` / `hw gps`
-- on the console, or MESH / BASE on the first-boot screen). Nothing is
-- detected at run time: the app asks the firmware which of the two it is and
-- says so in the title.
--
--   BASE (no radio module): ORION reads the GPS itself, orion.gps.
--   MESH (RAK4630 radio):   the GPS is wired to the node, and ORION only
--                           gets what the node reports, orion.mesh.position().
--                           The radio must be on; this app can switch it on.
--   neither:                the variant was never set, and the app says how.
--
-- DIRECT GPS: ON ONLY WHILE THIS APP IS OPEN. It costs about 30 mA and keeps
-- the device awake, and nothing else uses it. The price is a cold start at
-- every opening (its backup supply is on the same rail): the first fix
-- needs open sky and a minute or more. It stays on with the panel off, or a
-- slow first fix would never arrive; leaving the app switches it off.
--
-- Three faults look alike from outside, "no position", and are told apart
-- here: no bytes at all (a wire), bytes that are not NMEA (a bad joint, or
-- the wrong speed), good sentences and no fix (the sky, or the antenna).
--
-- NODE GPS: the node keeps its GPS on by itself and remembers the last fix
-- across reboots, so a position can be hours old: fix_age is always shown.
-- A radio switched on here is switched off on leaving (the node saves first,
-- ~10 s) unless the user chooses to leave it on.
--
-- Needs API 0.7.0 (orion.gps); the node part needs orion.mesh (0.3.0).

local G = orion.gfx
local GPS = orion.gps
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K

local W, H = 536, 336
local TOP = 32
local ROW_H = 22
local LIST_Y = TOP + 34
local FOOT_Y = H - 24
local QUIET_S = 4                      -- this long without a byte or a sentence is a fault
local BARS, BAR_P, BAR_W, BAR_SNR = 12, 43, 24, 50

local tried = false                    -- on() was called
local started = false                  -- and it worked
local t_draw = -10000

local function bold(x, y, s)
    G.text(x, y, s, BLACK, 2); G.text(x + 1, y, s, BLACK, 2)
end

local function row(r, s) G.text(10, LIST_Y + r * ROW_H, s, BLACK, 2) end

local function footer(s)
    G.fill_rect(0, FOOT_Y - 4, W, 1, BLACK)
    G.text(10, FOOT_Y, s, BLACK, 2)
end

-- "45.123456 N" from degrees x 1e7: integers, because a 32-bit float
-- latitude has noise in the sixth decimal. Six decimals are 11 cm.
local function degrees(e7, pos, neg)
    local a = ((e7 < 0) and -e7 or e7)
    a = (a + 5) // 10
    return string.format("%d.%06d %s", a // 1000000, a % 1000000, (e7 < 0) and neg or pos)
end

local function span(s)
    if s < 60 then return s .. " s" end
    if s < 3600 then return (s // 60) .. " min" end
    return (s // 3600) .. " h"
end

-- Words for the mean C/N0 of the four strongest: outdoors 35-45, indoors
-- under 30.
local function verdict(snr, n)
    if n == 0 then return "none" end
    if n < 4 then return "too few satellites" end
    if snr >= 40 then return "excellent" end
    if snr >= 35 then return "good" end
    if snr >= 28 then return "fair" end
    return "weak"
end

local function state(g)
    if not g.on then return "off" end
    if g.sentences == 0 then
        if g.on_s < QUIET_S then return "starting" end
        return (g.bytes == 0) and "nothing" or "garbled"
    end
    if (g.quiet_ms or 0) >= QUIET_S * 1000 then return "mute" end
    return g.fix and "fix" or "search"
end

-- One bar per tracked satellite, strongest first: dB-Hz on top, name below.
local function bars(sats, y0)
    local y_name = FOOT_Y - 4 - 24
    local base = y_name - 1
    local h_max = base - y0 - 24
    for i = 1, math.min(#sats, BARS) do
        local s = sats[i]
        local cx = 10 + (i - 1) * BAR_P + BAR_P // 2
        local snr = math.min(s.snr, BAR_SNR)
        local h = math.max(2, snr * h_max // BAR_SNR)
        G.fill_rect(cx - BAR_W // 2, base - h, BAR_W, h, BLACK)
        local t = tostring(s.snr)
        G.text(cx - G.text_width(t, 2) // 2, base - h - 24, t, BLACK, 2)
        -- three characters fit a column: BeiDou and QZSS above 99 keep two digits
        t = string.format("%s%02d", s.sys, s.prn % 100)
        G.text(cx - G.text_width(t, 2) // 2, y_name, t, BLACK, 2)
    end
    G.fill_rect(10, base, BARS * BAR_P, 1, BLACK)
end

local function data(g, st)
    local sats = GPS.satellites()
    if g.lat_e7 then
        row(0, degrees(g.lat_e7, "N", "S") .. "  " .. degrees(g.lon_e7, "E", "W"))
        local alt = g.alt and string.format("%.1f m", g.alt) or "-"
        if st == "fix" then row(1, "Altitude " .. alt)
        else row(1, "Altitude " .. alt .. "  (fix lost " .. span(g.age or 0) .. " ago)") end
    else
        row(0, "No position yet. The first fix needs")
        row(1, "open sky and takes a minute or more.")
    end
    local hdop = (g.hdop and st == "fix") and string.format("HDOP %.2f", g.hdop) or "HDOP -"
    row(2, string.format("Satellites %d used, %d in view  %s", g.used, g.in_view, hdop))
    if #sats == 0 then row(3, "Signal none")
    else row(3, string.format("Signal %s, %d dB-Hz", verdict(g.signal, #sats), g.signal)) end
    -- only with a fix: without one the last time stays still and would pass
    -- for now
    local u = g.utc
    if u and st == "fix" then
        row(4, string.format("UTC %02d:%02d:%02d  %02d/%02d/%04d", u.hour, u.min, u.sec, u.day, u.month, u.year))
    else
        row(4, "UTC -")
    end
    bars(sats, LIST_Y + 5 * ROW_H)
end

local function draw()
    local g = GPS.info()
    local st = state(g)
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    local title = ({ fix = (g.mode == 3) and "GPS  3D fix" or (g.mode == 2) and "GPS  2D fix" or "GPS  fix",
                     search = "GPS  searching", starting = "GPS  starting", off = "GPS  off" })[st]
                  or "GPS  no data"
    bold(10, TOP + 4, title)
    if g.on then
        local b = "on for " .. span(g.on_s)
        G.text(W - 10 - G.text_width(b, 2), TOP + 4, b, BLACK, 2)
    end
    G.fill_rect(6, TOP + 4 + ROW_H, W - 12, 2, BLACK)
    if st == "off" then
        row(0, "The GPS did not turn on.")
    elseif st == "starting" then
        row(0, "Waiting for the GPS...")
    elseif st == "nothing" then
        row(0, "The GPS sends nothing.")
        row(1, "Check the wire from its TX (RAK pad 6)")
        row(2, "to pad 10, or to UART_RX1.")
    elseif st == "garbled" then
        row(0, "Data arrives, but it is not readable.")
        row(1, "Check the solder joints, and that the")
        row(2, "GPS speaks at 9600 baud.")
    elseif st == "mute" then
        row(0, "The GPS stopped talking " .. span((g.quiet_ms or 0) // 1000) .. " ago.")
        row(1, "Check the wires.")
    else
        data(g, st)
    end
    footer((st == "off") and "ENTER try again   ESC back" or "ESC back, and the GPS turns off")
    G.present()
end

-- ===================================================== the node's GPS (MESH)
local M = orion.mesh
local radio_ours = false               -- the radio was switched on by this app
local node_t0 = 0                      -- when on() was called

local function ago(s)
    if s < 90 then return "fresh" end
    return span(s) .. " old"
end

local SOURCE = { gps = "the node's GPS", fixed = "a fixed position set on the node",
                 external = "the phone (via the node)", unknown = "unknown" }

local function draw_node()
    local st = M.state()
    local p = (st == "ready") and M.position() or nil
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    local title = p and "GPS  node fix" or "GPS  via radio node"
    bold(10, TOP + 4, title)
    local tag = "MESH board"
    G.text(W - 10 - G.text_width(tag, 2), TOP + 4, tag, BLACK, 2)
    G.fill_rect(6, TOP + 4 + ROW_H, W - 12, 2, BLACK)
    local foot = "ESC back"
    if st == "off" then
        row(0, "On this board the GPS is wired to the")
        row(1, "radio node (RAK): ORION sees it only")
        row(2, "through the radio, which is off.")
        row(4, "ENTER: switch the radio on (~3 s)")
        foot = "ENTER radio on   ESC back"
    elseif st == "connecting" then
        row(0, "Starting the radio...")
        row(1, "Reading the node's setup.")
    elseif st == "no answer" then
        row(0, "The radio node does not answer.")
        row(1, "ENTER restarts it (about 15 s). If it")
        row(2, "stays silent, check `mesh` and `lora`")
        row(3, "on the console.")
        foot = "ENTER restart the radio   ESC back"
    elseif not p then
        local wait = (orion.sys.ms() - node_t0) // 1000
        row(0, "Radio on, no position from the node yet.")
        row(1, "Its GPS needs open sky; the first fix")
        row(2, "takes a minute or more.")
        if radio_ours and wait < 600 then row(3, "Waiting " .. span(wait) .. ".") end
        row(4, "If it never comes: is the GPS enabled")
        row(5, "in the node's settings (phone app)?")
    else
        row(0, string.format("%.5f %s  %.5f %s", math.abs(p.lat), (p.lat < 0) and "S" or "N",
                             math.abs(p.lon), (p.lon < 0) and "W" or "E"))
        row(1, "Altitude " .. (p.alt and (p.alt .. " m") or "-"))
        local sats = p.sats and (p.sats .. " satellites") or "satellites -"
        local hdop = p.hdop and string.format("HDOP %.2f", p.hdop) or "HDOP -"
        row(2, sats .. "  " .. hdop)
        row(3, "Fix " .. (p.fix_age and ago(p.fix_age) or "age unknown")
               .. ((p.fix_age and p.fix_age >= 90) and " - may not be here" or ""))
        row(4, "From " .. (SOURCE[p.source] or p.source))
        row(5, "Read from the node " .. span(p.age or 0) .. " ago")
    end
    footer(foot)
    G.present()
end

local function radio_on()
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    bold(10, TOP + 4, "GPS  via radio node")
    G.fill_rect(6, TOP + 4 + ROW_H, W - 12, 2, BLACK)
    -- on() returns at once on a radio that is on but silent: a retry is an
    -- orderly off (~10 s, the node saves first) and then on again
    local restart = M.state() == "no answer"
    row(0, restart and "Restarting the radio, about 15 s..." or "Switching the radio on...")
    G.present()                        -- off() and on() block: say it first
    if restart then M.off() end
    if M.on() then radio_ours = true end
    node_t0 = orion.sys.ms()
end

-- Leaving: a radio this app switched on goes off, unless the user says no.
local function leave_node()
    if radio_ours and M.state() ~= "off" then
        local i = orion.ui.choose("The radio is on", { "Turn it off (~10 s)", "Leave it on" })
        if not i then t_draw = -10000; return false end
        if i == 2 and M.keep_on then
            M.keep_on()
        else
            G.clear(WHITE)
            G.set_font(G.system_font(2))
            row(0, "Turning the radio off...")
            row(1, "the node saves its settings first.")
            G.present()
        end
    end
    orion.sys.exit()
    return true
end

-- ============================================================ no GPS at all
local function no_gps()
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    bold(10, TOP + 4, "GPS")
    G.fill_rect(6, TOP + 4 + ROW_H, W - 12, 2, BLACK)
    if not GPS then
        row(0, "This app needs firmware API 0.7.0.")
    else
        row(0, "The board variant is not set, so ORION")
        row(1, "does not know who reads the GPS.")
        row(3, "It is set once, when the board is made:")
        row(4, "MESH or BASE on the first-boot screen,")
        row(5, "or `hw rak` / `hw gps` on the console.")
    end
    footer("ESC back")
    G.present()
end

-- direct = this board reads the GPS itself; node = through the radio
local mode

function init()
    orion.sys.set_fps(4)
    orion.sys.status_bar(true)
    if GPS and GPS.available() then
        mode = "direct"
        tried = true
        started = GPS.on() and true or false
    elseif M and M.present and M.present() and M.position then
        mode = "node"
        node_t0 = orion.sys.ms()
    else
        mode = "none"
    end
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            if ev.key == K.ESC then
                if mode == "node" then
                    if leave_node() then return end
                else
                    -- the system switches it off at exit too; this is to be clear
                    if GPS and started then GPS.off() end
                    orion.sys.exit()
                    return
                end
            elseif ev.key == K.ENTER then
                if mode == "direct" and not GPS.info().on then
                    started = GPS.on() and true or false
                    t_draw = -10000
                elseif mode == "node" and (M.state() == "off" or M.state() == "no answer") then
                    radio_on()
                    t_draw = -10000
                end
            end
        end
    end
    if mode == "none" then
        if t_draw < 0 then no_gps(); t_draw = 0 end
        return
    end
    -- position() must be asked often, or ORION stops polling the node
    if mode == "node" and M.state() == "ready" then M.position() end
    -- once a second: the GPS itself speaks once a second
    local now = orion.sys.ms()
    if now - t_draw >= 1000 then
        t_draw = now
        if mode == "node" then draw_node() else draw() end
    end
end

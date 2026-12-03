-- tuner.lua: a guitar tuner. Play a string near the microphone.
-- category: music
-- name: Tuner
-- description: Guitar tuner
--
-- Keys: LEFT/RIGHT choose a string or AUTO, UP/DOWN the tuning (standard,
-- drop D, open G, ... and chromatic), + and - move the reference A4 by 1 Hz,
-- ESC quits. Tuning and A4 are remembered. A cover is shown for five seconds
-- at the start; any key skips it.
--
-- How it reacts: a pitch estimate every 40 ms (McLeod's method, below), a
-- median of three and a smoothing filter on the estimates, and a needle that
-- follows the filtered value as a damped spring at 30 frames per second, so
-- it glides instead of jumping. A note change needs two estimates in a row,
-- and when the string dies away the needle holds the last reading for a
-- moment before returning to the centre.
--
-- The screen is sent in vertical strips: every frame only the columns the
-- needle crossed, plus the text that changed if it fits.

-- Pitch detection: the McLeod method (normalized square difference, NSDF),
-- in two stages to keep the cost down in Lua.
--
-- NSDF(t) = 2 * sum(x[i] * x[i+t]) / sum(x[i]^2 + x[i+t]^2) is 1 for a
-- signal that repeats exactly after t samples, and does not depend on the
-- loudness. Plain autocorrelation favours short lags and halves or doubles
-- the note on a guitar, whose second harmonic is often louder than the
-- fundamental; with NSDF the rule "the first peak close to the highest one"
-- picks the real period.
--
-- 1. Coarse: the window decimated to 4000 Hz, every lag from 667 to 55 Hz.
-- 2. Fine: at 12000 Hz, only the six lags around the coarse peak, then a
--    parabola through the top three points for the fraction of a sample.

local RATE   = 12000          -- must divide 48000
local WIN    = 768            -- 64 ms: two periods of a low C at 65 Hz
local DEC    = 3              -- coarse stage at RATE / DEC = 4000 Hz
local NC     = WIN // DEC     -- 256 coarse samples
local KC     = 128            -- products per coarse lag: 32 ms, enough to choose
local TC_MIN = 6              -- 667 Hz
local TC_MAX = 80             -- 50 Hz; KC + TC_MAX must not exceed NC
local PEAK_K = 0.88           -- "close to the highest": MPM uses 0.8 - 0.93

local y  = {}                 -- the window decimated
local nc = {}                 -- coarse NSDF
local kt, kv = {}, {}         -- key maxima: lag and value
local fv = { 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 }   -- fine NSDF, lo-1 .. hi+1
for i = 1, NC do y[i] = 0.0; nc[i] = 0.0 end

-- The window is read where it lies, src[o + 1 .. o + WIN], and the caller
-- has already removed the DC: no copy, because every table slot costs heap.
local src, o = nil, 0

-- Fine NSDF at lag t over the whole window. The energies are summed in the
-- same loop: a prefix-sum table would be another 768 slots.
local function nsdf_fine(t)
    local s, m = 0.0, 0.0
    for i = o + 1, o + WIN - t do
        local a, b = src[i], src[i + t]
        s = s + a * b
        m = m + a * a + b * b
    end
    if m <= 0 then return 0.0 end
    return 2 * s / m
end

-- Vertex of the parabola through (-1, a), (0, b), (1, c).
local function vertex(a, b, c)
    local den = a - 2 * b + c
    if den >= 0 then return 0.0, b end     -- not a maximum
    local d = 0.5 * (a - c) / den
    return d, b - 0.25 * (a - c) * d
end

-- Analyses s[first .. first + WIN - 1], which must have no DC. `hint` is a
-- frequency the caller expects (the string chosen, or the note shown), or
-- nil. Returns frequency, clarity (0..1) and rms (0..1); the frequency is 0
-- when there is no clear period.
local function analyze(s, first, hint)
    src, o = s, first - 1

    -- coarse: the sum of three is a cheap low-pass before decimating
    local e = 0.0
    for j = 1, NC do
        local i = o + (j - 1) * DEC
        local v = src[i + 1] + src[i + 2] + src[i + 3]
        y[j] = v
        e = e + v * v
    end
    local rms = math.sqrt(e / (WIN * DEC))
    if rms < 1e-5 then return 0, 0, rms end

    -- energy of y[1..KC], fixed, and of y[t+1..t+KC], sliding with t
    local e0 = 0.0
    for i = 1, KC do e0 = e0 + y[i] * y[i] end
    local et = 0.0
    for i = 3, KC + 2 do et = et + y[i] * y[i] end    -- t = 2

    local nk, nmax = 0, 0.0
    local started, pos, bt, bv = false, false, 0, 0.0
    for t = 2, TC_MAX do
        local sc = 0.0
        for i = 1, KC do sc = sc + y[i] * y[i + t] end
        local m = e0 + et
        local v = (m > 0) and (2 * sc / m) or 0.0
        if t < TC_MAX then
            local a, b = y[t + 1], y[t + KC + 1]
            et = et - a * a + b * b
        end
        nc[t] = v
        -- MPM: ignore the lobe around lag 0, then keep the highest point
        -- of each positive lobe
        if not started then
            if v < 0 then started = true end
        elseif v > 0 then
            if not pos then pos, bt, bv = true, t, v
            elseif v > bv then bt, bv = t, v end
        elseif pos then
            pos = false
            if bt >= TC_MIN then
                nk = nk + 1; kt[nk] = bt; kv[nk] = bv
                if bv > nmax then nmax = bv end
            end
        end
    end
    if pos and bt < TC_MAX and bt >= TC_MIN then   -- last lobe, peak inside
        nk = nk + 1; kt[nk] = bt; kv[nk] = bv
        if bv > nmax then nmax = bv end
    end
    if nk == 0 or nmax < 0.5 then return 0, nmax, rms end

    -- The first key maximum close to the highest one. With a hint, the key
    -- maximum nearest to it in log frequency, if it is clear enough: that
    -- folds a note heard an octave off back to the string being tuned.
    local pick = 0
    for k = 1, nk do
        if kv[k] >= PEAK_K * nmax then pick = k; break end
    end
    if hint and hint > 0 then
        local want = (RATE / DEC) / hint
        local best = 1e9
        for k = 1, nk do
            if kv[k] >= 0.6 * nmax then
                local d = math.abs(math.log(kt[k] / want))
                if d < best then best, pick = d, k end
            end
        end
        if best > 0.25 then   -- more than ~4 semitones away: ignore the hint
            pick = 0
            for k = 1, nk do
                if kv[k] >= PEAK_K * nmax then pick = k; break end
            end
        end
    end

    local t = kt[pick]
    local d = 0.0
    if t > 2 and t < TC_MAX then d = vertex(nc[t - 1], nc[t], nc[t + 1]) end

    -- fine: six lags around the coarse estimate
    local T  = (t + d) * DEC
    local lo = math.floor(T) - 2
    if lo < 2 then lo = 2 end
    local hi = lo + 5
    if hi + 1 > WIN // 2 then return 0, 0, rms end
    local bi, bval = 0, -2.0
    for k = 2, 7 do
        local v = nsdf_fine(lo + k - 2)
        fv[k] = v
        if v > bval then bi, bval = k, v end
    end
    -- the maximum must be inside the six lags, or the coarse stage was off
    if bi == 2 then
        fv[1] = nsdf_fine(lo - 1)
        if fv[1] > bval then return 0, 0, rms end
    elseif bi == 7 then
        fv[8] = nsdf_fine(hi + 1)
        if fv[8] > bval then return 0, 0, rms end
    end
    local dd, peak = vertex(fv[bi - 1], fv[bi], fv[bi + 1])
    if peak > 1 then peak = 1 end
    return RATE / (lo + bi - 2 + dd), peak, rms
end

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local fl, abs, min, max = math.floor, math.abs, math.min, math.max
local F_SMALL, F_BIG               -- 5x7 for labels, 6x12 for values

-- ---------------------------------------------------------------- tunings --
-- MIDI numbers, low string first. E2 = 40, A4 = 69.
local TUNINGS = {
    { "STANDARD",  { 40, 45, 50, 55, 59, 64 } },
    { "DROP D",    { 38, 45, 50, 55, 59, 64 } },
    { "HALF DOWN", { 39, 44, 49, 54, 58, 63 }, true },   -- true: say Eb, not D#
    { "FULL DOWN", { 38, 43, 48, 53, 57, 62 } },
    { "DROP C",    { 36, 43, 48, 53, 57, 62 } },
    { "DADGAD",    { 38, 45, 50, 55, 57, 62 } },
    { "OPEN G",    { 38, 43, 50, 55, 59, 62 } },
    { "OPEN D",    { 38, 45, 50, 54, 57, 62 } },
    { "CHROMATIC", nil },
}
local SHARPS = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
local FLATS  = { "C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B" }

local tuning = 1
local a4     = 440
local sel    = 0               -- 0 = AUTO, 1..6 = the string chosen
local tuned  = {}              -- strings that reached the centre since the
                               -- tuning was chosen, like a checklist

local function midi_hz(m) return a4 * 2 ^ ((m - 69) / 12) end
local function note_name(m)
    local names = TUNINGS[tuning][3] and FLATS or SHARPS
    return names[m % 12 + 1], m // 12 - 1
end
local function strings() return TUNINGS[tuning][2] end

-- ------------------------------------------------------------ the reading --
local HOP       = 480          -- 40 ms between two estimates
local CLARITY   = 0.85         -- NSDF peak below this is not a note
local GATE_RMS  = 0.002        -- quieter than this is silence
local IN_TUNE   = 3            -- cents: inside this for IN_TIME it is in tune
local OUT_TUNE  = 5            -- and it leaves only beyond this (hysteresis)
local IN_TIME   = 350
local LIVE_MS   = 250          -- readings this recent: the needle is live
local HOLD_MS   = 1500         -- then it holds the last value, then idles

local buf = {}
for i = 1, WIN do buf[i] = 0.0 end
local fresh, filled = 0, 0     -- samples since the last estimate, in all
local dc_x, dc_y = 0.0, 0.0

local cur_key, cur_midi, cur_string = nil, 0, 0
local cand_key, cand_n = nil, 0
local hist = { 0, 0, 0 }
local hist_i = 1
local target = 0               -- filtered cents
local last_valid = -1e6
local in_since, in_tune = nil, false
local state = "idle"           -- "live", "hold", "idle"

local mic_ok, mic_err = false, nil
local cost_ms, cost_n = 0, 0   -- running average of one estimate
local skip = false             -- analyse every other frame if too slow

local OCTAVES = { 0, -1200, 1200 }

-- Turns a frequency into what the tuner shows: a key (what must stay the
-- same for the readings to be averaged), the MIDI note shown, the string
-- (0 in chromatic mode) and the cents off.
local function classify(f)
    local st = strings()
    if not st then
        local m = 69 + 12 * math.log(f / a4, 2)
        local n = fl(m + 0.5)
        return n, n, 0, (m - n) * 100
    end
    local best, bs, bc = 1e9, 1, 0
    for s = 1, 6 do
        if sel == 0 or sel == s then
            local c = 1200 * math.log(f / midi_hz(st[s]), 2)
            -- An octave off counts, with a penalty: a 12th fret harmonic,
            -- or a low string whose fundamental the small microphone barely
            -- hears, still reads against the right string.
            for _, o in ipairs(OCTAVES) do
                local d = abs(c + o) + (o == 0 and 0 or 30)
                if d < best then best, bs, bc = d, s, c + o end
            end
        end
    end
    return bs, st[bs], bs, bc
end

local function median3(a, b, c)
    if a > b then a, b = b, a end
    if b > c then b = c end
    return (a > b) and a or b
end

local function accept(f, now)
    local key, midi, s, c = classify(f)

    if key ~= cur_key then
        -- a new note must be seen twice, unless nothing was showing
        if cur_key ~= nil and state == "live" then
            if key == cand_key then cand_n = cand_n + 1
            else cand_key, cand_n = key, 1 end
            if cand_n < 2 then return end
        end
        cur_key, cur_midi, cur_string = key, midi, s
        cand_key, cand_n = nil, 0
        hist[1], hist[2], hist[3] = c, c, c
        target = c
        in_since, in_tune = nil, false
    else
        cand_key, cand_n = nil, 0
    end

    hist[hist_i] = c
    hist_i = hist_i % 3 + 1
    local m = median3(hist[1], hist[2], hist[3])
    -- fast after a new pluck, gentle while the note rings
    local d = m - target
    target = target + ((abs(d) > 15) and 0.6 or 0.3) * d

    if abs(target) <= IN_TUNE then
        in_since = in_since or now
        if now - in_since >= IN_TIME then
            in_tune = true
            if cur_string > 0 then tuned[cur_string] = true end
        end
    elseif abs(target) > OUT_TUNE then
        in_since, in_tune = nil, false
    end
    last_valid = now
end

-- The microphone delivers a burst of ~2000 samples every 166 ms into a ring
-- of 2048 in the firmware. Reading one hop per frame leaves the backlog
-- there instead of in a Lua table: buf is only the window, and a burst
-- becomes four estimates spread over four frames instead of one every
-- 166 ms. At 30 frames a second this reads faster than the microphone
-- fills, so the backlog never grows.
local function intake()
    local new = orion.mic.read(HOP)
    local n = #new
    if n == 0 then return end
    table.move(buf, n + 1, WIN, 1)
    local base = WIN - n
    -- A DC blocker (a high-pass at ~10 Hz): the analysis then reads the
    -- window in place, with no mean to remove and no copy.
    local px, py = dc_x, dc_y
    for i = 1, n do
        local v = new[i] * (1 / 32768)
        py = v - px + 0.995 * py
        px = v
        buf[base + i] = py
    end
    dc_x, dc_y = px, py
    fresh, filled = fresh + n, filled + n
end

local function listen(now)
    if not mic_ok then return end
    intake()
    if skip then skip = false
    elseif fresh >= HOP and filled >= WIN then
        fresh = 0
        local hint = nil
        if sel > 0 then hint = midi_hz(strings()[sel])
        elseif state ~= "idle" and cur_key then hint = midi_hz(cur_midi) end

        local t0 = orion.sys.ms()
        local f, clarity, rms = analyze(buf, 1, hint)
        local dt = orion.sys.ms() - t0
        cost_ms = (cost_n == 0) and dt or (cost_ms * 0.9 + dt * 0.1)
        cost_n = cost_n + 1
        if cost_n == 20 then
            orion.sys.log(string.format("tuner: %.1f ms per estimate, Lua %d KB",
                                        cost_ms, fl(collectgarbage("count"))))
        end
        skip = cost_ms > 20

        if f > 50 and f < 1100 and clarity >= CLARITY and rms >= GATE_RMS then
            accept(f, now)
        end
    end

    local age = now - last_valid
    if age <= LIVE_MS then state = "live"
    elseif age <= HOLD_MS then state = "hold"
    else
        state = "idle"
        cur_key, in_since, in_tune = nil, nil, false
    end
end

-- ----------------------------------------------------------------- needle --
-- A critically damped spring towards the filtered cents: it settles in about
-- a quarter of a second and never overshoots.
local OMEGA = 18
local pos, vel = 0.0, 0.0
local last_ms = 0

local function spring(now)
    local dt = (now - last_ms) / 1000
    last_ms = now
    if dt > 0.1 then dt = 0.1 elseif dt < 0 then dt = 0 end
    local goal = (state == "idle") and 0 or target
    if goal > 60 then goal = 60 elseif goal < -60 then goal = -60 end
    local h = dt / 3
    for _ = 1, 3 do
        vel = vel + (OMEGA * OMEGA * (goal - pos) - 2 * OMEGA * vel) * h
        pos = pos + vel * h
    end
end

-- ----------------------------------------------------------------- layout --
local W, H, CX
local HEAD_H, FOOT_H = 28, 26
local MT, MB = 152, 232        -- the scale
local MX0, MX1                 -- -50 and +50 cents
local PXC                      -- pixels per cent
local NH = 9                   -- half width of the needle head
local SY, SH = 262, 42         -- string boxes
local BOX_W, BOX_GAP = 62, 10
local BOX_X0

local function needle_x()
    local p = pos
    if p > 52 then p = 52 elseif p < -52 then p = -52 end
    return fl(CX + p * PXC + 0.5)
end

local function centered(s, cx, y, color, scale)
    G.text(cx - G.text_width(s, scale) // 2, y, s, color, scale)
end

-- What the text panels show. Snapshotted at most every 120 ms so the
-- numbers can be read.
local disp = { freq = "--", cents = "--", status = "", level = 0 }
local disp_ms = -1000

local function snapshot(now)
    if now - disp_ms < 120 then return end
    disp_ms = now
    -- in decibels, 4.5 per segment from -54 to 0: a string a metre away
    -- still lights a segment or two
    local lv = orion.mic.level() or 0
    local seg = 0
    if lv > 0 then seg = fl((20 * math.log(lv / 1000, 10) + 54) / 4.5) end
    disp.level = max(0, min(seg, 12))
    if state == "idle" then
        disp.freq, disp.cents = "--", "--"
        disp.status = mic_ok and "PLAY A STRING" or "NO MICROPHONE"
        return
    end
    local f = midi_hz(cur_midi) * 2 ^ (target / 1200)
    disp.freq = string.format("%.1f", f)
    local c = fl(target + ((target < 0) and -0.5 or 0.5))
    disp.cents = (c > 0 and "+" or "") .. c
    if in_tune then disp.status = "IN TUNE"
    elseif target < 0 then disp.status = "TUNE UP"
    else disp.status = "TUNE DOWN" end
end

-- ------------------------------------------------------------------ draw ---
local function draw_header()
    G.fill_rect(0, 0, W, HEAD_H, BLACK)
    G.set_font(F_BIG)
    G.text(10, 2, "TUNER", WHITE, 2)
    G.set_font(F_SMALL)
    local mode = strings() and ((sel == 0) and "AUTO" or ("STRING " .. (7 - sel))) or ""
    local r = TUNINGS[tuning][1] .. "  " .. (mode ~= "" and (mode .. "  ") or "")
              .. "A4 " .. a4
    G.text(W - 10 - G.text_width(r, 2), 7, r, WHITE, 2)
end

local LP_X0, LP_X1 = 12, 180          -- left panel: frequency and input
local RP_X0, RP_X1 = 356, 524         -- right panel: cents and advice
local NB_W, NB_H, NB_Y = 128, 100, 36 -- the note box

local function draw_left()
    local cx = (LP_X0 + LP_X1) // 2
    G.set_font(F_SMALL)
    centered("FREQUENCY", cx, 40, BLACK, 2)
    G.set_font(F_BIG)
    centered(disp.freq, cx, 60, BLACK, 3)
    G.set_font(F_SMALL)
    centered("Hz", cx, 100, BLACK, 2)
    -- input level, so you can see the microphone hears the string
    local bx, bw = cx - 60, 120
    G.rect(bx, 122, bw, 10, BLACK)
    for i = 0, disp.level - 1 do G.fill_rect(bx + 2 + i * 10, 124, 7, 6, BLACK) end
end

local function draw_note()
    local bx = CX - NB_W // 2
    local inv = in_tune and state ~= "idle"
    local fg = inv and WHITE or BLACK
    if inv then G.fill_rect(bx, NB_Y, NB_W, NB_H, BLACK)
    else
        G.rect(bx, NB_Y, NB_W, NB_H, BLACK)
        G.rect(bx + 1, NB_Y + 1, NB_W - 2, NB_H - 2, BLACK)
    end
    G.set_font(F_BIG)
    if state == "idle" then
        centered("-", CX, NB_Y + 2, BLACK, 8)
        return
    end
    local name, oct = note_name(cur_midi)
    local letter, acc = name:sub(1, 1), name:sub(2)
    local lw = 48
    local tw = lw + 4 + 24
    local x = CX - tw // 2
    G.text(x, NB_Y + 2, letter, fg, 8)
    if acc ~= "" then G.text(x + lw + 4, NB_Y + 4, acc, fg, 4) end
    G.text(x + lw + 4, NB_Y + 58, tostring(oct), fg, 3)
end

local function draw_right()
    local cx = (RP_X0 + RP_X1) // 2
    G.set_font(F_BIG)
    centered(disp.cents, cx, 40, BLACK, 4)
    G.set_font(F_SMALL)
    centered("CENTS", cx, 92, BLACK, 2)
    local s = disp.status
    G.set_font(F_BIG)
    if s == "IN TUNE" then
        local w = G.text_width(s, 2) + 16
        G.fill_rect(cx - w // 2, 112, w, 28, BLACK)
        centered(s, cx, 114, WHITE, 2)
    else
        centered(s, cx, 114, BLACK, 2)
    end
end

local function draw_scale()
    local zone = fl(IN_TUNE * PXC + 0.5)
    local inv = in_tune and state ~= "idle"
    if inv then G.fill_rect(CX - zone, MT, 2 * zone + 1, MB - MT, BLACK)
    else
        G.set_pattern("light")
        G.fill_rect(CX - zone, MT, 2 * zone + 1, MB - MT, BLACK)
        G.set_pattern(nil)
    end
    G.fill_rect(MX0 - 8, MT, MX1 - MX0 + 17, 2, BLACK)
    G.fill_rect(MX0 - 8, MB - 2, MX1 - MX0 + 17, 2, BLACK)
    for c = -50, 50, 5 do
        local x = fl(CX + c * PXC + 0.5)
        local len = (c % 10 == 0) and 14 or 7
        if c == 0 then len = 22 end
        G.fill_rect(x - 1, MT + 2, 2, len, BLACK)
        G.fill_rect(x - 1, MB - 2 - len, 2, len, BLACK)
    end
    G.set_font(F_SMALL)
    for _, c in ipairs({ -50, -25, 25, 50 }) do
        local s = (c > 0 and "+" or "") .. c
        centered(s, fl(CX + c * PXC + 0.5), MB + 6, BLACK, 2)
    end
    centered("0", CX, MB + 6, BLACK, 2)
    G.set_font(F_BIG)
    G.text(MX0 - 36, (MT + MB) // 2 - 18, "b", BLACK, 3)
    G.text(MX1 + 18, (MT + MB) // 2 - 18, "#", BLACK, 3)
end

local function draw_needle()
    local x = needle_x()
    local idle = state == "idle"
    -- head: a triangle pointing at the scale
    for r = 0, NH - 1 do
        local w = 2 * (NH - r) - 1
        if idle and r < NH - 2 then
            G.fill_rect(x - (NH - r) + 1, MT - NH - 2 + r, 1, 1, BLACK)
            G.fill_rect(x + (NH - r) - 1, MT - NH - 2 + r, 1, 1, BLACK)
        else
            G.fill_rect(x - (NH - r) + 1, MT - NH - 2 + r, w, 1, BLACK)
        end
    end
    if idle then
        G.fill_rect(x - NH + 1, MT - NH - 2, 2 * NH - 1, 1, BLACK)
        G.rect(x - 2, MT + 4, 5, MB - MT - 8, BLACK)
    elseif in_tune then
        -- white core, black edges: visible on the black zone and beside it
        G.fill_rect(x - 3, MT + 4, 7, MB - MT - 8, BLACK)
        G.fill_rect(x - 1, MT + 4, 3, MB - MT - 8, WHITE)
    else
        G.fill_rect(x - 2, MT + 4, 5, MB - MT - 8, BLACK)
    end
end

local function box_x(s) return BOX_X0 + (s - 1) * (BOX_W + BOX_GAP) end

local function draw_string(s)
    local st = strings()
    local x = box_x(s)
    local active = state ~= "idle" and cur_string == s
    local name = note_name(st[s])
    G.set_font(F_BIG)
    if active then
        G.fill_rect(x, SY, BOX_W, SH, BLACK)
    else
        G.rect(x, SY, BOX_W, SH, BLACK)
        if sel == s then
            G.rect(x + 1, SY + 1, BOX_W - 2, SH - 2, BLACK)
            G.rect(x + 2, SY + 2, BOX_W - 4, SH - 4, BLACK)
        end
    end
    centered(name, x + BOX_W // 2, SY + 3, active and WHITE or BLACK, 3)
    if tuned[s] then   -- a tick mark under the box
        G.fill_rect(x + BOX_W // 2 - 8, SY + SH + 2, 16, 3, BLACK)
    end
end

local function draw_strings()
    if not strings() then
        G.set_font(F_BIG)
        centered("CHROMATIC: ANY NOTE", CX, SY + 8, BLACK, 2)
        return
    end
    for s = 1, 6 do draw_string(s) end
end

local function draw_footer()
    G.fill_rect(0, H - FOOT_H, W, FOOT_H, BLACK)
    G.set_font(F_SMALL)
    local help = "L/R STRING   UP/DN TUNING   +/- A4"
    G.text((W - G.text_width(help, 2)) // 2, H - FOOT_H + 6, help, WHITE, 2)
end

local function draw_scene()
    G.fill_rect(0, 0, W, H, WHITE)
    draw_header()
    draw_left()
    draw_note()
    draw_right()
    draw_scale()
    draw_strings()
    draw_needle()
    draw_footer()
end

-- ------------------------------------------------------------ the strips ---
-- Each region is a group of columns whose content is described by a string.
-- When the string changes the region is dirty, and it is sent whole: half a
-- number from before and half from after would be worse than a late one.
local REG = {}
local function region(x0, x1, sig) REG[#REG + 1] = { x0, x1, sig, false, nil } end

local full = true
local shown_nx, shown_style = 0, ""

local function needle_style() return state .. (in_tune and "T" or "") end

local function setup_regions()
    REG = {}
    region(LP_X0, LP_X1, function() return disp.freq .. "|" .. disp.level end)
    region(CX - NB_W // 2, CX + NB_W // 2,
           function() return state .. cur_midi .. tostring(in_tune) end)
    region(RP_X0, RP_X1, function() return disp.cents .. "|" .. disp.status end)
    local zone = fl(IN_TUNE * PXC + 0.5)
    region(CX - zone, CX + zone + 1, function() return tostring(in_tune and state ~= "idle") end)
    if strings() then
        for s = 1, 6 do
            region(box_x(s), box_x(s) + BOX_W, function()
                return tostring(state ~= "idle" and cur_string == s)
                       .. tostring(sel == s) .. tostring(tuned[s])
            end)
        end
    end
end

local BUDGET = 240             -- columns: ~34 ms of transfer, one frame

-- Grows [a, b) until no dirty region is cut in two.
local function expand(a, b)
    local changed = true
    while changed do
        changed = false
        for _, r in ipairs(REG) do
            if r[4] and r[1] < b and r[2] > a and (r[1] < a or r[2] > b) then
                a, b = min(a, r[1]), max(b, r[2])
                changed = true
            end
        end
    end
    return max(a, 0), min(b, W)
end

local function refresh()
    if full then
        draw_scene()
        if G.present() then
            full = false
            for _, r in ipairs(REG) do r[5] = r[3]() end
            shown_nx, shown_style = needle_x(), needle_style()
        end
        return
    end

    for _, r in ipairs(REG) do
        r[6] = r[3]()
        r[4] = (r[6] ~= r[5])
    end

    local nx, style = needle_x(), needle_style()
    local a, b
    if nx ~= shown_nx or style ~= shown_style then
        a = min(nx, shown_nx) - NH - 1
        b = max(nx, shown_nx) + NH + 2
        a, b = expand(a, b)
    end
    -- A dirty region that has waited three frames goes first, alone if it
    -- must: otherwise a needle that keeps moving would starve the numbers.
    for _, r in ipairs(REG) do
        if r[4] then
            r[7] = (r[7] or 0) + 1
            if r[7] > 3 and a and (max(b, r[2]) - min(a, r[1])) > BUDGET then
                a, b = expand(r[1], r[2])
                break
            end
        else
            r[7] = 0
        end
    end
    for _, r in ipairs(REG) do
        if r[4] and not (a and r[1] >= a and r[2] <= b) then
            local na, nb = expand(a and min(a, r[1]) or r[1], b and max(b, r[2]) or r[2])
            if not a or nb - na <= BUDGET then a, b = na, nb end
        end
    end
    if not a then return end      -- nothing changed: send nothing

    G.set_clip(a, 0, b - a, H)
    draw_scene()
    G.clear_clip()
    if G.present_area(a, 0, b - a, H) then
        for _, r in ipairs(REG) do
            if r[1] >= a and r[2] <= b then r[5] = r[6] end
        end
        if shown_nx - NH - 1 >= a and shown_nx + NH + 2 <= b
           and nx - NH - 1 >= a and nx + NH + 2 <= b then
            shown_nx, shown_style = nx, style
        end
    end
end

-- -------------------------------------------------------------- lifecycle --
-- ------------------------------------------------------------------ cover --
-- Five seconds of title, or until a key. The picture is examples/tuner/
-- cover.obm, which goes in apps/data/tuner/ on the card; without it a plain
-- title is drawn, so the app works anyway.
local COVER_MS = 5000
local cover, cover_until = nil, nil
local cover_shown = false

local function draw_cover()
    if cover then
        cover:draw(0, 0)
    else
        G.clear(WHITE)
        G.rect(8, 8, W - 16, H - 16, BLACK)
        G.rect(10, 10, W - 20, H - 20, BLACK)
        G.set_font(F_BIG)
        centered("GUITAR", CX, H // 2 - 70, BLACK, 5)
        centered("TUNER", CX, H // 2 + 4, BLACK, 5)
    end
end

local function relayout()
    tuned = {}
    sel = 0
    setup_regions()
    full = true
end

function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    CX = W // 2
    MX0, MX1 = 54, W - 54
    PXC = (MX1 - MX0) / 100
    BOX_X0 = (W - (6 * BOX_W + 5 * BOX_GAP)) // 2
    F_SMALL, F_BIG = G.system_font(0), G.system_font(2)
    orion.sys.set_fps(30)
    -- the microphone tables are garbage every frame: collect in small steps
    collectgarbage("incremental", 120, 300)

    tuning = orion.pref.get("tuning", 1)
    if tuning < 1 or tuning > #TUNINGS then tuning = 1 end
    a4 = orion.pref.get("a4", 440)
    if a4 < 415 or a4 > 466 then a4 = 440 end

    cover = G.image("data/cover.obm")       -- nil if missing: draw_cover copes
    cover_until = orion.sys.ms() + COVER_MS
end

-- The microphone starts after the cover: started earlier, its ring would
-- fill while nobody reads it and the first estimates would be stale.
local function start_tuner()
    if cover then cover:free(); cover = nil end
    cover_until = nil
    local ok, err = orion.mic.listen("internal", RATE)
    mic_ok = ok and true or false
    if not ok then
        mic_err = tostring(err)
        orion.sys.log("microphone: " .. mic_err)
    end
    last_ms = orion.sys.ms()
    snapshot(last_ms)
    relayout()
end

local function set_a4(v)
    if v < 415 then v = 415 elseif v > 466 then v = 466 end
    if v ~= a4 then a4 = v; orion.pref.set("a4", a4); full = true end
end

function update()
    if cover_until then
        for ev in orion.input.events() do
            if ev.kind == "down" then
                if ev.key == orion.K.ESC then orion.sys.exit(); return end
                cover_until = 0                   -- any other key skips it
            end
        end
        if not cover_shown then
            draw_cover()
            cover_shown = G.present()             -- false: panel busy, retry
        end
        if orion.sys.ms() >= cover_until then start_tuner() end
        return
    end

    for ev in orion.input.events() do
        if ev.kind == "down" then
            local k = ev.key
            if k == orion.K.ESC then
                orion.mic.listen_stop()
                orion.sys.exit()
                return
            elseif k == orion.K.UP or k == orion.K.DOWN then
                tuning = (tuning - 1 + ((k == orion.K.UP) and -1 or 1)) % #TUNINGS + 1
                orion.pref.set("tuning", tuning)
                cur_key, state = nil, "idle"
                relayout()
            elseif (k == orion.K.LEFT or k == orion.K.RIGHT) and strings() then
                -- AUTO, then the strings from the low E to the high E
                sel = (sel + ((k == orion.K.RIGHT) and 1 or -1)) % 7
                cur_key = nil
                full = true
            elseif ev.ch == "+" or ev.ch == "=" then set_a4(a4 + 1)
            elseif ev.ch == "-" or ev.ch == "_" then set_a4(a4 - 1)
            end
        end
    end

    local now = orion.sys.ms()
    listen(now)
    spring(now)
    snapshot(now)
    refresh()
end

function close()
    orion.mic.listen_stop()
end

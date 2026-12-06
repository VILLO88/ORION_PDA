-- video.lua: the video player, a system app.
-- category: other
-- name: Video
-- description: Plays the .bin and .av videos in /video
--
-- The list is the app; playback is the firmware's (orion.video.play). A
-- video goes from the card to the panel as frames already packed for its
-- SPI, with no framebuffer in between, so it cannot be drawn by a script:
-- play() holds everything until the file ends or ESC, then the app draws
-- again. While it plays: ESC (or MENU) stops, PLAY or ENTER pauses,
-- LEFT/RIGHT jump 10 seconds and UP/DOWN a minute, the
-- volume keys work.
--
-- Files come from the Companion: .bin is picture only, .av has the sound.
-- Needs API 0.7.0 (orion.video).

local G = orion.gfx
local V = orion.video
local BLACK, WHITE = orion.BLACK, orion.WHITE
local K = orion.K

local W, H = 536, 336
local TOP = 32
local DIR = "shared/video"
local ROW_H = 26
local LIST_Y = TOP + 40
local FOOT_Y = H - 24
local ROWS = (FOOT_Y - 8 - LIST_Y - 26) // ROW_H   -- one line left for the outcome

local files = {}
local sel, top = 1, 1
local outcome = nil                    -- the line under the list after a playback
local dirty = true

local function playable(name)
    local l = name:lower()
    return (l:sub(-4) == ".bin") or (l:sub(-3) == ".av")
end

local function scan()
    files = {}
    if not orion.fs.exists(DIR) then orion.fs.make_dir(DIR) end
    for e in orion.fs.list(DIR) do
        -- macOS leaves ._name and .DS_Store on the card
        if not e.is_dir and e.name:sub(1, 1) ~= "." and playable(e.name) then
            files[#files + 1] = e.name
        end
    end
    table.sort(files, function(a, b) return a:lower() < b:lower() end)
    if sel > #files then sel = math.max(1, #files) end
end

local function bold(x, y, s)
    G.text(x, y, s, BLACK, 2); G.text(x + 1, y, s, BLACK, 2)
end

local function fit(s, w)
    if G.text_width(s, 2) <= w then return s end
    while #s > 1 and G.text_width(s .. "...", 2) > w do s = s:sub(1, -2) end
    return s .. "..."
end

local function draw()
    G.clear(WHITE)
    G.set_font(G.system_font(2))
    bold(16, TOP + 8, "VIDEO")
    G.fill_rect(16, TOP + 28, W - 32, 1, BLACK)
    if not V then
        G.text(16, LIST_Y, "This app needs firmware API 0.7.0.", BLACK, 2)
    elseif #files == 0 then
        G.text(16, LIST_Y, "No .bin or .av in /video.", BLACK, 2)
        G.text(16, LIST_Y + ROW_H, "The Companion converts them.", BLACK, 2)
    else
        if sel < top then top = sel end
        if sel >= top + ROWS then top = sel - ROWS + 1 end
        for i = 0, ROWS - 1 do
            local n = top + i
            if n > #files then break end
            local y = LIST_Y + i * ROW_H
            local fg = BLACK
            if n == sel then
                G.fill_rect(12, y - 4, W - 24, ROW_H, BLACK)
                fg = WHITE
            end
            G.text(16, y, fit(files[n], W - 40), fg, 2)
        end
    end
    if outcome then G.text(16, FOOT_Y - 30, fit(outcome, W - 32), BLACK, 2) end
    G.fill_rect(0, FOOT_Y - 4, W, 1, BLACK)
    G.text(10, FOOT_Y, "ENTER play  <> 10s  ^v 1min  ESC back", BLACK, 2)
    G.present()
end

local function play(name)
    if not V.available() then
        orion.ui.notice("No video player on this system")
        return
    end
    local ok, why = V.play(DIR .. "/" .. name)
    if ok then
        local s = V.stats()
        -- frames per second, skipped frames and gaps: the whole diagnosis.
        -- Many skipped = the file asks more than the panel takes; gaps = the
        -- card does not keep up.
        local fps = (s.ms > 0) and (s.frames * 1000 / s.ms) or 0
        outcome = string.format("%d frames, %.1f fps", s.frames, fps)
        if s.skipped > 0 then outcome = outcome .. string.format(", %d skipped", s.skipped) end
        if s.gaps > 0 then outcome = outcome .. string.format(", %d gaps", s.gaps) end
    else
        outcome = "Not played: " .. (why or "?")
    end
end

function init()
    orion.sys.set_fps(10)
    orion.sys.status_bar(true)
    orion.sys.sleep_after(5000)
    scan()
end

function update()
    for ev in orion.input.events() do
        if ev.kind == "down" then
            if ev.key == K.ESC then
                orion.sys.exit()
                return
            elseif ev.key == K.UP and sel > 1 then
                sel = sel - 1; dirty = true
            elseif ev.key == K.DOWN and sel < #files then
                sel = sel + 1; dirty = true
            elseif ev.key == K.ENTER and V and #files > 0 then
                play(files[sel])
                dirty = true            -- the last frame is still on the panel
            end
        end
    end
    if dirty then dirty = false; draw() end
end

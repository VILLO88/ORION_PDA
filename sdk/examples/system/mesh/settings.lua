-- settings.lua: the Settings menu of the Mesh app, loaded from data/ when
-- it opens and dropped after (mesh.lua, settings_menu()).

return function(E)
local M, notice, SLEEP_S, sleep_index, apply_sleep = E.M, E.notice, E.SLEEP_S, E.sleep_index, E.apply_sleep
return function()
    local r = M.radio()
    local s = SLEEP_S[sleep_index()]
    local bt = (not r or r.bluetooth == nil) and "[?] Node Bluetooth" or (r.bluetooth and "[x] Node Bluetooth" or "[ ] Node Bluetooth")
    local opts = {
        (M.sound() and "[x]" or "[ ]") .. " Sound on message",
        "Sleep after: " .. ((s == 0) and "never" or (s .. " s")),
        bt,
        "Hop limit: " .. ((r and r.known) and tostring(r.hop) or "?"),
    }
    local i = orion.ui.choose("Settings", opts)
    if i == 1 then
        M.sound(not M.sound())
    elseif i == 2 then
        local o = {}
        for k, v in ipairs(SLEEP_S) do
            o[k] = ((k == sleep_index()) and "[x] " or "[ ] ") .. ((v == 0) and "never" or (v .. " s"))
        end
        local k = orion.ui.choose("Sleep after no key for", o)
        if k then orion.pref.set("sleep", k); apply_sleep() end
    elseif i == 3 then
        -- the node saves and reboots by itself (~10 s of "connecting")
        if M.state() ~= "ready" then notice("Turn the radio on first")
        elseif not r or r.bluetooth == nil then notice("Node settings not read yet")
        elseif not M.set_bluetooth(not r.bluetooth) then notice("Could not send")
        else notice(r.bluetooth and "Node BT off, restarting" or "Node BT on, restarting") end
    elseif i == 4 then
        if M.state() ~= "ready" then notice("Turn the radio on first")
        elseif not r or not r.known then notice("Node settings not read yet")
        else
            local o = {}
            for h = 1, 7 do o[h] = ((h == r.hop) and "[x] " or "[ ] ") .. h .. ((h == 3) and "  (default)" or "") end
            local h = orion.ui.choose("Hop limit: times our packets repeat", o)
            if h and h ~= r.hop then
                notice(M.set_hop(h) and ("Hop limit " .. h .. " sent") or "Could not send")
            end
        end
    end
end
end

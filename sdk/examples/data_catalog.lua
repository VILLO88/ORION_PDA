-- data_catalog.lua: a small Psion-inspired offline database.
-- category: office
-- name: Data catalog
-- description: A small offline database
--
-- Copy this one Lua file to apps/ on the card. Records are stored in the
-- app's private data/records.tsv file; no extra libraries are required.
-- Keys: UP/DOWN browse, ENTER view, SAVE new, SEARCH find, PLAY edit,
-- MENU menu, DEL delete, ESC clear search / exit.
-- (In the emulator MENU, SAVE, SEARCH and PLAY are F1, F2, F3 and F4.)

local W, H = 536, 336
local BLACK, WHITE = orion.BLACK, orion.WHITE
local DATA_PATH = "data/records.tsv"
local records, visible = {}, {}
local custom_fields = {}
local MAX_CUSTOM_FIELDS = 3
local selected = 1
local record_view = false
local search_query = ""
local sort_mode = "name"
local status_line = ""
local dirty = true

-- The dialog is drawn over the app's screen, so every dialog forces a
-- redraw; otherwise its picture stays after an early return.
local function dialog(call, ...)
    dirty = true
    return call(...)
end

local function text(value)
    return tostring(value or "")
end

local function trim(value)
    return value:match("^%s*(.-)%s*$")
end

local function fit(value, length)
    value = text(value)
    if #value <= length then return value end
    if length <= 3 then return value:sub(1, length) end
    return value:sub(1, length - 3) .. "..."
end

local function encode(value)
    return (text(value)
        :gsub("%%", function() return "%25" end)
        :gsub("\t", function() return "%09" end)
        :gsub("\r", function() return "%0D" end)
        :gsub("\n", function() return "%0A" end))
end

local function decode(value)
    return (value:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function split_fields(line)
    local fields = {}
    if line == "" then return fields end
    for field in (line .. "\t"):gmatch("(.-)\t") do
        fields[#fields + 1] = decode(field)
    end
    return fields
end

local function display_date(value)
    local year, month, day = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if year then return day .. "/" .. month .. "/" .. year end
    return value
end

local function valid_uk_date(value)
    local day, month, year = value:match("^(%d%d)/(%d%d)/(%d%d%d%d)$")
    day, month, year = tonumber(day), tonumber(month), tonumber(year)
    if not day or not month or not year or month < 1 or month > 12 then return false end
    local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if month == 2 and (year % 400 == 0 or (year % 4 == 0 and year % 100 ~= 0)) then
        days[2] = 29
    end
    return day >= 1 and day <= days[month]
end

local function split_record(line)
    local fields = split_fields(line)
    if #fields < 7 then return nil end
    local custom = {}
    for i = 8, #fields do custom[#custom + 1] = fields[i] end
    for i = #custom + 1, #custom_fields do custom[i] = "" end
    return {
        id = fields[1],
        name = fields[2],
        kind = fields[3],
        location = fields[4],
        quantity = tonumber(fields[5]) or 0,
        added = display_date(fields[6]),
        notes = fields[7],
        custom = custom
    }
end

local function save_records()
    local lines = {
        "ORION-DATA\t2",
        table.concat((function()
            local values = {}
            for i, field in ipairs(custom_fields) do values[i] = encode(field) end
            return values
        end)(), "\t")
    }
    for _, record in ipairs(records) do
        local values = {
            encode(record.id), encode(record.name), encode(record.kind),
            encode(record.location), encode(record.quantity),
            encode(record.added), encode(record.notes)
        }
        record.custom = record.custom or {}
        for i = 1, #custom_fields do
            values[#values + 1] = encode(record.custom[i])
        end
        lines[#lines + 1] = table.concat(values, "\t")
    end
    local ok, why = orion.fs.write_all(DATA_PATH, table.concat(lines, "\n") .. "\n")
    if ok then
        status_line = "SAVED TO CARD"
    else
        status_line = "SAVE FAILED"
        orion.sys.log("database save failed: " .. text(why))
    end
    dirty = true
end

local function csv_value(value)
    value = text(value)
    if value:find('[,"\r\n]') then
        return '"' .. value:gsub('"', '""') .. '"'
    end
    return value
end

local function export_csv()
    local name = dialog(orion.ui.ask_text, "CSV filename (without extension)", "data_catalog")
    if name == nil then
        status_line = "EXPORT CANCELLED"
        dirty = true
        return
    end
    name = trim(name)
    if not name:match("^[%w_-]+$") then
        dialog(orion.ui.notice, "Use only letters, numbers, _ or -")
        return
    end

    local path = "shared/" .. name .. ".csv"
    if orion.fs.exists(path) and not dialog(orion.ui.confirm, "Replace " .. name .. ".csv?") then
        status_line = "EXPORT CANCELLED"
        dirty = true
        return
    end

    local columns = { "ID", "Name", "Type", "Location", "Quantity", "Added", "Notes" }
    for _, field in ipairs(custom_fields) do columns[#columns + 1] = field end
    local lines = { table.concat((function()
        local escaped = {}
        for i, column in ipairs(columns) do escaped[i] = csv_value(column) end
        return escaped
    end)(), ",") }

    for _, record in ipairs(records) do
        local row = {
            record.id, record.name, record.kind, record.location,
            record.quantity, record.added, record.notes
        }
        for i = 1, #custom_fields do row[#row + 1] = record.custom[i] end
        for i, value in ipairs(row) do row[i] = csv_value(value) end
        lines[#lines + 1] = table.concat(row, ",")
    end

    local ok, why = orion.fs.write_all(path, table.concat(lines, "\r\n") .. "\r\n")
    if ok then
        status_line = "EXPORTED TO " .. name .. ".csv"
    else
        status_line = "EXPORT FAILED"
        orion.sys.log("CSV export failed: " .. text(why))
    end
    dirty = true
end

local function today()
    local year, month, day = orion.sys.date_time()
    return string.format("%02d/%02d/%04d", day, month, year)
end

local function load_records()
    local contents = orion.fs.read_all(DATA_PATH)
    if contents ~= nil then
        local lines = {}
        for line in (contents .. "\n"):gmatch("([^\n]*)\n") do
            lines[#lines + 1] = line:gsub("\r$", "")
        end
        local row_start = 2
        custom_fields = {}
        if lines[1] == "ORION-DATA\t2" then
            custom_fields = split_fields(lines[2] or "")
            row_start = 3
        end
        for i = row_start, #lines do
            local line = lines[i]
            if line ~= "" then
                local record = split_record(line)
                if record then records[#records + 1] = record end
            end
        end
        status_line = #records == 0 and "EMPTY DATABASE" or "READY"
    else
        records = {}
        save_records()
        status_line = "EMPTY DATABASE"
    end
end

local function matches(record, query)
    if query == "" then return true end
    query = query:lower()
    if record.name:lower():find(query, 1, true) ~= nil
        or record.kind:lower():find(query, 1, true) ~= nil
        or record.location:lower():find(query, 1, true) ~= nil
        or record.notes:lower():find(query, 1, true) ~= nil then return true end
    for _, value in ipairs(record.custom or {}) do
        if value:lower():find(query, 1, true) ~= nil then return true end
    end
    return false
end

local function refresh_view()
    visible = {}
    for _, record in ipairs(records) do
        if matches(record, search_query) then
            visible[#visible + 1] = record
        end
    end
    table.sort(visible, function(a, b)
        local custom_index = tonumber(sort_mode:match("^custom:(%d+)$"))
        if custom_index then
            local av = text(a.custom[custom_index]):lower()
            local bv = text(b.custom[custom_index]):lower()
            if av == bv then return a.id < b.id end
            return av < bv
        end
        if sort_mode == "location" then
            local av, bv = a.location:lower(), b.location:lower()
            if av == bv then return a.name:lower() < b.name:lower() end
            return av < bv
        elseif sort_mode == "id" then
            return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
        end
        return a.name:lower() < b.name:lower()
    end)
    selected = math.max(1, math.min(selected, math.max(1, #visible)))
    dirty = true
end

local function selected_record()
    return visible[selected]
end

local function next_id()
    local highest = 0
    for _, record in ipairs(records) do
        highest = math.max(highest, tonumber(record.id) or 0)
    end
    return string.format("%02d", highest + 1)
end

local function prompt_record(existing)
    local function cancel_entry()
        status_line = existing and "EDIT CANCELLED" or "NEW RECORD CANCELLED"
        dirty = true
    end

    local name = dialog(orion.ui.ask_text, "Item name", existing and existing.name or "")
    if name == nil then cancel_entry(); return end
    name = trim(name)
    if name == "" then
        dialog(orion.ui.notice, "Name cannot be empty")
        return
    end

    local kind = dialog(orion.ui.ask_text, "Type / category", existing and existing.kind or "")
    if kind == nil then cancel_entry(); return end
    local location = dialog(orion.ui.ask_text, "Location", existing and existing.location or "")
    if location == nil then cancel_entry(); return end
    local quantity_text = dialog(orion.ui.ask_text, "Quantity", text(existing and existing.quantity or 1))
    if quantity_text == nil then cancel_entry(); return end
    local quantity = tonumber(quantity_text)
    if not quantity or quantity < 0 or quantity % 1 ~= 0 then
        dialog(orion.ui.notice, "Enter a whole number")
        return
    end
    local added = dialog(orion.ui.ask_text, "Added (DD/MM/YYYY)", existing and existing.added or today())
    if added == nil then cancel_entry(); return end
    added = trim(added)
    if not valid_uk_date(added) then
        dialog(orion.ui.notice, "Use DD/MM/YYYY")
        return
    end
    local notes = dialog(orion.ui.ask_text, "Notes", existing and existing.notes or "")
    if notes == nil then cancel_entry(); return end
    local custom = {}
    for i, field in ipairs(custom_fields) do
        custom[i] = dialog(orion.ui.ask_text, field, existing and existing.custom[i] or "")
        if custom[i] == nil then cancel_entry(); return end
    end

    if existing then
        existing.name = name
        existing.kind = trim(kind)
        existing.location = trim(location)
        existing.quantity = quantity
        existing.added = added
        existing.notes = notes
        existing.custom = custom
    else
        records[#records + 1] = {
            id = next_id(), name = name, kind = trim(kind),
            location = trim(location), quantity = quantity,
            added = added, notes = notes, custom = custom
        }
    end
    save_records()
    refresh_view()
end

local function add_record()
    prompt_record(nil)
end

local function edit_selected()
    local record = selected_record()
    if record then
        prompt_record(record)
    else
        status_line = "NO RECORD TO EDIT"
        dirty = true
    end
end

local function delete_selected()
    local record = selected_record()
    if not record then return end
    if not dialog(orion.ui.confirm, "Delete " .. record.name .. "?") then return end
    for i, item in ipairs(records) do
        if item.id == record.id then
            table.remove(records, i)
            break
        end
    end
    save_records()
    refresh_view()
end

local function find_records()
    local query = dialog(orion.ui.ask_text, "Find in name, type, location, notes", search_query)
    if query == nil then
        status_line = "FIND CANCELLED"
        dirty = true
        return
    end
    search_query = trim(query)
    selected = 1
    status_line = search_query == "" and "SHOWING ALL RECORDS" or ("FIND: " .. search_query)
    refresh_view()
end

local function sort_label()
    local custom_index = tonumber(sort_mode:match("^custom:(%d+)$"))
    if custom_index then return text(custom_fields[custom_index]):upper() end
    return sort_mode:upper()
end

local function cycle_sort()
    local modes = { "name", "location", "id" }
    for i = 1, #custom_fields do modes[#modes + 1] = "custom:" .. i end
    local current = 0
    for i, mode in ipairs(modes) do
        if mode == sort_mode then current = i; break end
    end
    sort_mode = modes[current % #modes + 1]
    status_line = "SORT: " .. sort_label()
    refresh_view()
end

local function manage_fields()
    local choices = { "Add custom field" }
    local actions = { { kind = "add" } }
    for i, field in ipairs(custom_fields) do
        choices[#choices + 1] = "Rename: " .. field
        actions[#actions + 1] = { kind = "rename", index = i }
        choices[#choices + 1] = "Remove: " .. field
        actions[#actions + 1] = { kind = "remove", index = i }
    end
    local choice = dialog(orion.ui.choose, "MANAGE FIELDS", choices)
    local action = actions[choice or 0]
    if not action then
        status_line = "FIELD MENU CANCELLED"
        dirty = true
        return
    end

    if action.kind == "add" then
        if #custom_fields >= MAX_CUSTOM_FIELDS then
            dialog(orion.ui.notice, "Maximum 3 custom fields")
            return
        end
        local name = dialog(orion.ui.ask_text, "New field name", "")
        if name == nil then status_line = "FIELD ADD CANCELLED"; dirty = true; return end
        name = trim(name)
        if name == "" then dialog(orion.ui.notice, "Field name cannot be empty"); return end
        for _, reserved in ipairs({ "name", "type", "location", "quantity", "added", "notes" }) do
            if name:lower() == reserved then
                dialog(orion.ui.notice, "That field name is already in use")
                return
            end
        end
        for _, field in ipairs(custom_fields) do
            if field:lower() == name:lower() then
                dialog(orion.ui.notice, "Field already exists")
                return
            end
        end
        custom_fields[#custom_fields + 1] = name
        for _, record in ipairs(records) do record.custom[#custom_fields] = "" end
        status_line = "FIELD ADDED"
    elseif action.kind == "rename" then
        local old_name = custom_fields[action.index]
        local name = dialog(orion.ui.ask_text, "Rename field", old_name)
        if name == nil then status_line = "RENAME CANCELLED"; dirty = true; return end
        name = trim(name)
        if name == "" then dialog(orion.ui.notice, "Field name cannot be empty"); return end
        for i, field in ipairs(custom_fields) do
            if i ~= action.index and field:lower() == name:lower() then
                dialog(orion.ui.notice, "Field already exists")
                return
            end
        end
        custom_fields[action.index] = name
        status_line = "FIELD RENAMED"
    else
        local old_name = custom_fields[action.index]
        if not dialog(orion.ui.confirm, "Remove field " .. old_name .. "? Values are deleted." ) then
            status_line = "FIELD REMOVE CANCELLED"
            dirty = true
            return
        end
        table.remove(custom_fields, action.index)
        for _, record in ipairs(records) do table.remove(record.custom, action.index) end
        local removed_sort = "custom:" .. action.index
        if sort_mode == removed_sort then sort_mode = "name"
        elseif tonumber(sort_mode:match("^custom:(%d+)$")) and
               tonumber(sort_mode:match("^custom:(%d+)$")) > action.index then
            sort_mode = "custom:" .. (tonumber(sort_mode:match("^custom:(%d+)$")) - 1)
        end
        status_line = "FIELD REMOVED"
    end
    save_records()
    refresh_view()
end

local function menu()
    local choice = dialog(orion.ui.choose, "ORION DATA", {
        "New record", "Edit selected", "Find records", "Clear search",
        "Sort by: " .. sort_label(), "Manage fields", "Delete selected",
        "Export CSV (all records)", "About", "Exit app"
    })
    if choice == nil then
        status_line = "MENU CANCELLED"
        dirty = true
    end
    if choice == 1 then add_record()
    elseif choice == 2 then edit_selected()
    elseif choice == 3 then find_records()
    elseif choice == 4 then
        search_query = ""
        status_line = "SHOWING ALL RECORDS"
        refresh_view()
    elseif choice == 5 then cycle_sort()
    elseif choice == 6 then manage_fields()
    elseif choice == 7 then delete_selected()
    elseif choice == 8 then export_csv()
    elseif choice == 9 then dialog(orion.ui.notice, "ORION DATA  /  SAVED ON CARD")
    elseif choice == 10 then orion.sys.exit() end
end

local function draw_header()
    local year, month, day, hour, minute = orion.sys.date_time()
    local battery = orion.sys.battery()
    local battery_text = battery >= 0 and string.format("BATT %d%%", battery) or "BATT --"
    if orion.sys.is_charging() then battery_text = battery_text .. "+" end
    orion.gfx.fill_rect(0, 0, W, 29, BLACK)
    orion.gfx.text(14, 6, "DATA", WHITE, 2)
    orion.gfx.text(78, 10, "LOCAL DB", WHITE, 1)
    orion.gfx.text(170, 10,
        string.format("%02d:%02d %02d/%02d/%04d", hour, minute, day, month, year), WHITE, 1)
    orion.gfx.text(385, 10, string.format("%02d RECORDS", #records), WHITE, 1)
    orion.gfx.text(470, 10, battery_text, WHITE, 1)
end

local function draw_list()
    orion.gfx.rect(10, 62, 316, 225, BLACK)
    orion.gfx.fill_rect(11, 63, 314, 23, BLACK)
    local columns = {}
    for i, field in ipairs(custom_fields) do
        columns[#columns + 1] = { label = field, custom_index = i }
    end
    local fallback = { { label = "LOCATION", key = "location" }, { label = "QTY", key = "quantity" } }
    local fallback_index = 1
    while #columns < 3 and fallback_index <= #fallback do
        columns[#columns + 1] = fallback[fallback_index]
        fallback_index = fallback_index + 1
    end

    local function column_value(record, column)
        if column.custom_index then return record.custom[column.custom_index] end
        return record[column.key]
    end

    orion.gfx.text(19, 68, "ID", WHITE, 1)
    orion.gfx.text(49, 68, "NAME", WHITE, 1)
    for i, column in ipairs(columns) do
        orion.gfx.text(132 + (i - 1) * 64, 68, fit(column.label, 10), WHITE, 1)
    end

    local first = math.max(1, math.min(selected - 2, math.max(1, #visible - 5)))
    for row = 0, 5 do
        local index = first + row
        local record = visible[index]
        if record then
            local y = 87 + row * 27
            if index == selected then
                orion.gfx.fill_rect(12, y, 312, 27, BLACK)
                orion.gfx.text(19, y + 7, fit(record.id, 3), WHITE, 1)
                orion.gfx.text(49, y + 7, fit(record.name, 13), WHITE, 1)
                for i, column in ipairs(columns) do
                    orion.gfx.text(132 + (i - 1) * 64, y + 7,
                        fit(column_value(record, column), 10), WHITE, 1)
                end
            else
                orion.gfx.text(19, y + 7, fit(record.id, 3), BLACK, 1)
                orion.gfx.text(49, y + 7, fit(record.name, 13), BLACK, 1)
                for i, column in ipairs(columns) do
                    orion.gfx.text(132 + (i - 1) * 64, y + 7,
                        fit(column_value(record, column), 10), BLACK, 1)
                end
            end
        end
    end
    orion.gfx.line(12, 251, 324, 251, BLACK)
    orion.gfx.text(19, 259, "UP/DOWN MOVE  ENTER OPEN", BLACK, 1)
end

local function draw_detail(record)
    orion.gfx.rect(336, 62, 190, 225, BLACK)
    orion.gfx.fill_rect(337, 63, 188, 23, BLACK)
    if not record then
        orion.gfx.text(346, 68, "NO MATCH", WHITE, 1)
        orion.gfx.text(346, 105,
            #records == 0 and "No records. SAVE adds one." or "No records found.", BLACK, 1)
        return
    end
    orion.gfx.text(346, 68, "RECORD " .. fit(record.id, 4), WHITE, 1)
    orion.gfx.text(346, 94, fit(record.name, 28), BLACK, 1)
    orion.gfx.line(346, 117, 516, 117, BLACK)
    local labels = { "TYPE", "LOCATION", "QUANTITY", "ADDED", "NOTES" }
    local values = { record.kind, record.location, text(record.quantity), record.added, record.notes }
    for i, field in ipairs(custom_fields) do
        labels[#labels + 1] = field
        values[#values + 1] = record.custom[i]
    end
    for i = 1, math.min(#labels, 8) do
        local y = 124 + (i - 1) * 19
        orion.gfx.text(346, y, fit(labels[i], 9), BLACK, 1)
        orion.gfx.text(404, y, fit(values[i], 19), BLACK, 1)
    end
end

local function draw_record_view(record)
    orion.gfx.clear(WHITE)
    orion.gfx.fill_rect(0, 0, W, 36, BLACK)
    orion.gfx.text(14, 8, "RECORD " .. fit(record.id, 4), WHITE, 2)
    orion.gfx.text(400, 12, "READ ONLY", WHITE, 1)

    orion.gfx.text(18, 50, fit(record.name, 38), BLACK, 2)
    orion.gfx.line(18, 82, W - 18, 82, BLACK)

    local labels = { "TYPE", "LOCATION", "QUANTITY", "ADDED" }
    local values = { record.kind, record.location, text(record.quantity), record.added }
    for i, field in ipairs(custom_fields) do
        labels[#labels + 1] = field
        values[#values + 1] = record.custom[i]
    end

    for i = 1, #labels do
        local x, y
        if i <= 4 then
            x, y = 18, 96 + (i - 1) * 27
        else
            x, y = 278, 96 + (i - 5) * 27
        end
        orion.gfx.text(x, y, fit(labels[i]:upper(), 10), BLACK, 1)
        orion.gfx.text(x + 78, y, fit(values[i], 20), BLACK, 1)
    end

    orion.gfx.text(18, 220, "NOTES", BLACK, 1)
    local notes = trim(record.notes)
    if notes == "" then notes = "-" end
    orion.gfx.text(18, 241, fit(notes, 82), BLACK, 1)
    if #notes > 82 then orion.gfx.text(18, 258, fit(notes:sub(83), 82), BLACK, 1) end

    orion.gfx.fill_rect(0, 294, W, 42, BLACK)
    orion.gfx.text(12, 300, "ENTER / ESC BACK", WHITE, 1)
    orion.gfx.text(184, 300, "PLAY EDIT", WHITE, 1)
    orion.gfx.text(290, 300, "MENU", WHITE, 1)
    orion.gfx.line(12, 318, 524, 318, WHITE)
    orion.gfx.text(12, 322,
        string.format("RECORD %s  /  %d OF %d", record.id, selected, #visible), WHITE, 1)
    orion.gfx.present()
    dirty = false
end

local function draw()
    if record_view then
        local record = selected_record()
        if record then draw_record_view(record) else record_view = false end
        if record_view then return end
    end
    orion.gfx.clear(WHITE)
    draw_header()
    orion.gfx.fill_rect(0, 29, W, 25, WHITE)
    orion.gfx.text(14, 34, "VIEW: RECORDS", BLACK, 1)
    orion.gfx.text(112, 34, "SORT: " .. fit(sort_label(), 10), BLACK, 1)
    local filter_label = search_query == "" and "FILTER: ALL" or ("FILTER: " .. fit(search_query, 30))
    orion.gfx.text(200, 34, filter_label, BLACK, 1)
    orion.gfx.text(477, 34, string.format("%d/%d", selected, #visible), BLACK, 1)
    orion.gfx.line(0, 54, W, 54, BLACK)
    draw_list()
    draw_detail(selected_record())
    orion.gfx.fill_rect(0, 294, W, 42, BLACK)
    orion.gfx.text(12, 300, "MENU", WHITE, 1)
    orion.gfx.text(60, 300, "SAVE NEW", WHITE, 1)
    orion.gfx.text(130, 300, "SEARCH FIND", WHITE, 1)
    orion.gfx.text(220, 300, "PLAY EDIT", WHITE, 1)
    orion.gfx.text(300, 300, "ESC EXIT", WHITE, 1)
    orion.gfx.text(400, 300, string.format("%d RECORDS", #records), WHITE, 1)
    orion.gfx.line(12, 318, 524, 318, WHITE)
    local footer = status_line ~= "" and status_line or "LOCAL DATABASE / SAVED ON CARD"
    orion.gfx.text(12, 322, fit(footer, 70), WHITE, 1)
    orion.gfx.present()
    dirty = false
end

function init()
    orion.gfx.set_font(orion.gfx.system_font(2))
    load_records()
    refresh_view()
end

function update()
    for event in orion.input.events() do
        if event.kind == "down" then
            if record_view then
                if event.key == orion.K.ENTER or event.key == orion.K.ESC then
                    record_view = false
                    dirty = true
                elseif event.key == orion.K.PLAY then
                    record_view = false
                    edit_selected()
                    dirty = true
                elseif event.key == orion.K.MENU then
                    menu()
                    dirty = true
                end
            elseif event.key == orion.K.UP and selected > 1 then
                selected = selected - 1
                dirty = true
            elseif event.key == orion.K.DOWN and selected < #visible then
                selected = selected + 1
                dirty = true
            elseif event.key == orion.K.ENTER then
                if selected_record() then
                    record_view = true
                else
                    status_line = "NO RECORD TO VIEW"
                end
                dirty = true
            elseif event.key == orion.K.PLAY then
                edit_selected()
            elseif event.key == orion.K.SAVE then
                add_record()
            elseif event.key == orion.K.SEARCH then
                find_records()
            elseif event.key == orion.K.MENU then
                menu()
            elseif event.key == orion.K.DEL or event.key == orion.K.BACK then
                delete_selected()
            elseif event.key == orion.K.ESC then
                if search_query ~= "" then
                    search_query = ""
                    selected = 1
                    status_line = "SHOWING ALL RECORDS"
                    refresh_view()
                else
                    orion.sys.exit()
                    return
                end
            end
        end
    end

    if dirty then draw() end
end

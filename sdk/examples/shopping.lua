-- shopping.lua: a shopping list, grouped by aisle.
-- category: office
-- name: Shopping
-- description: Shopping list by aisle
--
-- Keys: type to add an item ("2 milk" adds two), UP/DOWN to move, ENTER puts
-- it in the cart (or takes it out), LEFT/RIGHT change the quantity, DEL or
-- BACK removes it, MENU for the rest: change the aisle, rename, add again
-- something bought before, finish the shopping. ESC quits.
--
-- The aisle is guessed from the name, in English and Italian ("latte" and
-- "milk" both go to Dairy). When the guess is wrong and you change it, the
-- list remembers your choice for that item. Everything you buy is counted,
-- and "Bought before" offers the most frequent items first.
--
-- Files: data/list.tsv (the list) and data/known.tsv (what was bought, how
-- many times, in which aisle), one tab-separated record per line.

local G = orion.gfx
local BLACK, WHITE = orion.BLACK, orion.WHITE
local F_SMALL, F_BIG

local AISLES = { "Fruit & veg", "Bakery", "Dairy & eggs", "Meat & fish",
                 "Pantry", "Frozen", "Drinks", "Household", "Other" }
local OTHER = #AISLES

-- Word starts that point to an aisle. Matched at the start of a word, so
-- "tea" does not catch "steak". Frozen is checked first: "ice cream" is not
-- dairy.
local GUESS = {
    { 6, "frozen", "surgel", "gelat", "ice cream", "ghiacci" },
    { 1, "appl", "mel", "banan", "orang", "aranc", "lemon", "limon", "tomat",
         "pomodor", "salad", "insalat", "lettuc", "lattug", "potat", "patat",
         "onion", "cipoll", "carrot", "carot", "zucchin", "garlic", "aglio",
         "pear", "pere", "grape", "uva", "berr", "fragol", "peach", "pesch",
         "fruit", "frutt", "verdur", "vegetab", "spinac", "pepper", "peperon",
         "basil", "prezzem", "avocad", "kiwi", "melon", "anguri" },
    { 2, "bread", "pane", "panin", "brioch", "cornett", "croissant", "biscott",
         "cookie", "cake", "torta", "grissin", "cracker", "focacc", "piadin" },
    { 3, "milk", "latte", "chees", "formagg", "yogurt", "yoghurt", "butter",
         "burro", "cream", "panna", "egg", "uova", "uovo", "mozzarell",
         "parmigian", "grana", "ricott", "mascarpon", "stracchin" },
    { 4, "chicken", "pollo", "beef", "manzo", "pork", "maial", "ham",
         "prosciutt", "salam", "fish", "pesce", "tuna", "tonno", "salmon",
         "salmon", "sausag", "salsicc", "meat", "carne", "bacon", "pancett",
         "turkey", "tacchin", "mortadell", "bresaol", "speck", "gamber" },
    { 7, "water", "acqua", "juice", "succo", "beer", "birra", "wine", "vino",
         "soda", "cola", "aranciat", "spritz", "tonic" },
    { 8, "soap", "sapon", "deterg", "detersiv", "paper", "carta", "toilet",
         "shampoo", "toothpast", "dentifric", "spong", "spugn", "bag",
         "sacchett", "bleach", "candeggin", "batter", "tissue", "fazzolett",
         "foil", "alluminio", "pellicol", "ammorbid" },
    { 5, "pasta", "spaghett", "penne", "rice", "riso", "flour", "farina",
         "sugar", "zucchero", "salt", "sale", "oil", "olio", "vinegar", "aceto",
         "coffee", "caff", "tea", "tè", "honey", "miele", "jam", "marmellat",
         "sauce", "sugo", "passat", "bean", "fagiol", "ceci", "lenticch",
         "cereal", "muesli", "spice", "pepe", "nutella", "cioccolat",
         "chocolat", "legum", "brodo", "stock" },
}

local LIST, KNOWN = "data/list.tsv", "data/known.tsv"
local W, H
local HEAD_H, FOOT_H = 28, 26
local ROW_H, SEC_H = 28, 22
local AREA_Y0, AREA_Y1

local items = {}               -- { name, qty, aisle, cart }
local known = {}               -- lower-case name -> { name, aisle, count }
local sel = 1                  -- index into the rows that are items
local scroll = 0               -- pixels the list is scrolled by
local dirty = true

-- ------------------------------------------------------------------ files --
local function split(line)
    local f = {}
    for v in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
    return f
end

local function load_all()
    items, known = {}, {}
    local s = orion.fs.read_all(LIST)
    if s then
        for line in s:gmatch("[^\r\n]+") do
            local f = split(line)
            if #f >= 4 and f[4] ~= "" then
                items[#items + 1] = { name = f[4], qty = tonumber(f[1]) or 1,
                                      aisle = tonumber(f[2]) or OTHER, cart = f[3] == "1" }
            end
        end
    end
    s = orion.fs.read_all(KNOWN)
    if s then
        for line in s:gmatch("[^\r\n]+") do
            local f = split(line)
            if #f >= 3 and f[3] ~= "" then
                known[f[3]:lower()] = { name = f[3], count = tonumber(f[1]) or 1,
                                        aisle = tonumber(f[2]) or OTHER }
            end
        end
    end
end

local function save_list()
    local out = {}
    for i, it in ipairs(items) do
        out[i] = it.qty .. "\t" .. it.aisle .. "\t" .. (it.cart and "1" or "0") .. "\t" .. it.name
    end
    local ok, err = orion.fs.write_all(LIST, table.concat(out, "\n") .. "\n")
    if not ok then orion.ui.notice("NOT SAVED: " .. tostring(err)) end
end

-- At most 200 items remembered, the most bought ones.
local function save_known()
    local arr = {}
    for _, k in pairs(known) do arr[#arr + 1] = k end
    table.sort(arr, function(a, b) return a.count > b.count end)
    local out = {}
    for i = 1, math.min(#arr, 200) do
        local k = arr[i]
        out[i] = k.count .. "\t" .. k.aisle .. "\t" .. k.name
    end
    orion.fs.write_all(KNOWN, table.concat(out, "\n") .. "\n")
end

local function guess(name)
    local k = known[name:lower()]
    if k then return k.aisle end
    local low = " " .. name:lower()
    for _, g in ipairs(GUESS) do
        for j = 2, #g do
            if low:find("%f[%w]" .. g[j]) or low:find(" " .. g[j], 1, true) then return g[1] end
        end
    end
    return OTHER
end

-- --------------------------------------------------------------- the rows --
-- The screen is a list of rows: an aisle title, then its items; the items in
-- the cart at the end, under IN CART. Rebuilt after every change.
local rows = {}                -- { kind = "sec"|"item", text, index, y, h }
local item_rows = {}           -- positions in rows of the item rows, in order

local function build()
    rows, item_rows = {}, {}
    local y = 0
    local function sec(t) rows[#rows + 1] = { kind = "sec", text = t, y = y, h = SEC_H }; y = y + SEC_H end
    local function item(i)
        rows[#rows + 1] = { kind = "item", index = i, y = y, h = ROW_H }
        item_rows[#item_rows + 1] = #rows
        y = y + ROW_H
    end
    for a = 1, #AISLES do
        local first = true
        for i, it in ipairs(items) do
            if it.aisle == a and not it.cart then
                if first then sec(AISLES[a]); first = false end
                item(i)
            end
        end
    end
    local first = true
    for i, it in ipairs(items) do
        if it.cart then
            if first then sec("IN CART"); first = false end
            item(i)
        end
    end
    return y
end

local function counts()
    local left, cart = 0, 0
    for _, it in ipairs(items) do if it.cart then cart = cart + 1 else left = left + 1 end end
    return left, cart
end

local function sel_item()
    local r = rows[item_rows[sel] or 0]
    return r and r.index
end

-- Keeps the selected row on screen, and its aisle title too when possible.
local function follow()
    if sel > #item_rows then sel = #item_rows end
    if sel < 1 then sel = 1 end
    local r = rows[item_rows[sel] or 0]
    if not r then scroll = 0; return end
    local view = AREA_Y1 - AREA_Y0
    local top = r.y
    local prev = rows[item_rows[sel] - 1]
    if prev and prev.kind == "sec" then top = prev.y end
    if top < scroll then scroll = top end
    if r.y + r.h > scroll + view then scroll = r.y + r.h - view end
    if scroll < 0 then scroll = 0 end
end

-- Puts the selection back on item i after the rows moved.
local function select_item(i)
    for k, ri in ipairs(item_rows) do
        if rows[ri].index == i then sel = k; return end
    end
end

-- ------------------------------------------------------------------- draw --
local function draw()
    local total_h = build()
    follow()
    G.clear(WHITE)

    G.set_clip(0, AREA_Y0, W, AREA_Y1 - AREA_Y0)
    local cur = item_rows[sel]
    for k, r in ipairs(rows) do
        local y = AREA_Y0 + r.y - scroll
        if y + r.h > AREA_Y0 and y < AREA_Y1 then
            if r.kind == "sec" then
                -- the aisle: a black label and a rule to the edge
                G.set_font(F_SMALL)
                local t = r.text:upper()
                local tw = G.text_width(t, 2) + 12
                G.fill_rect(8, y + 2, tw, r.h - 3, BLACK)
                G.text(14, y + 5, t, WHITE, 2)
                G.fill_rect(8 + tw, y + r.h - 3, W - 20 - tw, 2, BLACK)
            else
                local it = items[r.index]
                local on = (k == cur)
                local fg = on and WHITE or BLACK
                if on then G.fill_rect(0, y, W, r.h, BLACK) end
                G.set_font(F_BIG)
                local qs = it.qty > 1 and (it.qty .. "x") or ""
                G.text(46 - G.text_width(qs, 2), y + 2, qs, fg, 2)
                local name = it.name
                local max = (W - 70) // 12
                if #name > max then name = name:sub(1, max - 3) .. "..." end
                G.text(56, y + 2, name, fg, 2)
                if it.cart then
                    G.fill_rect(54, y + 13, G.text_width(name, 2) + 4, 2, fg)
                end
            end
        end
    end
    G.clear_clip()

    if #items == 0 then
        G.set_font(F_BIG)
        local msg = "The list is empty."
        G.text((W - G.text_width(msg, 2)) // 2, 120, msg, BLACK, 2)
        G.set_font(F_SMALL)
        local hint = next(known) and "Type to add, or MENU > Bought before"
                                  or "Type an item to add it, e.g. 2 milk"
        G.text((W - G.text_width(hint, 2)) // 2, 160, hint, BLACK, 2)
    end

    -- a scroll bar when the list is longer than the screen
    local view = AREA_Y1 - AREA_Y0
    if total_h > view then
        local bh = math.max(20, view * view // total_h)
        local by = AREA_Y0 + (view - bh) * scroll // (total_h - view)
        G.fill_rect(W - 5, AREA_Y0, 1, view, BLACK)
        G.fill_rect(W - 7, by, 5, bh, BLACK)
    end

    G.fill_rect(0, 0, W, HEAD_H, BLACK)
    G.set_font(F_BIG)
    G.text(10, 2, "SHOPPING", WHITE, 2)
    G.set_font(F_SMALL)
    local left, cart = counts()
    local s = left .. " TO GET  " .. cart .. " IN CART"
    G.text(W - 10 - G.text_width(s, 2), 7, s, WHITE, 2)

    G.fill_rect(0, H - FOOT_H, W, FOOT_H, BLACK)
    local help = "TYPE ADDS  ENTER CART  L/R QTY  MENU"
    G.text((W - G.text_width(help, 2)) // 2, H - FOOT_H + 6, help, WHITE, 2)
    return G.present()
end

-- ---------------------------------------------------------------- actions --
local function add_item(name, qty, aisle)
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return end
    -- the same item already on the list: add to its quantity instead
    for i, it in ipairs(items) do
        if it.name:lower() == name:lower() then
            if it.cart then it.cart = false; it.qty = qty else it.qty = it.qty + qty end
            save_list(); build(); select_item(i)
            return
        end
    end
    items[#items + 1] = { name = name, qty = qty, aisle = aisle or guess(name), cart = false }
    save_list()
    build()
    select_item(#items)
end

local function add(first)
    local s = orion.ui.ask_text("Add (e.g. 2 milk)", first or "")
    dirty = true
    if not s then return end
    local q, rest = s:match("^%s*(%d+)%s*[xX]?%s+(.+)$")
    local qty = tonumber(q) or 1
    if qty < 1 then qty = 1 elseif qty > 99 then qty = 99 end
    add_item(rest or s, qty)
end

local function bought(it)
    local key = it.name:lower()
    local k = known[key]
    if k then k.count = k.count + 1; k.aisle = it.aisle; k.name = it.name
    else known[key] = { name = it.name, aisle = it.aisle, count = 1 } end
end

local function remove()
    local i = sel_item()
    if not i then return end
    local ok = orion.ui.confirm("Remove " .. items[i].name .. "?")
    dirty = true
    if ok then table.remove(items, i); save_list() end
end

local function bought_before()
    local on = {}
    for _, it in ipairs(items) do on[it.name:lower()] = true end
    local arr = {}
    for key, k in pairs(known) do if not on[key] then arr[#arr + 1] = k end end
    if #arr == 0 then orion.ui.notice("Nothing new to add"); return end
    table.sort(arr, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.name < b.name
    end)
    -- choose() shows 16 options: 15 items and a way out, one page at a time
    local page = 0
    while true do
        local opts = {}
        for i = 1, 15 do
            local k = arr[page * 15 + i]
            if not k then break end
            opts[#opts + 1] = k.name .. "  (" .. k.count .. ")"
        end
        local more = arr[page * 15 + 16] ~= nil
        if more then opts[#opts + 1] = "More..." end
        local c = orion.ui.choose("Bought before", opts)
        if not c then return end
        if more and c == #opts then page = page + 1
        else
            local k = arr[page * 15 + c]
            add_item(k.name, 1, k.aisle)
            return
        end
    end
end

local function menu()
    local i = sel_item()
    local _, cart = counts()
    local opts, acts = {}, {}
    local function opt(label, f) opts[#opts + 1] = label; acts[#acts + 1] = f end
    if i then
        local it = items[i]
        opt("Aisle: " .. AISLES[it.aisle], function()
            local c = orion.ui.choose("Aisle for " .. it.name, AISLES)
            if c then
                it.aisle = c
                local k = known[it.name:lower()]
                if k then k.aisle = c else known[it.name:lower()] = { name = it.name, aisle = c, count = 0 } end
                save_list(); save_known(); build(); select_item(i)
            end
        end)
        opt("Rename", function()
            local s = orion.ui.ask_text("Rename", it.name)
            if s and s:match("%S") then it.name = s; save_list() end
        end)
        opt("Remove", remove)
    end
    opt("Add item", function() add() end)
    if next(known) then opt("Bought before...", bought_before) end
    if cart > 0 then
        opt("Finish shopping (" .. cart .. ")", function()
            if not orion.ui.confirm("Clear the " .. cart .. " items in the cart?") then return end
            local keep = {}
            for _, it in ipairs(items) do
                if it.cart then bought(it) else keep[#keep + 1] = it end
            end
            items = keep
            save_list(); save_known()
        end)
    end
    if #items > 0 then
        opt("Clear the whole list", function()
            if orion.ui.confirm("Remove all " .. #items .. " items?") then
                items = {}; save_list()
            end
        end)
    end
    local c = orion.ui.choose("Shopping", opts)
    dirty = true
    if c then acts[c]() end
end

-- -------------------------------------------------------------- lifecycle --
function init()
    local _, _, w, h = orion.sys.content_area()
    W, H = w, h
    AREA_Y0, AREA_Y1 = HEAD_H + 2, H - FOOT_H - 2
    F_SMALL, F_BIG = G.system_font(0), G.system_font(2)
    orion.sys.set_fps(20)
    load_all()
    build()
end

function update()
    local K = orion.K
    for ev in orion.input.events() do
        if ev.kind == "down" then
            local k = ev.key
            if k == K.ESC then orion.sys.exit(); return
            elseif k == K.UP then sel = sel - 1; dirty = true
            elseif k == K.DOWN then sel = sel + 1; dirty = true
            elseif k == K.LEFT or k == K.RIGHT then
                local i = sel_item()
                if i then
                    local it = items[i]
                    it.qty = it.qty + ((k == K.RIGHT) and 1 or -1)
                    if it.qty < 1 then it.qty = 1 elseif it.qty > 99 then it.qty = 99 end
                    save_list(); dirty = true
                end
            elseif k == K.ENTER then
                local i = sel_item()
                if i then
                    items[i].cart = not items[i].cart
                    save_list(); build()
                    -- stay on the same place in the list, not on the item
                    -- that just moved to the bottom
                    if sel > #item_rows then sel = #item_rows end
                    dirty = true
                else add() end
            elseif k == K.DEL or k == K.BACK then remove()
            elseif k == K.MENU then menu()
            elseif ev.ch and ev.ch:match("%S") then add(ev.ch)
            end
        end
    end
    if dirty and draw() then dirty = false end
end

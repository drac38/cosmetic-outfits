-- SPDX-License-Identifier: MIT OR Apache-2.0
-- Cosmetic Outfits. The look is really worn, so every player sees it; the armor it took the
-- place of stays in the inventory, and a status effect makes up the difference in protection.
-- Hiding an armor is a look too: a copy of the armor without a model is worn in its place.
-- NVSE/Plugins/Scripts/gr_cosmetic_outfits.txt reads what a code mod cannot (the key, the
-- selected item, an armor's numbers) and calls the functions registered in on_init.

local PLAYER = 0x14
local SAVED = "looks"
local DEFAULT_KEY = 46 -- C, as DirectInput numbers it
local EFFECT = "under"
local DT, DR = 76, 18 -- the actor values
local MOST_MODIFIERS = 16 -- in one effect
local EFFECT_SECS = 604800 -- the longest an effect may last; renewed by `protect`
local RENEW_SECS = 3600
local HOLD = 50 -- health points a look is held at least at, so that no hit is cut short by its breaking
local CHECK_FRAMES = 5 -- between looks at the condition of what is worn for a look

-- Looks worn now: look -> { armor -> { dt, dr, bonus = { actor value -> amount }, mask, full, hp, owed } }.
-- dt and dr are the whole armor's; full its most health points, hp what the carried one has, owed what
-- hits took that is not written to it yet (see `lose`). `edid` are editor IDs, for the save: a FormID
-- changes with the load order.
local looks = {}
local edid = {}
local worn = {} -- what the script last reported: item -> { mask, dt, dr, bonus, full, hp, slot }
local skin = {} -- look -> { real = its own health points, hold = what it is held at }
local chores = {} -- for the script: { what to do, item, health points to give it, those it has }
local SET, PUT_ON, SETTLE, DRESS = 1, 2, 3, 4
local names = {} -- item -> its name
local hides = {} -- a blank copy of an armor -> that armor
local blank = {} -- an armor -> its blank copy
local bare = {} -- blank copies the script has yet to give their armor's numbers
local hiding = {} -- blank copies to be put on then -> { mask, name }: none is there before the Pip-Boy closes
local key_names = {} -- code -> name
local controls = {} -- control -> key code
local given = nil -- what the effect on the player makes up for, as text
local effect = nil -- its handle
local since = 0 -- seconds since they were given
local loaded = false
local warned = nil
local message = nil -- for a box
local selected = nil -- the page's selected apparel
local held = false
local frames = 0
local redraw = 0 -- reports after which the item list is still to be drawn again

local function info(text) log.info(text) end

-- FormIDs from 0x80000000 on (the copies made here; mods far down a load order) are kept as
-- negative numbers: a Luau table of NVForever 0.10.0 does not find such a key again.
local function inner(id) return if id and id >= 0x80000000 then id - 0x100000000 else id end
local function outer(item) return if item < 0 then item + 0x100000000 else item end

local function by_name(id) return inner(forms.by_editor_id(id)) end
local function count(item) return inventory.count(PLAYER, outer(item)) end
local function carried(item) return count(item) > 0 end
local function equip(item) actors.equip(PLAYER, outer(item), true) end
local function unequip(item) actors.unequip(PLAYER, outer(item), true) end
local function is_worn(item) return table.find(actors.equipped(PLAYER), outer(item)) ~= nil end

local function form(value)
  if type(value) == "table" then value = value.form end
  return if type(value) == "number" and value ~= 0 then inner(value) else nil
end

-- ---- the key ----

-- What the ITEMS page does with a key whatever the Controls page says, and keys NVForever
-- added, at their defaults: a mod cannot read where the player moved those.
local PIPBOY_KEYS = {
  { { 1 }, "opens the pause menu" }, { { 15 }, "puts the Pip-Boy away" },
  { { 28, 156, 57 }, "wears or uses the selected item" }, { { 14 }, "leaves a folder" },
  { { 17, 200, 201 }, "moves up the list" }, { { 31, 208, 209 }, "moves down the list" },
  { { 30, 203, 32, 205 }, "changes the tab" }, { { 59, 60, 61 }, "changes the page" },
  { { 16 }, "drops the selected item, if you turned that on" }, { { 19 }, "opens the repair list" },
  { { 45 }, "opens the weapon mod list" }, { { 18 }, "leaves the repair and weapon mod lists" },
  { { 42, 54, 29, 157 }, "changes how many you drop" },
  { { 48 }, "is push to talk in co-op, unless you moved it" },
  { { 21 }, "is chat in co-op, unless you moved it" },
  { { 41, 88 }, "is the console or screenshot key, unless you moved it" },
}

local function clash(key)
  for control = 17, 24 do
    if controls[control] == key then return "holds hotkey slot " .. (control - 16) end
  end
  if controls[14] == key then return "puts the Pip-Boy away" end
  for _, entry in PIPBOY_KEYS do
    if table.find(entry[1], key) then return entry[2] end
  end
  return nil
end

local function typed() return ((config.get_text("outfit_key") or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- A key's name without what people spell differently ("Page Up", "PgUp").
local function plain(name) return (name:lower():gsub(" ", ""):gsub("^page", "pg"):gsub("^pgdown$", "pgdn")) end

local function chosen_key()
  local text = typed()
  local hex = text:match("^0[xX](%x%x?)$")
  if hex then return tonumber(hex, 16) end
  for code, name in key_names do
    if plain(name) == plain(text) then return code end
  end
  return nil
end

-- The key's code; a change the player should know of goes to the message box, once.
local function key()
  local found = chosen_key()
  local code = found or DEFAULT_KEY
  local name = key_names[code] or "C"
  local text = nil
  if not found and next(key_names) then
    text = `There is no key called "{typed()}". Cosmetic Outfits uses {name}.`
  else
    local does = clash(code)
    if does then text = `Cosmetic Outfits: {name} also {does} in the Pip-Boy. Pressing it will do both. You can pick another key in Settings, Code Mods.` end
  end
  if text ~= warned then
    warned = text
    message = text
    if text then info(text) end
  end
  return code
end

-- ---- the looks ----

-- A copy of an armor that has no model, so that wearing it shows nothing. The game keeps its
-- FormID in the save, by its key; its slots, condition and bonuses are the script's to set.
local function copy(armor, id, name)
  if blank[armor] then return blank[armor] end
  if id == "" then return nil end
  local key = "hide-" .. id:gsub("[^%w_.-]", "_"):sub(1, 100)
  local made, err = content.define_armor({ key = key, clone_from = outer(armor), name = `{name:sub(1, 200)} (hidden)`, value = 0, weight = 0 })
  if not made then
    log.warn(`a copy of {id}: {(err or {}).message}`)
    return nil
  end
  local item = inner(made.form_id)
  hides[item], blank[armor], bare[item] = armor, item, true
  edid[item], names[item] = "hide:" .. id, `{name} (hidden)`
  names[armor] = name
  return item
end

local function save()
  local lines = {}
  for look, armor in looks do
    local parts = { edid[look] or "" }
    if skin[look] then parts[1] ..= `=h{skin[look].real}` end
    if hides[look] then parts[1] ..= `=n{(names[hides[look]] or "Armor"):gsub("[|=\n]", " ")}` end
    for item, stats in armor do
      local bonus = {}
      for av, n in stats.bonus do table.insert(bonus, `{av}:{n}`) end
      table.insert(parts, `{edid[item] or ""}={stats.dt}={stats.dr}={table.concat(bonus, ",")}=m{stats.mask or ""}{if stats.hp then `=p{stats.hp}:{stats.owed or 0}` else ""}`)
    end
    table.insert(lines, table.concat(parts, "|"))
  end
  storage.set(SAVED, table.concat(lines, "\n"))
end

local function load()
  -- Whatever effect the save brought back is set anew.
  looks, given, since, loaded = {}, nil, 0, true
  skin, chores = {}, {}
  hides, blank, bare, hiding = {}, {}, {}, {}
  for line in (storage.get(SAVED) or ""):gmatch("[^\n]+") do
    local parts = line:split("|")
    local own = parts[1]:split("=")
    local real, name = nil, "Armor"
    for i = 2, #own do
      local kind, rest = own[i]:sub(1, 1), own[i]:sub(2)
      if kind == "h" then real = tonumber(rest) end
      if kind == "n" then name = rest end
    end
    local hidden = own[1]:match("^hide:(.+)$")
    local look = by_name(hidden or own[1])
    if look and hidden then look = copy(look, hidden, name) end
    if look then
      edid[look] = own[1]
      if real then skin[look] = { real = real } end
      looks[look] = {}
      for i = 2, #parts do
        local field = parts[i]:split("=")
        local id = field[1]
        local item = by_name(id)
        if item then
          edid[item] = id
          local bonus = {}
          for av, n in (field[4] or ""):gmatch("(%d+):(-?[%d.]+)") do bonus[tonumber(av)] = tonumber(n) end
          local stats = { dt = tonumber(field[2]) or 0, dr = tonumber(field[3]) or 0, bonus = bonus, owed = 0 }
          for j = 5, #field do
            local kind, rest = field[j]:sub(1, 1), field[j]:sub(2)
            if kind == "m" then stats.mask = tonumber(rest) end
            if kind == "p" then
              local health = rest:split(":")
              stats.hp, stats.owed = tonumber(health[1]), tonumber(health[2]) or 0
            end
          end
          looks[look][item] = stats
        end
      end
    end
  end
  local n = 0
  for _ in looks do n += 1 end
  info(`outfits worn for looks: {n}`)
end

-- How much of its DT and DR an armor gives: all of it down to half condition, then less, as
-- the game counts it.
local function share(stats)
  if not stats.hp or not stats.full or stats.full <= 0 then return 1 end
  local condition = math.max(stats.hp - (stats.owed or 0), 0) / stats.full
  return if condition < 0.5 then 1 - (0.5 - condition) * 0.8 else 1
end

-- Make up the difference between the looks and the armor under them: protection, and what
-- their enchantments add to actor values.
local function protect()
  local need = {}
  local function add(stats, sign)
    need[DT] = (need[DT] or 0) + sign * stats.dt * share(stats)
    need[DR] = (need[DR] or 0) + sign * stats.dr * share(stats)
    for av, n in stats.bonus do need[av] = (need[av] or 0) + sign * n end
  end
  local on = config.get_bool("protection") ~= false
  for look, armor in looks do
    if on or hides[look] then
      -- With no armor left under it, the outfit's own count.
      local under = false
      for item, stats in armor do
        if carried(item) then
          under = true
          if not worn[item] then add(stats, 1) end
        end
      end
      if under and worn[look] then add(worn[look], -1) end
    end
  end
  local modifiers, parts = {}, {}
  for av = 0, 76 do
    local n = math.floor((need[av] or 0) * 10 + 0.5) / 10
    if n ~= 0 and #modifiers < MOST_MODIFIERS then
      table.insert(modifiers, { av = av, delta = n })
      table.insert(parts, `{av}:{n}`)
    end
  end
  local text = table.concat(parts, " ")
  if text == given and since < RENEW_SECS then return end
  if text ~= given then info(`made up for (actor value:amount): {if text == "" then "nothing" else text}`) end
  given, since = text, 0
  if text == "" then
    status_effects.clear_effect(PLAYER, EFFECT)
    return
  end
  local err
  effect, err = status_effects.define_effect({ effect_key = EFFECT, name = "Armor under your outfit", category = "buff", modifiers = modifiers })
  local ok, err2 = status_effects.apply_effect(PLAYER, EFFECT, EFFECT_SECS, 1)
  if not effect or not ok then log.warn(`the armor's protection: {(err or err2 or {}).message}`) end
end

local function wear(armor)
  for item in armor do
    if carried(item) then equip(item) end
  end
end

-- ---- condition ----

local function chore(what, item, to, from) table.insert(chores, { what, item, to, from or to }) end

local function several(item) return count(item) > 1 end

-- Wear the armor of a look again: of several copies, the one that was under it.
local function put_on(armor)
  for item, stats in armor do
    if carried(item) then
      if stats.hp and (stats.full or 0) > 0 and (several(item) or stats.owed > 0) then
        chore(PUT_ON, item, math.max(stats.hp - stats.owed, 0), stats.hp)
      else
        equip(item)
      end
    end
  end
end

-- A look is over and its armor stays off: write what hits took and is not written yet.
local function settle(armor)
  for item, stats in armor do
    if carried(item) and stats.hp and (stats.owed or 0) > 0 then
      chore(SETTLE, item, math.max(stats.hp - stats.owed, 0), stats.hp)
    end
  end
end

-- A look is over: its own condition is what it was, and a blank copy goes.
local function end_skin(look)
  if hides[look] then
    if carried(look) then inventory.remove(PLAYER, outer(look), count(look), true) end
  elseif skin[look] then chore(SET, look, skin[look].real) end
  skin[look] = nil
end

-- What a hit took from a look, taken from the armor under it, in health points. A script can
-- only reach the first of several copies, so with more than one it is owed until the armor is
-- worn again.
local function lose(armor, points, hidden)
  local struck, all = {}, {}
  for item, stats in armor do
    if carried(item) and stats.hp then
      table.insert(all, item)
      if stats.dt > 0 or stats.dr > 0 then table.insert(struck, item) end
    end
  end
  if #struck == 0 then struck = all end
  for _, item in struck do
    local stats = armor[item]
    local before = stats.hp - stats.owed
    local after = math.max(before - points / #struck, 0)
    if several(item) then
      stats.owed = stats.hp - after
    else
      stats.hp, stats.owed = after, 0
      chore(SET, item, after)
    end
    info(string.format("wear: %s loses %.2f, %.2f of %d left", edid[item] or "?", before - after, after, stats.full or 0))
    if before > 0 and after == 0 then ui.show_message(if hidden then `Your hidden {names[item] or "armor"} is worn out.` else `{names[item] or "The armor"} under your outfit is worn out.`) end
  end
end

-- The condition of what is worn for a look, in health points.
local function health(look, now, full)
  local armor = looks[look]
  if not armor or not hides[look] and config.get_bool("protection") == false then return end
  local under = false
  for item, stats in armor do under = under or (carried(item) and stats.hp ~= nil) end
  if not under then return end
  local own = skin[look]
  if not own then
    own = { real = now }
    skin[look] = own
    save()
  end
  if not own.hold then
    -- A blank copy is kept whole, so that it is never up for repair.
    own.hold = if hides[look] then full else math.max(now, math.min(full, HOLD))
    if own.hold > now then chore(SET, look, own.hold) end
  elseif now > own.hold + 0.05 then
    -- Repaired.
    own.real, own.hold = now, now
    save()
  elseif now < own.hold - 0.01 then
    lose(armor, own.hold - now, hides[look] ~= nil)
    chore(SET, look, own.hold)
    save()
  end
end

-- An armor under a look as it is in the inventory.
local function hidden(item, dt, dr, full, now)
  for _, armor in looks do
    local stats = armor[item]
    if stats then
      stats.dt, stats.dr, stats.full, stats.owed = dt, dr, full, stats.owed or 0
      if stats.hp == nil then
        stats.hp = now
      elseif not several(item) then
        stats.hp = math.max(now - stats.owed, 0)
        if stats.owed > 0 then
          stats.owed = 0
          chore(SET, item, stats.hp)
        end
      end
    end
  end
end

-- What the script is to look at: slots of looks with armor under them, and that armor.
local slots, under_looks = {}, {}
local checks = 0

local function to_check()
  slots = {}
  checks += 1
  for item in bare do chore(DRESS, item) end
  if checks % CHECK_FRAMES == 0 then
    for look, armor in looks do
      if worn[look] and next(armor) then table.insert(slots, worn[look].slot) end
    end
  end
  return #slots
end

local function to_read()
  under_looks = {}
  for _, armor in looks do
    for item in armor do
      if carried(item) then table.insert(under_looks, item) end
    end
  end
  return #under_looks
end

local doing = nil
local function next_chore()
  doing = table.remove(chores, 1)
  return if doing then doing[1] else 0
end

-- The look an armor is under.
local function over(item)
  for look, armor in looks do
    if armor[item] and is_worn(look) then return look end
  end
  return nil
end

-- The words under the Pip-Boy's own key hints, for the selected apparel.
local function hint(item)
  selected = item
  local name = key_names[chosen_key() or DEFAULT_KEY] or "C"
  if not item or not loaded then return "" end
  if hiding[blank[item] or 0] then return `Hides on Exit {name})` end
  local look = if looks[item] then item else over(item)
  if look then return if hides[look] then `Show {name})` else `Armor Back {name})` end
  return if is_worn(item) then `Hide {name})` else `Cosmetic {name})`
end

-- ---- the squares beside the rows ----

local marked = {} -- names whose square is not the game's own now
local squares = {} -- this frame's: { name, the page's own: 0 none, 1 filled; the mod's: 2 hollow, 3 filled }

-- An item in a look whose name the script has yet to tell.
local function unnamed()
  for look, armor in looks do
    if not names[look] then return { form = outer(look) } end
    for item in armor do
      if not names[item] then return { form = outer(item) } end
    end
  end
  return { form = 0 }
end

-- The player used the look's own row: the game, for which it is worn, took it off. They want
-- it worn as itself, so back on it goes, without the armor under it.
local function wear_as_itself(look)
  settle(looks[look])
  looks[look] = nil
  equip(look)
  end_skin(look)
  frames, redraw = 29, 2
  info(`worn as itself: {edid[look]}`)
  save()
end

-- The armor of a look is worn again, and seen.
local function take_off(look, name)
  local armor, hidden = looks[look], hides[look]
  looks[look] = nil
  if is_worn(look) then unequip(look) end
  end_skin(look)
  put_on(armor)
  local text = if hidden then `No longer hidden: {names[hidden] or name}` else `Look off: {name}`
  ui.show_message(text)
  info(text)
end

local function covers_armor(look)
  for item in looks[look] do
    if carried(item) then return true end
  end
  return false
end

-- Before anything else in a frame on the page: whether the selected look was just used.
local function used()
  if selected and looks[selected] and covers_armor(selected) and carried(selected) and not is_worn(selected) then
    if hides[selected] then
      take_off(selected, "")
      frames, redraw = 29, 2
      save()
    else
      wear_as_itself(selected)
    end
  end
  return 0
end

-- How many rows' squares to set this frame: filled for the armor under a look, hollow for the
-- look, and once more as worn for one that is neither any longer.
local function rows()
  local now = {}
  for look, armor in looks do
    for item in armor do
      if names[item] and carried(item) then now[names[item]] = 3 end
    end
  end
  for look, armor in looks do
    if names[look] and next(armor) then now[names[look]] = 2 end
  end
  squares = {}
  for name, how in now do table.insert(squares, { name, how }) end
  for name in marked do
    if now[name] == nil then
      local how = 0
      for item in worn do
        if names[item] == name then how = 1 end
      end
      table.insert(squares, { name, how })
    end
  end
  marked = now
  return #squares
end

local function press(item, mask, name)
  local look = if looks[item] then item else over(item)
  if look then
    take_off(look, names[look] or name)
  elseif is_worn(item) then
    -- Hidden, once the script has given the copy the armor's numbers.
    local made = copy(item, edid[item], name)
    if not made then
      ui.show_message(`{name} cannot be hidden.`)
    elseif hiding[made] then
      hiding[made] = nil
    elseif bare[made] then
      hiding[made] = { mask = mask, name = name }
      info(`to be hidden: {name}`)
    else
      press(made, mask, name)
    end
    return
  else
    -- What it takes the place of; for another look, the armor under that one.
    local under, replaced, uncovered = {}, {}, {}
    for other, stats in worn do
      if bit32.band(stats.mask, mask) ~= 0 then
        replaced[other] = true
        if looks[other] then
          for below, s in looks[other] do
            if bit32.band(s.mask or mask, mask) ~= 0 then under[below] = s else uncovered[below] = s end
          end
        else
          under[other] = { dt = stats.dt, dr = stats.dr, bonus = stats.bonus, mask = stats.mask, full = stats.full, hp = stats.hp, owed = 0 }
        end
      end
    end
    under[item], uncovered[item] = nil, nil
    if hides[item] and not carried(item) then inventory.add(PLAYER, outer(item), 1, true) end
    equip(item)
    if not is_worn(item) then
      if hides[item] then end_skin(item) end
      wear(replaced)
      ui.show_message(`{name} cannot be worn now.`)
      info(`{name} cannot be worn now`)
      return
    end
    for other in replaced do
      looks[other] = nil
      end_skin(other)
    end
    looks[item] = under
    -- What the old look hid and this one does not is worn again, where nothing else is.
    for below, s in uncovered do
      for other, stats in worn do
        if not replaced[other] and bit32.band(stats.mask, s.mask) ~= 0 then uncovered[below] = nil end
      end
    end
    put_on(uncovered)
    local text = if hides[item] then `Hidden: {name}` else `Look on: {name}`
    ui.show_message(text)
    info(text)
  end
  save()
end

-- The script has given a blank copy its armor's numbers: it can be worn.
local function dressed(item)
  bare[item] = nil
  if looks[item] and not is_worn(item) and covers_armor(item) then
    if not carried(item) then inventory.add(PLAYER, outer(item), 1, true) end
    equip(item)
  end
  -- What is worn is told later in this frame.
  if hiding[item] or looks[item] then frames, redraw = 29, 2 end
end

-- The script has reported everything worn: a look taken off some other way is over.
local function update()
  if not loaded then return end
  -- A copy for each armor that could be hidden, ahead of the key.
  for item in worn do
    if not looks[item] and not hides[item] and names[item] and not (edid[item] or ""):lower():match("^pipboy") then
      copy(item, edid[item], names[item])
    end
  end
  for _, armor in looks do
    for item in armor do
      if names[item] and carried(item) then copy(item, edid[item] or "", names[item]) end
    end
  end
  for made, how in hiding do
    if not bare[made] then
      hiding[made] = nil
      if is_worn(hides[made]) then
        press(made, how.mask, how.name)
        frames, redraw = 29, 2
        return -- `worn` is from before it
      end
    end
  end
  local ended = false
  for look in looks do
    if bare[look] then continue end
    if hides[look] and not covers_armor(look) then
      -- The armor it hid is gone, and its protection with it.
      unequip(look)
      worn[look] = nil
    end
    if not worn[look] then
      if hides[look] then redraw = 2 end
      settle(looks[look])
      end_skin(look)
      looks[look] = nil
      ended = true
      info(`look over: {edid[look]}`)
    end
  end
  if ended then save() end
  protect()
end

-- ---- what the script calls ----

-- One frame of the script: whether the key is down now. A press counts once; what is worn
-- is told on a press and otherwise twice a second; the Pip-Boy's keys every ten seconds.
local function frame(down)
  local pressed = down and not held
  held = down
  frames += 1
  if pressed then
    -- Told again on the next frame too.
    frames, redraw = 29, 2
    return 2
  end
  if frames == 1 then return 4 end
  if frames % 600 == 2 then return 3 end
  if frames % 30 == 0 then return 1 end
  return 0
end

local calls = {}

local function register(name, params, returns, call)
  local list = {}
  for i, kind in params do list[i] = { name = "p" .. i, kind = kind } end
  calls[script.register_function("CosmeticOutfits_" .. name, list, returns)] = call
end

function on_init()
  register("Alive", {}, "int", function() return 1 end)
  register("KeyName", { "int", "text" }, "number", function(a) if a[2] and a[2] ~= "" and a[2]:sub(1, 1) ~= "<" or a[2] == "<" then key_names[a[1]] = a[2] end return 0 end)
  register("Control", { "int", "int" }, "number", function(a) controls[a[1]] = a[2] return 0 end)
  register("Key", {}, "int", key)
  register("Frame", { "int" }, "int", function(a) return frame(a[1] ~= 0) end)
  register("Message", {}, "text", function() local m = message; message = nil; return m or "" end)
  register("WornStart", {}, "number", function() worn = {} return 0 end)
  register("Worn", { "form", "text", "int", "number", "number", "number", "number", "int", "text" }, "number", function(a)
    local item = form(a[1])
    if item and not hides[item] then names[item] = a[9] end
    if item then edid[item] = if hides[item] then edid[item] else a[2]; worn[item] = { mask = a[3], dt = a[4], dr = a[5], hp = a[6], full = a[7], slot = a[8], bonus = {} } end
    return 0
  end)
  register("Bonus", { "form", "int", "number" }, "number", function(a)
    local stats = worn[form(a[1]) or 0]
    if stats and a[2] >= 0 and a[2] <= 76 then stats.bonus[a[2]] = (stats.bonus[a[2]] or 0) + a[3] end
    return 0
  end)
  register("Slots", {}, "int", to_check)
  register("Slot", { "int" }, "int", function(a) return slots[a[1]] end)
  register("Health", { "form", "number", "number" }, "number", function(a) health(form(a[1]) or 0, a[2], a[3]) return 0 end)
  register("Unders", {}, "int", to_read)
  register("Under", { "int" }, "form", function(a) return { form = outer(under_looks[a[1]]) } end)
  register("Hidden", { "form", "number", "number", "number", "number", "text" }, "number", function(a) names[form(a[1]) or 0] = a[6]; hidden(form(a[1]) or 0, a[2], a[3], a[4], a[5]) return 0 end)
  register("Chore", {}, "int", next_chore)
  register("ChoreItem", {}, "form", function() return { form = outer(doing[2]) } end)
  register("ChoreOther", {}, "form", function() return { form = outer(hides[doing[2]] or 0) } end)
  register("Dressed", { "form" }, "number", function(a) dressed(form(a[1])) return 0 end)
  register("ChoreTo", {}, "number", function() return doing[3] or 0 end)
  register("ChoreFrom", {}, "number", function() return doing[4] or 0 end)
  register("Unnamed", {}, "form", unnamed)
  register("Named", { "form", "text" }, "number", function(a) names[form(a[1]) or 0] = a[2] return 0 end)
  register("Used", {}, "number", used)
  register("Rows", {}, "int", rows)
  register("RowName", { "int" }, "text", function(a) return squares[a[1]][1] end)
  register("RowSquare", { "int" }, "int", function(a) return squares[a[1]][2] end)
  register("Hint", { "form" }, "text", function(a) return hint(form(a[1])) end)
  register("Update", {}, "int", function()
    update()
    redraw -= 1
    return if redraw >= 0 then 1 else 0
  end)
  register("Press", { "form", "text", "int", "text" }, "number", function(a)
    local item = form(a[1])
    if item and loaded then
      if not hides[item] then edid[item] = a[2] end
      press(item, a[3], a[4])
    end
    return 0
  end)
  for _, kind in { "tick", "game-loaded", "new-game" } do events.subscribe(kind) end
  info("ready")
end

function on_call(id, args) return calls[id](args) end

function on_event(kind, data)
  if kind == "tick" then
    since += data.dt or 0
    if not loaded then load() end
  else
    load()
  end
end

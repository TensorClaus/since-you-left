-- Plain-Lua check of the since-you-left mod with stubbed Factorio globals.
-- Run from the repo root: lua tests/since_you_left_test.lua

local handlers, nth_tick_handler, renders = {}, nil, {}

local function new_gui_element(name)
  local element = {name = name, style = {}, children = {}, valid = true}
  function element.add(spec)
    local child = new_gui_element(spec.name)
    for k, v in pairs(spec) do if k ~= "style" then child[k] = v end end
    child.tags = spec.tags or {}
    element.children[#element.children + 1] = child
    if spec.name then element[spec.name] = child end
    function child.destroy()
      child.valid = false
      if spec.name and element[spec.name] == child then element[spec.name] = nil end
    end
    return child
  end
  function element.destroy() element.valid = false end
  return element
end

local function new_player(index, name)
  return {index = index, name = name, connected = true, position = {x = 0, y = 0}, surface_index = 1,
          gui = {screen = new_gui_element(), top = new_gui_element()}, printed = {},
          print = function(msg) end, set_controller = function(spec) end}
end

local players = {new_player(1, "you"), new_player(2, "friend")}
local you, friend = players[1], players[2]
you.print = function(msg) you.printed[#you.printed + 1] = msg end
-- Like the real API, a remote-view jump moves position (the camera).
you.set_controller = function(spec) you.remote_at = spec.position; you.position = {x = spec.position[1], y = spec.position[2]} end

storage = {}
local live_ghosts, live_marked = {}, {}
local function find_entity(name, pos)
  local key = pos[1] .. ":" .. pos[2]
  if name == "entity-ghost" then return live_ghosts[key] or nil end
  return live_marked[name .. ":" .. key] and {to_be_deconstructed = function() return true end} or nil
end
game = {tick = 0, players = players, get_player = function(i) return players[i] end,
        surfaces = {[1] = {name = "nauvis", planet = {name = "nauvis"}, find_entity = find_entity},
                    [2] = {name = "platform-1", platform = {name = "Platform 1"}, find_entity = find_entity}}}
helpers = {is_valid_sprite_path = function(path) return path:find("^entity/") ~= nil end}
package.preload["mod-gui"] = function()
  return {button_style = "mod_gui_button", get_button_flow = function(player) return player.gui.top end}
end

-- Turns localised strings into English using the mod's own locale file, so a missing key fails the test.
local locale = {}
for line in io.lines("locale/en/locale.cfg") do
  local section = line:match("^%[(.+)%]$")
  if section then locale.section = section
  else
    local key, value = line:match("^([^=]+)=(.*)$")
    if key then locale[locale.section .. "." .. key] = value end
  end
end
locale["space-location-name.nauvis"] = "Nauvis"
local function tr(s)
  if type(s) ~= "table" then return tostring(s) end
  local args = {}
  for i = 2, #s do args[i - 1] = tr(s[i]) end
  if s[1] == "" then return table.concat(args) end
  local template = assert(locale[s[1]], "missing locale key " .. tostring(s[1]))
  template = template:gsub("__plural_for_parameter__(%d)__{1=([^|]*)|rest=([^}]*)}__", function(n, one, rest)
    return args[tonumber(n)] == "1" and one or rest
  end)
  return (template:gsub("__(%d)__", function(n) return args[tonumber(n)] end))
end
defines = {events = setmetatable({}, {__index = function(_, k) return k end}), controllers = {remote = "remote"}}
script = {
  on_init = function(fn) handlers.init = fn end,
  on_configuration_changed = function(fn) end,
  on_event = function(id, fn) handlers[id] = fn end,
  on_nth_tick = function(_, fn) nth_tick_handler = fn end,
}
commands = {add_command = function(name, _, fn) handlers["/" .. name] = fn end}
local function new_render(spec)
  local obj = {valid = true, spec = spec}
  obj.set_dashes = function() end
  obj.destroy = function() obj.valid = false end
  renders[#renders + 1] = obj
  return obj
end
rendering = {draw_line = new_render, draw_text = new_render, draw_rectangle = new_render}

local mod = dofile("control.lua")
assert(handlers["since-you-left-toggle"], "hotkey handled")

local function entity(name, x, y, type_, half, surface_index)
  half = half or 0.5
  return {name = name, type = type_ or name, position = {x = x, y = y}, surface_index = surface_index or 1,
          ghost_name = "inserter",
          bounding_box = {left_top = {x = x - half, y = y - half}, right_bottom = {x = x + half, y = y + half}}}
end
local function fire(id, event)
  event.tick = game.tick
  handlers[id](event)
end

handlers.init()
assert(storage.last_seen[1] == 0 and storage.last_seen[2] == 0)

-- Server console and RCON commands have no player: must not crash.
handlers["/since"]({})
handlers["/since-debug"]({})

-- You leave; your friend plays.
game.tick = 100
you.connected = false
fire("on_player_left_game", {player_index = 1})

game.tick = 200
for i = 0, 9 do fire("on_built_entity", {player_index = 2, entity = entity("transport-belt", i, 0)}) end
for i = 0, 2 do
  fire("on_player_mined_entity", {player_index = 2, entity = entity("stone-furnace", 3 + i * 2, 4, nil, 1)})
end
-- A separate build 30 tiles away gets its own outline.
for i = 0, 6 do fire("on_built_entity", {player_index = 2, entity = entity("transport-belt", 40 + i, 0)}) end
-- Blueprint far away, built by robots: credited to the ghost placer.
for i = 0, 5 do
  fire("on_built_entity", {player_index = 2, entity = entity("entity-ghost", 1000 + i, 1000)})
  fire("on_robot_built_entity", {entity = entity("inserter", 1000 + i, 1000)})
end
-- Robots deconstruct what the friend marked.
for i = 0, 4 do
  fire("on_marked_for_deconstruction", {player_index = 2, entity = entity("wooden-chest", -500, i * 2)})
  fire("on_robot_mined_entity", {entity = entity("wooden-chest", -500, i * 2)})
end
-- Ghosts robots haven't built yet: a planned area. One more was cancelled some other way.
for i = 0, 7 do
  fire("on_built_entity", {player_index = 2, entity = entity("entity-ghost", 200 + i, 200)})
  live_ghosts[(200 + i) .. ":200"] = true
end
fire("on_built_entity", {player_index = 2, entity = entity("entity-ghost", -300, -300)})
-- A console or other mod builds for the friend: credited via last_user.
for i = 0, 4 do
  local e = entity("stone-wall", -200 + i, 50)
  e.last_user = friend
  fire("script_raised_built", {entity = e})
end
-- Four artillery turrets scattered across the map: one building each, far apart.
for i = 0, 3 do
  fire("on_built_entity", {player_index = 2, entity = entity("artillery-turret", 3000 + i * 200, -2000, nil, 1.5)})
end
-- One stray belt far from everything: still shows up.
fire("on_built_entity", {player_index = 2, entity = entity("transport-belt", 5000, 0)})
-- A mod revives a ghost instantly: credited to the ghost placer.
fire("on_built_entity", {player_index = 2, entity = entity("entity-ghost", 7000, 0)})
fire("script_raised_revive", {entity = entity("assembling-machine-1", 7000, 0)})
local waiting = 0
for _ in pairs(storage.ghost_owner) do waiting = waiting + 1 end
assert(waiting == 9, "robot-built and revived ghosts consumed, unbuilt ones kept")
assert(next(storage.decon_owner) == nil, "decon owners consumed")
-- Built on a platform that is then destroyed: forgotten, so drawing it can't crash the join.
fire("on_built_entity", {player_index = 2, entity = entity("transport-belt", 0, 0, nil, nil, 2)})
fire("on_marked_for_deconstruction", {player_index = 2, entity = entity("wooden-chest", 0, 9, nil, nil, 2)})
game.surfaces[2] = nil
fire("on_surface_deleted", {surface_index = 2})
for _, c in ipairs(storage.changes) do assert(c.s ~= 2, "records on deleted surface dropped") end
assert(next(storage.decon_owner) == nil, "marks on deleted surface dropped")
-- Marked, then destroyed by biters before robots came: the mark goes on the next join.
fire("on_marked_for_deconstruction", {player_index = 2, entity = entity("stone-wall", 9000, 0)})
live_marked["stone-wall:9000:0"] = nil
assert(next(storage.decon_owner))

-- You come back.
game.tick = 300
you.connected = true
fire("on_player_joined_game", {player_index = 1})

local pending = storage.pending[1]
local function find(pred)
  for _, area in ipairs(pending) do if pred(area) then return area end end
end
assert(next(storage.decon_owner) == nil, "stale mark pruned on join")
assert(#pending == 12, "every change shows, even the stray belt: got " .. #pending)
assert(find(function(a) return a.left == 6999.5 and a.players[2] end), "revived ghost credited")
local belt_area = find(function(a) return a.built == 10 end)
assert(belt_area == pending[1] and belt_area.removed == 3, "biggest area (by tiles covered) first")
assert(belt_area.left == -0.5 and belt_area.right == 9.5 and belt_area.top == -0.5 and belt_area.bottom == 5,
  "area bounds hug entity footprints")
assert(belt_area.breakdown:find("%[entity=transport%-belt%]×10") and belt_area.breakdown:find("%[entity=stone%-furnace%]×3"),
  "breakdown lists every type: " .. belt_area.breakdown)
local turrets = 0
for _, a in ipairs(pending) do if a.group == "artillery-turret|built" then turrets = turrets + 1 end end
assert(turrets == 4, "lone turrets each kept as their own area")
assert(find(function(a) return a.planned == 8 and a.built == 0 and a.players[2] end), "unbuilt ghosts are planned")
assert(find(function(a) return a.built == 7 and a.left == 39.5 end), "nearby separate build is its own area")
local robot_area = find(function(a) return a.top_name == "inserter" and a.built == 6 and a.players[2] end)
assert(robot_area, "robot build credited to friend")
assert(find(function(a) return a.top_name == "stone-wall" and a.built == 5 and a.players[2] end), "script build credited")
assert(find(function(a) return a.removed == 5 and a.built == 0 and a.players[2] end), "robot decon credited")
assert(find(function(a) return a.built == 1 and a.left == 4999.5 end), "stray belt shows")
waiting = 0
for _ in pairs(storage.ghost_owner) do waiting = waiting + 1 end
assert(waiting == 8, "cancelled ghost dropped")

-- One outline per changed entity in the world; the area box and label only on the map.
local outlines, chart_lines, blue_outlines = 0, 0, 0
for _, r in ipairs(renders) do
  assert(r.spec.players[1] == 1 and #r.spec.players == 1, "only you see it")
  if r.spec.left_top then
    outlines = outlines + 1
    assert(r.spec.render_mode == nil, "entity outlines are in the world")
    if r.spec.color.b == 1 then blue_outlines = blue_outlines + 1 end
  elseif r.spec.from then
    chart_lines = chart_lines + 1
    assert(r.spec.render_mode == "chart", "area boxes are map-only")
  end
end
assert(outlines == 50, "one outline per changed entity: got " .. outlines)
assert(blue_outlines == 8, "planned entities outlined blue")
assert(chart_lines == 12 * 4, "one dashed map box per area")
assert(#storage.changes == 0, "records pruned once nobody offline needs them")

-- No pop-up on join: a chat line and a button with the number of new areas instead.
assert(not you.gui.screen.since_you_left_frame, "list does not pop up on join")
assert(#you.printed == 1 and tr(you.printed[1]):find("^Since you left: friend changed 12 places%."), tr(you.printed[1] or ""))
local button = you.gui.top.since_you_left_button
assert(button and button.number == 12, "button shows the new count")

-- Elements by tag, searching the whole window; only live ones.
local function all(element, out)
  out = out or {}
  for _, child in ipairs(element.children) do
    if child.valid ~= false then out[#out + 1] = child; all(child, out) end
  end
  return out
end
local function find_el(root, pred)
  for _, el in ipairs(all(root)) do if pred(el) then return el end end
end
local function rows_of(frame)
  local list = find_el(frame, function(el) return el.type == "scroll-pane" end)
  local rows = {}
  for _, child in ipairs(list.children) do
    if child.type == "flow" and child.valid ~= false then
      local text = child.children[3]
      rows[#rows + 1] = {flow = child, checkbox = child.children[1], icon = child.children[2],
                         title = tr(text.children[1].caption), sub = tr(text.children[2].caption),
                         title_label = text.children[1]}
    end
  end
  return rows
end
local function row_with(frame, text)
  for _, row in ipairs(rows_of(frame)) do
    if row.title:find(text, 1, true) then return row end
  end
end

-- The hotkey opens and closes it; so does the button.
fire("since-you-left-toggle", {player_index = 1})
local frame = you.gui.screen.since_you_left_frame
assert(frame and frame.valid, "hotkey opens the list")
fire("since-you-left-toggle", {player_index = 1})
assert(not you.gui.screen.since_you_left_frame, "hotkey closes it")
fire("on_gui_click", {player_index = 1, element = button})
frame = you.gui.screen.since_you_left_frame
assert(frame and frame.valid, "button opens it")

-- Title bar with drag handle and close button.
local bar = frame.children[1]
assert(bar.drag_target == frame, "window can be dragged by its title bar")
assert(tr(bar.children[1].caption) == "Since you left (12 new)")
local close = find_el(frame, function(el) return el.tags.since_you_left_close end)
assert(close and close.sprite == "utility/close")

-- Rows in plain words, with time and distance, icon first; turrets share a row with previous/next.
local rows = rows_of(frame)
assert(#rows == 8, "turrets share a row, the two single-belt-type areas share a row: got " .. #rows)
local belt_row = row_with(frame, "friend built 10, removed 3")
assert(belt_row, "plain wording")
assert(belt_row.sub == "just now  ·  right here", belt_row.sub)
assert(belt_row.icon.sprite == "entity/transport-belt")
local robot_row = row_with(frame, "friend built 6")
assert(robot_row.sub:find("1.4 km SE", 1, true), robot_row.sub)
local turret_row = row_with(frame, "friend built 4")
assert(turret_row.sub:find("4 places", 1, true) and turret_row.checkbox.state == true, turret_row.sub)
local next_button = turret_row.flow.children[6]
local prev_button = turret_row.flow.children[4]
assert(next_button.tags.since_you_left_step == 1 and prev_button.tags.since_you_left_step == -1)
assert(turret_row.flow.children[5].caption == "–/4")

-- Filters appear once there is more than one planet or player; here only one of each.
assert(not find_el(frame, function(el) return el.type == "drop-down" end), "no filters with nothing to filter")

-- Next/previous step through the turret spots and show where you are.
local visited_x = {}
for _ = 1, 4 do
  fire("on_gui_click", {player_index = 1, element = next_button})
  visited_x[#visited_x + 1] = you.remote_at[1]
  frame = you.gui.screen.since_you_left_frame
  next_button = row_with(frame, "friend built 4").flow.children[6]
end
local distinct = {}
for i = 1, 4 do distinct[visited_x[i]] = true end
assert(distinct[3000] and distinct[3200] and distinct[3400] and distinct[3600], "four clicks visit all four turrets")
fire("on_gui_click", {player_index = 1, element = next_button})
assert(you.remote_at[1] == visited_x[1], "fifth click wraps to the first")
frame = you.gui.screen.since_you_left_frame
prev_button = row_with(frame, "friend built 4").flow.children[4]
fire("on_gui_click", {player_index = 1, element = prev_button})
assert(you.remote_at[1] == visited_x[4], "previous wraps back to the last")
frame = you.gui.screen.since_you_left_frame
assert(row_with(frame, "friend built 4").flow.children[5].caption == "4/4")

-- Clicking a row's text or icon jumps there; the checkbox doesn't.
robot_row = row_with(frame, "friend built 6")
fire("on_gui_click", {player_index = 1, element = robot_row.title_label})
assert(you.remote_at[1] == 1002.5 and you.remote_at[2] == 1000)

-- Unticking a row hides its highlights; ticking shows them again.
local function turret_renders_visible()
  local seen, all_visible, none_visible = 0, true, true
  for _, area in ipairs(pending) do
    if area.group == "artillery-turret|built" then
      for _, r in ipairs(area.renders) do
        seen = seen + 1
        if r.visible == false then all_visible = false else none_visible = false end
      end
    end
  end
  assert(seen > 0)
  return all_visible, none_visible
end
for _, area in ipairs(pending) do if area.group == "artillery-turret|built" then area.seen = nil; area.visited = nil; area.hidden = nil
  for _, r in ipairs(area.renders) do r.visible = true end end end
local turret_toggle = row_with(frame, "friend built 4").checkbox
turret_toggle.state = false
fire("on_gui_checked_state_changed", {player_index = 1, element = turret_toggle})
local all_visible, none_visible = turret_renders_visible()
assert(none_visible, "unticked: turret highlights hidden")
assert(belt_area.renders[1].visible ~= false, "other areas untouched")
turret_toggle.state = true
fire("on_gui_checked_state_changed", {player_index = 1, element = turret_toggle})
all_visible = turret_renders_visible()
assert(all_visible, "ticked again: shown")
local at = you.remote_at[1]
fire("on_gui_click", {player_index = 1, element = turret_toggle})  -- a checkbox click must not jump
assert(you.remote_at[1] == at)

-- Looking at the belt area and away marks it seen: the row stays, dimmed, at the bottom; highlights hide.
you.position = {x = 4, y = 2}
nth_tick_handler()
assert(not belt_area.seen)
you.position = {x = 300, y = 300}
nth_tick_handler()
assert(belt_area.seen and #storage.pending[1] == 12, "seen, not removed")
for _, r in ipairs(belt_area.renders) do assert(r.valid and r.visible == false, "highlights hidden, not destroyed") end
frame = you.gui.screen.since_you_left_frame
rows = rows_of(frame)
assert(rows[#rows].title:find("friend built 10, removed 3", 1, true), "seen row moved to the bottom")
assert(rows[#rows].sub:find("seen", 1, true) and rows[#rows].title_label.style.font_color, "seen row dimmed")
assert(you.gui.top.since_you_left_button.number < 12, "button counts only unseen areas")

-- Mark all seen hides everything but keeps the rows; Clear seen removes them and the button.
local mark = find_el(frame, function(el) return el.tags.since_you_left_mark_seen end)
fire("on_gui_click", {player_index = 1, element = mark})
assert(#storage.pending[1] == 12 and you.gui.top.since_you_left_button.number == nil)
for _, area in ipairs(storage.pending[1]) do assert(area.seen) end
frame = you.gui.screen.since_you_left_frame
assert(tr(frame.children[1].children[1].caption) == "Since you left (0 new)")
local clear = find_el(frame, function(el) return el.tags.since_you_left_clear_seen end)
fire("on_gui_click", {player_index = 1, element = clear})
assert(#storage.pending[1] == 0, "Clear seen empties the list")
for _, r in ipairs(renders) do assert(not r.valid, "Clear seen removes every highlight") end
assert(not you.gui.screen.since_you_left_frame, "empty list closes")
assert(not you.gui.top.since_you_left_button, "button goes when there is nothing left")
fire("since-you-left-toggle", {player_index = 1})
assert(tr(you.printed[#you.printed]) == "Since you left: nothing new.")

-- Online-time cap marks an area seen on its own.
storage.pending[1] = {{id = 999, surface_index = 1, left = 0, right = 1, top = 0, bottom = 1, renders = {},
                       online_ticks = 2 * 60 * 60 * 60, built = 1, planned = 0, removed = 0, players = {[2] = true},
                       newest = 0}}
nth_tick_handler()
assert(storage.pending[1][1].seen)

-- Filters: two planets and two players give two drop-downs that narrow the list.
game.surfaces[2] = {name = "platform-2", platform = {name = "Platform 1"}, find_entity = find_entity}
storage.pending[1] = {
  {id = 1000, surface_index = 1, left = 0, right = 1, top = 0, bottom = 1, renders = {}, online_ticks = 0,
   built = 1, planned = 0, removed = 0, players = {[2] = true}, newest = 0, icon = "inserter", breakdown = ""},
  {id = 1001, surface_index = 2, left = 0, right = 1, top = 0, bottom = 1, renders = {}, online_ticks = 0,
   built = 2, planned = 0, removed = 0, players = {[0] = true}, newest = 0, icon = "inserter", breakdown = ""},
}
fire("since-you-left-toggle", {player_index = 1})
frame = you.gui.screen.since_you_left_frame
assert(#rows_of(frame) == 2)
assert(row_with(frame, "someone built 2").sub:find("on Platform 1", 1, true))
local surface_filter = find_el(frame, function(el) return el.tags.since_you_left_filter == "surface" end)
local player_filter = find_el(frame, function(el) return el.tags.since_you_left_filter == "player" end)
assert(surface_filter and player_filter, "both filters offered")
surface_filter.selected_index = 3  -- all, Nauvis, Platform 1
fire("on_gui_selection_state_changed", {player_index = 1, element = surface_filter})
frame = you.gui.screen.since_you_left_frame
rows = rows_of(frame)
assert(#rows == 1 and rows[1].title:find("someone built 2", 1, true), "surface filter narrows the list")
surface_filter = find_el(frame, function(el) return el.tags.since_you_left_filter == "surface" end)
assert(surface_filter.selected_index == 3, "filter remembered")
player_filter = find_el(frame, function(el) return el.tags.since_you_left_filter == "player" end)
player_filter.selected_index = 2  -- all, friend, someone
fire("on_gui_selection_state_changed", {player_index = 1, element = player_filter})
frame = you.gui.screen.since_you_left_frame
assert(#rows_of(frame) == 0, "filters combine")
storage.filters[1] = nil
fire("since-you-left-toggle", {player_index = 1})
storage.pending[1] = {}

-- Your own builds never show up for you.
local areas = mod.cluster_changes({{t = 1, p = 1, s = 1, x = 0, y = 0, n = "a"},
  {t = 1, p = 1, s = 1, x = 1, y = 0, n = "a"}}, 0, 1)
assert(#areas == 0)

-- A player gone for over a week of game time no longer holds back cleanup.
friend.connected = false
storage.last_seen[2] = 300
game.tick = 400
fire("on_built_entity", {player_index = 1, entity = entity("transport-belt", 0, 0)})
you.connected = false
fire("on_player_left_game", {player_index = 1})
assert(#storage.changes == 1, "kept while friend may still come back")
game.tick = 300 + 7 * 24 * 60 * 60 * 60 + 1
fire("on_player_left_game", {player_index = 1})
assert(#storage.changes == 0, "dropped once friend has been gone a week")

print("since-you-left: all checks passed")

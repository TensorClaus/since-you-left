-- Plain-Lua check of the since-you-left mod with stubbed Factorio globals.
-- Run from the repo root: lua tests/since_you_left_test.lua

local handlers, nth_tick_handler, renders = {}, nil, {}

local function new_gui_element(name)
  local element = {name = name, style = {}, children = {}, valid = true}
  function element.add(spec)
    local child = new_gui_element(spec.name)
    child.type, child.caption, child.tags, child.state = spec.type, spec.caption, spec.tags or {}, spec.state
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
          physical_position = {x = 0, y = 0}, physical_surface_index = 1,
          gui = {screen = new_gui_element()}, printed = {},
          print = function(msg) end, set_controller = function(spec) end}
end

local players = {new_player(1, "you"), new_player(2, "friend")}
local you, friend = players[1], players[2]
you.print = function(msg) you.printed[#you.printed + 1] = msg end
-- Like the real API, a remote-view jump moves position (the camera) but not physical_position.
you.set_controller = function(spec) you.remote_at = spec.position; you.position = {x = spec.position[1], y = spec.position[2]} end

storage = {}
local live_ghosts, live_marked = {}, {}
local function find_entity(name, pos)
  local key = pos[1] .. ":" .. pos[2]
  if name == "entity-ghost" then return live_ghosts[key] or nil end
  return live_marked[name .. ":" .. key] and {to_be_deconstructed = function() return true end} or nil
end
game = {tick = 0, players = players, get_player = function(i) return players[i] end,
        surfaces = {[1] = {find_entity = find_entity}, [2] = {find_entity = find_entity}}}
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

-- The list: one row per area, repeats grouped, a checkbox per row, a breakdown under mixed areas.
local frame = you.gui.screen.since_you_left_frame
assert(frame and frame.valid, "list opened on join")
local list = frame.children[1]
local rows, labels = {}, 0
for _, child in ipairs(list.children) do
  if child.type == "flow" then rows[#rows + 1] = child elseif child.type == "label" then labels = labels + 1 end
end
assert(#rows == 8, "turrets share a row, the two single-belt-type areas share a row: got " .. #rows)
assert(labels == 1, "breakdown shown under the one mixed area")
local function row_with(text)
  for _, row in ipairs(rows) do
    if row.children[2].caption:find(text, 1, true) then return row end
  end
end
local turret_row = row_with("4 spots")
assert(turret_row and turret_row.children[1].type == "checkbox" and turret_row.children[1].state == true)
local turret_button = turret_row.children[2]
local visited_x = {}
for _ = 1, 5 do
  fire("on_gui_click", {player_index = 1, element = turret_button})
  visited_x[#visited_x + 1] = you.remote_at[1]
end
local distinct = {}
for i = 1, 4 do distinct[visited_x[i]] = true end
assert(distinct[3000] and distinct[3200] and distinct[3400] and distinct[3600], "four clicks visit all four turrets")
assert(visited_x[5] == visited_x[1], "fifth click wraps to the first")
assert(turret_button.caption:find("%(1/4%)"), turret_button.caption)
local inserter_row = row_with("[entity=inserter] friend: +6")
fire("on_gui_click", {player_index = 1, element = inserter_row.children[2]})
assert(you.remote_at[1] == 1002.5 and you.remote_at[2] == 1000)

-- Unticking a row hides its highlights; ticking shows them again.
local turret_toggle = turret_row.children[1]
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
turret_toggle.state = false
fire("on_gui_checked_state_changed", {player_index = 1, element = turret_toggle})
local all_visible, none_visible = turret_renders_visible()
assert(none_visible, "unticked: turret highlights hidden")
assert(belt_area.renders[1].visible ~= false, "other areas untouched")
turret_toggle.state = true
fire("on_gui_checked_state_changed", {player_index = 1, element = turret_toggle})
all_visible = turret_renders_visible()
assert(all_visible, "ticked again: shown")
fire("on_gui_click", {player_index = 1, element = turret_toggle})  -- a checkbox click must not jump
assert(you.remote_at[1] == 1002.5)

-- Looking at an area in remote view or panning the map is not a visit: nothing clears.
you.position = {x = 4, y = 2}
nth_tick_handler()
you.position = {x = 300, y = 300}
nth_tick_handler()
assert(#storage.pending[1] == 12, "camera movement doesn't dismiss")

-- Walking into the belt area and away again clears it, and the open list updates.
you.physical_position = {x = 4, y = 2}
nth_tick_handler()
assert(#storage.pending[1] == 12)
you.physical_position = {x = 300, y = 300}
nth_tick_handler()
assert(#storage.pending[1] == 11, "visited area dismissed")
for _, r in ipairs(belt_area.renders) do assert(not r.valid, "its renders destroyed") end
assert(not frame.valid, "old list replaced")
frame = you.gui.screen.since_you_left_frame
assert(frame and frame.caption == "Since you left: 11 area(s)", "list rebuilt with the new count")

-- A spot that clears while clicking through a group doesn't make the next click skip one.
local function find_turret_button()
  for _, child in ipairs(frame.children[1].children) do
    if child.type == "flow" and child.children[2].caption:find("spots", 1, true) then return child.children[2] end
  end
end
turret_button = find_turret_button()
fire("on_gui_click", {player_index = 1, element = turret_button})
local cleared_x = you.remote_at[1]
you.physical_position = {x = cleared_x, y = -2000}
nth_tick_handler()
you.physical_position = {x = 300, y = 300}
nth_tick_handler()
assert(#storage.pending[1] == 10, "walked-through turret dismissed")
frame = you.gui.screen.since_you_left_frame
turret_button = find_turret_button()
assert(cleared_x == visited_x[2], "second spot in order was the one cleared")
local order_after = {}
for _ = 1, 3 do
  fire("on_gui_click", {player_index = 1, element = turret_button})
  order_after[#order_after + 1] = you.remote_at[1]
end
assert(order_after[1] == visited_x[3] and order_after[2] == visited_x[4] and order_after[3] == visited_x[1],
  "clicks carry on from the cleared spot without skipping one")

-- Clear all removes every highlight and closes the list.
local clear_button = frame.children[2].children[1]
assert(clear_button.caption == "Clear all")
fire("on_gui_click", {player_index = 1, element = clear_button})
assert(#storage.pending[1] == 0, "Clear all empties the list")
for _, r in ipairs(renders) do assert(not r.valid, "Clear all removes every highlight") end
assert(not frame.valid and not you.gui.screen.since_you_left_frame, "Clear all closes the list")

-- Online-time cap still clears areas on its own.
storage.pending[1] = {{id = 999, surface_index = 1, left = 0, right = 1, top = 0, bottom = 1, renders = {},
                       online_ticks = 2 * 60 * 60 * 60}}
nth_tick_handler()
assert(#storage.pending[1] == 0)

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

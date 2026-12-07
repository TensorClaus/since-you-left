-- Records who built/removed what; on join, shows each player the areas others changed while they were away.
-- Game ticks only, never real time: every peer runs this and must stay deterministic.
-- All player-facing text is in locale/en/locale.cfg under [since-you-left].

local mod_gui = require("mod-gui")

local CELL_SIZE = 4                 -- changes in touching 4x4 cells (diagonals too) form one area: gaps of 4-8 tiles
local OUTLINE_PADDING = 1
local MAX_AREAS_SHOWN = 100         -- biggest areas (by tiles covered) win when there are more
local MAX_OUTLINES = 5000           -- per-entity outlines drawn per join; past this, areas get only the map box
local BREAKDOWN_KINDS = 6           -- entity types listed per row before "and N more"
local MAX_RECORDS = 100000          -- stored changes; the oldest tenth is dropped when this is reached
local STALE_PLAYER_TICKS = 7 * 24 * 60 * 60 * 60  -- players gone longer (game time) stop holding back cleanup
local DISMISS_AFTER_TICKS = 2 * 60 * 60 * 60  -- 2h of the player's online time
local CHECK_INTERVAL = 60
local VISIT_MARGIN = 4
local BUILT_COLOR = {r = 0.2, g = 0.9, b = 0.3, a = 0.9}
local REMOVED_COLOR = {r = 0.95, g = 0.25, b = 0.2, a = 0.9}
local PLANNED_COLOR = {r = 0.3, g = 0.6, b = 1, a = 0.9}
local SEEN_COLOR = {r = 0.6, g = 0.6, b = 0.6}
local GUI_NAME = "since_you_left_frame"
local BUTTON_NAME = "since_you_left_button"
local TOGGLE_INPUT = "since-you-left-toggle"  -- hotkey, defined in data.lua
local MAX_NAMES = 2                 -- player names spelled out in a row before "and N others"

local function init_storage()
  storage.changes = storage.changes or {}
  storage.last_seen = storage.last_seen or {}
  storage.pending = storage.pending or {}
  storage.ghost_owner = storage.ghost_owner or {}   -- key -> ghost snapshot; stale entries are dropped on join
  for key, ghost in pairs(storage.ghost_owner) do
    if type(ghost) ~= "table" then storage.ghost_owner[key] = nil end  -- 0.1.0/0.1.1 stored a bare player index
  end
  storage.decon_owner = storage.decon_owner or {}   -- key -> mark snapshot; stale entries are dropped on join
  for key, mark in pairs(storage.decon_owner) do
    if type(mark) ~= "table" then storage.decon_owner[key] = nil end  -- up to 1.2.0 stored a bare player index
  end
  storage.next_area_id = storage.next_area_id or 1
  storage.group_cursor = storage.group_cursor or {}
  storage.gui_location = storage.gui_location or {}  -- player index -> where they last left the list window
  storage.filters = storage.filters or {}            -- player index -> {surface = index?, player = index?}
end

local function position_key(entity)
  local p = entity.position
  return entity.surface_index .. ":" .. p.x .. ":" .. p.y
end

local function is_ghost(entity)
  return entity.type == "entity-ghost" or entity.type == "tile-ghost"
end

local function snapshot(entity, player_index, name)
  local p, box = entity.position, entity.bounding_box
  return {
    t = game.tick, p = player_index, s = entity.surface_index, x = p.x, y = p.y, n = name,
    l = box.left_top.x, u = box.left_top.y, rx = box.right_bottom.x, d = box.right_bottom.y,
  }
end

local function record(entity, player_index, removed)
  local change = snapshot(entity, player_index, entity.name)
  change.r = removed or nil
  local changes = storage.changes
  changes[#changes + 1] = change
  if #changes > MAX_RECORDS then
    local keep_from = math.floor(MAX_RECORDS / 10)
    local kept = {}
    for i = keep_from, #changes do kept[#kept + 1] = changes[i] end
    storage.changes = kept
  end
end

-- Records older than every offline player's last visit are no longer needed by anyone.
-- Someone who joined once and never came back would keep every record forever, so long absences don't count.
local function prune_records()
  local cutoff = game.tick
  for index, tick in pairs(storage.last_seen) do
    local player = game.get_player(index)
    if player and not player.connected and tick < cutoff and game.tick - tick < STALE_PLAYER_TICKS then
      cutoff = tick
    end
  end
  local changes = storage.changes
  local first_needed = #changes + 1
  for i = 1, #changes do
    if changes[i].t >= cutoff then first_needed = i break end
  end
  if first_needed == 1 then return end
  local kept = {}
  for i = first_needed, #changes do kept[#kept + 1] = changes[i] end
  storage.changes = kept
end

-- Pure: groups changes into areas of touching cells, biggest first. Exposed for the test.
local function cluster_changes(changes, since_tick, viewer_index)
  local cells, cell_list = {}, {}
  for _, c in ipairs(changes) do
    if c.t >= since_tick and c.p ~= viewer_index then
      local cx, cy = math.floor(c.x / CELL_SIZE), math.floor(c.y / CELL_SIZE)
      local key = c.s .. ":" .. cx .. ":" .. cy
      local cell = cells[key]
      if not cell then
        cell = {s = c.s, cx = cx, cy = cy, items = {}}
        cells[key] = cell
        cell_list[#cell_list + 1] = cell
      end
      cell.items[#cell.items + 1] = c
    end
  end

  local areas = {}
  for _, start in ipairs(cell_list) do
    if not start.done then
      local area = {surface_index = start.s, built = 0, removed = 0, planned = 0, players = {}, names = {}, kinds = {},
                    weight = 0, items = {}, newest = 0,
                    left = math.huge, top = math.huge, right = -math.huge, bottom = -math.huge}
      local stack = {start}
      start.done = true
      while #stack > 0 do
        local cell = table.remove(stack)
        for _, c in ipairs(cell.items) do
          if c.r then area.removed = area.removed + 1 else
            if c.planned then area.planned = area.planned + 1 else area.built = area.built + 1 end
            area.names[c.n] = (area.names[c.n] or 0) + 1
          end
          area.players[c.p or 0] = true
          area.kinds[c.n] = (area.kinds[c.n] or 0) + 1
          area.items[#area.items + 1] = c
          if c.t > area.newest then area.newest = c.t end
          -- Records from before 0.1.1 have no footprint; fall back to the centre point.
          local l, u, r, d = c.l or c.x, c.u or c.y, c.rx or c.x, c.d or c.y
          area.weight = area.weight + math.max(1, math.floor((r - l) * (d - u) + 0.5))
          if l < area.left then area.left = l end
          if r > area.right then area.right = r end
          if u < area.top then area.top = u end
          if d > area.bottom then area.bottom = d end
        end
        for dx = -1, 1 do
          for dy = -1, 1 do
            local neighbour = cells[cell.s .. ":" .. (cell.cx + dx) .. ":" .. (cell.cy + dy)]
            if neighbour and not neighbour.done then
              neighbour.done = true
              stack[#stack + 1] = neighbour
            end
          end
        end
      end
      local top_count = 0
      for name, count in pairs(area.names) do
        if count > top_count then area.top_name, top_count = name, count end
      end
      local kinds = {}
      for name, count in pairs(area.kinds) do kinds[#kinds + 1] = {name = name, count = count} end
      table.sort(kinds, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return a.name < b.name
      end)
      -- Areas of one entity type (a lone turret, a single belt) group into one list row per type and colour.
      if #kinds == 1 then
        local colour = area.built > 0 and "built" or area.planned > 0 and "planned" or "removed"
        area.group, area.top_name = kinds[1].name .. "|" .. colour, kinds[1].name
      end
      local parts = {}
      for i = 1, math.min(#kinds, BREAKDOWN_KINDS) do
        parts[#parts + 1] = "[entity=" .. kinds[i].name .. "]×" .. kinds[i].count
      end
      if #kinds > BREAKDOWN_KINDS then parts[#parts + 1] = "and " .. (#kinds - BREAKDOWN_KINDS) .. " more" end
      area.breakdown = table.concat(parts, "  ")
      area.icon = area.top_name or kinds[1].name  -- an area of only removals has no top_name
      area.names, area.kinds = nil, nil
      areas[#areas + 1] = area
    end
  end

  table.sort(areas, function(a, b)
    if a.weight ~= b.weight then return a.weight > b.weight end
    return a.built + a.planned > b.built + b.planned
  end)
  while #areas > MAX_AREAS_SHOWN do table.remove(areas) end
  return areas
end

-- "alice", "alice and bob", or "alice and 3 others" for a set of player indices (0 = unknown).
local function player_names(players)
  local names = {}
  for index in pairs(players) do
    local player = index ~= 0 and game.get_player(index)
    names[#names + 1] = player and player.name or false
  end
  table.sort(names, function(a, b)
    if a == false or b == false then return b == false and a ~= false end
    return a < b
  end)
  local function name(i) return names[i] or {"since-you-left.someone"} end
  if #names == 1 then return name(1) end
  if #names <= MAX_NAMES then return {"since-you-left.names-2", name(1), name(2)} end
  return {"since-you-left.names-more", name(1), #names - 1}
end

-- "built 12, planned 3, removed 4"
local function actions(area)
  local parts = {""}
  local function add(key, n)
    if n == 0 then return end
    if #parts > 1 then parts[#parts + 1] = ", " end
    parts[#parts + 1] = {"since-you-left." .. key, n}
  end
  add("built", area.built)
  add("planned", area.planned)
  add("removed", area.removed)
  return parts
end

-- "alice and bob built 12, removed 4"
local function describe(area)
  return {"since-you-left.row-title", player_names(area.players), actions(area)}
end

-- Rich-text icon plus description, for labels drawn in the world and on the map.
local function map_label(area)
  return {"", area.icon and ("[entity=" .. area.icon .. "] ") or "", describe(area)}
end

local function time_ago(ticks)
  local minutes = math.floor(ticks / 3600)
  if minutes < 1 then return {"since-you-left.time-just-now"} end
  if minutes < 60 then return {"since-you-left.time-minutes", minutes} end
  local hours = math.floor(minutes / 60)
  if hours < 24 then return {"since-you-left.time-hours", hours} end
  return {"since-you-left.time-days", math.floor(hours / 24)}
end

local function surface_label(surface_index)
  local surface = game.surfaces[surface_index]
  if not surface then return "?" end
  if surface.platform then return surface.platform.name end
  if surface.planet then return {"space-location-name." .. surface.planet.name} end
  return surface.name
end

-- Eight-point compass; y grows southwards in Factorio. 0.4142 = tan(22.5 degrees).
local function compass(dx, dy)
  local ns, ew = dy < 0 and "n" or "s", dx > 0 and "e" or "w"
  local ax, ay = math.abs(dx), math.abs(dy)
  if ax < ay * 0.4142 then return ns end
  if ay < ax * 0.4142 then return ew end
  return ns .. ew
end

-- "340 m NE" from the player's character (not the camera), or "on Vulcanus" for another surface.
local function where(player, area)
  local pos = player.physical_position or player.position
  local surface_index = player.physical_surface_index or player.surface_index
  if surface_index ~= area.surface_index then return {"since-you-left.on-surface", surface_label(area.surface_index)} end
  local dx = (area.left + area.right) / 2 - pos.x
  local dy = (area.top + area.bottom) / 2 - pos.y
  local distance = math.floor(math.sqrt(dx * dx + dy * dy) + 0.5)
  if distance < 16 then return {"since-you-left.distance-here"} end
  local direction = {"since-you-left.dir-" .. compass(dx, dy)}
  if distance < 1000 then return {"since-you-left.distance-m", distance, direction} end
  return {"since-you-left.distance-km", math.floor(distance / 100) / 10, direction}
end

local function entity_sprite(name)
  local path = name and ("entity/" .. name)
  if path and helpers.is_valid_sprite_path(path) then return path end
  return nil
end

-- Returns how many per-entity outlines it drew, so the caller can keep to MAX_OUTLINES.
local function draw_area(area, player_index, outline_budget)
  local color = area.built > 0 and BUILT_COLOR or area.planned > 0 and PLANNED_COLOR or REMOVED_COLOR
  local players = {player_index}
  local renders = {}
  local drawn = 0
  if #area.items <= outline_budget then
    for _, c in ipairs(area.items) do
      local item_color = c.r and REMOVED_COLOR or c.planned and PLANNED_COLOR or BUILT_COLOR
      renders[#renders + 1] = rendering.draw_rectangle{
        color = item_color, width = 2, filled = false,
        left_top = {(c.l or c.x - 0.4) - 0.05, (c.u or c.y - 0.4) - 0.05},
        right_bottom = {(c.rx or c.x + 0.4) + 0.05, (c.d or c.y + 0.4) + 0.05},
        surface = area.surface_index, players = players,
      }
    end
    drawn = #area.items
  end
  local label = map_label(area)
  local label_at = {(area.left + area.right) / 2, area.top - 1.2}
  renders[#renders + 1] = rendering.draw_text{
    text = label, use_rich_text = true, color = color, scale = 1.5, target = label_at, alignment = "center",
    surface = area.surface_index, players = players,
  }
  -- On the map a single entity is a dot, so the map keeps a dashed box around the whole area.
  local l, t = area.left - OUTLINE_PADDING, area.top - OUTLINE_PADDING
  local r, b = area.right + OUTLINE_PADDING, area.bottom + OUTLINE_PADDING
  local corners = {{l, t}, {r, t}, {r, b}, {l, b}}
  for i = 1, 4 do
    renders[#renders + 1] = rendering.draw_line{
      color = color, width = 3, dash_length = 1, gap_length = 0.5, from = corners[i], to = corners[i % 4 + 1],
      surface = area.surface_index, players = players, render_mode = "chart",
    }
  end
  renders[#renders + 1] = rendering.draw_text{
    text = label, use_rich_text = true, color = color, scale = 1.5, target = {(l + r) / 2, t - 1},
    alignment = "center", surface = area.surface_index, players = players, render_mode = "chart",
  }
  area.renders = renders
  area.items = nil  -- drawn; not worth keeping in the save
  return drawn
end

local function set_visible(area, visible)
  area.hidden = not visible or nil
  for _, render in ipairs(area.renders) do
    if render.valid then render.visible = visible end
  end
end

-- Seen areas stay in the list, dimmed, with their highlights hidden; the eye checkbox shows them again.
local function mark_seen(area)
  area.seen = true
  set_visible(area, false)
end

local function dismiss(player_index, area_id)
  local pending = storage.pending[player_index]
  if not pending then return end
  for i, area in ipairs(pending) do
    if area.id == area_id then
      for _, render in ipairs(area.renders) do
        if render.valid then render.destroy() end
      end
      table.remove(pending, i)
      return
    end
  end
end

local function unseen_count(pending)
  local n = 0
  for _, area in ipairs(pending or {}) do
    if not area.seen then n = n + 1 end
  end
  return n
end

local function group_members(pending, group)
  local members = {}
  for _, area in ipairs(pending) do
    if area.group == group then members[#members + 1] = area end
  end
  return members
end

-- One area summing a group's counts and players, for the list row label.
local function group_total(members)
  local total = {built = 0, planned = 0, removed = 0, players = {}, newest = 0, seen = true}
  for _, area in ipairs(members) do
    total.built, total.planned, total.removed = total.built + area.built, total.planned + area.planned,
                                                total.removed + area.removed
    total.icon = area.icon
    if area.newest > total.newest then total.newest = area.newest end
    total.seen = total.seen and area.seen or false
    for index in pairs(area.players) do total.players[index] = true end
  end
  return total
end

local function jump_to(player, area)
  player.set_controller{type = defines.controllers.remote, surface = area.surface_index,
                        position = {(area.left + area.right) / 2, (area.top + area.bottom) / 2}}
end

---------------------------------------------------------------------------------------------------
-- The button at the top left: shows how many areas are new, opens the list.

local function update_button(player)
  local flow = mod_gui.get_button_flow(player)
  local button = flow[BUTTON_NAME]
  local pending = storage.pending[player.index] or {}
  if #pending == 0 then
    if button then button.destroy() end
    return
  end
  if not button then
    button = flow.add{type = "sprite-button", name = BUTTON_NAME, sprite = "item/radar",
                      style = mod_gui.button_style, tags = {since_you_left_open = true}}
  end
  local unseen = unseen_count(pending)
  button.number = unseen > 0 and unseen or nil
  button.tooltip = {"since-you-left.button-tooltip", unseen, #pending - unseen}
end

---------------------------------------------------------------------------------------------------
-- The list window.

local function close_gui(player)
  local frame = player.gui.screen[GUI_NAME]
  if frame then
    storage.gui_location[player.index] = frame.location
    frame.destroy()
  end
end

local function passes_filter(area, filter)
  if filter.surface and area.surface_index ~= filter.surface then return false end
  if filter.player and not area.players[filter.player] then return false end
  return true
end

-- A drop-down whose tags carry the value behind each item; -1 stands for "all".
local function add_filter(parent, kind, all_caption, options, selected)
  local items, values = {all_caption}, {-1}
  local selected_index = 1
  for _, option in ipairs(options) do
    items[#items + 1] = {"since-you-left.filter-count", option.caption, option.count}
    values[#values + 1] = option.value
    if option.value == selected then selected_index = #values end
  end
  parent.add{type = "drop-down", items = items, selected_index = selected_index,
             tags = {since_you_left_filter = kind, values = values}}
end

-- Only offered when there is more than one surface or player to choose from.
local function add_filters(frame, pending, filter)
  local surfaces, players, surface_options, player_options = {}, {}, {}, {}
  for _, area in ipairs(pending) do
    if not surfaces[area.surface_index] then
      surfaces[area.surface_index] = {value = area.surface_index, caption = surface_label(area.surface_index), count = 0}
      surface_options[#surface_options + 1] = surfaces[area.surface_index]
    end
    surfaces[area.surface_index].count = surfaces[area.surface_index].count + 1
    for index in pairs(area.players) do
      if not players[index] then
        local player = index ~= 0 and game.get_player(index)
        players[index] = {value = index, caption = player and player.name or {"since-you-left.someone"}, count = 0,
                          sort = player and player.name or "~"}
        player_options[#player_options + 1] = players[index]
      end
      players[index].count = players[index].count + 1
    end
  end
  table.sort(surface_options, function(a, b) return a.value < b.value end)
  table.sort(player_options, function(a, b) return a.sort < b.sort end)
  if #surface_options < 2 and #player_options < 2 then return end
  local row = frame.add{type = "flow", direction = "horizontal"}
  if #surface_options >= 2 then
    add_filter(row, "surface", {"since-you-left.all-surfaces"}, surface_options, filter.surface)
  end
  if #player_options >= 2 then
    add_filter(row, "player", {"since-you-left.all-players"}, player_options, filter.player)
  end
end

-- One row: eye checkbox, entity icon, two lines of text, and for groups previous/next buttons.
-- Clicking the icon or the text jumps there.
local function add_row(list, row)
  local flow = list.add{type = "flow", direction = "horizontal"}
  flow.style.vertical_align = "center"
  flow.style.horizontal_spacing = 8
  local toggle_tags = {since_you_left_toggle = true}
  for k, v in pairs(row.target) do toggle_tags[k] = v end
  flow.add{type = "checkbox", state = row.visible, tags = toggle_tags, tooltip = {"since-you-left.eye-tooltip"}}
  flow.add{type = "sprite-button", style = "slot_button", sprite = row.icon, tags = row.jump, tooltip = row.tooltip}
  local text = flow.add{type = "flow", direction = "vertical"}
  text.style.vertical_spacing = 0
  text.style.horizontally_stretchable = true
  local title = text.add{type = "label", caption = row.title, tags = row.jump, tooltip = row.tooltip}
  local sub = text.add{type = "label", caption = row.sub, tags = row.jump, tooltip = row.tooltip}
  sub.style.font_color = SEEN_COLOR
  if row.seen then title.style.font_color = SEEN_COLOR end
  if row.group then
    flow.add{type = "button", style = "tool_button", caption = "<", tooltip = {"since-you-left.previous-spot"},
             tags = {since_you_left_group = row.group, since_you_left_step = -1}}
    flow.add{type = "label", caption = row.position}
    flow.add{type = "button", style = "tool_button", caption = ">", tooltip = {"since-you-left.next-spot"},
             tags = {since_you_left_group = row.group, since_you_left_step = 1}}
  end
end

-- "2 h ago  ·  340 m NE", or "seen" in place of the distance. Groups pass their place count instead.
local function sub_line(player, area, places)
  local parts = {"", time_ago(game.tick - area.newest), "  ·  "}
  if area.seen then
    parts[#parts + 1] = {"since-you-left.seen"}
  elseif places then
    parts[#parts + 1] = {"since-you-left.places", places}
  else
    parts[#parts + 1] = where(player, area)
  end
  return parts
end

-- Where the spot cursor of a group stands, as "2/9", or "–/9" before the first click.
local function group_position(player, group, members)
  local cursor = storage.group_cursor[player.index]
  local id = cursor and cursor[group]
  for i, member in ipairs(members) do
    if member.id == id then return i .. "/" .. #members end
  end
  return "–/" .. #members
end

local function open_gui(player)
  local old = player.gui.screen[GUI_NAME]
  local location = old and old.location or storage.gui_location[player.index]
  close_gui(player)
  local pending = storage.pending[player.index] or {}
  if #pending == 0 then
    player.print({"since-you-left.nothing-new"})
    return
  end
  local frame = player.gui.screen.add{type = "frame", name = GUI_NAME, direction = "vertical"}
  if location then frame.location = location else frame.auto_center = true end

  -- Title bar: drag it to move the window, X to close.
  local bar = frame.add{type = "flow", direction = "horizontal"}
  bar.drag_target = frame
  bar.add{type = "label", style = "frame_title", ignored_by_interaction = true,
          caption = {"since-you-left.window-title", unseen_count(pending)}}
  local handle = bar.add{type = "empty-widget", style = "draggable_space_header", ignored_by_interaction = true}
  handle.style.horizontally_stretchable = true
  handle.style.height = 24
  handle.style.right_margin = 4
  bar.add{type = "sprite-button", style = "frame_action_button", sprite = "utility/close",
          tooltip = {"since-you-left.close-tooltip"}, tags = {since_you_left_close = true}}

  local filter = storage.filters[player.index] or {}
  add_filters(frame, pending, filter)

  local list = frame.add{type = "scroll-pane", direction = "vertical"}
  list.style.maximal_height = 500
  list.style.minimal_width = 360

  -- Rows not yet seen first, then seen ones; a group sits where its first member would.
  local visible = {}
  for _, area in ipairs(pending) do
    if passes_filter(area, filter) then visible[#visible + 1] = area end
  end
  local group_counts = {}
  for _, area in ipairs(visible) do
    if area.group then group_counts[area.group] = (group_counts[area.group] or 0) + 1 end
  end
  local rows, shown = {}, {}
  for _, area in ipairs(visible) do
    local spots = area.group and group_counts[area.group] or 1
    if spots > 1 then
      if not shown[area.group] then
        shown[area.group] = true
        local members = group_members(visible, area.group)
        local total = group_total(members)
        local any_visible = false
        for _, member in ipairs(members) do any_visible = any_visible or not member.hidden end
        rows[#rows + 1] = {
          seen = total.seen, visible = any_visible, icon = entity_sprite(total.icon), group = area.group,
          title = describe(total), position = group_position(player, area.group, members),
          sub = sub_line(player, total, spots),
          tooltip = {"since-you-left.group-tooltip", members[1].breakdown},
          target = {since_you_left_group = area.group},
          jump = {since_you_left_group = area.group, since_you_left_step = 1},
        }
      end
    else
      rows[#rows + 1] = {
        seen = area.seen, visible = not area.hidden, icon = entity_sprite(area.icon),
        title = describe(area), sub = sub_line(player, area),
        tooltip = {"since-you-left.row-tooltip", area.breakdown},
        target = {since_you_left_area = area.id}, jump = {since_you_left_area = area.id},
      }
    end
  end
  for _, seen in ipairs({false, true}) do
    for _, row in ipairs(rows) do
      if (row.seen or false) == seen then add_row(list, row) end
    end
  end
  if #rows == 0 then list.add{type = "label", caption = {"since-you-left.filter-empty"}} end

  local buttons = frame.add{type = "flow", direction = "horizontal"}
  buttons.add{type = "button", caption = {"since-you-left.mark-all-seen"}, tags = {since_you_left_mark_seen = true},
              tooltip = {"since-you-left.mark-all-seen-tooltip"}}
  buttons.add{type = "button", caption = {"since-you-left.clear-seen"}, tags = {since_you_left_clear_seen = true},
              tooltip = {"since-you-left.clear-seen-tooltip"}}
end

local function toggle_gui(player)
  if player.gui.screen[GUI_NAME] then close_gui(player) else open_gui(player) end
end

-- After areas change, rebuild the open list in place, or close it once empty; keep the button in step.
local function refresh_gui(player)
  update_button(player)
  if not player.gui.screen[GUI_NAME] then return end
  if #(storage.pending[player.index] or {}) > 0 then open_gui(player) else close_gui(player) end
end

local function mark_all_seen(player)
  for _, area in ipairs(storage.pending[player.index] or {}) do mark_seen(area) end
  refresh_gui(player)
end

local function clear_seen(player)
  local pending = storage.pending[player.index] or {}
  for i = #pending, 1, -1 do
    if pending[i].seen then dismiss(player.index, pending[i].id) end
  end
  if #pending == 0 then storage.group_cursor[player.index] = nil end
  refresh_gui(player)
end

-- Steps through a group's spots. The cursor remembers an area id, so it survives the list changing.
-- Members are in ascending id order.
local function step_group(player, group, step)
  local members = group_members(storage.pending[player.index] or {}, group)
  if #members == 0 then return end
  storage.group_cursor[player.index] = storage.group_cursor[player.index] or {}
  local cursor = storage.group_cursor[player.index]
  local current
  for i, member in ipairs(members) do
    if member.id == cursor[group] then current = i end
  end
  local target
  if current then
    target = (current - 1 + step) % #members + 1
  else
    target = step > 0 and 1 or #members
  end
  cursor[group] = members[target].id
  jump_to(player, members[target])
  refresh_gui(player)
end

---------------------------------------------------------------------------------------------------

-- Ghosts still standing are "planned"; built or cancelled ones were removed from ghost_owner already.
local function unbuilt_ghosts()
  local planned = {}
  for key, ghost in pairs(storage.ghost_owner) do
    local surface = game.surfaces[ghost.s]
    if surface and surface.find_entity("entity-ghost", {ghost.x, ghost.y}) then
      ghost.planned = true
      planned[#planned + 1] = ghost
    else
      storage.ghost_owner[key] = nil
    end
  end
  return planned
end

-- Marks whose entity is gone (destroyed by biters or a script) would otherwise stay forever.
local function prune_decon_marks()
  for key, mark in pairs(storage.decon_owner) do
    local surface = game.surfaces[mark.s]
    local entity = surface and surface.find_entity(mark.n, {mark.x, mark.y})
    if not (entity and entity.to_be_deconstructed()) then storage.decon_owner[key] = nil end
  end
end

-- A deleted surface (a destroyed space platform, say) would crash drawing and jumping, so forget everything on it.
local function forget_missing_surfaces()
  local function gone(surface_index) return not game.surfaces[surface_index] end
  local kept = {}
  for _, c in ipairs(storage.changes) do
    if not gone(c.s) then kept[#kept + 1] = c end
  end
  storage.changes = kept
  for _, owners in pairs({storage.ghost_owner, storage.decon_owner}) do
    for key, entry in pairs(owners) do
      if gone(entry.s) then owners[key] = nil end
    end
  end
  for index, pending in pairs(storage.pending) do
    local before = #pending
    for i = #pending, 1, -1 do
      if gone(pending[i].surface_index) then dismiss(index, pending[i].id) end
    end
    local player = game.get_player(index)
    if player and #pending ~= before then refresh_gui(player) end
  end
  for _, filter in pairs(storage.filters) do
    if filter.surface and gone(filter.surface) then filter.surface = nil end
  end
end

-- The list no longer opens on join: a chat line and the button's number say there is something new.
local function on_player_joined(event)
  local index = event.player_index
  local player = game.get_player(index)
  local since = storage.last_seen[index]
  if since then
    local pending = storage.pending[index] or {}
    storage.pending[index] = pending
    -- Rows seen last time have done their job.
    for i = #pending, 1, -1 do
      if pending[i].seen then dismiss(index, pending[i].id) end
    end
    local candidates = unbuilt_ghosts()
    for _, change in ipairs(storage.changes) do candidates[#candidates + 1] = change end
    -- A planned area keeps its blue label until visited, even if robots finish it meanwhile (see README).
    local outline_budget = MAX_OUTLINES
    local new_areas, who = 0, {}
    for _, area in ipairs(cluster_changes(candidates, since, index)) do
      area.id = storage.next_area_id
      storage.next_area_id = storage.next_area_id + 1
      area.online_ticks = 0
      outline_budget = outline_budget - draw_area(area, index, outline_budget)
      pending[#pending + 1] = area
      new_areas = new_areas + 1
      for p in pairs(area.players) do who[p] = true end
    end
    if new_areas > 0 then player.print({"since-you-left.join-message", player_names(who), new_areas}) end
  end
  storage.last_seen[index] = game.tick
  prune_records()
  prune_decon_marks()
  refresh_gui(player)
end

local function on_player_left(event)
  storage.last_seen[event.player_index] = game.tick
  prune_records()
end

-- An area counts as seen when the player has looked at it and then looked away, or after the online-time cap.
-- player.position follows the camera in remote view and on the map, so looking counts, not only walking there.
local function check_visits()
  for index, pending in pairs(storage.pending) do
    local player = game.get_player(index)
    if player and player.connected and #pending > 0 then
      local pos, surface_index = player.position, player.surface_index
      local changed = false
      for _, area in ipairs(pending) do
        if not area.seen then
          area.online_ticks = area.online_ticks + CHECK_INTERVAL
          local inside = surface_index == area.surface_index
            and pos.x >= area.left - VISIT_MARGIN and pos.x <= area.right + VISIT_MARGIN
            and pos.y >= area.top - VISIT_MARGIN and pos.y <= area.bottom + VISIT_MARGIN
          if inside then area.visited = true end
          if (area.visited and not inside) or area.online_ticks >= DISMISS_AFTER_TICKS then
            mark_seen(area)
            changed = true
          end
        end
      end
      if changed then refresh_gui(player) end
    end
  end
end

script.on_init(function()
  init_storage()
  -- Players offline when the mod is added see changes from now on.
  for _, player in pairs(game.players) do storage.last_seen[player.index] = game.tick end
end)
script.on_configuration_changed(function()
  init_storage()
  forget_missing_surfaces()  -- saves from before 1.2.1 may hold records for surfaces deleted since
  -- From 1.3.0 the list window has a new layout and a button replaces the pop-up: rebuild both for everyone.
  for _, player in pairs(game.players) do
    for _, area in ipairs(storage.pending[player.index] or {}) do
      area.newest = area.newest or 0
      area.icon = area.icon or area.top_name
    end
    local frame = player.gui.screen[GUI_NAME]
    if frame then frame.destroy() end
    update_button(player)
  end
end)
script.on_event(defines.events.on_surface_deleted, forget_missing_surfaces)

local function on_placed(entity, player_index)
  if entity.type == "entity-ghost" then
    storage.ghost_owner[position_key(entity)] = snapshot(entity, player_index, entity.ghost_name)
  elseif entity.type ~= "tile-ghost" then
    record(entity, player_index)
  end
end

script.on_event(defines.events.on_built_entity, function(event)
  on_placed(event.entity, event.player_index)
end)

-- Other mods' and console builds: credit whoever they set as last_user.
script.on_event(defines.events.script_raised_built, function(event)
  local entity = event.entity
  on_placed(entity, entity.last_user and entity.last_user.index)
end)

local function on_automated_build(event)
  local entity = event.entity
  if is_ghost(entity) then return end
  local key = position_key(entity)
  local ghost = storage.ghost_owner[key]
  local owner = ghost and ghost.p or (entity.last_user and entity.last_user.index)
  storage.ghost_owner[key] = nil
  record(entity, owner)
end
script.on_event(defines.events.on_robot_built_entity, on_automated_build)
script.on_event(defines.events.on_space_platform_built_entity, on_automated_build)
script.on_event(defines.events.script_raised_revive, on_automated_build)  -- mods that build ghosts instantly

script.on_event(defines.events.on_player_mined_entity, function(event)
  local entity = event.entity
  if is_ghost(entity) then
    storage.ghost_owner[position_key(entity)] = nil
  else
    storage.decon_owner[position_key(entity)] = nil
    record(entity, event.player_index, true)
  end
end)

script.on_event(defines.events.on_marked_for_deconstruction, function(event)
  if event.player_index then
    local entity = event.entity
    storage.decon_owner[position_key(entity)] = snapshot(entity, event.player_index, entity.name)
  end
end)

script.on_event(defines.events.on_cancelled_deconstruction, function(event)
  storage.decon_owner[position_key(event.entity)] = nil
end)

local function on_automated_mine(event)
  local entity = event.entity
  if is_ghost(entity) then return end
  local key = position_key(entity)
  local mark = storage.decon_owner[key]
  storage.decon_owner[key] = nil
  record(entity, mark and mark.n == entity.name and mark.p or nil, true)
end
script.on_event(defines.events.on_robot_mined_entity, on_automated_mine)
script.on_event(defines.events.on_space_platform_mined_entity, on_automated_mine)

script.on_event(defines.events.on_player_joined_game, on_player_joined)
script.on_event(defines.events.on_player_left_game, on_player_left)

script.on_event(defines.events.on_player_removed, function(event)
  storage.last_seen[event.player_index] = nil
  storage.pending[event.player_index] = nil
  storage.group_cursor[event.player_index] = nil
  storage.gui_location[event.player_index] = nil
  storage.filters[event.player_index] = nil
end)

script.on_event(defines.events.on_gui_click, function(event)
  local tags = event.element.valid and event.element.tags
  if not tags then return end
  local player = game.get_player(event.player_index)
  if tags.since_you_left_toggle then
    return  -- checkboxes are handled in on_gui_checked_state_changed
  elseif tags.since_you_left_open then
    toggle_gui(player)
  elseif tags.since_you_left_close then
    close_gui(player)
  elseif tags.since_you_left_mark_seen then
    mark_all_seen(player)
  elseif tags.since_you_left_clear_seen then
    clear_seen(player)
  elseif tags.since_you_left_area then
    for _, area in ipairs(storage.pending[player.index] or {}) do
      if area.id == tags.since_you_left_area then
        jump_to(player, area)
        return
      end
    end
  elseif tags.since_you_left_group then
    step_group(player, tags.since_you_left_group, tags.since_you_left_step or 1)
  end
end)

script.on_event(defines.events.on_gui_checked_state_changed, function(event)
  local element = event.element
  local tags = element.valid and element.tags
  if not (tags and tags.since_you_left_toggle) then return end
  for _, area in ipairs(storage.pending[event.player_index] or {}) do
    if area.id == tags.since_you_left_area or (tags.since_you_left_group and area.group == tags.since_you_left_group) then
      set_visible(area, element.state)
    end
  end
end)

script.on_event(defines.events.on_gui_selection_state_changed, function(event)
  local element = event.element
  local tags = element.valid and element.tags
  if not (tags and tags.since_you_left_filter) then return end
  local value = tags.values[element.selected_index]
  storage.filters[event.player_index] = storage.filters[event.player_index] or {}
  storage.filters[event.player_index][tags.since_you_left_filter] = value ~= -1 and value or nil
  open_gui(game.get_player(event.player_index))
end)

script.on_event(TOGGLE_INPUT, function(event)
  toggle_gui(game.get_player(event.player_index))
end)

script.on_nth_tick(CHECK_INTERVAL, check_visits)

-- player_index is nil when run from the server console or RCON.
commands.add_command("since", {"since-you-left.command-since"}, function(command)
  if not command.player_index then return end
  toggle_gui(game.get_player(command.player_index))
end)

commands.add_command("since-debug", {"since-you-left.command-debug"}, function(command)
  if not command.player_index then return end
  local player = game.get_player(command.player_index)
  local ghosts = 0
  for _ in pairs(storage.ghost_owner) do ghosts = ghosts + 1 end
  player.print("records=" .. #storage.changes .. " ghosts waiting for robots=" .. ghosts
    .. " your areas=" .. #(storage.pending[player.index] or {}))
  for index, tick in pairs(storage.last_seen) do
    local p = game.get_player(index)
    player.print("  " .. (p and p.name or index) .. " last_seen tick " .. tick)
  end
end)

return {cluster_changes = cluster_changes}

-- Records who built/removed what; on join, shows each player the areas others changed while they were away.
-- Game ticks only, never real time: every peer runs this and must stay deterministic.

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
local GUI_NAME = "since_you_left_frame"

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
                    weight = 0, items = {},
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

local function describe(area)
  local names = {}
  for index in pairs(area.players) do
    local player = index ~= 0 and game.get_player(index)
    names[#names + 1] = player and player.name or "someone"
  end
  table.sort(names)
  local counts = {}
  if area.built > 0 then counts[#counts + 1] = "+" .. area.built end
  if area.planned > 0 then counts[#counts + 1] = area.planned .. " planned" end
  if area.removed > 0 then counts[#counts + 1] = "-" .. area.removed end
  local text = table.concat(names, ", ") .. ": " .. table.concat(counts, " / ")
  if area.top_name then text = "[entity=" .. area.top_name .. "] " .. text end
  return text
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
  local label = describe(area)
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

local function group_members(pending, group)
  local members = {}
  for _, area in ipairs(pending) do
    if area.group == group then members[#members + 1] = area end
  end
  return members
end

-- One area summing a group's counts and players, for the list row label.
local function group_total(pending, group)
  local total = {built = 0, planned = 0, removed = 0, players = {}}
  for _, area in ipairs(group_members(pending, group)) do
    total.built, total.planned, total.removed = total.built + area.built, total.planned + area.planned,
                                                total.removed + area.removed
    total.top_name = area.top_name
    for index in pairs(area.players) do total.players[index] = true end
  end
  return total
end

local function jump_to(player, area)
  player.set_controller{type = defines.controllers.remote, surface = area.surface_index,
                        position = {(area.left + area.right) / 2, (area.top + area.bottom) / 2}}
end

local function close_gui(player)
  local frame = player.gui.screen[GUI_NAME]
  if frame then frame.destroy() end
end

local function clear_all(player)
  local pending = storage.pending[player.index] or {}
  for i = #pending, 1, -1 do dismiss(player.index, pending[i].id) end
  storage.group_cursor[player.index] = nil
  close_gui(player)
end

local function open_gui(player)
  local old = player.gui.screen[GUI_NAME]
  local location = old and old.location
  close_gui(player)
  local pending = storage.pending[player.index] or {}
  if #pending == 0 then
    player.print("Since you left: nothing new.")
    return
  end
  local frame = player.gui.screen.add{type = "frame", name = GUI_NAME, direction = "vertical",
                                      caption = "Since you left: " .. #pending .. " area(s)"}
  if location then frame.location = location else frame.auto_center = true end
  local list = frame.add{type = "scroll-pane", direction = "vertical"}
  list.style.maximal_height = 400
  local groups = {}
  for _, area in ipairs(pending) do
    if area.group then groups[area.group] = (groups[area.group] or 0) + 1 end
  end
  local shown = {}
  local function add_row(caption, breakdown, visible, target_tags, button_tags, tooltip)
    local row = list.add{type = "flow", direction = "horizontal"}
    row.style.vertical_align = "center"
    local toggle_tags = {since_you_left_toggle = true}
    for k, v in pairs(target_tags) do toggle_tags[k] = v end
    row.add{type = "checkbox", state = visible, tags = toggle_tags, tooltip = "Show or hide these highlights."}
    local button = row.add{type = "button", caption = caption, tags = button_tags, tooltip = tooltip}
    button.style.horizontally_stretchable = true
    if breakdown ~= "" then
      local detail = list.add{type = "label", caption = breakdown}
      detail.style.left_margin = 28
    end
  end
  for _, area in ipairs(pending) do
    local spots = area.group and groups[area.group] or 1
    if spots > 1 then
      if not shown[area.group] then
        shown[area.group] = true
        local members = group_members(pending, area.group)
        local visible = false
        for _, member in ipairs(members) do visible = visible or not member.hidden end
        local caption = describe(group_total(pending, area.group)) .. "  ·  " .. spots .. " spots"
        add_row(caption, "", visible, {since_you_left_group = area.group},
                {since_you_left_group = area.group, since_you_left_caption = caption},
                "Click again to jump to the next spot. Each spot clears once you've walked there and moved on.")
      end
    else
      add_row(describe(area), area.group and "" or area.breakdown, not area.hidden, {since_you_left_area = area.id},
              {since_you_left_area = area.id}, "Click to view. Clears once you've walked there and moved on.")
    end
  end
  local buttons = frame.add{type = "flow", direction = "horizontal"}
  buttons.add{type = "button", caption = "Clear all", tags = {since_you_left_clear = true},
              tooltip = "Remove every highlight and empty this list."}
  buttons.add{type = "button", caption = "Hide list", tags = {since_you_left_close = true},
              tooltip = "Close this list but keep the highlights. /since opens it again."}
end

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

-- After areas clear, the open list would show stale rows; rebuild it in place, or close it once empty.
local function refresh_gui(player)
  if not player.gui.screen[GUI_NAME] then return end
  if #(storage.pending[player.index] or {}) > 0 then open_gui(player) else close_gui(player) end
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
end

local function on_player_joined(event)
  local index = event.player_index
  local since = storage.last_seen[index]
  if since then
    local pending = storage.pending[index] or {}
    storage.pending[index] = pending
    local candidates = unbuilt_ghosts()
    for _, change in ipairs(storage.changes) do candidates[#candidates + 1] = change end
    -- A planned area keeps its blue label until visited, even if robots finish it meanwhile (see README).
    local outline_budget = MAX_OUTLINES
    for _, area in ipairs(cluster_changes(candidates, since, index)) do
      area.id = storage.next_area_id
      storage.next_area_id = storage.next_area_id + 1
      area.online_ticks = 0
      outline_budget = outline_budget - draw_area(area, index, outline_budget)
      pending[#pending + 1] = area
    end
  end
  storage.last_seen[index] = game.tick
  prune_records()
  prune_decon_marks()
  local player = game.get_player(index)
  if storage.pending[index] and #storage.pending[index] > 0 then open_gui(player) end
end

local function on_player_left(event)
  storage.last_seen[event.player_index] = game.tick
  prune_records()
end

-- An area clears when the player has physically been inside it and then moved away, or after the online-time cap.
-- Physical position, not player.position: that follows the camera in remote view, so jumping from the list or
-- panning the map would count as a visit.
local function check_visits()
  for index, pending in pairs(storage.pending) do
    local player = game.get_player(index)
    if player and player.connected and #pending > 0 then
      local pos, surface_index = player.physical_position, player.physical_surface_index
      local before = #pending
      for i = #pending, 1, -1 do
        local area = pending[i]
        area.online_ticks = area.online_ticks + CHECK_INTERVAL
        local inside = surface_index == area.surface_index
          and pos.x >= area.left - VISIT_MARGIN and pos.x <= area.right + VISIT_MARGIN
          and pos.y >= area.top - VISIT_MARGIN and pos.y <= area.bottom + VISIT_MARGIN
        if inside then area.visited = true end
        if (area.visited and not inside) or area.online_ticks >= DISMISS_AFTER_TICKS then
          dismiss(index, area.id)
        end
      end
      if #pending ~= before then refresh_gui(player) end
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
end)

script.on_event(defines.events.on_gui_click, function(event)
  local tags = event.element.valid and event.element.tags
  if not tags then return end
  local player = game.get_player(event.player_index)
  if tags.since_you_left_toggle then
    return  -- checkboxes are handled in on_gui_checked_state_changed
  elseif tags.since_you_left_close then
    close_gui(player)
  elseif tags.since_you_left_clear then
    clear_all(player)
  elseif tags.since_you_left_area then
    for _, area in ipairs(storage.pending[player.index] or {}) do
      if area.id == tags.since_you_left_area then
        jump_to(player, area)
        return
      end
    end
  elseif tags.since_you_left_group then
    local members = group_members(storage.pending[player.index] or {}, tags.since_you_left_group)
    if #members == 0 then return end
    storage.group_cursor[player.index] = storage.group_cursor[player.index] or {}
    local cursor = storage.group_cursor[player.index]
    -- Remember the spot by area id, not list position: spots drop out of the list as they clear.
    -- Members are in ascending id order, so the next spot is the first with a higher id, else wrap.
    local last_id = cursor[tags.since_you_left_group] or 0
    local next_spot = 1
    for i, member in ipairs(members) do
      if member.id > last_id then next_spot = i break end
    end
    cursor[tags.since_you_left_group] = members[next_spot].id
    jump_to(player, members[next_spot])
    event.element.caption = tags.since_you_left_caption .. "  (" .. next_spot .. "/" .. #members .. ")"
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

script.on_nth_tick(CHECK_INTERVAL, check_visits)

-- player_index is nil when run from the server console or RCON.
commands.add_command("since", "Reopen the 'Since you left' list.", function(command)
  if not command.player_index then return end
  open_gui(game.get_player(command.player_index))
end)

commands.add_command("since-debug", "Show what Since You Left has recorded.", function(command)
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

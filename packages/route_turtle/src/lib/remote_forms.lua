-- Pocket remote forms: asks the player for the fields of a remote_compose form (menus for
-- choices, library names and conditions; prompts for text), the condition builder, the
-- inputs of a job from its declarations, and running a job with them.
-- Tab cancels at every question; a cancelled form returns nil and changes nothing.
local compose = require("src.lib.remote_compose")
local remote_app = require("src.lib.remote_app")
local remote_inputs = require("src.lib.remote_inputs")
local route_util = require("src.lib.route_util")

local M = {}

local CANCEL = {}
local NONE = "(none)"

local function withNone(items)
  local out = { NONE }
  for _, v in ipairs(items) do
    out[#out + 1] = v
  end
  return out
end

-- One item input's value by source (remote_inputs.itemSources). Returns true, value (nil:
-- the declared default slot), or false (cancelled).
local function itemValue(app, tid, p, slots)
  local ui = app.ui
  local sources = remote_inputs.itemSources(p, slots)
  local labels = {}
  for i, src in ipairs(sources) do
    labels[i] = src.label
  end
  while true do
    local i = ui:menu(p.name, labels, { lines = { p.label } })
    if not i then
      return false
    end
    local kind, ok, v = sources[i].kind, false, nil
    if kind == "default" then
      return true, nil
    elseif kind == "type" and p.choices then
      local c = ui:menu(p.name, p.choices)
      if c then
        ok, v = true, p.choices[c]
      end
    elseif kind == "type" or kind == "slot" then
      local text = ui:prompt(kind == "slot" and ("Turtle slot (1-" .. route_util.SLOTS .. ") for " .. p.name)
        or ("Input " .. p.label), function(t)
        local good, val = remote_inputs.sourceValue(p, kind, t)
        v = val
        return good and val ~= nil, not good and val or "Required."
      end)
      ok = text ~= nil
    else
      local data, err = app:call(tid, "inv_get", {})
      local items = remote_inputs.invItems(data and data.slots)
      if not data or #items == 0 then
        ui:notice(p.name, { data and "The turtle holds no items." or err })
      else
        local names = {}
        for n, it in ipairs(items) do
          names[n] = it.label
        end
        local c = ui:menu("Turtle items", names)
        if c then
          ok, v = remote_inputs.sourceValue(p, "inv", items[c])
          if not ok then
            ui:notice(p.name, { v })
          end
        end
      end
    end
    if ok then
      return true, v
    end
  end
end

-- Asks the player for one job's input values. prompts: remote_inputs.inputPrompts.
-- allowRefs: "$name" may pass an input of the job being composed. tid: the turtle (item
-- inputs may come from its items); slots: slot values allowed (a run, not a call inside
-- another job). Returns values, or nil (cancelled).
function M.inputs(app, prompts, allowRefs, tid, slots)
  local ui, values = app.ui, {}
  for _, p in ipairs(prompts) do
    if p.decl.type == "item" and not allowRefs and tid then
      local ok, v = itemValue(app, tid, p, slots)
      if not ok then
        return nil
      end
      values[p.name] = v
    elseif p.choices and not allowRefs then
      local i = ui:menu(p.name, p.choices, { lines = { p.label } })
      if not i then
        return nil
      end
      values[p.name] = p.choices[i]
    else
      local value
      local text = ui:prompt("Input " .. p.label .. (allowRefs and " ($name: pass an input)" or ""), function(t)
        local ok, v = p.parse(t, allowRefs)
        if ok and v ~= nil then
          value = v
          return true
        end
        return false, ok and "Required." or v
      end)
      if not text then
        return nil
      end
      values[p.name] = value
    end
  end
  return values
end

local field

-- The condition builder: a condition, or nil (cancelled).
function M.cond(app, tid, title)
  local items = {}
  for i, spec in ipairs(compose.CONDS) do
    items[i] = spec.label
  end
  local i = app.ui:menu(title or "Condition", items)
  if not i then
    return nil
  end
  local spec = compose.CONDS[i]
  local answers = {}
  for _, f in ipairs(spec.fields) do
    if compose.active(f, answers) then
      local v = field(app, tid, f, answers)
      if v == CANCEL then
        return nil
      end
      answers[f.key] = v
    end
  end
  local c, err = compose.buildCond(spec.id, answers)
  if not c then
    app.ui:notice("Condition", { err })
    return nil
  end
  return c
end

-- A list of 1 to MAX_CONDS conditions (any/all), or CANCEL. X deletes the selected one.
local function condList(app, tid, f)
  local list = {}
  while true do
    local items = {}
    for i, c in ipairs(list) do
      items[i] = compose.describeCond(c)
    end
    items[#items + 1] = "+ Add a condition"
    items[#items + 1] = "Done"
    local i, ch = app.ui:menu(f.label, items, { footer = "Enter pick X del Tab back", hotkeys = { x = true }, digits = false })
    if not i then
      return CANCEL
    elseif ch == "x" then
      if i <= #list then
        table.remove(list, i)
      end
    elseif i == #list + 1 then
      if #list >= compose.MAX_CONDS then
        app.ui:notice(f.label, { "At most " .. compose.MAX_CONDS .. " conditions." })
      else
        local c = M.cond(app, tid)
        if c then
          list[#list + 1] = c
        end
      end
    elseif i == #list + 2 then
      if #list > 0 then
        return list
      end
      app.ui:notice(f.label, { "Add at least one condition." })
    end
  end
end

-- Asks one field. Returns its value (nil for a skipped optional field), or CANCEL.
function field(app, tid, f, answers)
  local ui = app.ui
  if f.type == "choice" then
    local items = f.optional and withNone(f.choices) or f.choices
    local i = ui:menu(f.label, items)
    if not i then
      return CANCEL
    end
    if f.optional and i == 1 then
      return nil
    end
    return items[i]
  elseif f.type == "bool" then
    local labels = f.labels or { "yes", "no" }
    local i = ui:menu(f.label, labels)
    if not i then
      return CANCEL
    end
    return i == 1
  elseif f.type == "pick" then
    local names, err = app:libNames(tid, f.kind)
    if not names then
      ui:notice(f.label, { err })
      return CANCEL
    end
    if #names == 0 and not f.optional then
      ui:notice(f.label, { "No " .. f.kind .. " saved on the turtle yet." })
      return CANCEL
    end
    local items = f.optional and withNone(names) or names
    local i = ui:menu(f.label, items)
    if not i then
      return CANCEL
    end
    if f.optional and i == 1 then
      return nil
    end
    return items[i]
  elseif f.type == "cond" then
    if f.optional then
      local i = ui:menu(f.label, { NONE, "Build a condition" })
      if not i then
        return CANCEL
      elseif i == 1 then
        return nil
      end
    end
    local c = M.cond(app, tid, f.label)
    if not c then
      return CANCEL
    end
    return c
  elseif f.type == "condList" then
    return condList(app, tid, f)
  elseif f.type == "inputs" then
    local entry, err = app:entry(tid, "jobs", answers.job)
    if not entry then
      ui:notice("Inputs", { err })
      return CANCEL
    end
    for _, d in pairs(type(entry.inputs) == "table" and entry.inputs or {}) do
      if type(d) == "table" and d.type == "item" and d.slot ~= nil then
        ui:notice("Inputs", { compose.callNote() })
        break
      end
    end
    local values = M.inputs(app, remote_inputs.inputPrompts(entry.inputs), true)
    if not values then
      return CANCEL
    end
    return values
  elseif f.type == "grid" then
    local grid, any = {}, false
    for _, slot in ipairs(route_util.GRID_SLOTS) do
      local value
      local text = ui:prompt("Grid slot " .. slot .. " item (blank: empty)", function(t)
        local ok, v = compose.parse(compose.GRID_FIELD, t)
        value = v
        return ok, not ok and v or nil
      end)
      if not text then
        return CANCEL
      end
      if value then
        grid[slot], any = value, true
      end
    end
    if not any then
      ui:notice("Craft", { "The recipe needs at least one item." })
      return CANCEL
    end
    return grid
  end
  local value
  local text = ui:prompt(f.label .. (f.input and " ($name: input)" or ""), function(t)
    local ok, v = compose.parse(f, t)
    value = v
    return ok, not ok and v or nil
  end, f.default)
  if not text then
    return CANCEL
  end
  return value
end

M.field = function(app, tid, f, answers)
  local v = field(app, tid, f, answers or {})
  if v == CANCEL then
    return false
  end
  return true, v
end

-- Fills a step form: the step, or nil (cancelled or refused, with a notice).
function M.step(app, tid, id)
  local spec = compose.step(id)
  local answers = {}
  for _, f in ipairs(spec.fields) do
    if compose.active(f, answers) then
      local v = field(app, tid, f, answers)
      if v == CANCEL then
        return nil
      end
      answers[f.key] = v
    end
  end
  local s, err = compose.build(id, answers)
  if not s then
    app.ui:notice(spec.label, { err })
    return nil
  end
  local note = compose.fuelNote(s)
  if note then
    app.ui:notice(spec.label, { note })
  end
  return s
end

-- Picks a step form: group, then form. groups: list of group ids to offer (default all).
function M.pickStep(app, groups)
  local list = {}
  for _, g in ipairs(compose.GROUPS) do
    if not groups or groups[g.id] then
      list[#list + 1] = g
    end
  end
  local labels = {}
  for i, g in ipairs(list) do
    labels[i] = g.label
  end
  while true do
    local gi = app.ui:menu("Add step", labels)
    if not gi then
      return nil
    end
    local forms = compose.stepsIn(list[gi].id)
    local names = {}
    for i, spec in ipairs(forms) do
      names[i] = spec.label
    end
    local si = app.ui:menu(list[gi].label, names)
    if si then
      return forms[si].id
    end
  end
end

-- Runs job `name` on turtle tid, asking its inputs first. Shows the outcome.
function M.runJob(app, tid, name)
  local entry, err = app:entry(tid, "jobs", name)
  if not entry then
    return app.ui:notice("Run " .. name, { err })
  end
  local values = M.inputs(app, remote_inputs.inputPrompts(entry.inputs), false, tid, true)
  if not values then
    return
  end
  local data, rerr = app:call(tid, "run", { job = name, inputs = values })
  if not data then
    return app.ui:notice("Run " .. name, { "Not started:", rerr }, colours.red)
  end
  app.ui:notice("Run " .. name, { "Started (" .. (remote_app.str(data.jobId) or "?") .. ").",
    "The Status screen shows its progress." })
end

return M

-- Pocket remote: Programs (saved jobs: run here, run at..., details and materials), the
-- job editor (steps, repeat/if blocks, settings, inputs), and the Library screen
-- (places, patterns, blueprints). The turtle validates everything again on lib_put and
-- run; its refusal (with detail) is shown as it comes.
local compose = require("src.lib.remote_compose")
local forms = require("src.lib.remote_forms")
local remote_inputs = require("src.lib.remote_inputs")
local remote_app = require("src.lib.remote_app")
local route_util = require("src.lib.route_util")
local route_library = require("src.lib.route_library")

local M = {}
M.MAX_INFO_LINES = 40

local str = remote_app.str
local copy = route_util.copy
local isInt = route_util.isInt

local function nameField(label, optional)
  return { key = "name", type = "name", label = label, optional = optional }
end

-- Asks for a library name (blank: default, when given); confirms before replacing an
-- existing one. nil when cancelled.
local function askName(app, tid, kind, label, default)
  local ok, name = forms.field(app, tid, nameField(label, default ~= nil))
  if default and ok and name == nil then
    name = default
  end
  if not ok or not name then
    return nil
  end
  for _, n in ipairs(app:libNames(tid, kind, true) or {}) do
    if n == name and not app.ui:confirm(name .. " exists. Replace it?") then
      return nil
    end
  end
  return name
end

local function put(app, tid, kind, name, entry)
  local data, err = app:call(tid, "lib_put", { kind = kind, name = name, entry = entry })
  app:libChanged(tid)
  return data ~= nil, err
end

function M.delete(app, tid, kind, name)
  if not app.ui:confirm("Delete " .. name .. "?") then
    return
  end
  local ok, err = put(app, tid, kind, name, nil)
  app.ui:notice("Delete", { ok and (name .. " deleted.") or ("Not deleted: " .. err) })
end

-- Material lines for the blueprints a job builds (fetched from the turtle).
local function materialLines(app, tid, steps)
  local totals, items = {}, {}
  local failed = {}
  for bp in pairs(compose.blueprintsIn(steps)) do
    local entry, err = app:entry(tid, "blueprints", bp)
    if not entry then
      failed[#failed + 1] = "  " .. bp .. ": not fetched (" .. tostring(err) .. ")"
    end
    for _, m in ipairs(compose.materials(entry)) do
      if not totals[m.item] then
        items[#items + 1] = m.item
      end
      totals[m.item] = (totals[m.item] or 0) + m.count
    end
  end
  table.sort(items)
  local out = {}
  for i, item in ipairs(items) do
    out[i] = "  " .. totals[item] .. " " .. compose.short(item)
  end
  table.sort(failed)
  for _, line in ipairs(failed) do
    out[#out + 1] = line
  end
  return out
end

local function infoLines(app, tid, name, entry)
  local lines = { str(entry.description, route_library.MAX_NOTE) or "(no description)" }
  local labels = {}
  for _, p in ipairs(remote_inputs.inputPrompts(entry.inputs)) do
    labels[#labels + 1] = p.label
  end
  lines[#lines + 1] = "Inputs: " .. (#labels > 0 and table.concat(labels, ", ") or "none")
  lines[#lines + 1] = "Steps: " .. (type(entry.steps) == "table" and #entry.steps or 0)
    .. (entry.allowDig == true and "  digs" or "") .. (entry.allowAttack == true and "  attacks" or "")
  local mats = materialLines(app, tid, entry.steps)
  if #mats > 0 then
    lines[#lines + 1] = "Blueprint materials:"
    for _, l in ipairs(mats) do
      lines[#lines + 1] = l
    end
  end
  for i, s in ipairs(type(entry.steps) == "table" and entry.steps or {}) do
    if #lines >= M.MAX_INFO_LINES then
      break
    end
    lines[#lines + 1] = i .. " " .. compose.describeStep(s)
  end
  return lines
end

-- Run at...: goto a place or F3 coordinates, then call the program there. Saved as a job
-- (the turtle runs jobs by name) and started.
function M.runAt(app, tid, name, entry)
  local ui = app.ui
  local where = ui:menu("Run " .. name .. " at", { "A saved place", "F3 coordinates" })
  if not where then
    return
  end
  local opts = { job = name, allowDig = entry.allowDig == true, allowAttack = entry.allowAttack == true }
  local ok
  if where == 1 then
    ok, opts.place = forms.field(app, tid, { key = "place", type = "pick", kind = "places", label = "Place" })
  else
    ok, opts.world = forms.field(app, tid, compose.step("gotoWorld").fields[1])
    if ok then
      ok, opts.facing = forms.field(app, tid, compose.step("gotoWorld").fields[2])
    end
  end
  if not ok then
    return
  end
  -- Item inputs are the wrapper's own (compose.runAt passes them through), so they take
  -- the same sources as Run here, slots included, and go in the run; the rest go in the call.
  local values = forms.inputs(app, remote_inputs.inputPrompts(entry.inputs), false, tid, true)
  if not values then
    return
  end
  local runInputs = {}
  opts.inputs, opts.decls = {}, entry.inputs
  for name, v in pairs(values) do
    local d = type(entry.inputs) == "table" and entry.inputs[name]
    if type(d) == "table" and d.type == "item" then
      runInputs[name] = v
    else
      opts.inputs[name] = v
    end
  end
  ok, opts.supply = forms.field(app, tid, { key = "supply", type = "pick", kind = "places", optional = true,
    label = "Supply place (refills)" })
  if ok then
    ok, opts.deposit = forms.field(app, tid, { key = "deposit", type = "pick", kind = "places", optional = true,
      label = "Deposit place (unloads)" })
  end
  if not ok then
    return
  end
  local default = compose.runAtName(name)
  local jobName = askName(app, tid, "jobs", "Save as (blank: " .. default .. ")", default)
  if not jobName then
    return
  end
  local saved, err = put(app, tid, "jobs", jobName, compose.runAt(opts))
  if not saved then
    return ui:notice("Run at", { "Not saved:", err }, colours.red)
  end
  local data, rerr = app:call(tid, "run", { job = jobName, inputs = runInputs })
  ui:notice("Run at", data and { "Saved " .. jobName .. " and started it." } or { "Saved " .. jobName .. ".", "Not started:", rerr })
end

-- Details of one program and what to do with it.
function M.detail(app, tid, name)
  local ui = app.ui
  local entry, err = app:entry(tid, "jobs", name)
  if not entry then
    return ui:notice(name, { err })
  end
  while true do
    local i = ui:menu(name, { "Run here", "Run at...", "Info and materials", "Edit", "Delete" },
      { lines = { str(entry.description, 60) or "" } })
    if not i then
      return
    elseif i == 1 then
      forms.runJob(app, tid, name)
    elseif i == 2 then
      M.runAt(app, tid, name, entry)
    elseif i == 3 then
      ui:scroll(name, infoLines(app, tid, name, entry))
    elseif i == 4 then
      M.edit(app, tid, name, entry)
      entry = app:entry(tid, "jobs", name) or entry
    elseif i == 5 then
      M.delete(app, tid, "jobs", name)
      return
    end
  end
end

-- Editor -------------------------------------------------------------------------------------

local function inputsEditor(app, tid, job)
  local ui = app.ui
  while true do
    local prompts = remote_inputs.inputPrompts(job.inputs)
    local items = {}
    for i, p in ipairs(prompts) do
      items[i] = p.label
    end
    items[#items + 1] = "+ Add input"
    local i, ch = ui:menu("Inputs", items, { hotkeys = { x = true }, digits = false, footer = "Enter add X del Tab back" })
    if not i then
      return
    elseif ch == "x" and prompts[i] then
      job.inputs[prompts[i].name] = nil
    elseif not ch and i == #items then
      local ok, name = forms.field(app, tid, nameField("Input name (use as $name)"))
      local ok2, ty = false, nil
      if ok and name then
        ok2, ty = forms.field(app, tid, { key = "type", type = "choice", label = "Type", choices = { "item", "int" } })
      end
      if ok2 then
        local a, okA = { type = ty }, true
        if ty == "int" then
          okA, a.min = forms.field(app, tid, { key = "min", type = "int", label = "Min (blank: none)", optional = true })
          if okA then
            okA, a.max = forms.field(app, tid, { key = "max", type = "int", label = "Max (blank: none)", optional = true })
          end
        else
          okA, a.allowed = forms.field(app, tid, { key = "allowed", type = "itemList", optional = true,
            label = "Allowed items (blank: any)" })
          if okA then
            okA, a.slot = forms.field(app, tid, { key = "slot", type = "int", min = 1, max = route_util.SLOTS,
              optional = true, label = "Default turtle slot (blank: none)" })
          end
        end
        local decl, why = nil, nil
        if okA then
          decl, why = remote_inputs.buildDecl(a)
        end
        if decl then
          job.inputs = job.inputs or {}
          job.inputs[name] = decl
        elseif why then
          ui:notice("Input", { why })
        end
      end
    end
  end
end

local function settings(app, tid, job)
  local ui = app.ui
  local function yes(v)
    return v == true and "yes" or "no"
  end
  while true do
    local n = 0
    for _ in pairs(type(job.inputs) == "table" and job.inputs or {}) do
      n = n + 1
    end
    local supply = type(job.supply) == "table" and job.supply["*"] or nil
    local items = { "Description: " .. (str(job.description, 40) or "-"), "Allow dig: " .. yes(job.allowDig),
      "Allow attack: " .. yes(job.allowAttack), "Inputs: " .. n, "Supply: " .. (supply or "default"),
      "Deposit: " .. (job.deposit or "default"), "Keep free: " .. (job.keepFree or 0) }
    local i = ui:menu("Job settings", items)
    if not i then
      return
    end
    local ok, v
    if i == 1 then
      ok, v = forms.field(app, tid, { key = "description", type = "text", optional = true, max = route_library.MAX_NOTE,
        label = "Description" })
      if ok then
        job.description = v
      end
    elseif i == 2 then
      job.allowDig = job.allowDig ~= true or nil
    elseif i == 3 then
      job.allowAttack = job.allowAttack ~= true or nil
    elseif i == 4 then
      inputsEditor(app, tid, job)
    elseif i == 5 then
      ok, v = forms.field(app, tid, { key = "supply", type = "pick", kind = "places", optional = true, label = "Supply place" })
      if ok then
        job.supply = type(job.supply) == "table" and job.supply or {}
        job.supply["*"] = v
        if next(job.supply) == nil then
          job.supply = nil
        end
      end
    elseif i == 6 then
      ok, v = forms.field(app, tid, { key = "deposit", type = "pick", kind = "places", optional = true, label = "Deposit place" })
      if ok then
        job.deposit = v
      end
    elseif i == 7 then
      ok, v = forms.field(app, tid, { key = "keepFree", type = "int", min = 0, max = route_util.SLOTS - 1, optional = true,
        label = "Slots a supply trip keeps free" })
      if ok then
        job.keepFree = v
      end
    end
  end
end

local function save(app, tid, ctx)
  local problem = compose.problems(ctx.job.steps)
  if problem then
    return app.ui:notice("Save", { "Not saved: " .. problem .. "." })
  end
  local ok, err = put(app, tid, "jobs", ctx.name, ctx.job)
  if ok then
    ctx.dirty = false
  end
  app.ui:notice("Save", { ok and ("Saved " .. ctx.name .. ".") or "Not saved:", err })
end

local editSteps
local EDITOR_HELP = { "Enter: open a block, or change a step", "A: add a step after", "X: delete", "C: change",
  "J/K: move down/up", "E: else branch of an if", "W: save to the turtle", "S: job settings", "Tab: back" }

-- Fills a form again for step s (a block keeps its body).
local function change(app, tid, s)
  local id = compose.formOf(s)
  if not id then
    return nil
  end
  local new = forms.step(app, tid, id)
  if new and new.steps then
    new.steps, new.elseSteps = s.steps, s.elseSteps
  end
  return new
end

-- Edits one step list in place. ctx: { job, name, dirty }; top: the job's own list.
function editSteps(app, tid, ctx, list, title, top)
  local ui, sel = app.ui, 1
  local hot = { a = true, x = true, j = true, k = true, c = true, e = true, ["?"] = true }
  if top then
    hot.w, hot.s = true, true
  end
  while true do
    local items = {}
    for i, s in ipairs(list) do
      items[i] = compose.describeStep(s)
    end
    items[#items + 1] = "+ Add step"
    local i, ch = ui:menu(title, items, { selected = sel, hotkeys = hot, digits = false,
      footer = top and "A add X del W save ?help" or "A add X del C chg ?help" })
    sel = i or sel
    local s = list[sel]
    if not i and not ch then
      if not top or not ctx.dirty or ui:confirm("Leave without saving?") then
        return
      end
    elseif ch == "a" or (not ch and sel == #list + 1) then
      local id = forms.pickStep(app)
      local new = id and forms.step(app, tid, id)
      if new then
        local at = math.min(sel + 1, #list + 1)
        table.insert(list, at, new)
        sel, ctx.dirty = at, true
        if new.steps then
          editSteps(app, tid, ctx, new.steps, compose.describeStep(new))
        end
      end
    elseif ch == "x" and s then
      table.remove(list, sel)
      ctx.dirty = true
    elseif ch == "k" and s and sel > 1 then
      list[sel], list[sel - 1], sel, ctx.dirty = list[sel - 1], s, sel - 1, true
    elseif ch == "j" and s and sel < #list then
      list[sel], list[sel + 1], sel, ctx.dirty = list[sel + 1], s, sel + 1, true
    elseif ch == "c" and s then
      local new = change(app, tid, s)
      if new then
        list[sel], ctx.dirty = new, true
      end
    elseif ch == "e" and s and s.k == "if" then
      s.elseSteps = s.elseSteps or {}
      editSteps(app, tid, ctx, s.elseSteps, "else of " .. compose.describeStep(s))
      if #s.elseSteps == 0 then
        s.elseSteps = nil
      end
      ctx.dirty = true
    elseif ch == "?" then
      ui:notice("Editor keys", EDITOR_HELP)
    elseif ch == "w" then
      save(app, tid, ctx)
    elseif ch == "s" then
      settings(app, tid, ctx.job)
      ctx.dirty = true
    elseif not ch and s then
      if type(s.steps) == "table" and s.k ~= "call" then
        editSteps(app, tid, ctx, s.steps, compose.describeStep(s))
        ctx.dirty = true
      else
        local new = change(app, tid, s)
        if new then
          list[sel], ctx.dirty = new, true
        end
      end
    end
  end
end

-- Edits job `name` (entry: the saved entry, or nil for a new job).
function M.edit(app, tid, name, entry)
  local job = copy(type(entry) == "table" and entry or {})
  job.steps = type(job.steps) == "table" and job.steps or {}
  editSteps(app, tid, { job = job, name = name, dirty = entry == nil }, job.steps, "Edit " .. name, true)
end

function M.newJob(app, tid)
  local name = askName(app, tid, "jobs", "New job name")
  if name then
    M.edit(app, tid, name, nil)
  end
end

-- A program's list line: "hut_5x5 (door_side, material: slot 1)" (the list clamps it to
-- the width).
function M.programLabel(n, info)
  local ins = {}
  local slots = type(info.inputSlots) == "table" and info.inputSlots or {}
  for _, name in ipairs(type(info.inputNames) == "table" and info.inputNames or {}) do
    if route_util.validName(name) then
      local slot = slots[name]
      ins[#ins + 1] = name .. ((isInt(slot) and slot >= 1 and slot <= route_util.SLOTS) and (": slot " .. slot) or "")
    end
  end
  if #ins > 0 then
    return n .. " (" .. table.concat(ins, ", ") .. ")"
  elseif isInt(info.inputs) and info.inputs > 0 then
    return n .. " (" .. info.inputs .. " in)"
  end
  return n
end

-- The Programs screen: saved jobs.
function M.programs(app, tid)
  local ui, sel, fresh = app.ui, 1, true
  while true do
    local names, info = app:libNames(tid, "jobs", fresh)
    fresh = false
    if not names then
      return ui:notice("Programs", { info }, colours.red)
    end
    local items = {}
    for i, n in ipairs(names) do
      items[i] = M.programLabel(n, info[n])
    end
    items[#items + 1] = "+ New job"
    local i, ch = ui:menu("Programs", items, { selected = sel, digits = false,
      hotkeys = { r = true, e = true, n = true, x = true }, footer = "R run E edit N new X del" })
    sel = i or sel
    local name = names[sel]
    if not i and not ch then
      return
    elseif ch == "n" or (not ch and sel == #names + 1) then
      M.newJob(app, tid)
    elseif name and ch == "r" then
      forms.runJob(app, tid, name)
    elseif name and ch == "e" then
      local entry, err = app:entry(tid, "jobs", name)
      if entry then
        M.edit(app, tid, name, entry)
      else
        ui:notice(name, { err })
      end
    elseif name and ch == "x" then
      M.delete(app, tid, "jobs", name)
    elseif name and not ch then
      M.detail(app, tid, name)
    end
  end
end

-- Library: places, patterns, blueprints ---------------------------------------------------

local KINDS = { { "places", "Places" }, { "patterns", "Patterns" }, { "blueprints", "Blueprints" } }

local function libItem(kind, n, info)
  if kind == "places" and isInt(info.x) and isInt(info.y) and isInt(info.z) then
    return n .. " " .. info.x .. "," .. info.y .. "," .. info.z
  elseif kind == "patterns" then
    return n .. " @" .. (str(info.place, 16) or "?") .. " " .. (isInt(info.steps) and info.steps or "?")
  elseif kind == "blueprints" then
    return n .. " " .. (isInt(info.cells) and info.cells or "?") .. " blocks"
  end
  return n
end

local function showEntry(app, tid, kind, name)
  local entry, err = app:entry(tid, kind, name)
  if not entry then
    return app.ui:notice(name, { err })
  end
  local lines = {}
  if kind == "blueprints" then
    lines[1] = "Materials:"
    for _, m in ipairs(compose.materials(entry)) do
      lines[#lines + 1] = "  " .. m.count .. " " .. compose.short(m.item)
    end
  elseif kind == "patterns" then
    lines[1] = "Starts at " .. (str(entry.place) or "?")
    for i, s in ipairs(type(entry.steps) == "table" and entry.steps or {}) do
      if #lines >= M.MAX_INFO_LINES then
        break
      end
      lines[#lines + 1] = i .. " " .. compose.describeStep(s)
    end
  else
    local p = remote_app.pose(entry)
    lines[1] = p and ("At " .. remote_app.poseText(p)) or "?"
  end
  app.ui:scroll(name, lines)
end

function M.library(app, tid)
  local ui = app.ui
  local labels = {}
  for i, k in ipairs(KINDS) do
    labels[i] = k[2]
  end
  while true do
    local ki = ui:menu("Library", labels)
    if not ki then
      return
    end
    local kind, sel, fresh = KINDS[ki][1], 1, true
    while true do
      local names, info = app:libNames(tid, kind, fresh)
      fresh = false
      if not names then
        ui:notice(KINDS[ki][2], { info })
        break
      end
      local items = {}
      for i, n in ipairs(names) do
        items[i] = libItem(kind, n, info[n])
      end
      if #items == 0 then
        ui:notice(KINDS[ki][2], { "None saved yet. Record them in Record." })
        break
      end
      local i, ch = ui:menu(KINDS[ki][2], items, { selected = sel, digits = false, hotkeys = { x = true },
        footer = "Enter show X del Tab back" })
      sel = i or sel
      if not i and not ch then
        break
      elseif ch == "x" then
        M.delete(app, tid, kind, names[sel])
      else
        showEntry(app, tid, kind, names[sel])
      end
    end
  end
end

return M

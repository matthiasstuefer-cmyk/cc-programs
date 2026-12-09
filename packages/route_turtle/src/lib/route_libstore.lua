-- Route turtle library edits: storing one place, pattern, job or blueprint by name after
-- checking it (shape, name, and that the library would still validate), and short
-- summaries for the pocket. Used by route_service (lib_put/lib_get) and route_recorder.
local route_library = require("src.lib.route_library")
local route_blueprint = require("src.lib.route_blueprint")
local route_util = require("src.lib.route_util")

local M = {}
M.KINDS = { places = true, patterns = true, jobs = true, blueprints = true }
-- Job name used only inside a temporary copy of the library, never saved.
M.CHECK_JOB = "_rec_check"

local isInt = route_util.isInt

-- Example values for a job's declared inputs, so a stored job can be validated whole.
function M.sampleInputs(job)
  local out = {}
  local decls = type(job) == "table" and type(job.inputs) == "table" and job.inputs or {}
  for name, d in pairs(decls) do
    if type(d) == "table" and d.type == "item" then
      out[name] = type(d.allowed) == "table" and d.allowed[1] or "minecraft:stone"
    elseif type(d) == "table" and d.type == "int" then
      local v = 1
      if isInt(d.min) and v < d.min then
        v = d.min
      end
      if isInt(d.max) and v > d.max then
        v = d.max
      end
      out[name] = v
    end
  end
  return out
end

-- true, or nil, err when the library with entry stored as kind/name would not validate.
-- Jobs are checked with sample inputs, patterns through a job that runs them (allowing dig
-- and attack: the job that uses the pattern must allow them). dock: the turtle's dock
-- record (goto { world } needs it).
function M.checkEntry(lib, kind, name, entry, cfg, dock)
  local tmp = {}
  for k, v in pairs(lib) do
    tmp[k] = v
  end
  local list = {}
  for k, v in pairs(lib[kind] or {}) do
    list[k] = v
  end
  list[name] = entry
  tmp[kind] = list
  local job, inputs = name, nil
  if kind == "jobs" then
    inputs = M.sampleInputs(entry)
  elseif kind == "patterns" then
    local jobs = {}
    for k, v in pairs(tmp.jobs or {}) do
      jobs[k] = v
    end
    jobs[M.CHECK_JOB] = { steps = { { k = "pattern", name = name } }, allowDig = true, allowAttack = true }
    tmp.jobs, job, inputs = jobs, M.CHECK_JOB, {}
  else
    return true
  end
  local ok, why = route_library.validate(tmp, job, inputs, cfg, dock)
  if not ok then
    return nil, why
  end
  return true
end

-- What references kind/name ("pattern x" or "job y"), or nil. Default places (supply,
-- deposit, fuel) used without being named are not references.
function M.usedBy(lib, kind, name)
  if kind == "places" then
    for pn, p in pairs(lib.patterns or {}) do
      if p.place == name then
        return "pattern " .. pn
      end
    end
  end
  local function walk(list)
    for _, s in ipairs(type(list) == "table" and list or {}) do
      if type(s) == "table" then
        if (kind == "places" and (s.k == "goto" or s.k == "refuel") and s.place == name)
          or (kind == "patterns" and s.k == "pattern" and s.name == name)
          or (kind == "blueprints" and s.k == "blueprint" and s.name == name)
          or (kind == "jobs" and s.k == "call" and s.job == name)
          or walk(s.steps) or walk(s.elseSteps) then
          return true
        end
      end
    end
    return false
  end
  for jn, job in pairs(lib.jobs or {}) do
    local trips = false
    if kind == "places" then
      trips = job.deposit == name
      for _, place in pairs(type(job.supply) == "table" and job.supply or {}) do
        trips = trips or place == name
      end
    end
    if jn ~= name or kind ~= "jobs" then
      if trips or walk(job.steps) then
        return "job " .. jn
      end
    end
  end
  return nil
end

-- Cells all blueprints would hold with entry stored as name.
local function blueprintCells(lib, name, entry)
  local n = #entry.cells
  for other, bp in pairs(lib.blueprints or {}) do
    if other ~= name then
      n = n + #bp.cells
    end
  end
  return n
end

-- Stores (entry) or deletes (entry == nil) lib[kind][name] and saves the library in dir.
-- Returns true, or nil, reason, detail: bad_kind, bad_name, unknown_name, in_use (detail:
-- what uses it), bad_entry, rejected (detail: the validation error), library_full (all
-- blueprints together past route_blueprint.MAX_LIBRARY_CELLS) or save_failed.
-- Nothing changes on a refusal.
function M.put(lib, dir, kind, name, entry, cfg, dock)
  if not M.KINDS[kind] then
    return nil, "bad_kind"
  end
  if not route_util.validName(name) then
    return nil, "bad_name"
  end
  local entries = lib[kind]
  local old = entries[name]
  if entry == nil then
    if old == nil then
      return nil, "unknown_name"
    end
    local user = M.usedBy(lib, kind, name)
    if user then
      return nil, "in_use", user
    end
  else
    local data = route_library.migrate(kind, { v = route_library.VERSION, [kind] = { [name] = entry } })
    entry = data and data[kind][name]
    if not entry then
      return nil, "bad_entry"
    end
    if kind == "blueprints" and blueprintCells(lib, name, entry) > route_blueprint.MAX_LIBRARY_CELLS then
      return nil, "library_full", "blueprints hold at most " .. route_blueprint.MAX_LIBRARY_CELLS .. " cells in all"
    end
    local ok, err = M.checkEntry(lib, kind, name, entry, cfg, dock)
    if not ok then
      return nil, "rejected", err
    end
  end
  entries[name] = entry
  local saved, err = route_library.saveLibrary(dir, lib)
  if not saved then
    entries[name] = old
    return nil, "save_failed", err
  end
  return true
end

-- Entry counts per kind.
function M.counts(lib)
  local out = {}
  for kind in pairs(M.KINDS) do
    local n = 0
    for _ in pairs(lib[kind] or {}) do
      n = n + 1
    end
    out[kind] = n
  end
  return out
end

-- Sorted names of a kind and a shallow summary per name (full entries are fetched one at
-- a time, keeping each message under route.v1's size limits).
function M.summary(lib, kind)
  local names, info = {}, {}
  for n, e in pairs(lib[kind] or {}) do
    names[#names + 1] = n
    if kind == "places" then
      info[n] = { x = e.x, y = e.y, z = e.z, f = e.f }
    elseif kind == "patterns" then
      info[n] = { place = e.place, steps = #e.steps }
    elseif kind == "jobs" then
      local inputNames, inputSlots = {}, {}
      for input, d in pairs(e.inputs or {}) do
        if type(input) == "string" then
          inputNames[#inputNames + 1] = input
          inputSlots[input] = type(d) == "table" and isInt(d.slot) and d.slot or nil
        end
      end
      table.sort(inputNames)
      info[n] = { description = e.description, inputs = #inputNames, inputNames = inputNames, inputSlots = inputSlots,
        steps = #e.steps }
    else
      info[n] = { cells = #e.cells }
    end
  end
  table.sort(names)
  return names, info
end

return M

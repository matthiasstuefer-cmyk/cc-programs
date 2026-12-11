-- ranch.setup: every dialog of the ranch (ui_lib widgets): the first setup, a reconfiguration at the locked dock, resolving what
-- is on disk at start, the local herd check, the position recovery and the product review. Nothing here draws; widgets do.
--   setup.context(cfg, fixture, j, deps) -> Ctx | nil, why          the service's context for an open journal
--   setup.open(widgets, paths, fixtureFor, deps) -> Ctx, Result? | nil, Result
--       Resolves /ranch.dat (the authority, with its locked setup) and /ranch.cfg (its projection). An existing config never
--       creates state. Ctx, Result carries a note (config_restored, config_unsaved); nil, Result says why nothing runs.
--   setup.run(widgets, paths, fixtureFor, deps, current?) -> Ctx, Result? | nil, Result
--       The wizard: first setup, or with `current` (a settled module's Ctx) a reconfiguration of its layout and limits, which
--       keeps species, fixture and dock. The snapshot is committed first, the config projection written after it.
--   setup.confirmHerd(widgets, view, purpose) -> LocalCheck | nil
--   setup.recover(widgets, view, dock) -> Pose | nil, boolean?       dock-relative pose, and whether it is a re-anchor
--   setup.confirmProductReview(widgets, view) -> boolean
-- paths = { config, state }. Result = { kind, code, detail? } like every other module's.
local util = require("turtle_lib.util")
local state = require("turtle_lib.state")
local text = require("ui_lib.text")
local config = require("ranch.config")
local journal = require("ranch.journal")
local route = require("ranch.route")
local nav = require("ranch.nav")
local species = require("ranch.species")

local copy, isInt = util.copy, util.isInt
local ask = journal.ask

local M = {}

local FACINGS = { "north", "east", "south", "west" }
local HOME = { x = 0, y = 0, z = 0, f = 0 }

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

-- What the operator is told, per code: title, lines, role.
local MESSAGES = {
  cancelled = { "Setup", "Nothing was changed." },
  no_fixture = { "No evidence", "This build has no tested layout for that animal yet. Nothing was changed." },
  dock_unverified = { "Dock not verified", "The marker above the dock or the chest this layout delivers to is not the one it needs. Fix it, then try again." },
  herd_hold = { "Herd check first", "A breeder cell is on hold. Press Recover to check the herd first." },
  input_hold = { "Feed on hold", "The feed chest is on hold. Press Recover to clear it first." },
  product_hold = { "Product on hold", "A product cell is on hold. Press Recover and review it first." },
  state_fingerprint = { "Fixture changed", "The tested layout this setup was made with has changed. Nothing was changed; the saved state is kept." },
  not_settled = { "Not settled", "The turtle is between steps. Wait until it is idle at the dock." },
  not_at_dock = { "Not at the dock", "The turtle must be parked at the dock." },
  action_pending = { "Action pending", "The turtle is in the middle of an action. Wait for it to finish." },
  pass_pending = { "Pass running", "A pass is running. Wait until the turtle is idle at the dock." },
  save_failed = { "Not saved", "Could not save the setup, so nothing was changed. Check the disk and try again." },
  state_exists = { "Setup exists", "This computer already has a saved setup; nothing was replaced." },
  bad_config = { "Setup refused", "The setup is not valid." },
  config_unsaved = { "Config not saved", "The setup is saved, but its config file could not be written. It is restored at the next start." },
  config_restored = { "Config restored", "The config file was written again from the saved setup." },
  config_mismatch = { "Setup not changed", "The config file differs from the saved setup. Nothing was changed." },
  state_missing = { "No saved setup", "The saved state is missing. Nothing was changed." },
  state_future = { "Newer program", "The saved state belongs to a newer ranch. Update this computer; nothing was changed." },
  state_fixture = { "No evidence", "The saved setup needs a tested layout this build does not have. Nothing was changed." },
}

-- { title, text } for a Result: what the operator reads about it.
function M.explain(r)
  local m = MESSAGES[r.code] or { "Setup", "Stopped: " .. tostring(r.code) }
  local body = m[2]
  local DOCK = {
    marker = "The marker above the dock is not the one this layout needs. Fix it, then try again.",
    facing = "The turtle does not face along the aisle. Turn it so the aisle (open ahead, or the end block of an eggs-only dock) is in front and a solid block is on its right, then try again.",
    delivery = "The delivery chest below the dock is not the one this layout needs. Fix it, then try again.",
    collector = "The collector chest on the right of the dock is missing or is not the one this layout needs. Fix it, then try again.",
  }
  if r.code == "dock_unverified" and r.detail and DOCK[r.detail.why] then
    return { title = m[1], text = DOCK[r.detail.why] }
  end
  if r.detail and r.detail.why then body = body .. " (" .. tostring(r.detail.why) .. ")" end
  return { title = m[1], text = body }
end

local function notice(W, r)
  local m = M.explain(r)
  W:notice(m.title, { m.text }, r.kind == "ok" and "text" or "bad")
end

local function deepEqual(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepEqual(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- A name beside `path` that is free: path..suffix, then path..suffix.2, ...
local function freeName(path, suffix)
  local name, n = path .. suffix, 1
  while fs.exists(name) or fs.exists(name .. ".tmp") do
    n = n + 1
    name = path .. suffix .. "." .. n
  end
  return name
end

-- Copies a file (and the .tmp beside it) to a free name; nothing is overwritten. Returns the name, or nil when there was
-- nothing to keep.
local function keepCopy(path, suffix)
  if not fs.exists(path) then return nil end
  local name = freeName(path, suffix)
  fs.copy(path, name)
  return name
end

-- Moves a damaged state file (and its .tmp) to a free name.
local function moveAside(path, suffix)
  local name = freeName(path, suffix)
  if fs.exists(path) then fs.move(path, name) end
  if fs.exists(path .. ".tmp") then fs.move(path .. ".tmp", name .. ".tmp") end
  return name
end

local function fixtureKeys(deps, fixtureFor, sp)
  local keys = type(deps.fixtureKeys) == "function" and deps.fixtureKeys(sp) or nil
  if type(keys) == "table" then return keys end
  if ask(fixtureFor, sp) ~= nil then return { sp } end
  return {}
end

function M.context(cfg, fixture, j, deps)
  local nv, why = nav.new(j, j.route, fixture, deps)
  if not nv then return nil, why end
  return { cfg = cfg, species = species.get(cfg.species), fixture = fixture, route = j.route, journal = j, nav = nv, deps = deps }
end

-- Live evidence at the dock: the dock's overhead marker, the delivery chest, the collector when it is on the right.
local function dockLive(fixture, cfg, deps, j)
  if j then j:drain() end
  local turtle = deps.turtle
  if ask(fixture.observeMarker, copy(HOME), turtle) ~= true then return result("blocked", "dock_unverified", { why = "marker" }) end
  -- the way the turtle faces (the layout is relative to it): the first forward must lead along the aisle, never into a pen. The
  -- fixture looks ahead and, at a first setup only (no journal yet, so a turn and its undo leave nothing unsaved), to the right.
  if type(fixture.verifyDockFacing) == "function"
    and ask(fixture.verifyDockFacing, cfg and copy(cfg) or nil, turtle, j == nil) ~= true then
    return result("blocked", "dock_unverified", { why = "facing" })
  end
  if ask(fixture.verifyEndpoint, "delivery", copy(HOME), turtle, deps.peripheral) ~= true then
    return result("blocked", "dock_unverified", { why = "delivery" })
  end
  if cfg and cfg.collector == "right"
    and ask(fixture.verifyEndpoint, "collector", copy(HOME), turtle, deps.peripheral) ~= true then
    return result("blocked", "dock_unverified", { why = "collector" })
  end
  return nil
end

---------------------------------------------------------------------------------------------- the wizard

local LAYOUTS = {
  cow = { { "Milk at one post", "milk", 1 }, { "Milk with a breeding pair", "milk", 2 }, { "Breeding pair only", "off", 2 } },
  sheep = { { "Wool at one post", "wool", 1 }, { "Wool with a breeding pair", "wool", 2 }, { "Breeding pair only", "off", 2 } },
  chicken = { { "Eggs without a post", "eggs", 0 }, { "Eggs with a breeding pair", "eggs", 2 }, { "Breeding pair only", "off", 2 } },
  pig = { { "Breeding pair only", "off", 2 } },
}

local function whole(min)
  return function(s)
    local n = tonumber(s)
    if n and n == math.floor(n) and n >= min then return true end
    return false, "A whole number, " .. min .. " or more."
  end
end

local function wholeAny(s)
  local n = tonumber(s)
  if n and n == math.floor(n) and math.abs(n) <= config.SAFE then return true end
  return false, "A whole number."
end

local function limitValidator(field, raw, fixtureFor, min)
  return function(s)
    local ok, why = whole(min)(s)
    if not ok then return false, why end
    local probe = copy(raw)
    probe[field] = tonumber(s)
    local valid, reason = config.validate(probe, fixtureFor)
    if not valid and reason and reason:find("^" .. field .. ":") then return false, reason end
    raw[field] = tonumber(s)
    return true
  end
end

local function facingNumber(label)
  for i, name in ipairs(FACINGS) do
    if name == label then return i - 1 end
  end
end

-- Asks the whole wizard. Returns the raw config table, or nil, Result.
local function ask_(W, fixtureFor, deps, current, seed)
  local raw, fixture
  if current then
    raw = { species = current.cfg.species, fixture = current.cfg.fixture, dock = copy(current.cfg.dock) }
    fixture = current.fixture
  else
    local keys = species.keys()
    local names = {}
    for i, key in ipairs(keys) do names[i] = text.prettyName(key) end
    local at = W:menu("Species", names)
    if not at then return nil, result("blocked", "cancelled") end
    local fixtures = fixtureKeys(deps, fixtureFor, keys[at])
    if #fixtures == 0 then return nil, result("blocked", "no_fixture") end
    local key = fixtures[1]
    if #fixtures > 1 then
      local labels = {}
      for i, k in ipairs(fixtures) do labels[i] = text.prettyName(k) end
      local pick = W:menu("Fixture", labels)
      if not pick then return nil, result("blocked", "cancelled") end
      key = fixtures[pick]
    end
    fixture = ask(fixtureFor, key)
    if type(fixture) ~= "table" then return nil, result("blocked", "no_fixture") end
    raw = { species = keys[at], fixture = key, dock = seed and seed.dock and copy(seed.dock) or { x = 0, y = 64, z = 0, f = 0 } }
  end
  local failed = dockLive(fixture, nil, deps, current and current.journal)
  if failed then return nil, failed end

  -- the layouts this species and fixture accept with SOME choice of collector (and a cap the fixture's capacity allows)
  local capacity = isInt(fixture.capacity) and fixture.capacity or 4
  local function collectors(products)
    if products == "wool" then return { "delivery", "right", "none" } end
    if products == "eggs" then return { "delivery", "right" } end
    return { false }
  end
  -- a layout is accepted when some cap and retained-adult count among a few fixed candidates (the smallest, the defaults and
  -- the fixture's capacity) make a valid config: a bounded check whatever the capacity is
  local function candidates(limit, list)
    local out, seen = {}, {}
    for _, v in ipairs(list) do
      if isInt(v) and v >= 1 and v <= limit and not seen[v] then seen[v] = true out[#out + 1] = v end
    end
    return out
  end
  local function accepts(layout, collector)
    local probe = copy(raw)
    probe.products, probe.stations = layout[2], layout[3]
    if collector then probe.collector = collector end
    for _, cap in ipairs(candidates(capacity, { 1, math.min(4, capacity), capacity })) do
      probe.populationCap = cap
      for _, keep in ipairs(candidates(cap, { 1, 2, math.min(2, cap), cap })) do
        probe.keepAdults = keep
        if config.validate(probe, fixtureFor) ~= nil then return true end
      end
    end
    return false
  end
  local choices = {}
  for _, layout in ipairs(LAYOUTS[raw.species] or {}) do
    for _, collector in ipairs(collectors(layout[2])) do
      if accepts(layout, collector) then
        choices[#choices + 1] = layout
        break
      end
    end
  end
  if #choices == 0 then return nil, result("blocked", "no_fixture") end
  local labels = {}
  for i, layout in ipairs(choices) do labels[i] = layout[1] end
  local at = W:menu("Layout", labels)
  if not at then return nil, result("blocked", "cancelled") end
  raw.products, raw.stations = choices[at][2], choices[at][3]

  local options = {}
  for _, collector in ipairs(collectors(raw.products)) do
    if collector and accepts(choices[at], collector) then options[#options + 1] = collector end
  end
  if #options > 1 then
    local LABELS = { delivery = "Chest below the dock", right = "Chest on the right", none = "No collector" }
    local labels = {}
    for i, o in ipairs(options) do labels[i] = LABELS[o] end
    local pick = W:menu("Collector", labels)
    if not pick then return nil, result("blocked", "cancelled") end
    raw.collector = options[pick]
  elseif #options == 1 then
    raw.collector = options[1]
  end
  if raw.stations > 0 and fixture.endpoints and fixture.endpoints.feed then
    local pick = W:menu("Feed chest", { "Feed from the turtle's own stock", "Feed from the chest behind the dock" })
    if not pick then return nil, result("blocked", "cancelled") end
    raw.feedInput = pick == 2
  end

  local base = seed or (current and current.cfg) or {}
  local function default(field, fallback) return tostring(base[field] or fallback) end
  -- the dry-run of each answer sees the answers before it (and the defaults after it)
  raw.populationCap = tonumber(default("populationCap", math.min(4, capacity)))
  raw.keepAdults = tonumber(default("keepAdults", math.min(2, raw.populationCap)))
  raw.breedSeconds = tonumber(default("breedSeconds", 330))
  raw.productSeconds = tonumber(default("productSeconds", 300))
  raw.fuelMargin = tonumber(default("fuelMargin", 8))
  local list = {
    { "Most animals in the pen", prompt = { default = default("populationCap", math.min(4, capacity)), validate = limitValidator("populationCap", raw, fixtureFor, 1) } },
    { "Adults to keep", prompt = { default = default("keepAdults", math.min(2, raw.populationCap)), validate = limitValidator("keepAdults", raw, fixtureFor, 1) } },
    { "Seconds between breedings", prompt = { default = default("breedSeconds", 330), validate = limitValidator("breedSeconds", raw, fixtureFor, 300) } },
    { "Seconds between product passes", prompt = { default = default("productSeconds", 300), validate = limitValidator("productSeconds", raw, fixtureFor, 60) } },
    { "Spare fuel to keep", prompt = { default = default("fuelMargin", 8), validate = limitValidator("fuelMargin", raw, fixtureFor, 0) } },
  }
  local fields = { "populationCap", "keepAdults", "breedSeconds", "productSeconds", "fuelMargin" }
  local cores = {}
  if type(fixture.censusPlan) == "function" then
    list[#list + 1] = { "Count animals with a Husbandry core (optional add-on)", choices = { "off", "on" } }
    cores[#cores + 1] = "coreCensus"
  end
  if type(fixture.pickupSlot) == "function" then
    list[#list + 1] = { "Pick up items with a Weak core (optional add-on)", choices = { "off", "on" } }
    cores[#cores + 1] = "corePickup"
  end
  local answers = W:steps("Limits", list)
  if not answers then return nil, result("blocked", "cancelled") end
  for i, field in ipairs(fields) do raw[field] = tonumber(answers[i]) end
  for i, field in ipairs(cores) do raw[field] = answers[#fields + i] == "on" end

  if not current then
    local pos = W:steps("Dock position", {
      { "Dock x (F3)", prompt = { default = tostring(raw.dock.x), validate = wholeAny } },
      { "Dock y (F3)", prompt = { default = tostring(raw.dock.y), validate = wholeAny } },
      { "Dock z (F3)", prompt = { default = tostring(raw.dock.z), validate = wholeAny } },
      { "Dock facing", choices = FACINGS },
    })
    if not pos then return nil, result("blocked", "cancelled") end
    raw.dock = { x = tonumber(pos[1]), y = tonumber(pos[2]), z = tonumber(pos[3]), f = facingNumber(pos[4]) }
  end
  return raw, nil, fixture
end

local function confirmAll(W, cfg, fixture)
  local feed = cfg.feedInput and " and the feed chest behind it" or ""
  if not W:confirm("Containment: the pens are closed so no animal can leave, and the aisle is clear.") then return false end
  local where = cfg.collector == "right" and "the collector chest on its right" or "the delivery chest below it"
  if not W:confirm("Endpoints: the dock has " .. where .. feed .. ".") then return false end
  return W:confirm("Save this setup?")
end

-- Commits a first setup. Ctx, Result? | nil, Result.
local function create(W, paths, fixtureFor, deps, raw, fixture, seed)
  local cfg, why = config.validate(raw, fixtureFor)
  if not cfg then
    local r = result("error", "bad_config", { why = why })
    notice(W, r)
    return nil, r
  end
  local compiled, compileWhy = route.compile(cfg, fixture)
  if not compiled then
    local r = result("error", "bad_config", { why = compileWhy })
    notice(W, r)
    return nil, r
  end
  if not confirmAll(W, cfg, fixture) then return nil, result("blocked", "cancelled") end
  local failed = dockLive(fixture, cfg, deps, nil)
  if failed then
    notice(W, failed)
    return nil, failed
  end
  local j, code, detail = journal.create(paths.state, cfg, compiled, fixture, deps)
  if not j then
    local r = result("error", code == "state_exists" and "state_exists" or "save_failed", { why = detail })
    notice(W, r)
    return nil, r
  end
  keepCopy(paths.config, ".old")
  local ctx = M.context(cfg, fixture, j, deps)
  local saved = config.save(paths.config, cfg, fixtureFor)
  if not saved then
    local r = result("wait", "config_unsaved")
    notice(W, r)
    return ctx, r
  end
  return ctx
end

function M.run(W, paths, fixtureFor, deps, current)
  if current then
    local refused = current.journal:reconfigurable()
    if refused then
      notice(W, refused)
      return nil, refused
    end
    -- the marker and the delivery chest now; the NEW setup's receivers are checked before it is committed
    local failed = dockLive(current.fixture, nil, deps, current.journal)
    if failed then
      notice(W, failed)
      return nil, failed
    end
  end
  local raw, r, fixture = ask_(W, fixtureFor, deps, current, deps.seedConfig)
  if not raw then
    if r.code ~= "cancelled" then notice(W, r) end
    return nil, r
  end
  if not current then return create(W, paths, fixtureFor, deps, raw, fixture, deps.seedConfig) end

  local cfg, why = config.validate(raw, fixtureFor)
  local compiled = cfg and route.compile(cfg, fixture)
  if not cfg or not compiled then
    r = result("error", "bad_config", { why = why })
    notice(W, r)
    return nil, r
  end
  if not confirmAll(W, cfg, fixture) then return nil, result("blocked", "cancelled") end
  local j = current.journal
  local unverified = dockLive(fixture, cfg, deps, j)
  if unverified then
    notice(W, unverified)
    return nil, unverified
  end
  local done = j:reconfigure(cfg, compiled, fixture)
  if done.kind ~= "ok" then
    notice(W, done)
    return nil, done
  end
  keepCopy(paths.config, ".old")
  local ctx, why2 = M.context(cfg, fixture, j, deps)
  if not ctx then
    r = result("error", "bad_config", { why = why2 })
    notice(W, r)
    return nil, r
  end
  if not config.save(paths.config, cfg, fixtureFor) then
    r = result("wait", "config_unsaved")
    notice(W, r)
    return ctx, r
  end
  return ctx
end

---------------------------------------------------------------------------------------------- start

local function opened(j, deps, note)
  local ctx, why = M.context(j.snap.locked, j.fixture, j, deps)
  if not ctx then return nil, result("error", "bad_ctx", { why = why }) end
  return ctx, note
end

function M.open(W, paths, fixtureFor, deps)
  local j, code, detail = journal.openLocked(paths.state, fixtureFor, deps)
  if j then
    local locked = j.snap.locked
    local raw, reason = state.readCandidate(paths.config)
    local cfg = raw and config.validate(raw, fixtureFor)
    if cfg and deepEqual(cfg, locked) then return opened(j, deps) end
    if not raw and reason == "missing" then
      if config.save(paths.config, locked, fixtureFor) then return opened(j, deps, result("ok", "config_restored")) end
      return opened(j, deps, result("wait", "config_unsaved"))
    end
    local pick = W:menu("Config differs", { "Restore from the saved setup", "Stop" })
    if pick ~= 1 then return nil, result("blocked", "config_mismatch") end
    keepCopy(paths.config, ".old")
    if not config.save(paths.config, locked, fixtureFor) then return opened(j, deps, result("wait", "config_unsaved")) end
    return opened(j, deps, result("ok", "config_restored"))
  end

  if code == "state_fingerprint" then
    local pick = W:menu("Fixture changed", { "Stop and keep the saved state", "Use the new evidence, keep the saved state" })
    if pick ~= 2 then return nil, result("blocked", "state_fingerprint") end
    local adopted, why, more = journal.adoptFixture(paths.state, fixtureFor, deps)
    if not adopted then
      local r = result("blocked", "state_fingerprint", { why = tostring(why) .. (more and (": " .. tostring(more)) or "") })
      notice(W, r)
      return nil, r
    end
    return M.open(W, paths, fixtureFor, deps)
  end
  if code == "state_future" or code == "state_fixture" or code == "journal_args" then
    return nil, result("blocked", code, { why = detail })
  end
  local seed
  if code == "state_missing" then
    local cfg = config.load(paths.config, fixtureFor)
    if cfg then
      local pick = W:menu("Missing state", { "Set up again", "Stop" })
      if pick ~= 1 then return nil, result("blocked", "state_missing") end
      seed = cfg
    end
  else
    local pick = W:menu("Damaged state", { "Keep it and stop", "Move it aside and set up again" })
    if pick ~= 2 then return nil, result("blocked", code, { why = detail }) end
    moveAside(paths.state, ".damaged")
  end
  local saved = deps.seedConfig
  deps.seedConfig = seed
  local ctx, r = M.run(W, paths, fixtureFor, deps, nil)
  deps.seedConfig = saved
  return ctx, r
end

---------------------------------------------------------------------------------------------- local confirmations

local function count(label)
  return function(s)
    local n = tonumber(s)
    if n and n == math.floor(n) and n >= 0 and n <= 99 then return true end
    return false, "A whole number, 0 to 99."
  end
end

function M.confirmHerd(W, view, purpose)
  local adults = W:prompt("How many adults are in the pen?", count(), "")
  if adults == nil then return nil end
  local young = W:prompt("How many young are in the pen?", count(), "0")
  if young == nil then return nil end
  local check = { adults = tonumber(adults), young = tonumber(young) }
  check.adultA = W:confirm("Breeder A (post 1) is an adult.")
  check.adultB = W:confirm("Breeder B (post 2) is an adult.")
  check.facesClear = W:confirm("Both breeder cells are clear of stray animals.")
  check.priorAccounted = W:confirm("Everything the last feeding spent is accounted for.")
  if purpose == "recover" or (view and view.code == "herd_hold") then
    check.birthObserved = W:confirm("A baby was seen born since the last check.")
  end
  check.confirmed = W:confirm("These counts are right. Use them?")
  if not check.confirmed then return nil end
  return check
end

-- Compass name of a dock-relative heading.
local function compass(dock, relative)
  return FACINGS[((dock.f or 0) + relative) % 4 + 1]
end

function M.recover(W, view, dock)
  local pick = W:menu("Recover position", { "Enter the F3 position", "The turtle is on the marked dock", "One of the positions it may be in" })
  if not pick then return nil end
  if pick == 2 then
    -- never a heading the operator did not give: the dock's own facing is the only one the journal can re-anchor to
    local facing = compass(dock, 0)
    local labels = {}
    for i, name in ipairs(FACINGS) do labels[i] = name .. (name == facing and " (the dock's facing)" or "") end
    local at = W:menu("Which way does the turtle face?", labels)
    if not at then return nil end
    if FACINGS[at] ~= facing then
      W:notice("Recover position", { "Turn the turtle to face " .. facing .. ", the dock's facing, then try again." }, "bad")
      return nil
    end
    return copy(HOME), true
  end
  if pick == 3 then
    local list = view and view.detail and view.detail.candidates or {}
    if #list == 0 then
      W:notice("Recover position", { "No candidate positions are known." }, "bad")
      return nil
    end
    local labels = {}
    for i, p in ipairs(list) do labels[i] = string.format("Post %d facing %s", -p.z, compass(dock, p.f)) end
    local at = W:menu("Candidate positions", labels)
    if not at then return nil end
    local p = list[at]
    return { x = p.x, y = p.y, z = p.z, f = p.f }
  end
  local ans = W:steps("F3 position", {
    { "x", prompt = { validate = wholeAny } },
    { "y", prompt = { validate = wholeAny } },
    { "z", prompt = { validate = wholeAny } },
    { "Facing", choices = FACINGS },
  })
  if not ans then return nil end
  local world = { x = tonumber(ans[1]), y = tonumber(ans[2]), z = tonumber(ans[3]), f = facingNumber(ans[4]) }
  local p, why = route.fromWorld(dock, world)
  if not p then
    W:notice("Recover position", { tostring(why) }, "bad")
    return nil
  end
  return p
end

-- The posts the operator confirms one by one (each named with what held it): a list of posts, or false when none.
function M.confirmProductReview(W, view)
  local held, seen = {}, {}
  for _, list in ipairs({ view and view.productHold or {}, view and view.productMisses or {} }) do
    for _, entry in ipairs(list) do
      if not seen[entry.station] then
        seen[entry.station] = true
        held[#held + 1] = { station = entry.station, why = entry.code or "misses in a row" }
      end
    end
  end
  table.sort(held, function(a, b) return a.station < b.station end)
  local reviewed = {}
  for _, h in ipairs(held) do
    if W:confirm(string.format("Post %d is on hold (%s). You looked at it and it is clear.", h.station, (text.clean(h.why):gsub("_", " ")))) then
      reviewed[#reviewed + 1] = h.station
    end
  end
  return #reviewed > 0 and reviewed or false
end

return M

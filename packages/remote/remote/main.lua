-- remote.main: the screens and the event loop of `remote`. It lists the machines that announce net_lib
-- commands, pairs with one by computer id, sends it a command and shows its reply.
--
--   require("remote.main").run({ presence = p, updateLines = {...} })    -- blocks until the player quits
--
-- One loop pulls every event and feeds the watcher, the presence and the coroutines: the UI (ui_lib.widgets
-- screens that pull their events from the loop) and one worker per network request. `net_lib.command`
-- client calls block (5 s for a command or describe, up to 65 s for a pair) and discard unrelated events,
-- so each runs in a worker with its own wait; the UI shows "Waiting for #N..." meanwhile, and Tab stops
-- waiting (the worker is dropped, a late reply is ignored). Workers are resumed before the UI, so a
-- finished job is seen on the same event. Coroutines may yield an event filter; they are resumed only on
-- a matching event or on "terminate".
-- The command list of a machine comes from `describe` (labels, confirm flags, the machine's order). When it does
-- not answer (or the wait is stopped) no command is offered, only Retry and Pair/Unpair: the remote cannot know
-- which command needs a confirm tap, and presence carries only names.
-- opts (all optional; the rest is for tests): presence, updateLines, term, netEnv (a net_lib env for the watcher,
-- presence and client), pullEvent, path (the paired-ids file). CC Lua 5.1.
local widgets = require("ui_lib.widgets")
local text = require("ui_lib.text")
local style = require("ui_lib.style")
local command = require("net_lib.command")
local watch = require("net_lib.watch")
local store = require("remote.store")

local M = {}

M.PROGRAM = "remote"
local REDRAW = { term_resize = true, peripheral = true, peripheral_detach = true, monitor_resize = true }

local Remote = {}
Remote.__index = Remote

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Remote)
  self.term = opts.term or term.current()
  self.rawPull = opts.pullEvent or os.pullEvent
  self.presence = opts.presence
  self.updateLines = opts.updateLines or {}
  self.store = store.load(opts.path)
  self.replies = {}
  self.workers = {}
  self.filters = {}
  self.dirty = true
  self.published = nil
  -- Every wait inside a coroutine yields to the loop, which resumes it with the next event.
  self.pull = function(filter) return coroutine.yield(filter) end
  self.ui = widgets.new(self.term, { pullEvent = self.pull })
  local clientEnv = {}
  for k, v in pairs(opts.netEnv or {}) do clientEnv[k] = v end
  clientEnv.pullEvent = self.pull
  self.client = command.client({ env = clientEnv })
  self.watcher = watch.new({ env = opts.netEnv, onChange = function() self.dirty = true end })
  return self
end

-- Presence ----------------------------------------------------------------------------------------

function Remote:publish(machines)
  if not self.presence then return end
  local paired = self.store:count()
  local key = machines .. "/" .. paired
  if key == self.published then return end
  self.published = key
  pcall(self.presence.set, self.presence, {
    state = "ok", code = "idle", text = "Remote", notices = {},
    values = { { label = "Machines", value = machines }, { label = "Paired", value = paired } },
  })
end

-- Coroutines -----------------------------------------------------------------------------------------

local STOPPED = {}

-- Resumes co with the event (or starts it); remembers the filter it yields next.
function Remote:step(co, ev)
  local f = self.filters[co]
  if ev ~= nil and f ~= nil and f ~= ev[1] and ev[1] ~= "terminate" then return end
  local r
  if ev then
    r = table.pack(coroutine.resume(co, table.unpack(ev, 1, ev.n)))
  else
    r = table.pack(coroutine.resume(co))
  end
  if not r[1] then error(r[2], 0) end
  self.filters[co] = r[2]
end

function Remote:spawn(fn)
  local co = coroutine.create(fn)
  self:step(co)
  if coroutine.status(co) == "suspended" then self.workers[#self.workers + 1] = co end
  return co
end

function Remote:drop(co)
  for i, w in ipairs(self.workers) do
    if w == co then
      table.remove(self.workers, i)
      break
    end
  end
  self.filters[co] = nil
end

-- Runs fn in a worker and shows `lines` until it ends or the player presses Tab. Returns true and the
-- results of fn, or false and the error text, or false and STOPPED.
function Remote:await(lines, fn)
  local job = { done = false }
  local function draw()
    local ui = self.ui
    ui:clear()
    ui:header("Remote", "wait")
    ui:message(lines, "active", 2)
    ui:footer("Tab stops waiting")
  end
  draw()
  local co = self:spawn(function()
    local r = table.pack(pcall(fn))
    job.results, job.done = r, true
  end)
  while not job.done do
    local ev, p1 = self.pull()
    if ev == "term_resize" then
      draw()
    elseif ev == "key" and p1 == keys.tab then
      self:drop(co)
      return false, STOPPED
    end
  end
  local r = job.results
  if not r[1] then return false, tostring(r[2]) end
  return table.unpack(r, 1, r.n)
end

-- Screens --------------------------------------------------------------------------------------------

local function clampIndex(i, n)
  return math.max(1, math.min(i, math.max(1, n)))
end

local function entryRows(entry, w, colour)
  local mark = (entry.role == "bad" and not colour) and style.MARK.bad or ""
  return text.wrap(mark .. entry.text, w)
end

-- The head lines that fit above the list: entries { text, role, prio } (lower prio is kept first) are
-- added whole while they fit `budget` rows, and shown in their own order. Nothing is cut.
local function fitHead(entries, budget, w, colour)
  local order = {}
  for i = 1, #entries do order[i] = i end
  table.sort(order, function(a, b)
    local pa, pb = entries[a].prio or 5, entries[b].prio or 5
    if pa ~= pb then return pa < pb end
    return a < b
  end)
  local keep, used = {}, 0
  for _, i in ipairs(order) do
    local rows = entryRows(entries[i], w, colour)
    if used + #rows <= budget then
      keep[i] = rows
      used = used + #rows
    end
  end
  local out = {}
  for i, e in ipairs(entries) do
    if keep[i] then
      for _, row in ipairs(keep[i]) do out[#out + 1] = { text = row, role = e.role } end
    end
  end
  return out
end

-- A list the player picks from. spec: title, footer (at most 25 characters), hotkeys ({ [char] = true }),
-- selected (a key), build() -> { state?, head = function(key) -> { { text, role, prio } }, items, keys,
-- empty? }. The view is built again only when something changed or the player moved. Returns index, key
-- (nil, nil on Tab) and, for a hotkey, nil, nil, char, key.
function Remote:choose(spec)
  local ui = self.ui
  local sel, top, selKey, needDraw = 1, 1, spec.selected, true
  local first, rows = 2, 1
  local view
  while true do
    if needDraw or self.dirty then
      self.dirty, needDraw = false, false
      view = spec.build()
      local n = #view.items
      if selKey ~= nil then
        for i, key in ipairs(view.keys) do
          if key == selKey then sel = i end
        end
      end
      sel = clampIndex(sel, n)
      selKey = view.keys[sel]
      local w, h = ui:size()
      local empty = view.empty or "Nothing here yet."
      local minList = n > 0 and 1 or #text.wrap(empty, w)
      local head = fitHead(view.head(selKey), math.max(0, h - 2 - minList), w, ui.colour)
      ui:clear()
      ui:header(spec.title, view.state or "ok")
      local y = 2
      for _, line in ipairs(head) do
        ui:text(y, line.text, line.role)
        y = y + 1
      end
      top, first, rows = ui:list(view.items, n > 0 and sel or 0, top, y, empty)
      ui:footer(spec.footer)
    end
    local n = #view.items
    local ev, p1, p2, p3 = self.pull()
    if ev == "key" then
      needDraw = true
      if p1 == keys.up then
        sel = sel > 1 and sel - 1 or n
      elseif p1 == keys.down then
        sel = sel < n and sel + 1 or 1
      elseif p1 == keys.pageUp then
        sel = sel - rows
      elseif p1 == keys.pageDown then
        sel = sel + rows
      elseif p1 == keys.home then
        sel = 1
      elseif p1 == keys["end"] then
        sel = n
      elseif (p1 == keys.enter or p1 == keys.numPadEnter) and n > 0 then
        return sel, view.keys[sel]
      elseif p1 == keys.tab then
        return nil, nil
      end
      sel = clampIndex(sel, n)
      selKey = view.keys[sel]
    elseif ev == "char" then
      local ch = tostring(p1):lower()
      if spec.hotkeys and spec.hotkeys[ch] then return nil, nil, ch, selKey end
    elseif ev == "mouse_click" and type(p3) == "number" then
      local i = top + p3 - first
      if p3 >= first and p3 < first + rows and view.items[i] then return i, view.keys[i] end
    end
  end
end

local function peerName(peer)
  if peer.label and peer.label ~= "" then return peer.label end
  if peer.program then return text.prettyName(peer.program) end
  return "#" .. peer.id
end

local function badge(peer)
  local state = peer.gone and "off" or peer.state
  return style.STATES[state] and style.badge(state) or ""
end

-- The machines worth listing: they announce commands, or this remote paired with them before.
function Remote:machines()
  local out = {}
  for _, peer in ipairs(self.watcher:peers()) do
    if (peer.commands and #peer.commands > 0) or self.store:has(peer.id) then out[#out + 1] = peer end
  end
  table.sort(out, function(a, b)
    local na, nb = peerName(a):lower(), peerName(b):lower()
    if na ~= nb then return na < nb end
    return a.id < b.id
  end)
  return out
end

-- Entries naming a machine and its last reply. The name and the reply matter most; the program line
-- gives way first on a short screen.
function Remote:describeLines(peer)
  local name = "#" .. peer.id .. " " .. peerName(peer)
  local b = badge(peer)
  if b ~= "" then name = name .. " " .. b end
  local lines = { { text = name, role = "focus", prio = 1 } }
  local about = peer.program and text.prettyName(peer.program) or "Unknown program"
  if peer.text and peer.text ~= "" then about = about .. ": " .. peer.text end
  lines[#lines + 1] = { text = about, role = "hint", prio = 4 }
  local reply = self.replies[peer.id]
  if reply then lines[#lines + 1] = { text = reply.text, role = reply.ok and "good" or "bad", prio = 2 } end
  return lines
end

-- A list row: the badge always stays; only the name is cut (the whole name is in the details above).
function Remote:listItem(peer, width)
  local mark = self.store:has(peer.id) and "+ " or "  "
  local b = badge(peer)
  local room = width - 2 - #mark - (b ~= "" and #b + 1 or 0)
  local name = peerName(peer)
  if #name > room then name = text.clip(name, math.max(1, room)) end
  return mark .. name .. (b ~= "" and (" " .. b) or "")
end

function Remote:listView()
  local peers = self:machines()
  self:publish(#peers)
  local width = self.ui:size()
  local view = { items = {}, keys = {} }
  local fixed = {}
  if not self.watcher:isOnline() then
    view.state = "wait"
    fixed[1] = { text = "No modem: attach one to see machines.", role = "bad", prio = 1 }
  end
  for _, line in ipairs(self.updateLines) do fixed[#fixed + 1] = { text = line, role = "active", prio = 3 } end
  local byId = {}
  for _, peer in ipairs(peers) do
    view.items[#view.items + 1] = self:listItem(peer, width)
    view.keys[#view.keys + 1] = peer.id
    byId[peer.id] = peer
  end
  view.head = function(key)
    local out = {}
    for _, e in ipairs(fixed) do out[#out + 1] = e end
    if byId[key] then
      for _, e in ipairs(self:describeLines(byId[key])) do out[#out + 1] = e end
    end
    return out
  end
  view.empty = "No machines with commands yet. They show up when a machine announces its commands."
  return view
end

-- The commands of machine `id` from describe, or nil, reason (never a guess from the status: see the header).
function Remote:commandsFor(id)
  local ran, list, reason = self:await("Waiting for #" .. id .. "...", function() return self.client:describe(id) end)
  if ran and type(list) == "table" then
    for _, entry in ipairs(list) do
      if entry.label == "" then entry.label = text.prettyName(entry.name) end
    end
    return list
  end
  if not ran then reason = list == STOPPED and "stopped waiting" or list end
  return nil, tostring(reason or "no answer")
end

function Remote:reply(id, ok, line)
  self.replies[id] = { ok = ok, text = line }
  self.dirty = true
end

function Remote:savePaired(id, paired)
  local ok, reason = self.store:set(id, paired)
  if not ok then return " (not saved: " .. tostring(reason) .. ")" end
  return ""
end

local function present(s)
  return type(s) == "string" and s ~= ""
end

function Remote:sendCommand(id, entry)
  if entry.confirm and not self.ui:confirm("Send " .. entry.label .. " to #" .. id .. "?") then return end
  local ok, answer, detail = self:await("Waiting for #" .. id .. "...", function()
    return self.client:send(id, entry.name)
  end)
  if not ok then
    if answer == STOPPED then return self:reply(id, false, "Stopped waiting for #" .. id) end
    return self:reply(id, false, "Failed: " .. tostring(answer))
  end
  if answer == nil then return self:reply(id, false, tostring(detail)) end
  if answer then return self:reply(id, true, entry.label .. ": " .. (present(detail) and detail or "done")) end
  if detail == "not paired" then
    local note = self:savePaired(id, false)
    return self:reply(id, false, "Not paired: choose Pair." .. note)
  end
  self:reply(id, false, entry.label .. " failed: " .. (present(detail) and detail or "no reason given"))
end

function Remote:pair(id)
  local ok, answer, detail = self:await({ "Waiting for #" .. id .. "...", "", "Allow it on that machine's screen." },
    function() return self.client:pair(id) end)
  if not ok then
    if answer == STOPPED then return self:reply(id, false, "Stopped waiting for #" .. id) end
    return self:reply(id, false, "Pairing failed: " .. tostring(answer))
  end
  if answer then
    return self:reply(id, true, "Paired with #" .. id .. "." .. self:savePaired(id, true))
  end
  self:reply(id, false, "Pairing failed: " .. tostring(detail))
end

-- The machine must confirm: the mark is cleared only on its answer, never on "the packet was sent".
function Remote:unpair(id)
  local ok, answer, detail = self:await("Waiting for #" .. id .. "...", function() return self.client:unpair(id) end)
  if not ok then
    if answer == STOPPED then return self:reply(id, false, "Stopped waiting for #" .. id .. ". It may still trust this computer.") end
    return self:reply(id, false, "Unpair failed: " .. tostring(answer))
  end
  if answer then return self:reply(id, true, "Unpaired from #" .. id .. "." .. self:savePaired(id, false)) end
  detail = tostring(detail)
  if detail:find("^No answer") then
    return self:reply(id, false, "Could not confirm: no answer from #" .. id
      .. ". It may still trust this computer; unpair it on that machine.")
  elseif detail == "No modem" then
    return self:reply(id, false, "No modem: could not unpair #" .. id .. ".")
  end
  self:reply(id, false, "Could not unpair #" .. id .. ": " .. detail .. ". It still trusts this computer; unpair it on that machine.")
end

-- One machine's menu; it returns on Tab and keeps its place by key after each action.
function Remote:openMachine(id)
  local commands, reason = self:commandsFor(id)
  local selKey
  while true do
    local _, key = self:choose({
      title = "Remote", footer = "Enter pick  Tab back", selected = selKey,
      build = function()
        local peer = self.watcher:get(id) or { id = id }
        local view = { items = {}, keys = {} }
        view.head = function()
          local out = self:describeLines(peer)
          if not commands then
            out[#out + 1] = { text = "Could not read the commands: " .. reason .. ". Pick Retry.", role = "bad", prio = 3 }
          end
          return out
        end
        for i, entry in ipairs(commands or {}) do
          view.items[#view.items + 1] = entry.label
          view.keys[#view.keys + 1] = i
        end
        if not commands then
          view.items[#view.items + 1] = "Retry"
          view.keys[#view.keys + 1] = "retry"
        end
        view.items[#view.items + 1] = self.store:has(id) and "Unpair" or "Pair"
        view.keys[#view.keys + 1] = "pairing"
        return view
      end,
    })
    if key == nil then return end
    selKey = key
    if key == "retry" then
      commands, reason = self:commandsFor(id)
    elseif key == "pairing" then
      if self.store:has(id) then self:unpair(id) else self:pair(id) end
    else
      self:sendCommand(id, commands[key])
    end
  end
end

function Remote:main()
  local last
  while true do
    local _, id, char, kept = self:choose({
      title = "Remote", footer = "Enter R refresh Tab quit", hotkeys = { r = true, q = true }, selected = last,
      build = function() return self:listView() end,
    })
    if char == "q" or (id == nil and char == nil) then return end
    if char == "r" then
      last = kept
      self.watcher:refresh()
    else
      last = id
      self:openMachine(id)
    end
  end
end

-- Event loop -----------------------------------------------------------------------------------------

-- One event to everything: watcher, presence, workers, then the UI. Returns true while the UI lives.
function Remote:dispatch(ev)
  local n = ev.n
  self.watcher:handle(table.unpack(ev, 1, math.min(n, 4)))
  if self.presence then pcall(self.presence.handle, self.presence, table.unpack(ev, 1, math.min(n, 4))) end
  if REDRAW[ev[1]] then self.dirty = true end
  local list = self.workers
  self.workers = {}
  for _, co in ipairs(list) do
    self:step(co, ev)
    if coroutine.status(co) == "suspended" then
      self.workers[#self.workers + 1] = co
    else
      self.filters[co] = nil
    end
  end
  self:step(self.uiCo, ev)
  return coroutine.status(self.uiCo) == "suspended"
end

function Remote:run()
  self:publish(0)
  self.watcher:handle()
  if self.presence then pcall(self.presence.handle, self.presence) end
  self.uiCo = coroutine.create(function() self:main() end)
  local ok, err = pcall(function()
    self:step(self.uiCo)
    while coroutine.status(self.uiCo) == "suspended" do
      if not self:dispatch(table.pack(self.rawPull())) then break end
    end
  end)
  self.watcher:stop()
  if self.presence then pcall(self.presence.stop, self.presence) end
  pcall(function() self.ui:clear() end)
  if not ok then error(err, 0) end
end

function M.run(opts)
  return M.new(opts):run()
end

return M

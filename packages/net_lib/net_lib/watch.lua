-- net_lib.watch: the watcher. Keeps a directory of every participant it hears on the net_lib protocol.
--
--   local w = watch.new({ onChange = function(id, peer) ... end })   -- onChange optional
--   parallel.waitForAny(myLoop, function() w:run() end)               -- or feed events to w:handle(...)
--   for _, peer in ipairs(w:peers()) do print(peer.id, peer.label, peer.state, peer.text) end
--
-- run opens modems. While online it sends one hello, then one every POLL seconds. One entry
-- per sender id, at most MAX_PEERS; a new id beyond that evicts the entry heard longest ago. An entry is
-- `gone` after a bye with its boot, or when nothing was heard for STALE seconds; it stays with its last
-- status and `heard`. Peers returned by peers/get/onChange are the stored tables: read only.
-- opts.modems controls which modems are opened at startup and on attachment: "all" (default) or
-- "wireless" (isWireless() returns true). Invalid selections raise in new.
-- Bad messages count in w.dropped. Errors from onChange propagate to the caller. env (optional, for tests):
-- as net_lib.presence (rednet, peripheral, epoch, clock, startTimer, cancelTimer, pullEvent) plus
-- selfId (number, default os.getComputerID()). CC Lua 5.1.
local environment = require("net_lib.env")
local message = require("net_lib.message")
local modem = require("net_lib.modem")

local M = {}

M.POLL = 60
M.STALE = 180
M.MAX_PEERS = 64
M.HELLO_GAP = 5

local STATUS_FIELDS = { "program", "label", "device", "version", "state", "code", "text", "since",
  "notices", "values", "commands", "boot", "seq" }

local Watch = {}
Watch.__index = Watch

-- opts: onChange (optional), modems, env.
function M.new(opts)
  opts = opts or {}
  if opts.onChange ~= nil and type(opts.onChange) ~= "function" then
    error("net_lib.watch.new: onChange must be a function", 2)
  end
  local modems = modem.checkSelection(opts.modems)
  local env = environment.new(opts.env)
  if env.selfId == nil then env.selfId = os.getComputerID() end
  return setmetatable({
    env = env, modems = modems, onChange = opts.onChange, entries = {}, count = 0, dropped = 0,
    started = false, stopped = false, openSides = {}, pollTimer = nil, pollDue = nil, helloAt = nil,
  }, Watch)
end

function Watch:change(id, peer)
  if self.onChange then self.onChange(id, peer) end
end

-- Marks every entry silent for longer than STALE as gone, then reports them in id order.
function Watch:sweep()
  local limit = M.STALE * 1000
  local now = self.env.epoch()
  local changed
  for id, e in pairs(self.entries) do
    if not e.gone and now - e.heard > limit then
      e.gone = true
      changed = changed or {}
      changed[#changed + 1] = id
    end
  end
  if changed then
    table.sort(changed)
    for _, id in ipairs(changed) do self:change(id, self.entries[id]) end
  end
end

-- Sorted by id.
function Watch:peers()
  self:sweep()
  local list = {}
  for _, e in pairs(self.entries) do list[#list + 1] = e end
  table.sort(list, function(a, b) return a.id < b.id end)
  return list
end

function Watch:get(id)
  self:sweep()
  return self.entries[id]
end

function Watch:isOnline()
  return not self.stopped and next(self.openSides) ~= nil
end

-- A hello now, unless one went out less than HELLO_GAP seconds ago. True when one was sent.
function Watch:refresh()
  if not self:isOnline() then return false end
  local now = self.env.clock()
  if self.helloAt and now - self.helloAt < M.HELLO_GAP then return false end
  if not pcall(self.env.rednet.broadcast, message.build("hello", {}), message.PROTOCOL) then return false end
  self.helloAt = now
  return true
end

function Watch:startPoll()
  self.pollDue = self.env.clock() + M.POLL
  self.pollTimer = self.env.startTimer(M.POLL)
end

function Watch:cancelPoll()
  if self.pollTimer then self.env.cancelTimer(self.pollTimer) end
  self.pollTimer, self.pollDue = nil, nil
end

-- Only a modem attaching, or a tracked open modem detaching, changes anything; skip the scan otherwise.
function Watch:onPeripheral(ev, side)
  if ev == "peripheral" then
    if not modem.isModem(self.env, side) then return end
  elseif not self.openSides[side] then
    return
  end
  self:updateModems(ev == "peripheral")
end

function Watch:updateModems(open)
  if open then modem.openAll(self.env, self.modems) end
  local previous = self.openSides
  self.openSides = modem.openSides(self.env)
  if not self:isOnline() then
    self:cancelPoll()
    return
  end
  if not self.pollTimer then self:startPoll() end
  if modem.hasNewSide(previous, self.openSides) then self:refresh() end
end

function Watch:start()
  if self.started or self.stopped then return end
  self.started = true
  self:updateModems(true)
end

-- Makes room for one more id by removing the entry heard longest ago.
function Watch:evict()
  local oldest, oldestId
  for id, e in pairs(self.entries) do
    if not oldest or e.heard < oldest or (e.heard == oldest and id < oldestId) then
      oldest, oldestId = e.heard, id
    end
  end
  if oldestId then
    self.entries[oldestId] = nil
    self.count = self.count - 1
  end
end

function Watch:add(id, entry)
  if not self.entries[id] then
    if self.count >= M.MAX_PEERS then self:evict() end
    self.count = self.count + 1
  end
  self.entries[id] = entry
end

function Watch:onStatus(sender, copy)
  local old = self.entries[sender]
  if old and old.boot == copy.boot and old.seq and copy.seq <= old.seq then return end
  local entry = { id = sender, heard = self.env.epoch(), gone = false, newer = false }
  for _, f in ipairs(STATUS_FIELDS) do entry[f] = copy[f] end
  self:add(sender, entry)
  self:change(sender, entry)
end

function Watch:onBye(sender, copy)
  local e = self.entries[sender]
  if not e or e.gone or copy.boot == nil or e.boot ~= copy.boot then return end
  e.gone = true
  e.state = "off"
  e.code = "stopped"
  e.heard = self.env.epoch()
  self:change(sender, e)
end

function Watch:onNewer(sender)
  local e = self.entries[sender]
  if not e then
    e = { id = sender, heard = self.env.epoch(), gone = false, newer = true }
    self:add(sender, e)
  else
    e.heard = self.env.epoch()
    e.gone = false
    e.newer = true
  end
  self:change(sender, e)
end

function Watch:onMessage(sender, msg, protocol)
  if protocol ~= message.PROTOCOL then return end
  if not message.finite(sender) or sender == self.env.selfId then return end
  local ok, copy, reason, newer = pcall(message.validate, msg)
  if not ok then
    self.dropped = self.dropped + 1
    return
  end
  if not copy then
    if newer then self:onNewer(sender) else self.dropped = self.dropped + 1 end
    return
  end
  if copy.kind == "status" then
    self:onStatus(sender, copy)
  elseif copy.kind == "bye" then
    self:onBye(sender, copy)
  end
end

function Watch:onTimer()
  -- Keep discovery running even when a stale-entry callback raises.
  self:startPoll()
  self:refresh()
  self:sweep()
end

-- One event. Update modem state before recovering a poll, then dispatch messages.
function Watch:handle(ev, a, b, c)
  if self.stopped then return end
  self:start()
  if ev == "timer" and a ~= nil and a == self.pollTimer then
    self:onTimer()
    return
  end
  if ev == "peripheral" or ev == "peripheral_detach" then
    self:onPeripheral(ev, a)
  end
  if self.pollDue and environment.timerOverdue(self.pollDue, self.env.clock()) then
    self:cancelPoll()
    self:onTimer()
  end
  if ev == "rednet_message" then
    self:onMessage(a, b, c)
  end
end

function Watch:run()
  self:start()
  while not self.stopped do
    self:handle(self.env.pullEvent())
  end
end

-- Ends run; cancels the poll timer. Idempotent.
function Watch:stop()
  if self.stopped then return end
  self.stopped = true
  self:cancelPoll()
end

return M

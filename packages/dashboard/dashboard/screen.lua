-- Connects one dashboard service attempt to its watcher and the shared ui_lib board.
local model = require("dashboard.model")
local style = require("ui_lib.style")
local watch = require("net_lib.watch")

local M = {}
local Screen = {}
Screen.__index = Screen

local TICK = 60
local TARGET_EVENTS = { peripheral = true, peripheral_detach = true, term_resize = true, monitor_resize = true }

function M.new(opts)
  return setmetatable({
    board = opts.board,
    presence = opts.presence,
    updateLines = opts.updateLines or {},
    watchEnv = opts.watchEnv,
    epoch = opts.epoch or function() return os.epoch("utc") end,
    time = opts.time or os.time,
    startTimer = opts.startTimer or os.startTimer,
    cancelTimer = opts.cancelTimer or os.cancelTimer,
    pullEvent = opts.pullEvent or os.pullEvent,
    hiddenBefore = {},
    heardHours = {},
  }, Screen)
end

local function tableWidth(board)
  local width
  for _, target in ipairs(board.targets) do
    local ok, w = pcall(function() return target.device.getSize() end)
    if ok and type(w) == "number" and w >= style.MIN_W then
      width = math.min(width or w, w)
    end
  end
  return width or style.MIN_W
end

function Screen:setPresence(machines, needYou)
  self.presence:set({
    state = "ok", code = "idle", text = "Dashboard", notices = {},
    values = { { label = "Machines", value = machines }, { label = "Need you", value = needYou } },
  })
end

function Screen:forgetSilent()
  if not self.watcher then return end
  -- Confirmation can arrive before the display has caught up with a returning peer.
  for _, peer in ipairs(self.watcher:peers()) do
    if model.isSilent(peer) then
      self.hiddenBefore[peer.id] = peer.heard
    end
  end
  self.pending = true
end

function Screen:show(peers, nowMs, gameHours)
  local hidden = {}
  for _, peer in ipairs(peers) do
    local heard = self.hiddenBefore[peer.id]
    if heard ~= nil and peer.heard <= heard then
      hidden[peer.id] = heard
    end
  end
  self.hiddenBefore = hidden

  -- Remember the in-game clock when each peer was last heard: the day cycle can be off or the
  -- server can lag, so it cannot be derived from the wall-clock age later.
  local remembered, hours = {}, {}
  for _, peer in ipairs(peers) do
    local entry = self.heardHours[peer.id]
    if entry == nil or entry.heard ~= peer.heard then
      local at = gameHours
      if nowMs - peer.heard > 2000 then at = (gameHours - (nowMs - peer.heard) / 1000 * 24 / 1200) % 24 end
      entry = { heard = peer.heard, hours = at }
    end
    remembered[peer.id], hours[peer.id] = entry, entry.hours
  end
  self.heardHours = remembered

  local board = self.board
  local frame = model.build(peers, nowMs, gameHours, tableWidth(board), hidden, hours)
  local online = self.watcher ~= nil and self.watcher:isOnline()
  -- The board keeps notices from the first on, so the cause of stale data goes first, then machine
  -- errors, the update lines, and the waiting machines.
  local notices = {}
  if not online then notices[1] = { heading = "No modem: attach one", role = "hint" } end
  local waiting = {}
  for _, notice in ipairs(frame.notices) do
    if notice.role == "bad" then notices[#notices + 1] = notice else waiting[#waiting + 1] = notice end
  end
  for _, line in ipairs(self.updateLines) do
    notices[#notices + 1] = { heading = line, role = "active" }
  end
  for _, notice in ipairs(waiting) do notices[#notices + 1] = notice end
  frame.notices = notices

  local buttons = false
  if frame.canForget then
    buttons = { {
      label = "Forget silent", role = "active", confirm = true,
      fn = function() self:forgetSilent() end,
    } }
  end
  local showBody = online or #peers > 0
  -- Override the board's presence fields before applying the aggregate state.
  self:setPresence(frame.counts.machines, frame.counts.needYou)
  board:set({
    state = frame.state, notices = frame.notices, priorityNotices = true, buttons = buttons,
    rows = showBody and frame.rows, table = showBody and frame.table,
    headline = showBody and frame.headline, headlineRole = showBody and frame.headlineRole,
  })
end

function Screen:run()
  local board = self.board
  local watcher = watch.new({ env = self.watchEnv, onChange = function(id, peer)
    -- The in-game clock is read when the watcher accepts the update, not at the deferred redraw.
    local entry = self.heardHours[id]
    if peer.heard and (entry == nil or entry.heard ~= peer.heard) then
      self.heardHours[id] = { heard = peer.heard, hours = self.time() }
    end
    self.pending = true
  end })
  self.watcher, self.hiddenBefore, self.heardHours, self.pending = watcher, {}, {}, true
  local tick, retained, needsAging, scheduled

  local function syncTick()
    if watcher:isOnline() or needsAging then
      if tick == nil then tick = self.startTimer(TICK) end
    elseif tick ~= nil then
      self.cancelTimer(tick)
      tick = nil
    end
  end

  local function snapshot()
    -- app.run may redraw the stopped board after this attempt has exited.
    if self.watcher ~= watcher then return end
    scheduled = false
    local peers = watcher:peers()
    -- peers() can report stale entries via onChange. They are already in this frame.
    self.pending = false
    retained = #peers > 0
    needsAging = false
    for _, peer in ipairs(peers) do
      if not peer.gone then
        needsAging = true
        break
      end
    end
    syncTick()
    self:show(peers, self.epoch(), self.time())
  end

  local function scheduleSnapshot()
    if self.pending and not scheduled then
      scheduled = true
      board:defer(snapshot)
    end
  end

  local ok, err = pcall(function()
    self:setPresence(0, 0)
    watcher:handle()
    self.presence:handle()
    syncTick()
    board:onKey("q", function() error("Terminated", 0) end, "Q quit")
    board:onKey("r", function() watcher:refresh() end, "R refresh")
    board:wake()
    scheduleSnapshot()

    while true do
      local event, p1, p2, p3 = self.pullEvent()
      watcher:handle(event, p1, p2, p3)
      if event == "timer" and tick ~= nil and p1 == tick then
        tick = nil
        if retained then self.pending = true end
        syncTick()
      elseif TARGET_EVENTS[event] then
        self.pending = true
        syncTick()
      end
      board:handle(event, p1, p2, p3)
      scheduleSnapshot()
    end
  end)

  self.watcher, self.pending = nil, false
  if tick ~= nil then self.cancelTimer(tick) end
  watcher:stop()
  if not ok then error(err, 0) end
end

return M

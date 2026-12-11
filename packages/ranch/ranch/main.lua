-- ranch.main: the program behind /ranch.lua. It wires ui_lib's board and widgets, net_lib's presence and the ranch service
-- together and owns the two coroutines of the run:
--   the pump  reads every event; the board and the presence get theirs (keys, touch, timers, rednet), the worker gets only the
--             events it acts on (timers, turtle_inventory, peripheral, peripheral_detach, ranch_request). A rednet message
--             never reaches the worker: the network shows the status and cannot start a pass, a check, a pause or a setup.
--   the worker the setup/start resolution, then the service, whose Setup exit runs the wizard and whose Retry-after-a-
--             failed-save exit reloads the saved state.
-- While a dialog (setup, herd check, recovery) is open the pump hands the board no input: a key typed into a dialog is the
-- dialog's alone. Requests (Breed, Pause, Retry, Recover, Setup) are queued by board keys and buttons only.
--   main.run(deps?) -> boolean       deps are for tests: turtle, peripheral, nowMs, paths, fixtureFor, fixtureKeys, term,
--                                    boardPeripheral, boardEnv, presence, installer, startTimer, cancelTimer, pullEvent,
--                                    queueEvent, parallel, widgets, appEnv.
--   main.install(force, opts?)       writes startup.lua through ui_lib.app (never over a file it did not write without force)
local app = require("ui_lib.app")
local board = require("ui_lib.board")
local widgetsLib = require("ui_lib.widgets")
local config = require("ranch.config")
local journal = require("ranch.journal")
local screen = require("ranch.screen")
local service = require("ranch.service")
local setup = require("ranch.setup")

local M = {}

M.PROGRAM = "ranch"
M.MARK = "-- ranch startup"
M.MAX_REQUESTS = 8

-- events the worker acts on; everything else is the board's or the presence's
local WORKER = { timer = true, turtle_inventory = true, peripheral = true, peripheral_detach = true, ranch_request = true }
-- the board hands these to its presence; during a dialog the pump does that itself
local PRESENCE = { rednet_message = true, timer = true, peripheral = true, peripheral_detach = true }

function M.install(force, opts)
  return app.installStartup(M.MARK, M.PROGRAM, force, opts)
end

local function defaults(deps)
  deps = deps or {}
  local d = {}
  for k, v in pairs(deps) do d[k] = v end
  d.turtle = d.turtle or turtle
  d.peripheral = d.peripheral or peripheral
  d.nowMs = d.nowMs or function() return os.epoch("utc") end
  d.paths = d.paths or { config = config.PATH, state = journal.PATH }
  if not d.fixtureFor then
    local found, evidence = pcall(require, "ranch.qualification")
    if found and type(evidence) == "table" and type(evidence.get) == "function" then
      d.fixtureFor = evidence.get
      d.fixtureKeys = d.fixtureKeys or evidence.keys
    else
      d.fixtureFor = function() return nil end
    end
  end
  d.installer = d.installer or function(...) return require("ranch.installer").call(...) end
  d.startTimer = d.startTimer or os.startTimer
  d.cancelTimer = d.cancelTimer or os.cancelTimer
  d.pullEvent = d.pullEvent or os.pullEvent
  d.queueEvent = d.queueEvent or os.queueEvent
  d.parallel = d.parallel or parallel
  return d
end

local function newPresence(d)
  if d.presence then return d.presence end
  local found, lib = pcall(require, "net_lib.presence")
  if not found then
    print("net_lib is missing: ranch runs without announcing (run `install ranch` once more)")
    return nil
  end
  local made, p = pcall(lib.new, { program = M.PROGRAM })
  return made and p or nil
end

function M.run(deps)
  local d = defaults(deps)
  -- the installer's check runs once at the start: a Retry after an error runs the body again, never this
  local updateLines = app.updateLines(d.installer, M.PROGRAM)
  local presence = newPresence(d)
  local env = d.boardEnv
  if env == nil and d.pullEvent ~= os.pullEvent then env = { pullEvent = d.pullEvent } end
  local b = board.new({ title = "Ranch", term = d.term, peripheral = d.boardPeripheral, env = env, presence = presence })

  local function body()
    local inbox, requests, modals = {}, {}, 0
    local W = d.widgets or widgetsLib.new(d.term or term.current(), { pullEvent = function() return d.pullEvent() end })

    local function queueRequest(request)
      if #requests >= M.MAX_REQUESTS then return end
      for _, queued in ipairs(requests) do
        if queued == request then return end
      end
      requests[#requests + 1] = request
      d.queueEvent("ranch_request")
    end

    local view = screen.new(b, presence, updateLines, queueRequest)
    if presence and presence.start then pcall(presence.start, presence) end

    local function push(ev)
      inbox[#inbox + 1] = ev
      d.queueEvent("ranch_inbox")
    end

    local function pump()
      b:wake()
      while true do
        local ev = table.pack(d.pullEvent())
        local name = ev[1]
        if name ~= "ranch_inbox" then
          if WORKER[name] then push(ev) end
          if modals > 0 then
            if PRESENCE[name] and presence then pcall(presence.handle, presence, table.unpack(ev, 1, ev.n)) end
          else
            b:handle(table.unpack(ev, 1, ev.n))
          end
        end
      end
    end

    local function pullInbox()
      while #inbox == 0 do d.pullEvent("ranch_inbox") end
      return table.unpack(table.remove(inbox, 1))
    end

    -- Runs a dialog: the board gets no input meanwhile, and is drawn fresh afterwards.
    local function modal(fn, ...)
      modals = modals + 1
      local out = table.pack(pcall(fn, ...))
      modals = modals - 1
      b:redraw()
      b:wake()
      if not out[1] then error(out[2], 0) end
      return table.unpack(out, 2, out.n)
    end

    local pending -- a Result to show as a notice with the next view
    local function noteResult(r)
      if r and r.code then pending = r end
    end

    local hooks = {
      show = function(v)
        view:show(v)
        if pending then
          local text = setup.explain(pending)
          view:note(text.title, text.text, pending.kind == "ok" and "good" or "bad")
          pending = nil
        end
      end,
      startTimer = d.startTimer,
      cancelTimer = d.cancelTimer,
      pullEvent = pullInbox,
      takeRequest = function() return table.remove(requests, 1) end,
      confirmHerd = function(v, purpose) return modal(setup.confirmHerd, W, v, purpose) end,
      recoverPose = function(v, dock) return modal(setup.recover, W, v, dock) end,
      confirmProductReview = function(v) return modal(setup.confirmProductReview, W, v) end,
    }

    local function stop(r)
      local text = setup.explain(r)
      app.fail(text.title, text.text, "Press R to try again, or Q to quit.")
    end

    local function worker()
      local ctx, note = modal(setup.open, W, d.paths, d.fixtureFor, d)
      if not ctx then stop(note) end
      noteResult(note)
      while true do
        d.onTurn = nil
        local s, why = service.new(ctx, hooks)
        if not s then app.fail("Ranch cannot start", tostring(why), "Press R to try again, or Q to quit.") end
        local out = s:run()
        s:close()
        if out == "setup" then
          local c2, r = modal(setup.run, W, d.paths, d.fixtureFor, d, ctx)
          if c2 then ctx = c2 end
          if r and r.code ~= "cancelled" then noteResult(r) end
        elseif out == "reload" then
          local c2, r = modal(setup.open, W, d.paths, d.fixtureFor, d)
          if not c2 then stop(r) end
          ctx = c2
          noteResult(r)
        else
          return
        end
      end
    end

    d.parallel.waitForAny(pump, worker)
  end

  return app.run(M.PROGRAM, body, { board = b, startupMark = M.MARK, term = d.term, peripheral = d.boardPeripheral,
    env = d.appEnv })
end

return M

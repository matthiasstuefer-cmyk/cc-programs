-- route_commands: the route turtle's net_lib commands (pairing and remote control), built on net_lib.command.
-- Pause and Resume come first in the list, Restart (confirm) last. A handler never moves the turtle: it
-- calls a route_service method, which sets a flag or queues work for the service's worker loop.
--   pause    stops a running job where it stands, its state kept (paused); a reboot keeps it paused.
--   resume   continues the saved job (queued work, the worker travels back and goes on).
--   go_home  queues a trip to the dock; refused ("Pause first") while a job runs.
--   refuel   burns fuel from the inventory up to cfg.fuelTarget; refused while a job runs.
--   restart  reboots when nothing runs (needs a startup.lua written by `route_turtle install`).
-- Trust: a computer paired over route.v1 (ep:isPaired) may command the turtle without a second pairing;
-- computers paired over net_lib are in the net_lib trust file. An `unpair` packet removes the sender from
-- both, so extraTrust never keeps honouring a computer that asked to leave.
local M = {}

-- The handler table for svc (a route_service). Each run(args, sender) returns ok, text.
function M.handlers(svc)
  local function call(method)
    return function()
      return svc[method](svc)
    end
  end
  return {
    pause = { label = "Pause", order = 1, run = call("pause") },
    resume = { label = "Resume", order = 2, run = call("resume") },
    go_home = { label = "Go home", order = 3, run = call("goHome") },
    refuel = { label = "Refuel", order = 4, run = call("refuel") },
    -- Hidden without a startup file of ours (a reboot would not bring the service back), like the tree farm.
    restart = { label = "Restart", order = 5, confirm = true, run = call("requestRestart"), available = function()
      return svc.canRestart == nil or svc.canRestart() == true
    end },
  }
end

-- The net_lib.command object for the turtle, or nil, reason when net_lib is not installed.
-- opts: presence, trustFile, env (tests), command (the net_lib.command module, tests).
function M.new(svc, ep, opts)
  opts = opts or {}
  local command = opts.command
  if not command then
    local ok, mod = pcall(require, "net_lib.command")
    if not ok then
      return nil, "net_lib is missing"
    end
    command = mod
  end
  return command.new({
    handlers = M.handlers(svc),
    presence = opts.presence,
    trustFile = opts.trustFile,
    env = opts.env,
    extraTrust = function(id)
      return ep:isPaired(id)
    end,
    onUnpair = function(id)
      if ep:isPaired(id) then
        ep:unpair(id)
      end
      svc:redraw() -- also for a net_lib-only computer: the board's Unpair all button depends on the list
    end,
  })
end

return M

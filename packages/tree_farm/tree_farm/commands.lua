-- tree_farm.commands: the net_lib commands of the farm turtle (pause, resume, go home, refuel, restart).
-- Handlers only set flags and queue the "tree_farm_command" event, which wakes the farm's wait at once; no turtle
-- movement or inventory call happens in a handler. The farm acts at its safe point (cycle.step, in the wait phase,
-- at home): refuel, then restart, then the pause hold.
--   pause, go_home  state.paused = true (saved, so a reboot keeps it); the farm finishes the phase it is in, then
--                   stays home with status paused. Both names do the same: the farm only ever waits at home.
--   resume          clears state.paused.
--   refuel          state.refuelAsked = true (saved); the farm refuels at its next safe point.
--   restart         env.restartFlag; the farm reboots at its next safe point. Only offered when startup.lua is the
--                   one `tree_farm install` wrote (a reboot brings the farm back only through it).
-- Until the farm has started (recovery and preflight done, ctl.ready()) every command answers "Starting up".
local abort = require("tree_farm.abort")

local M = {}

M.EVENT = "tree_farm_command"

M.TEXT = {
  starting = "Starting up",
  restarting = "Restarting",
  paused = "Paused at the next safe point",
  already_paused = "Already paused",
  resumed = "Resumed",
  not_paused = "Not paused",
  refuel = "Refuel queued",
  restart = "Restarting at the next safe point",
  restart_unavailable = "Restart needs startup.lua",
  save_failed = "Cannot save the state file",
}

-- true when `file` (startup.lua) is the one `tree_farm install` wrote: its first line is the mark.
function M.canRestart(file, mark)
  if not fs.exists(file) then
    return false
  end
  local handle = fs.open(file, "r")
  if not handle then
    return false
  end
  local first = handle.readLine()
  handle.close()
  return first == mark
end

-- ctl: env (the cycle env: state, saveState, wake), ready (fn -> bool), canRestart (fn -> bool), queueEvent.
function M.handlers(ctl)
  local env = ctl.env
  local queue = ctl.queueEvent or os.queueEvent
  local T = M.TEXT

  local function wake()
    env.wake = true
    queue(M.EVENT)
  end

  -- Refuses while starting or restarting; else sets the flag (saved), wakes the farm and answers `text`.
  local function setFlag(field, value, text, unchangedText)
    return function()
      if not ctl.ready() then
        return false, T.starting
      end
      if env.restartFlag then
        return false, T.restarting
      end
      local state = env.state
      if (state[field] == true) == value then
        return true, unchangedText or text
      end
      local previous = state[field]
      state[field] = value or nil
      if env.saveState() == false then
        state[field] = previous -- the reply says it failed: the farm must not act on it either
        return false, T.save_failed
      end
      wake()
      return true, text
    end
  end
  local pause = setFlag("paused", true, T.paused, T.already_paused)
  return {
    pause = { label = "Pause", order = 1, run = pause },
    resume = { label = "Resume", order = 2, run = setFlag("paused", false, T.resumed, T.not_paused) },
    go_home = { label = "Go home", order = 3, run = pause },
    refuel = { label = "Refuel", order = 4, run = setFlag("refuelAsked", true, T.refuel) },
    restart = {
      label = "Restart", order = 5, confirm = true,
      available = ctl.canRestart,
      run = function()
        if not ctl.ready() then
          return false, T.starting
        end
        if env.restartFlag then
          return false, T.restarting
        end
        if not ctl.canRestart() then
          return false, T.restart_unavailable
        end
        env.restartFlag = true
        wake()
        return true, T.restart
      end,
    },
  }
end

-- The net_lib.command object, or nil, reason when net_lib is not installed. opts: presence, trustFile, env, command
-- (the module, tests), onUnpair.
function M.new(ctl, opts)
  opts = opts or {}
  local command = opts.command
  if not command then
    local ok, mod = abort.call(require, "net_lib.command")
    if not ok then
      return nil, "net_lib is missing"
    end
    command = mod
  end
  return command.new({
    handlers = M.handlers(ctl), presence = opts.presence, trustFile = opts.trustFile, env = opts.env,
    onUnpair = opts.onUnpair,
  })
end

return M

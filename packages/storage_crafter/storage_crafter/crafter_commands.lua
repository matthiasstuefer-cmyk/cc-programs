-- crafter_commands: the crafting turtle's net_lib commands. The turtle offers one: `restart`. (Pausing crafting
-- is a command of the vault's crafter extension: the turtle never stops in the middle of a job.)
--
-- `restart` is offered only when startup.lua is the one `storage_crafter install` wrote (the reboot needs it to
-- bring the program back). The handler never reboots inside the rednet handler: it sets a flag and replies;
-- check() (called after every event this loop handles and after each craft request) reboots at the first safe
-- point, when no craft request is being served. A restart asked while a craft runs is answered
-- "Busy: restart when idle".
--
--   local commands, why = crafter_commands.new({ presence = p, busy = fn() -> bool, reboot = fn(),
--     startupHas = fn() -> bool, onChange = fn() })   -- nil, why without net_lib
--   commands.cmd                 -- the net_lib.command object (for the screen's pair buttons)
--   commands:handle(ev, a, b, c) -- one event: the command object, then check()
--   commands:run()               -- blocking loop (os.pullEvent) for parallel.waitForAny; returns never
--   commands:check()             -- reboots when a restart waits and the turtle is idle
--   commands:stop()              -- ends a waiting pair request (the requester hears "timeout")
-- opts (tests): command (the net_lib.command module), trustFile, env, pullEvent.
local M = {}

M.STARTUP_MARK = "-- storage_crafter startup"
M.ORDER = { restart = 1 }

local Commands = {}
Commands.__index = Commands

function M.new(opts)
  local command = opts.command
  if not command then
    local ok, mod = pcall(require, "net_lib.command")
    if not ok then
      return nil, "net_lib is missing"
    end
    command = mod
  end
  local self = setmetatable({
    presence = opts.presence, busy = opts.busy, reboot = opts.reboot, startupHas = opts.startupHas,
    onChange = opts.onChange, pullEvent = opts.pullEvent, restartFlag = false,
  }, Commands)
  local handlers = {
    restart = {
      label = "Restart", confirm = true, order = M.ORDER.restart,
      available = function() return self.startupHas() end,
      run = function() return self:requestRestart() end,
    },
  }
  local made, cmd = pcall(command.new, {
    handlers = handlers, presence = opts.presence, trustFile = opts.trustFile, env = opts.env,
    onUnpair = function()
      if self.onChange then self.onChange() end -- the board's Unpair all button depends on the list
    end,
  })
  if not made then
    return nil, tostring(cmd):match("^[^\r\n]*")
  end
  self.cmd = cmd
  return self
end

function Commands:requestRestart()
  if not self.startupHas() then
    return false, "Run storage_crafter install first"
  end
  self.restartFlag = true
  if self.busy() then
    return true, "Busy: restart when idle"
  end
  return true, "Restarting"
end

function Commands:check()
  if not self.restartFlag then
    return
  end
  if not self.startupHas() then
    self.restartFlag = false
    return
  end
  if self.busy() then
    return
  end
  self.restartFlag = false
  -- A waiting pair request hears "timeout", the bye goes out, then the reboot.
  pcall(self.cmd.stop, self.cmd)
  if self.presence then pcall(self.presence.stop, self.presence) end
  self.reboot()
end

function Commands:handle(ev, a, b, c)
  self.cmd:handle(ev, a, b, c)
  if ev == "net_lib_pair" and self.onChange then
    self.onChange()
  end
  self:check()
end

function Commands:run()
  local pull = self.pullEvent or os.pullEvent
  while true do
    self:handle(pull())
  end
end

function Commands:stop()
  pcall(self.cmd.stop, self.cmd)
end

return M

-- ui_lib.app: the top-level wrapper of a program. run(name, main, opts) calls main; an uncaught error
-- ends on an error screen (a board in state "error") instead of a stack trace and a reboot.
--
--   local app = require("ui_lib.app")
--   app.run("crafter", main, { startupMark = "-- crafter startup" })
--   app.fail("No wired modem found", "The crafter talks to vault over a wired modem.",
--            "Attach a wired modem and connect it to the storage network.")   -- inside main
--
-- Also here: startupHas / installStartup (the one reader and writer of startup.lua), capture (run a function
-- on an invisible window and get the printed lines) and updateLines (the installer's check through it).
--
-- run returns true when main returned, or was stopped ("Terminated": the board, if any, is set to state
-- off and redrawn so monitors stop saying [OK], then "<name> stopped." prints and run returns, with no
-- error screen), and false when Shaka quit the error screen (or it could not be drawn).
-- The error screen has the heading (fail's, else "<name> stopped with an error"), the message wrapped,
-- what to do when known, footer "R retry  Q quit", and Retry / Quit buttons for a monitor (Quit needs the
-- second tap). R, Retry, or (under auto-retry) the 30 s timer run main again from the top on a board
-- reset to empty (opts.board when given); Q or Quit return false.
-- Auto-retry is on when startupHas(opts.startupMark) is true (or opts.autoRetry = true/false says so);
-- its one timer exists only while the error screen shows. A program that crashes at once, again and
-- again, is bounded by that 30 s and does no work in between.
-- If the error screen itself cannot be drawn, the error and hint go to print and run returns false.
--
-- A board with a presence (opts.board.presence, a net_lib.presence, duck-typed): the error screen sets
-- { state = "error", code = "crashed", text = heading } on it and then starts it, without waiting (so a presence that
-- never started opens its modem and sends the crash before the screen waits), a retry resets it, and every exit that does not retry
-- (main returned, stopped, Q, the screen could not be drawn) calls its stop, after the board went off.
-- Every call on it is pcall'd.
--
-- opts: board (the program's board; else one titled `name` on opts.term / opts.peripheral / opts.env),
--   startupMark, startupPath ("/startup.lua"), autoRetry, term, peripheral, env (the board's env plus print).
local board = require("ui_lib.board")
local text = require("ui_lib.text")

local M = {}

M.RETRY_SECS = 30
M.HINTS = "R retry  Q quit"
-- In-game hours per real second (a day is 20 minutes), for the "Retries by itself at" clock.
local HOURS_PER_SEC = 24 / 1200

-- Raises a known fatal condition: the heading, what is wrong, and (optional) what to do.
function M.fail(heading, message, todo)
  if type(heading) ~= "string" or heading == "" then
    error("app.fail: heading (string) is required", 2)
  end
  error({
    uiLibError = true,
    heading = heading,
    message = message ~= nil and tostring(message) or "",
    todo = todo ~= nil and tostring(todo) or nil,
  }, 0)
end

-- True when the first line of the startup file equals mark. The one reader of that file.
function M.startupHas(mark, path)
  if type(mark) ~= "string" then
    return false
  end
  path = path or "/startup.lua"
  if not fs.exists(path) or fs.isDir(path) then
    return false
  end
  local handle = fs.open(path, "r")
  if not handle then
    return false
  end
  local line = handle.readLine()
  handle.close()
  return line ~= nil and line:gsub("\r$", "") == mark
end

-- Writes startup.lua starting `program` after a reboot: first line `mark`, then shell.run("<program>").
-- A startup.lua that does not start with the mark (app.startupHas) is kept unless force; the one writer
-- of that file, so its messages are one wording. Returns true when it wrote the file.
-- opts (tests): path ("startup.lua"), print.
function M.installStartup(mark, program, force, opts)
  opts = opts or {}
  local path = opts.path or "startup.lua"
  local out = opts.print or print
  if fs.exists(path) and not M.startupHas(mark, path) and not force then
    out("startup.lua already exists and was not written by " .. program .. ".")
    out("Keep it, or replace it with: " .. program .. " install force")
    return false
  end
  local handle = fs.open(path, "w")
  if not handle then
    out("Cannot write startup.lua")
    return false
  end
  handle.write(mark .. "\nshell.run(\"" .. program .. "\")\n")
  handle.close()
  out("Installed startup.lua: " .. program .. " starts after every reboot.")
  return true
end

-- Runs fn (with opts.args) on an invisible window of CAPTURE_W x CAPTURE_H and returns what it printed as
-- a list of trimmed, non-empty lines. For output a board's first redraw would wipe: the installer's
-- "Update available" lines. Wide and tall enough that nothing wraps or scrolls away. An error in fn is
-- raised after the terminal is redirected back. opts (tests): parent (the terminal to restore, default
-- term.current()), args.
M.CAPTURE_W = 200
M.CAPTURE_H = 50

function M.capture(fn, opts)
  opts = opts or {}
  local parent = opts.parent or term.current()
  local win = window.create(parent, 1, 1, M.CAPTURE_W, M.CAPTURE_H, false)
  local previous = term.redirect(win)
  local ok, err = pcall(fn, table.unpack(opts.args or {}))
  term.redirect(previous)
  if not ok then
    error(err, 0)
  end
  local lines = {}
  for y = 1, M.CAPTURE_H do
    local line = (win.getLine(y) or ""):match("^%s*(.-)%s*$")
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end
  return lines
end

-- The installer's startup check as lines: capture(installer, { args = { "check", program } }), or {} when
-- there is no /install.lua (nothing to run, no window made). `installer` is the program's own
-- installer helper (it must run before ui_lib is loaded, so it is passed in). Call it after the library
-- guards, never for `update`.
function M.updateLines(installer, program)
  if not fs.exists("/install.lua") then
    return {}
  end
  return M.capture(installer, { args = { "check", program } })
end

local function describe(err, name)
  if type(err) == "table" and err.uiLibError then
    return err.heading, err.message or "", err.todo
  end
  local msg
  if type(err) == "string" then
    msg = err
  elseif type(err) == "table" then
    local ok, ser = pcall(textutils.serialize, err)
    msg = ok and ser or "error object (table)"
  else
    msg = tostring(err)
  end
  return name .. " stopped with an error", text.clean(msg), nil
end

local function isTerminated(err)
  return err == "Terminated"
end

-- The program was stopped (Q, Ctrl+T): the board, if any, shows [OFF] on the terminal and every monitor
-- before "<name> stopped." prints, so nothing keeps saying [OK]. A board that cannot be drawn is ignored.
local function stopped(b, out, name)
  if b then
    pcall(function()
      b:set({ state = "off" })
      b:redraw()
    end)
  end
  out(name .. " stopped.")
end

local function stopPresence(p)
  if p then
    pcall(p.stop, p)
  end
end

-- Shows the error screen and waits for the answer: "retry", "quit" or "stopped" (Terminated).
-- Raises when the screen cannot be drawn or driven.
local function screen(b, auto, heading, message, todo)
  local answer
  local retryTimer
  local function finish(a)
    answer = answer or a
  end
  b:reset()
  local body = message
  if todo ~= nil and todo ~= "" then
    body = (body ~= "" and (body .. "\n") or "") .. todo
  end
  if auto then
    local hours = (b.env.time() + M.RETRY_SECS * HOURS_PER_SEC) % 24
    body = (body ~= "" and (body .. "\n") or "") .. "Retries by itself at " .. text.clock(hours)
  end
  b:onKey("r", function() finish("retry") end)
  b:onKey("q", function() finish("quit") end)
  b:set({
    state = "error",
    notices = { { heading = heading, text = body, role = "bad" } },
    hints = M.HINTS,
    buttons = {
      { label = "Retry", role = "good", fn = function() finish("retry") end },
      { label = "Quit", role = "bad", confirm = true, fn = function() finish("quit") end },
    },
  })
  if auto then
    retryTimer = b.env.startTimer(M.RETRY_SECS)
  end
  local ok, err = pcall(function()
    b:redraw()
    b:wake()
    while not answer do
      local ev, p1, p2, p3 = b.env.pullEvent()
      if retryTimer ~= nil and ev == "timer" and p1 == retryTimer then
        retryTimer = nil
        finish("retry")
      else
        b:handle(ev, p1, p2, p3)
      end
    end
  end)
  if retryTimer ~= nil then
    b.env.cancelTimer(retryTimer)
  end
  if not ok then
    if isTerminated(err) then
      b:reset()
      return "stopped"
    end
    error(err, 0)
  end
  -- Cancels the board's timers (alarm repeat) without touching the drawn screen: after Quit the error
  -- stays visible and no redraw is pending.
  b:reset(answer ~= "quit")
  return answer
end

function M.run(name, main, opts)
  if type(name) ~= "string" or type(main) ~= "function" then
    error("app.run needs a name (string) and main (function)", 2)
  end
  opts = opts or {}
  local out = (opts.env and opts.env.print) or print
  local auto = opts.autoRetry
  if auto == nil then
    auto = M.startupHas(opts.startupMark, opts.startupPath)
  end
  local b = opts.board
  local p = b and b.presence
  local first = true
  while true do
    if not first and b then
      b:reset()
      if p then
        pcall(p.reset, p)
      end
    end
    first = false
    local ok, err = pcall(main)
    if ok then
      stopPresence(p)
      return true
    end
    if isTerminated(err) then
      stopped(b, out, name)
      stopPresence(p)
      return true
    end
    local heading, message, todo = describe(err, name)
    if p then
      pcall(p.set, p, { state = "error", code = "crashed", text = heading })
      pcall(function() if p.start then p:start() end end)
    end
    local drew, answer = pcall(function()
      b = b or board.new({ title = name, term = opts.term, peripheral = opts.peripheral, env = opts.env })
      return screen(b, auto, heading, message, todo)
    end)
    if not drew then
      out(heading)
      if message ~= "" then
        out(message)
      end
      if todo then
        out(todo)
      end
      stopPresence(p)
      return false
    end
    if answer == "stopped" then
      stopped(b, out, name)
      stopPresence(p)
      return true
    elseif answer == "quit" then
      stopPresence(p)
      return false
    end
  end
end

return M

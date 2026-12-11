-- tree_farm.abort: the one protected call of the farm.
--
-- The rule: the fake world's power-loss sentinel (error("crash", 0)) and a real Ctrl+T ("Terminated") must never be
-- swallowed. A crash sweep only sees the real mid-action state when the abort travels up to the test (a real power
-- loss cleans nothing up), and a terminated program must stop at once. A bare pcall/xpcall anywhere else in this
-- package can swallow them, so every protected call goes through `abort.call`; test_abort_rule.lua fails on any other
-- pcall/xpcall under tree_farm/ (with an allow-list there for the rare reviewed exception).
local M = {}

-- The error the test world raises to simulate a power loss (fake_turtle: error("crash", 0)); production code never
-- raises it, it only passes it on untouched.
M.CRASH = "crash"

local function result(ok, ...)
  if not ok then
    local err = ...
    if err == M.CRASH or err == "Terminated" then
      error(err, 0)
    end
  end
  return ok, ...
end

-- abort.call(fn, ...) -> ok, results...: pcall that rethrows the two abort sentinels at once with error(err, 0);
-- every other error comes back as false, err.
function M.call(fn, ...)
  return result(pcall(fn, ...))
end

-- abort.finally(fn, cleanup) -> fn's results: runs fn, then cleanup on a normal return, on an error and on
-- "Terminated" (a Ctrl+T must still stop what the program started), always rethrowing what fn raised. Only the fake
-- world's power-loss sentinel skips the cleanup, like a real power loss. An error of the cleanup itself passes up
-- only when fn raised nothing.
function M.finally(fn, cleanup)
  local ok, a, b, c = pcall(fn)
  if not ok then
    if a ~= M.CRASH then
      pcall(cleanup)
    end
    error(a, 0)
  end
  cleanup()
  return a, b, c
end

return M

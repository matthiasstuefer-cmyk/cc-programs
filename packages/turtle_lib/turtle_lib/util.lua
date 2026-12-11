-- turtle_lib.util: small value helpers shared by the turtle programs (route_turtle's route_util
-- re-exports these). No dependencies.
local M = {}

-- Forward vector per facing (0..3 clockwise from the start facing, 0 = -z). The right vector of
-- facing f is VEC[(f + 1) % 4].
M.VEC = { [0] = { x = 0, z = -1 }, [1] = { x = 1, z = 0 }, [2] = { x = 0, z = 1 }, [3] = { x = -1, z = 0 } }

function M.copy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for k, v in pairs(value) do
    out[k] = M.copy(v)
  end
  return out
end

function M.isInt(v)
  return type(v) == "number" and v == math.floor(v) and v - v == 0
end

-- Same position and facing; false when either is missing.
function M.samePose(a, b)
  return a ~= nil and b ~= nil and a.x == b.x and a.y == b.y and a.z == b.z and a.f == b.f
end

return M

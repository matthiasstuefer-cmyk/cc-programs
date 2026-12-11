local state = require("turtle_lib.state")

local M = {}

local function copy(value)
  if type(value) ~= "table" then
    return value
  end

  local out = {}
  for key, inner in pairs(value) do
    out[key] = copy(inner)
  end
  return out
end

local function merge(defaults, loaded)
  local out = copy(defaults or {})

  if type(loaded) ~= "table" then
    return out
  end

  for key, value in pairs(loaded) do
    if type(value) == "table" and type(out[key]) == "table" then
      out[key] = merge(out[key], value)
    else
      out[key] = value
    end
  end

  return out
end

function M.load(path, defaults)
  return merge(defaults or {}, state.load(path, {}))
end

function M.save(path, data)
  return state.save(path, data)
end

function M.ensure(path, defaults)
  if not fs.exists(path) then
    return state.save(path, defaults or {})
  end
  return true
end

return M

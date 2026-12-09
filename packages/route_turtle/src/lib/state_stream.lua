-- Compact, line-based state format for large tables (route map, library, job state).
-- textutils.serialize pretty-prints the whole table in one call that never yields, so a
-- large table fails with "Too long without yielding" and costs ~240 bytes per map cell.
-- This writer emits one entry per line and yields every YIELD_LINES lines; the reader
-- parses line by line and yields the same way. Used through state.save(path, data,
-- { stream = true }); state.load recognises the format by its first line.
--
-- Format (version 1), ASCII only:
--   #state-lines 1          header (the version)
--   @{"cells"}              section: the table at this key path (created when missing)
--   "1,2,3",{s="p"}         entry of the current section: key, value (compact literal)
--   #end                    end marker: a file without it is truncated and rejected
-- A table with more than INLINE_NODES nodes gets its own section, so every line stays
-- small; smaller tables are written inline.
local M = {}
M.VERSION = 1
M.HEADER = "#state-lines " .. M.VERSION
M.END = "#end"
M.INLINE_NODES = 64
M.YIELD_LINES = 256
M.MAX_DEPTH = 64
M.YIELD_EVENT = "state_stream_yield"

-- Yields to the scheduler. Only this module's own event is pulled: other coroutines (the
-- parallel API) still get every event; this coroutine skips the ones that arrive meanwhile.
-- A raw pull, so ctrl+T arrives as "terminate" and is raised as M.TERMINATED, which
-- state.save/state.load raise again (never mistaken for a bad file).
M.TERMINATED = "Terminated"
local function defaultYield()
  os.queueEvent(M.YIELD_EVENT)
  local ev = os.pullEventRaw(M.YIELD_EVENT)
  if ev == "terminate" then
    error(M.TERMINATED, 0)
  end
end

local KEYWORDS = {}
for word in ("and break do else elseif end false for function goto if in local nil not or repeat return then true until while"):gmatch("%a+") do
  KEYWORDS[word] = true
end

-- Every control character, quote, backslash and non-ASCII byte as a \ddd escape: one
-- value never spans lines and the file is plain ASCII in text mode.
local function quote(s)
  return '"' .. s:gsub('[%c"\\\128-\255]', function(c)
    return string.format("\\%03d", c:byte())
  end) .. '"'
end

local lit

local function number(n)
  if n ~= n then
    return "0/0"
  elseif n == math.huge then
    return "1/0"
  elseif n == -math.huge then
    return "-1/0"
  end
  return string.format("%.17g", n)
end

local function key(k, depth)
  if type(k) == "string" and k:match("^[%a_][%w_]*$") and not KEYWORDS[k] then
    return k
  end
  return "[" .. lit(k, depth) .. "]"
end

-- Compact Lua literal of a value: no spaces, array part first.
function lit(v, depth)
  local t = type(v)
  if t == "string" then
    return quote(v)
  elseif t == "number" then
    return number(v)
  elseif t == "boolean" then
    return tostring(v)
  elseif t ~= "table" then
    error("cannot save a value of type " .. t, 0)
  end
  depth = (depth or 0) + 1
  if depth > M.MAX_DEPTH then
    error("table nested too deep (or recursive) to save", 0)
  end
  local parts, n = {}, 0
  while v[n + 1] ~= nil do
    n = n + 1
    parts[n] = lit(v[n], depth)
  end
  for k, inner in pairs(v) do
    if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
      parts[#parts + 1] = key(k, depth) .. "=" .. lit(inner, depth)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end
M.literal = lit

-- Nodes (entries, nested ones included) of t, counted up to limit + 1. Past MAX_DEPTH
-- levels (a recursive table) it reports "large", and walk() then refuses the depth.
local function nodes(t, limit, depth)
  depth = (depth or 0) + 1
  if depth > M.MAX_DEPTH then
    return limit + 1
  end
  local n = 0
  for _, v in pairs(t) do
    n = n + 1
    if type(v) == "table" then
      n = n + nodes(v, limit - n, depth)
    end
    if n > limit then
      return n
    end
  end
  return n
end

-- Writes data to an open handle (handle.write). opts.yield: the yield function (tests).
function M.write(handle, data, opts)
  if type(data) ~= "table" then
    error("only a table can be saved", 0)
  end
  local yield = opts and opts.yield or defaultYield
  local buf, lines, current = { M.HEADER }, 0, nil
  local function emit(line)
    buf[#buf + 1] = line
    lines = lines + 1
    if lines % M.YIELD_LINES == 0 then
      buf[#buf + 1] = ""
      handle.write(table.concat(buf, "\n"))
      buf = {}
      yield()
    end
  end
  local function section(path)
    local text = lit(path)
    if text ~= current then
      current = text
      emit("@" .. text)
    end
  end
  local function walk(t, path)
    if #path > M.MAX_DEPTH then
      error("table nested too deep (or recursive) to save", 0)
    end
    section(path)
    for k, v in pairs(t) do
      local kt = type(k)
      if kt ~= "string" and kt ~= "number" and kt ~= "boolean" then
        error("cannot save a key of type " .. kt, 0)
      end
      if type(v) == "table" and nodes(v, M.INLINE_NODES) > M.INLINE_NODES then
        local sub = { table.unpack(path) }
        sub[#sub + 1] = k
        walk(v, sub)
        section(path)
      else
        emit(lit(k) .. "," .. lit(v))
      end
    end
  end
  walk(data, {})
  buf[#buf + 1] = M.END
  buf[#buf + 1] = ""
  handle.write(table.concat(buf, "\n"))
end

local unserialize = textutils.unserialize or textutils.unserialise

-- The values of a line's comma-separated literals, parsed in an empty environment.
local function parse(text)
  local ok, t = pcall(unserialize, "{" .. text .. "}")
  if not ok or type(t) ~= "table" then
    return false
  end
  return true, t[1], t[2]
end

-- Reads the lines after the header from an open handle (handle.readLine): the table, or
-- nil, err for a malformed or truncated file. opts.yield as for write.
function M.read(handle, opts)
  local yield = opts and opts.yield or defaultYield
  local root = {}
  local cur, n = root, 0
  local line = handle.readLine()
  while line ~= M.END do
    if line == nil then
      return nil, "truncated state file"
    end
    n = n + 1
    if line:sub(1, 1) == "@" then
      local ok, path = parse(line:sub(2))
      if not ok or type(path) ~= "table" then
        return nil, "bad section on line " .. (n + 1)
      end
      cur = root
      for _, k in ipairs(path) do
        if cur[k] == nil then
          cur[k] = {}
        elseif type(cur[k]) ~= "table" then
          return nil, "bad section on line " .. (n + 1)
        end
        cur = cur[k]
      end
    else
      local ok, k, v = parse(line)
      if not ok or k == nil or k ~= k then
        return nil, "bad entry on line " .. (n + 1)
      end
      cur[k] = v
    end
    if n % M.YIELD_LINES == 0 then
      yield()
    end
    line = handle.readLine()
  end
  return root
end

return M

-- Version 1 of the game-to-brain JSON protocol. Validation copies only known fields.
local M = { MAX_BYTES = 65536, MAX_RESULT_BYTES = 8192, MAX_CALL_BYTES = 1024, MAX_ENTRIES = 4096 }

local fields = {
  ask = { question = "string", history = "history?", context = "string?", tools = "list", model = "string?" },
  tool_call = { call = "id", name = "id" }, -- args are checked after the call can be identified.
  tool_result = { call = "id", ok = "boolean", result = "json" },
  progress = { text = "string" },
  answer = { text = "string", model = "string?" },
  error = { reason = "id" },
  offline = {},
}

M.TYPES = {}
for kind in pairs(fields) do M.TYPES[kind] = true end

local function isId(value)
  return type(value) == "string" and #value > 0
end

function M.encode(value)
  local ok, json = pcall(textutils.serializeJSON, value, { unicode_strings = true })
  if not ok then return nil, json end
  return json
end

function M.encodeFrame(msg)
  local json, reason = M.encode(msg)
  if not json then return nil, reason end
  if #json > M.MAX_BYTES then return nil, "too large" end
  return json
end

local function isCallId(value)
  if not isId(value) or #value > M.MAX_CALL_BYTES then return false end
  local json = M.encode(value)
  return json ~= nil and #json - 2 <= M.MAX_CALL_BYTES
end

-- Bound the copy before serialisation. The websocket checks the final encoded frame size.
local function copyJson(value, budget, depth)
  local kind = type(value)
  if kind == "string" then
    budget.bytes = budget.bytes - #value
    if budget.bytes < 0 then return nil, "too large" end
    return value
  elseif kind == "boolean" then
    return value
  elseif kind == "number" and value > -math.huge and value < math.huge then
    return value
  elseif kind ~= "table" then
    return nil, "bad JSON value"
  end
  if value == textutils.empty_json_array or value == textutils.json_null then return value end
  if depth >= 12 then return nil, "too deep" end

  local out, arraySize, largestIndex, objectSize = {}, 0, 0, 0
  for key, entry in pairs(value) do
    budget.entries = budget.entries - 1
    if budget.entries < 0 then return nil, "too large" end
    if type(key) == "string" then
      budget.bytes = budget.bytes - #key
      if budget.bytes < 0 then return nil, "too large" end
      objectSize = objectSize + 1
    elseif type(key) == "number" and key >= 1 and key <= M.MAX_ENTRIES and key == math.floor(key) then
      arraySize = arraySize + 1
      largestIndex = math.max(largestIndex, key)
    else
      return nil, "bad JSON key"
    end
    local copy, reason = copyJson(entry, budget, depth + 1)
    if reason then return nil, reason end
    out[key] = copy
  end
  if largestIndex ~= arraySize or (arraySize > 0 and objectSize > 0) then
    return nil, "bad JSON array"
  end
  return out
end

local function isObject(value)
  if type(value) ~= "table" or value == textutils.empty_json_array or value == textutils.json_null then
    return false
  end
  local key = next(value)
  return key == nil or type(key) == "string"
end

local function isList(value)
  if type(value) ~= "table" or value == textutils.json_null then return false end
  local key = next(value)
  return key == nil or type(key) == "number"
end

function M.validate(msg)
  if type(msg) ~= "table" then return nil, "not a table" end
  if type(msg.v) == "number" and msg.v > 1 then return nil, "newer" end
  if msg.v ~= 1 then return nil, "bad v" end
  if not isId(msg.id) then return nil, "bad id" end
  local messageFields = fields[msg.type]
  if not messageFields then return nil, "bad type" end
  if messageFields.call and not isCallId(msg.call) then return nil, "bad call" end

  local out = { v = 1, type = msg.type, id = msg.id }
  local budget = { bytes = M.MAX_BYTES - #msg.id, entries = M.MAX_ENTRIES }
  if budget.bytes < 0 then return nil, "too large" end
  for field, rule in pairs(messageFields) do
    local value = msg[field]
    local optional = rule:sub(-1) == "?"
    if value ~= nil or not optional then
      if optional then rule = rule:sub(1, -2) end
      if (rule == "id" and not isId(value))
        or (rule == "string" and type(value) ~= "string")
        or (rule == "boolean" and type(value) ~= "boolean") then
        return nil, "bad " .. field
      end
      local copy, reason = copyJson(value, budget, 0)
      if reason then return nil, reason end
      if rule == "list" or rule == "history" then
        if not isList(copy) then return nil, "bad " .. field end
        if next(copy) == nil then copy = textutils.empty_json_array end
      end
      if rule == "history" then
        for i, turn in ipairs(copy) do
          if not isObject(turn) or type(turn.question) ~= "string" or type(turn.answer) ~= "string" then
            return nil, "bad history"
          end
          copy[i] = { question = turn.question, answer = turn.answer }
        end
      end
      out[field] = copy
    end
  end
  if msg.type == "tool_call" then
    local args = copyJson(msg.args, budget, 0)
    if not isObject(args) then return nil, "bad args" end
    out.args = args
  end
  return out
end

function M.build(kind, values)
  if not fields[kind] then error("ai_lib.message.build: bad type", 2) end
  local msg = { v = 1, type = kind, id = values.id }
  for field in pairs(fields[kind]) do msg[field] = values[field] end
  if kind == "tool_call" then msg.args = values.args end
  local out, reason = M.validate(msg)
  if not out then error("ai_lib.message.build: " .. reason, 2) end
  return out
end

return M

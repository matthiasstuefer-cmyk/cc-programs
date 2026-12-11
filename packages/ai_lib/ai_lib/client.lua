local message = require("ai_lib.message")
local displayText = require("ai_lib.display_text").convert

local M = {}
local Client = {}
Client.__index = Client

local MAX_TOOL_CALLS = 8
local paramTypes = { string = true, number = true, boolean = true }
local sequence = 0

local function describeParams(schema)
  assert(type(schema) == "table" and schema.type == "object", "tool params must be an object schema")
  local out = { type = "object", properties = {}, additionalProperties = false }
  for name, spec in pairs(schema.properties or {}) do
    assert(type(name) == "string" and type(spec) == "table" and paramTypes[spec.type], "bad tool parameter")
    assert(spec.description == nil or type(spec.description) == "string", "bad parameter description")
    out.properties[name] = { type = spec.type, description = spec.description }
  end
  if schema.required then
    out.required = {}
    for i, name in ipairs(schema.required) do
      assert(out.properties[name], "required tool parameter is not declared")
      out.required[i] = name
    end
    if #out.required == 0 then out.required = textutils.empty_json_array end
  end
  return out
end

function M.new(opts)
  local transport = opts.transport
  assert(transport and type(transport.send) == "function" and type(transport.receive) == "function"
    and type(transport.close) == "function", "ai_lib.client needs a transport")
  local timeout = opts.timeout or 90
  assert(type(timeout) == "number" and timeout > 0 and timeout < math.huge, "bad ask timeout")
  local client = setmetatable({ transport = transport, tools = {}, descriptions = {}, timeout = timeout }, Client)
  for i, tool in ipairs(opts.tools or {}) do
    local name = tool.name
    assert(type(name) == "string" and name ~= "" and not client.tools[name], "bad or duplicate tool name")
    assert(type(tool.description) == "string" and type(tool.run) == "function", "bad tool description or run")
    assert(tool.confirm == nil or type(tool.confirm) == "boolean", "bad tool confirm")
    assert(tool.validateProposal == nil or type(tool.validateProposal) == "function", "bad proposal validator")
    assert(tool.onResult == nil or type(tool.onResult) == "function", "bad tool result callback")
    local description = {
      name = name, description = tool.description, params = describeParams(tool.params), confirm = tool.confirm == true,
    }
    client.descriptions[i] = description
    client.tools[name] = {
      description = description, run = tool.run, validateProposal = tool.validateProposal, onResult = tool.onResult,
    }
  end
  return client
end

local function failure(reason, text)
  return { ok = false, reason = reason, text = type(text) == "string" and displayText(text) or nil, proposals = {} }
end

local function timeLeft(deadline)
  return (deadline - os.epoch("utc")) / 1000
end

local function send(transport, msg, deadline)
  local remaining = timeLeft(deadline)
  if remaining <= 0 then return failure("timeout") end
  local ok, detail = transport.send(msg, remaining)
  if timeLeft(deadline) <= 0 then return failure("timeout") end
  if ok == false or (ok == nil and detail ~= nil) then return failure("offline", detail) end
end

local function fitFrame(msg)
  local checked, reason = message.validate(msg)
  if not checked then return nil, reason end
  local json, encodeError = message.encodeFrame(checked)
  if not json then return nil, encodeError end
  return checked
end

local function askFrame(id, question, tools, opts)
  local msg = {
    v = 1, type = "ask", id = id, question = question, tools = tools,
    context = opts.context, model = opts.model,
  }
  local base, reason = fitFrame(msg)
  if not base or opts.history == nil then return base, reason end

  local history = opts.history
  if type(history) ~= "table" or #history <= message.MAX_ENTRIES then
    msg.history = history
    local full, fullError = fitFrame(msg)
    if full or fullError ~= "too large" then return full, fullError end
  end

  -- Keep the longest suffix that fits. Validation already bounds total list entries.
  msg.history = textutils.empty_json_array
  local best, emptyError = fitFrame(msg)
  if not best and emptyError ~= "too large" then return nil, emptyError end
  best = best or base
  local first, last = math.max(1, #history - message.MAX_ENTRIES + 1), #history
  while first <= last do
    local start = math.floor((first + last) / 2)
    local recent = {}
    for i = start, #history do recent[#recent + 1] = history[i] end
    msg.history = recent
    local candidate, candidateError = fitFrame(msg)
    if candidate then
      best, last = candidate, start - 1
    elseif candidateError == "too large" then
      first = start + 1
    else
      return nil, candidateError
    end
  end
  return best
end

local function argsMatch(args, params)
  for name, value in pairs(args) do
    local spec = params.properties[name]
    if not spec or type(value) ~= spec.type then return false end
  end
  for _, name in ipairs(params.required or {}) do
    if args[name] == nil then return false end
  end
  return true
end

local function runTool(tools, msg, proposals, badArgs)
  local tool = tools[msg.name]
  if not tool then return false, { error = "Unknown tool" } end
  local description = tool.description
  if badArgs or not argsMatch(msg.args, description.params) then return false, { error = "Bad tool arguments" } end
  if description.confirm then
    if tool.validateProposal then
      local checked, allowed, reason = pcall(tool.validateProposal, msg.args)
      if not checked or not allowed then
        -- false, table: the table becomes the tool result (e.g. an error plus the names that do exist).
        if checked and type(reason) == "table" then return false, reason end
        return false, { error = checked and type(reason) == "string" and reason or "Invalid proposal" }
      end
    end
    proposals[#proposals + 1] = { tool = msg.name, args = msg.args, summary = displayText(description.description) }
    return true, { proposed = true, note = "waits for the player" }
  end
  local ok, result = pcall(tool.run, msg.args)
  if not ok then
    return false, { error = type(result) == "string" and result or "Tool failed" }
  end
  if result == nil then result = textutils.json_null end
  return true, result, tool.onResult
end

local function toolReply(id, call, ok, result)
  local msg = { v = 1, type = "tool_result", id = id, call = call, ok = ok, result = result }
  local out, reason = fitFrame(msg)
  if out then
    local json = message.encode(out.result)
    if json and #json <= message.MAX_RESULT_BYTES then return out, true end
    reason = json and "too large" or "bad result"
  end
  if reason == "too large" then
    result = ok and { truncated = true } or { truncated = true, error = "Tool error exceeded the size limit" }
  else
    ok, result = false, { error = "Tool result is not JSON" }
  end
  return message.build("tool_result", { id = id, call = call, ok = ok, result = result })
end

local function resumeTool(state, thread, ...)
  local ok, value = coroutine.resume(thread, ...)
  if not ok then error(value, 0) end
  if coroutine.status(thread) == "dead" then
    state.tool, state.filter = nil, nil
    return value
  end
  state.tool, state.filter = thread, value
end

local function resumeToolsOnEvents(state)
  while true do
    -- Snapshot before pulling, so a tool started by this event receives only future events.
    local thread = state.tool
    local event = table.pack(os.pullEventRaw())
    if thread and state.tool == thread
      and (state.filter == nil or event[1] == state.filter or event[1] == "terminate") then
      local failed = resumeTool(state, thread, table.unpack(event, 1, event.n))
      if failed then return failed end
    end
  end
end

local function runAsk(self, id, question, opts, deadline, state)
  local transport = self.transport
  local request, buildError = askFrame(id, question, self.descriptions, opts)
  if not request then
    if buildError == "too large" then return failure("too_large", "Ask exceeds the message size limit") end
    error("ai_lib.message.build: " .. buildError, 0)
  end
  local sendError = send(transport, request, deadline)
  if sendError then return sendError, true end
  local proposals, calls = {}, 0
  while true do
    local remaining = timeLeft(deadline)
    if remaining <= 0 then break end
    local incoming = transport.receive(remaining)
    if not incoming or timeLeft(deadline) <= 0 then break end

    -- This notice comes from the transport when the socket closes. Wire frames always have an id.
    if type(incoming) == "table" and incoming.v == 1 and incoming.type == "error"
      and incoming.id == nil and incoming.reason == "closed" then
      return failure("closed")
    end

    local msg, reason = message.validate(incoming)
    local badArgs = reason == "bad args" -- The tool call envelope has already passed validation.
    if badArgs then msg = incoming end
    if timeLeft(deadline) <= 0 then break end
    if msg and msg.id == id then
      if msg.type == "answer" then
        return { ok = true, text = displayText(msg.text), rawText = msg.text, model = msg.model, proposals = proposals }
      elseif msg.type == "offline" then
        return failure("offline")
      elseif msg.type == "error" then
        return failure(displayText(msg.reason))
      elseif msg.type == "progress" and opts.onProgress and not state.tool then
        opts.onProgress(displayText(msg.text))
      elseif msg.type == "tool_call" then
        calls = calls + 1
        if calls > MAX_TOOL_CALLS then
          return failure("too_many_tools"), true
        end
        if state.tool then
          sendError = send(transport, toolReply(id, msg.call, false, { error = "one tool call at a time" }), deadline)
        else
          local thread = coroutine.create(function()
            local ok, result, onResult = runTool(self.tools, msg, proposals, badArgs)
            if timeLeft(deadline) <= 0 then return failure("timeout") end
            local reply, intact = toolReply(id, msg.call, ok, result)
            local failed = send(transport, reply, deadline)
            if not failed and intact and onResult then onResult(reply.result) end
            return failed
          end)
          sendError = resumeTool(state, thread)
        end
        if sendError then return sendError, true end
      end
    end
  end
  return failure("timeout"), true
end

function Client:ask(question, opts)
  opts = opts or {}
  local started = os.epoch("utc")
  local deadline = started + self.timeout * 1000
  sequence = sequence + 1
  local id = ("%d-%.0f-%d"):format(os.getComputerID(), started, sequence)
  local state, timer, result, close = {}
  local ok, winner = pcall(parallel.waitForAny, function()
    local remaining = timeLeft(deadline)
    while remaining > 0 do
      -- Game timers slow down with server ticks. Recheck UTC while the ask is active.
      timer = os.startTimer(math.min(remaining, 0.25))
      repeat
        local _, eventTimer = os.pullEvent("timer")
      until eventTimer == timer
      timer = nil
      remaining = timeLeft(deadline)
    end
  end, function()
    result, close = runAsk(self, id, question, opts, deadline, state)
  end, function()
    result, close = resumeToolsOnEvents(state), true
  end)

  if timer then os.cancelTimer(timer) end
  if not ok then
    self.transport.close()
    error(winner, 0)
  end
  if winner == 1 then result, close = failure("timeout"), true end
  if close then self.transport.close() end
  return result
end

return M

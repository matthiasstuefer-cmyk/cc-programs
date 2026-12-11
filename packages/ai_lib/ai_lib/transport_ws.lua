local message = require("ai_lib.message")

local M = {}
-- http.websocket rejects a connect timeout above 60 s (CC:Tweaked 1.120.2, seen on the probe server 2026-12-11).
M.MAX_CONNECT_TIMEOUT = 60
local finished = { answer = true, error = true, offline = true }
local connectionSequence = 0

local function now()
  return os.epoch("utc") / 1000
end

local function callHttp(fn, ...)
  local ok, value, reason = pcall(fn, ...)
  if not ok and value == "Terminated" then error(value, 0) end
  return ok, value, reason
end

local function closedNotice()
  return { v = 1, type = "error", reason = "closed" }
end

local function isClosedError(err)
  return type(err) == "string" and (err:find("attempt to use a closed websocket", 1, true)
    or err:find("attempt to use a closed file", 1, true))
end

function M.new(opts)
  local api = opts.http
  if api == nil then api = _G.http end
  local url, token = opts.url, opts.token
  assert(type(url) == "string" and type(token) == "string", "WebSocket URL and token must be strings")
  local idleClose = opts.idleClose or 60
  assert(type(idleClose) == "number" and idleClose >= 0 and idleClose < math.huge, "bad idle close interval")

  local socket, lastUsed, activeId
  local opening, connectUrl = false, url
  local transport = {}

  function transport:open(timeout)
    if timeout and timeout <= 0 then return false, "WebSocket connection timed out" end
    if socket then return true end
    if not api or type(api.websocket) ~= "function" then return false, "WebSocket API is unavailable" end
    local headers = { Authorization = "Bearer " .. token }
    local deadline = timeout and now() + timeout
    opening = true
    local ok, handle, reason
    if timeout then
      ok, handle, reason = callHttp(api.websocket, {
        url = connectUrl, headers = headers, timeout = math.min(timeout, M.MAX_CONNECT_TIMEOUT),
      })
    else
      ok, handle, reason = callHttp(api.websocket, connectUrl, headers)
    end
    opening = false
    if deadline and now() >= deadline then
      if ok and handle then pcall(handle.close) end
      return false, "WebSocket connection timed out"
    end
    if not ok then return false, handle end
    if not handle then return false, reason or "WebSocket connection failed" end
    socket, lastUsed = handle, now()
    return true
  end

  function transport.close()
    if opening then
      -- CC identifies handshake events by the Lua URL. The fragment tags a retry
      -- without changing the HTTP request target if the abandoned open finishes late.
      connectionSequence = connectionSequence + 1
      connectUrl = url:gsub("#.*$", "") .. "#ai_lib-" .. connectionSequence
      opening = false
    end
    local old = socket
    socket, lastUsed, activeId = nil, nil, nil
    if old then pcall(old.close) end
  end

  function transport.send(msg, timeout)
    if type(msg) ~= "table" then return false, "WebSocket message must be a table" end
    local deadline = timeout and now() + timeout
    local json, encodeError = message.encodeFrame(msg)
    if not json then
      if encodeError == "too large" then return false, "WebSocket message exceeds 65536 bytes" end
      return false, encodeError
    end

    local reused = socket ~= nil
    local opened, reason = transport:open(deadline and deadline - now())
    if not opened then return false, reason end
    local ok, err = callHttp(socket.send, json)
    -- This native error is raised before anything was sent. A cached idle handle can go stale.
    if not ok and reused and msg.type == "ask" and isClosedError(err) then
      transport.close()
      opened, reason = transport:open(deadline and deadline - now())
      if not opened then return false, reason end
      ok, err = callHttp(socket.send, json)
    end
    if not ok then
      transport.close()
      return false, err
    end
    if msg.type == "ask" then activeId = msg.id end
    lastUsed = now()
    return true
  end

  function transport.receive(timeout)
    local ws = socket
    if not ws then return closedNotice() end
    local deadline = now() + timeout
    while true do
      local remaining = deadline - now()
      if remaining <= 0 then break end
      local ok, raw, detail = callHttp(ws.receive, remaining)
      if socket ~= ws then return closedNotice() end
      -- Only the native timer carries "Timed out". A close may omit the reason.
      if not ok or (raw == nil and detail ~= "Timed out") then
        transport.close()
        return closedNotice()
      end
      if raw == nil or now() >= deadline then break end
      if type(raw) == "string" and #raw <= message.MAX_BYTES then
        local decoded, msg = pcall(textutils.unserialiseJSON, raw, { parse_null = true })
        if decoded and type(msg) == "table" and type(msg.id) == "string" and msg.id ~= "" then
          if msg.id == activeId and finished[msg.type] and message.validate(msg) then activeId = nil end
          lastUsed = now()
          return msg
        end
      end
    end
    activeId, lastUsed = nil, now()
    return nil
  end

  function transport:tick(time)
    if socket and not activeId and (time or now()) - lastUsed >= idleClose then transport.close() end
  end

  return transport
end

return M

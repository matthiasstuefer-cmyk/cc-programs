-- Client for the route.v1 protocol: lets another computer (pocket remote,
-- storage computer) pair with and drive a route turtle. Blocking API; sends
-- nothing until a method is called.
--
-- A job id is the turtle's `jobId` in the run ack (falls back to the run
-- message id). Its `progress`, `done` and `failed` messages carry `jobId`.

local proto = require("src.lib.route_proto")
local modem_rpc = require("src.lib.modem_rpc")

local M = {}

local Client = {}
Client.__index = Client

function M.new(opts)
  opts = opts or {}
  local rednetApi = opts.rednet
  if not rednetApi then
    local _, err = modem_rpc.openAny()
    if err then
      return nil, err
    end
    rednetApi = rednet
  end
  local selfId = opts.selfId
  if selfId == nil then
    selfId = os.getComputerID()
  end
  local ep = proto.endpoint({
    rednet = rednetApi,
    selfId = selfId,
    pairingPath = opts.pairingPath or "state/route/client.dat",
    now = opts.now,
  })
  return setmetatable({
    ep = ep,
    rednet = rednetApi,
    now = ep.now,
    request = opts.request or { timeout = 2, retries = 5 },
    onProgress = opts.onProgress,
  }, Client)
end

function Client:find(label)
  local id = self.rednet.lookup(proto.PROTOCOL, label)
  if not id then
    return nil, "no turtle named " .. tostring(label)
  end
  return id
end

-- Sends one request to the turtle with this computer id. opts: request timing (default
-- the client's). Returns ack data, nil, ack | nil, err, refusal data (data.detail etc.).
function Client:callId(id, msgType, body, opts)
  local ack, rerr = self.ep:request(id, msgType, body, opts or self.request)
  if not ack then
    return nil, rerr
  end
  local data = ack.data
  if data == nil then
    data = {}
  elseif type(data) ~= "table" then
    return nil, "bad reply"
  end
  if ack.ok == false or data.err then
    return nil, data.err ~= nil and tostring(data.err) or "refused", data
  end
  return data, nil, ack
end

-- Sends one request to the turtle with this label. Returns ack data | nil, err.
function Client:_call(label, msgType, body, needsPairing)
  local id, err = self:find(label)
  if not id then
    return nil, err
  end
  if needsPairing and not self.ep:isPaired(id) then
    return nil, "not_paired"
  end
  local data, cerr, ack = self:callId(id, msgType, body)
  if not data then
    return nil, cerr
  end
  return data, nil, ack, id
end

-- Pairs with the turtle with this computer id (the code its screen shows).
-- Returns true, label | nil, err.
function Client:pairId(id, code, opts)
  local data, err = self:callId(id, "pair", { code = tostring(code) }, opts)
  if not data then
    return nil, err
  end
  self.ep:trust(id)
  return true, data.label
end

-- Ids of the computers hosting route.v1 (rednet.lookup; blocks about 2 s).
function Client:discover()
  local ids = {}
  for _, id in ipairs({ self.rednet.lookup(proto.PROTOCOL) }) do
    if type(id) == "number" then
      ids[#ids + 1] = id
    end
  end
  return ids
end

-- Pairs with the turtle with this label. Returns true, id | nil, err.
function Client:pair(label, code)
  local id, err = self:find(label)
  if not id then
    return nil, err
  end
  local ok, perr = self:pairId(id, code)
  if not ok then
    return nil, perr
  end
  return true, id
end

function Client:run(label, job, inputs)
  local data, err, ack = self:_call(label, "run", { job = job, inputs = inputs }, true)
  if err then
    return nil, err
  end
  local jobId = data.jobId
  if jobId == nil then
    jobId = ack.re
  elseif type(jobId) ~= "string" then
    return nil, "bad reply"
  end
  return true, jobId
end

function Client:status(label)
  local data, err = self:_call(label, "status", {})
  if err then
    return nil, err
  end
  return data
end

function Client:abort(label)
  local data, err = self:_call(label, "abort", {}, true)
  if err then
    return nil, err
  end
  return data
end

-- Waits for the done/failed message of jobId. Progress messages keep the wait
-- going (and go to opts.onProgress); other messages are dropped. Messages that
-- arrived during an earlier request are read first (endpoint pending queue).
function Client:waitResult(jobId, timeout)
  local deadline = self.now() + (timeout or 30) * 1000
  while self.now() < deadline do
    local remaining = (deadline - self.now()) / 1000
    local from, raw = self.ep:receive(remaining)
    if not from then
      break
    end
    local msg = self.ep:accept(from, raw)
    if msg and msg.jobId == jobId then
      if msg.type == "done" or msg.type == "failed" then
        return msg
      elseif msg.type == "progress" and self.onProgress then
        self.onProgress(msg)
      end
    end
  end
  return nil, "timeout"
end

return M

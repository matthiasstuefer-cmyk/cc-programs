local M = {}

function M.openAny()
  local modem = peripheral.find("modem")
  if not modem then
    return nil, "No modem attached"
  end

  local name = peripheral.getName(modem)
  if not rednet.isOpen(name) then
    rednet.open(name)
  end

  return name
end

function M.request(hostId, protocol, message, timeout)
  local _, err = M.openAny()
  if err then
    return nil, err
  end

  rednet.send(hostId, message, protocol)

  local replyId, reply = rednet.receive(protocol, timeout or 5)
  if not replyId then
    return nil, "Timed out waiting for reply"
  end

  return reply, replyId
end

function M.serve(protocol, handler)
  local _, err = M.openAny()
  if err then
    return nil, err
  end

  while true do
    local senderId, message = rednet.receive(protocol)
    local ok, response = pcall(handler, senderId, message)

    if ok then
      rednet.send(senderId, { ok = true, data = response }, protocol)
    else
      rednet.send(senderId, { ok = false, error = tostring(response) }, protocol)
    end
  end
end

return M

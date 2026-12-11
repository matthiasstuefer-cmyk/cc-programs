local M = { MAX_TURNS = 6, IDLE_SECONDS = 600 }
local Conversation = {}
Conversation.__index = Conversation

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    maxTurns = opts.maxTurns or M.MAX_TURNS,
    idleSeconds = opts.idleSeconds or M.IDLE_SECONDS,
    clock = opts.clock or os.clock,
    entries = {},
  }, Conversation)
end

local function expire(self, asker, now)
  local entry = self.entries[asker]
  if entry and now - entry.touched >= self.idleSeconds then
    self.entries[asker] = nil
    return nil
  end
  return entry
end

function Conversation:sweep(now)
  now = now or self.clock()
  for asker in pairs(self.entries) do expire(self, asker, now) end
end

-- The bridge quotes these turns as untrusted history, oldest first.
function Conversation:history(asker)
  local entry = expire(self, asker, self.clock())
  local history = {}
  if entry then
    for _, turn in ipairs(entry.turns) do
      history[#history + 1] = { question = turn.question, answer = turn.answer }
    end
  end
  return history
end

function Conversation:add(asker, question, answer)
  local now = self.clock()
  self:sweep(now)
  local entry = self.entries[asker] or { turns = {} }
  entry.turns[#entry.turns + 1] = { question = question, answer = answer }
  if #entry.turns > self.maxTurns then table.remove(entry.turns, 1) end
  entry.touched = now
  self.entries[asker] = entry
end

return M

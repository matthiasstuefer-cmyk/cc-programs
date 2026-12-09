-- Route turtle pose recovery for route_service: the facing question (asked during boot
-- recovery, answered by a pocket or on the turtle screen) and the recovery commands a
-- pocket sends while the pose is unknown (recover_drive, recover_rezero). install() adds
-- the methods to the service class and the handlers to its handler table.
local route_util = require("src.lib.route_util")
local route_results = require("src.lib.route_results")

local M = {}

local copy = route_util.copy
local text = route_results.text
-- Raw moves a recovery drive may make.
local DRIVE = { forward = true, back = true, up = true, down = true, turnLeft = true, turnRight = true }

-- Service: the class; H: its handler table; S: the route_service module (constants);
-- helpers = { refuse(self, from, msg, reason, extra), resumeItem(self, st) }.
function M.install(Service, H, S, helpers)
  local refuse, resumeItem = helpers.refuse, helpers.resumeItem

  -- Answers the open question (a pocket's answer message, or the turtle screen): true, or
  -- nil, reason (no_question, stale_question, bad_answer).
  function Service:answer(answer, qid)
    local q = self.question
    if not q then
      return nil, "no_question"
    end
    if qid ~= nil and qid ~= q.qid then
      return nil, "stale_question"
    end
    local valid = false
    for _, choice in ipairs(q.choices or {}) do
      valid = valid or answer == choice
    end
    if not valid then
      return nil, "bad_answer"
    end
    self.queueEvent(S.ANSWER_EVENT, q.qid, answer)
    return true
  end

  function H.answer(self, from, msg)
    local ok, why = self:answer(msg.answer, msg.qid)
    if not ok then
      return refuse(self, from, msg, why)
    end
    self:reply(from, msg, { answered = true })
  end

  -- Recovery drive: raw turtle moves while the pose is unknown; the map is not touched.
  function H.recover_drive(self, from, msg)
    local reason, extra = self:blocked()
    if reason then
      return refuse(self, from, msg, reason, extra)
    end
    if self:poseState() ~= "unknown" then
      return refuse(self, from, msg, "pose_known")
    elseif self.question then
      return refuse(self, from, msg, "answer_first")
    elseif not DRIVE[msg.op] then
      return refuse(self, from, msg, "bad_op")
    end
    local ok, why = self.turtle[msg.op]()
    local probe = self.recorder:inspectAll()
    if not ok then
      return refuse(self, from, msg, "blocked", { reason = why and text(why) or nil, inspect = probe })
    end
    self:reply(from, msg, { moved = true, inspect = probe })
  end

  -- Re-zero at the dock: the player says which compass direction the turtle faces.
  function H.recover_rezero(self, from, msg)
    local reason, extra = self:blocked()
    if reason then
      return refuse(self, from, msg, reason, extra)
    end
    if self:poseState() ~= "unknown" then
      -- A confirmed pose is never reset, and a pending one belongs to boot recovery.
      return refuse(self, from, msg, "pose_not_unknown")
    elseif self.question then
      return refuse(self, from, msg, "answer_first")
    end
    if type(msg.compass) ~= "string" then
      return refuse(self, from, msg, "bad_compass")
    end
    local ok, err = self.pose:rezero(msg.compass)
    if not ok then
      return refuse(self, from, msg, tostring(err))
    end
    self.poseChecked = true
    local resumed = false
    if self.pendingResume then
      self.pendingResume = false
      local saved = self:savedJob()
      if saved then
        local item = resumeItem(self, saved)
        self.queue[#self.queue + 1] = item
        self.queueEvent(S.WORK_EVENT)
        resumed = true
      end
    end
    self:reply(from, msg, { pose = self.pose:get(), resumed = resumed })
    self:redraw()
  end

  -- Asks during pose recovery. A facing question is shown on the turtle screen (answered
  -- there with the arrow keys or N E S W) and sent to the paired pockets; it waits for the
  -- first answer, at most ASK_TIMEOUT s, then gives up (nil: the pose becomes unknown and a
  -- re-zero works). Anything else is a notice to the pockets and returns nil.
  function Service:ask(question)
    if type(question) ~= "table" or question.kind ~= "facing" then
      for _, id in ipairs(self.ep:pairedIds()) do
        self.ep:send(id, "ask", { kind = type(question) == "table" and question.kind or "notice", notice = true })
      end
      return nil
    end
    self.qid = self.qid + 1
    local qid = tostring(self.qid)
    self.question = { qid = qid, kind = "facing", choices = copy(question.choices) }
    for _, id in ipairs(self.ep:pairedIds()) do
      self.ep:send(id, "ask", copy(self.question))
    end
    self:redraw()
    local startTimer = self.startTimer or os.startTimer
    local timer = startTimer(self.cfg.askTimeout or S.ASK_TIMEOUT)
    local answer
    repeat
      local ev, got, value = self.pullEvent()
      if ev == S.ANSWER_EVENT and got == qid then
        answer = value
      elseif ev == "timer" and got == timer then
        break
      end
    until answer ~= nil
    if answer ~= nil then
      local cancel = self.cancelTimer or os.cancelTimer
      cancel(timer)
    end
    self.question = nil
    self:redraw()
    return answer
  end
end

return M

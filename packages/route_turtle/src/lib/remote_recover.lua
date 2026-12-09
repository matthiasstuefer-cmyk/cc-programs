-- Pocket remote: the Answer screen (a turtle asks which way it faces) and the Recover
-- screen (drive a lost turtle back to its dock, then re-zero it there with a compass
-- choice). Recover works only while the turtle reports its pose as unknown.
local compose = require("src.lib.remote_compose")
local remote_app = require("src.lib.remote_app")
local remote_record = require("src.lib.remote_record")

local M = {}

local str = remote_app.str

-- Answers one question q { qid, kind = "facing", choices } from turtle `from`. Tab leaves
-- it open: the Status screen offers it again (Y).
function M.answer(app, from, q)
  local ui = app.ui
  local who = app:label(from)
  local i = ui:menu("Asks: " .. who, q.choices, { lines = { who .. " lost track. Which way does it face? (F3)" } })
  if not i then
    app.notice = who .. " still asks: Status, Y"
    return
  end
  local data, err = app:call(from, "answer", { qid = q.qid, answer = q.choices[i] })
  if not data then
    ui:notice("Answer", { "Not taken:", err }, colours.red)
  else
    app.notice = who .. ": answered " .. q.choices[i]
  end
end

local function inspectLine(t)
  if type(t) ~= "table" then
    return nil
  end
  return "F " .. compose.short(str(t.front, 24) or "?") .. " U " .. compose.short(str(t.up, 24) or "?") .. " D "
    .. compose.short(str(t.down, 24) or "?")
end

-- The Recover screen for turtle tid.
function M.screen(app, tid)
  local ui = app.ui
  local data, err = app:call(tid, "status", {}, remote_app.FAST)
  if not data then
    return ui:notice("Recover", { err }, colours.red)
  end
  local st = remote_app.cleanStatus(data)
  if st.poseState ~= "unknown" then
    return ui:notice("Recover", { "The pose is " .. st.poseState .. ": nothing to recover.",
      st.poseState == "pending" and "The turtle is still checking it; answer its question if it asks." or "" })
  end
  if not st.dock then
    return ui:notice("Recover", { "The turtle has no dock: set it up on the turtle's own screen." })
  end
  local seen, last = nil, "Drive it onto its dock."
  while true do
    ui:clear()
    ui:header("Recover: " .. app:label(tid))
    ui:message({ "Pose lost. Drive with", "WASD, Space up, Shift down.", "On the dock: Enter.", seen or "", "> " .. last },
      nil, 2)
    ui:footer("Enter at dock  Tab back")
    local ev, p1, p2 = ui.pull()
    local op = remote_record.moveOp(ev, p1, p2)
    if ev == "key" and p1 == keys.tab then
      return
    elseif op then
      local d, derr, _, refusal = app:call(tid, "recover_drive", { op = op }, remote_app.SLOW)
      seen = inspectLine(d and d.inspect or refusal and refusal.inspect) or seen
      last = d and ("Moved " .. op) or derr
    elseif ev == "key" and (p1 == keys.enter or p1 == keys.numPadEnter) then
      local i = ui:menu("At the dock", compose.COMPASS, { lines = { "Which way does it face now? (F3)" } })
      if i then
        local d, rerr = app:call(tid, "recover_rezero", { compass = compose.COMPASS[i] }, remote_app.SLOW)
        if d then
          local pose = remote_app.pose(d.pose)
          ui:notice("Recover", { "Pose set" .. (pose and (": " .. remote_app.poseText(pose)) or "") .. ".",
            d.resumed == true and "The stopped job resumes." or "" })
          return
        end
        last = rerr
      end
    end
  end
end

return M

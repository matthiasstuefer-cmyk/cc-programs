-- ui_lib.style: the design language's values. The only place a colour is chosen; programs name a
-- role or a state, never a colour. Monochrome terminals get no colour call at all.
local M = {}

M.ROLES = {
  good = { fg = colours.green },
  bad = { fg = colours.red },
  active = { fg = colours.orange },
  focus = { fg = colours.lightBlue },
  hint = { fg = colours.lightGrey },
  text = { fg = colours.white },
  header = { fg = colours.black, bg = colours.grey },
  select = { fg = colours.black, bg = colours.white },
}

-- The screen's background: what every role is drawn on unless it has a background of its own.
M.BG = colours.black

-- Row backgrounds that alternate in tables.
M.ZEBRA = { M.BG, colours.grey }

-- Title bar states: background colour and the badge word written at the right end.
M.STATES = {
  ok = { bg = colours.green, badge = "OK" },
  busy = { bg = colours.orange, badge = "BUSY" },
  wait = { bg = colours.yellow, badge = "WAIT" },
  error = { bg = colours.red, badge = "ERROR" },
  off = { bg = colours.grey, badge = "OFF" },
}

-- Text on the title bar.
M.TITLE_FG = colours.black

-- Characters of the CC font (bytes), named so programs never write raw bytes.
M.glyph = { up = "\30", down = "\31", right = "\16", dot = "\7", block = "\127" }

-- Monochrome marks: before a bad value, and before the selected row.
M.MARK = { bad = "!", select = "* " }

-- Smallest drawable screen.
M.MIN_W = 26
M.MIN_H = 10

function M.isColour(t)
  local f = t.isColour or t.isColor
  return f ~= nil and f() == true
end

-- Sets the role's colours. A role with a background of its own sets it; otherwise bg (when given) is
-- used, else the caller's current background stays, so zebra and select rows keep theirs.
function M.apply(t, role, bg)
  local r = M.ROLES[role]
  if not r then
    error("unknown role " .. tostring(role), 2)
  end
  if not M.isColour(t) then
    return
  end
  t.setTextColour(r.fg)
  local back = r.bg or bg
  if back then
    t.setBackgroundColour(back)
  end
end

-- A filled cell of the role: the role's colour as background, black text. Colour terminals only.
function M.applyFill(t, role)
  local r = M.ROLES[role]
  if not r then
    error("unknown role " .. tostring(role), 2)
  end
  if not M.isColour(t) then
    return
  end
  t.setTextColour(colours.black)
  t.setBackgroundColour(r.bg or r.fg)
end

function M.applyState(t, state)
  local s = M.STATES[state]
  if not s then
    error("unknown state " .. tostring(state), 2)
  end
  if not M.isColour(t) then
    return
  end
  t.setTextColour(M.TITLE_FG)
  t.setBackgroundColour(s.bg)
end

function M.badge(state)
  local s = M.STATES[state]
  if not s then
    error("unknown state " .. tostring(state), 2)
  end
  return "[" .. s.badge .. "]"
end

return M

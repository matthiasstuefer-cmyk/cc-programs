-- ui_lib.targets: where a program draws. The terminal plus every monitor attached directly to a side
-- of this computer (never wired-modem monitors, whose names are monitor_N), the monitor scale, the
-- side speaker, and flicker-free rendering through a hidden window.
local style = require("ui_lib.style")

local M = {}

M.SIDES = { "top", "bottom", "left", "right", "front", "back" }

local function isSide(name)
  for _, side in ipairs(M.SIDES) do
    if side == name then
      return true
    end
  end
  return false
end

-- The sides of the peripheral API that currently hold a device of this type, in SIDES order.
local function sideDevices(api, kind)
  local out = {}
  if type(api) ~= "table" or type(api.getNames) ~= "function" or type(api.getType) ~= "function" then
    return out
  end
  local ok, present = pcall(api.getNames)
  if not ok or type(present) ~= "table" then
    return out
  end
  local have = {}
  for _, name in ipairs(present) do
    have[name] = true
  end
  for _, side in ipairs(M.SIDES) do
    if have[side] and api.getType(side) == kind then
      out[#out + 1] = side
    end
  end
  return out
end

-- list of { name = "term" | side, device, monitor = bool }; the terminal is always first.
function M.scan(peripheralApi, termObj)
  local list = { { name = "term", device = termObj, monitor = false } }
  for _, side in ipairs(sideDevices(peripheralApi, "monitor")) do
    local ok, dev = pcall(peripheralApi.wrap, side)
    if ok and dev then
      list[#list + 1] = { name = side, device = dev, monitor = true }
    end
  end
  return list
end

local function round(x)
  return math.floor(x + 0.5)
end

local function fits(w, h, minWidth)
  return w >= minWidth and h >= style.MIN_H
end

local function predictedScale(bx, by, minWidth)
  for step = 10, 1, -1 do
    local s = step / 2
    if fits(round((64 * bx - 20) / (6 * s)), round((64 * by - 20) / (9 * s)), minWidth) then
      return s
    end
  end
end

-- Largest text scale (5 down to 0.5) leaving at least the preferred width and MIN_H rows. Fall back
-- to MIN_W x MIN_H, then to scale 0.5 if even that does not fit. Changing the scale clears the
-- monitor and queues monitor_resize, so predict the result first and only set a different scale.
-- A monitor of bx x by blocks is round((64*bx - 20) / (6*s)) wide and
-- round((64*by - 20) / (9*s)) high at scale s (formula from the CC:Tweaked monitor, not verifiable
-- from the offline docs); bx and by are recovered from the current size and scale. The measured
-- current size also counts as a candidate. If the chosen scale does not fit once measured, step
-- down one scale at a time.
function M.scale(mon, preferredMinWidth)
  local cur = mon.getTextScale()
  local w, h = mon.getSize()
  local bx = round((w * 6 * cur + 20) / 64)
  local by = round((h * 9 * cur + 20) / 64)

  local function settle(minWidth, fallback)
    local start = predictedScale(bx, by, minWidth)
    if fits(w, h, minWidth) then
      start = math.max(cur, start or cur)
    end
    start = start or fallback
    if not start then
      return
    end
    for step = start * 2, 1, -1 do
      local scale = step / 2
      if scale ~= cur then
        mon.setTextScale(scale)
        cur = scale
        w, h = mon.getSize()
      end
      if fits(w, h, minWidth) then
        return scale
      end
    end
  end

  if preferredMinWidth and preferredMinWidth ~= style.MIN_W then
    local scale = settle(preferredMinWidth)
    if scale then
      return scale
    end
  end
  return settle(style.MIN_W, 0.5) or 0.5
end

-- The speaker attached directly to a side, or nil.
function M.speaker(peripheralApi)
  local sides = sideDevices(peripheralApi, "speaker")
  if #sides == 0 then
    return nil
  end
  local ok, dev = pcall(peripheralApi.wrap, sides[1])
  return ok and dev or nil
end

-- Draws one frame: fn(win, w, h) draws into a hidden window, which is then shown (one blit per row)
-- and hidden again. The window is recreated when the device size changed. Returns true, or
-- false, err, kind: kind "gone" when the device failed (a detached monitor: drop the target), kind
-- "draw" when fn raised (a bug in the caller's drawing: surface it, the device is fine).
function M.render(target, fn)
  local ok, err = pcall(function()
    local w, h = target.device.getSize()
    if not target.win or target.winW ~= w or target.winH ~= h then
      target.win = window.create(target.device, 1, 1, w, h, false)
      target.winW, target.winH = w, h
    end
  end)
  if not ok then
    target.win = nil
    return false, err, "gone"
  end
  local win = target.win
  ok, err = pcall(fn, win, target.winW, target.winH)
  if not ok then
    return false, err, "draw"
  end
  ok, err = pcall(function()
    win.setVisible(true)
    win.setVisible(false)
  end)
  if not ok then
    pcall(win.setVisible, false)
    target.win = nil
    return false, err, "gone"
  end
  return true
end

return M

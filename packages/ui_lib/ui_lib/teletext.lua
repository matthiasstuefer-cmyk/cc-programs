-- ui_lib.teletext: CC's 2x3 block characters (bytes 128..159), the sparkline and the big-text font.
-- Pure: it returns cells { ch, inverted } and never touches a terminal; draw paints them.
--
-- A character 128 + n (n = 0..31) lights the sub-pixels whose bit is set in n: 1 top-left, 2 top-right,
-- 4 middle-left, 8 middle-right, 16 bottom-left. The bottom-right pixel (32) has no bit: the font
-- leaves it unlit in every one of these characters. To light it, take the complement of the other five
-- bits and swap text and background ("inverted"): the unlit pixels then show the text colour.
local M = {}

-- cell(bits) -> ch, inverted for bits 0..63 (bit 32 = bottom-right).
function M.cell(bits)
  bits = math.floor(bits) % 64
  if bits >= 32 then
    return string.char(128 + (31 - bits % 32)), true
  end
  return string.char(128 + bits), false
end

local LEFT = { 1, 4, 16 }
local RIGHT = { 2, 8, 32 }

-- One character cell holding the heights (0..3, from the bottom) of its left and right sample.
local function heightsCell(left, right)
  local bits = 0
  for level = 1, 3 do
    local row = 4 - level -- level 1 is the bottom pixel row (index 3)
    if left >= level then
      bits = bits + LEFT[row]
    end
    if right >= level then
      bits = bits + RIGHT[row]
    end
  end
  local ch, inverted = M.cell(bits)
  return { ch, inverted }
end

-- The newest 2*w samples, older on the left, each scaled 0..3 against the largest shown (0 stays
-- empty, any positive sample is at least 1, the largest fills 3); two samples per character; fewer
-- samples are right aligned. Negative or non-number samples count as 0.
function M.sparkline(samples, w)
  local slots = 2 * w
  local n = #samples
  local from = math.max(1, n - slots + 1)
  local shown = {}
  local max = 0
  for i = from, n do
    local v = samples[i]
    if type(v) ~= "number" or v ~= v or v < 0 then
      v = 0
    end
    shown[#shown + 1] = v
    if v > max then
      max = v
    end
  end
  local heights = {}
  for i = 1, slots - #shown do
    heights[i] = 0
  end
  for _, v in ipairs(shown) do
    local h = 0
    if v > 0 and max > 0 then
      h = math.max(1, math.min(3, math.floor(v * 3 / max + 0.5)))
    end
    heights[#heights + 1] = h
  end
  local cells = {}
  for i = 1, w do
    cells[i] = heightsCell(heights[2 * i - 1], heights[2 * i])
  end
  return cells
end

-- Glyphs are 4 pixels wide and 7 tall; drawn 2 cells wide, 3 cells tall at pixel rows 2..8 of 9.
local FONT = {
  ["0"] = { ".##.", "#..#", "#..#", "#..#", "#..#", "#..#", ".##." },
  ["1"] = { ".#..", "##..", ".#..", ".#..", ".#..", ".#..", "###." },
  ["2"] = { ".##.", "#..#", "...#", "..#.", ".#..", "#...", "####" },
  ["3"] = { ".##.", "#..#", "...#", ".##.", "...#", "#..#", ".##." },
  ["4"] = { "..#.", ".##.", "#.#.", "#..#", "####", "..#.", "..#." },
  ["5"] = { "####", "#...", "###.", "...#", "...#", "#..#", ".##." },
  ["6"] = { ".##.", "#...", "###.", "#..#", "#..#", "#..#", ".##." },
  ["7"] = { "####", "...#", "..#.", ".#..", ".#..", ".#..", ".#.." },
  ["8"] = { ".##.", "#..#", "#..#", ".##.", "#..#", "#..#", ".##." },
  ["9"] = { ".##.", "#..#", "#..#", ".###", "...#", "...#", ".##." },
  A = { ".##.", "#..#", "#..#", "####", "#..#", "#..#", "#..#" },
  B = { "###.", "#..#", "#..#", "###.", "#..#", "#..#", "###." },
  C = { ".##.", "#..#", "#...", "#...", "#...", "#..#", ".##." },
  D = { "###.", "#..#", "#..#", "#..#", "#..#", "#..#", "###." },
  E = { "####", "#...", "#...", "###.", "#...", "#...", "####" },
  F = { "####", "#...", "#...", "###.", "#...", "#...", "#..." },
  G = { ".##.", "#..#", "#...", "#.##", "#..#", "#..#", ".###" },
  H = { "#..#", "#..#", "#..#", "####", "#..#", "#..#", "#..#" },
  I = { "###.", ".#..", ".#..", ".#..", ".#..", ".#..", "###." },
  J = { "..##", "...#", "...#", "...#", "...#", "#..#", ".##." },
  K = { "#..#", "#.#.", "##..", "##..", "#.#.", "#..#", "#..#" },
  L = { "#...", "#...", "#...", "#...", "#...", "#...", "####" },
  M = { "#..#", "####", "####", "#..#", "#..#", "#..#", "#..#" },
  N = { "#..#", "##.#", "##.#", "#.##", "#.##", "#..#", "#..#" },
  O = { ".##.", "#..#", "#..#", "#..#", "#..#", "#..#", ".##." },
  P = { "###.", "#..#", "#..#", "###.", "#...", "#...", "#..." },
  Q = { ".##.", "#..#", "#..#", "#..#", "#.##", "#..#", ".###" },
  R = { "###.", "#..#", "#..#", "###.", "#.#.", "#..#", "#..#" },
  S = { ".###", "#...", "#...", ".##.", "...#", "...#", "###." },
  T = { "####", ".##.", ".##.", ".##.", ".##.", ".##.", ".##." },
  U = { "#..#", "#..#", "#..#", "#..#", "#..#", "#..#", ".##." },
  V = { "#..#", "#..#", "#..#", "#..#", "#..#", ".##.", ".##." },
  W = { "#..#", "#..#", "#..#", "#..#", "####", "####", "#..#" },
  X = { "#..#", "#..#", ".##.", ".##.", ".##.", "#..#", "#..#" },
  Y = { "#..#", "#..#", ".##.", ".##.", ".##.", ".##.", ".##." },
  Z = { "####", "...#", "..#.", ".##.", ".#..", "#...", "####" },
  ["."] = { "....", "....", "....", "....", "....", ".##.", ".##." },
  ["%"] = { "#..#", "#..#", "..#.", ".##.", ".#..", "#..#", "#..#" },
  [":"] = { "....", ".##.", ".##.", "....", ".##.", ".##.", "...." },
  k = { "#...", "#...", "#..#", "#.#.", "##..", "#.#.", "#..#" },
  [" "] = { "....", "....", "....", "....", "....", "....", "...." },
  ["?"] = { ".##.", "#..#", "...#", "..#.", ".#..", "....", ".#.." },
}
M.FONT = FONT

local GLYPH_CELLS = 2

-- The font key for one input character: lower case is upper-cased except k, unknown draws "?".
local function key(ch)
  if ch ~= "k" then
    ch = ch:upper()
  end
  return FONT[ch] and ch or "?"
end

function M.bigWidth(s)
  s = tostring(s)
  if #s == 0 then
    return 0
  end
  return #s * GLYPH_CELLS + (#s - 1)
end

-- s -> { row1, row2, row3 }, each a list of { ch, inverted } (bigWidth(s) cells).
function M.big(s)
  s = tostring(s)
  local width = M.bigWidth(s)
  -- pixel[py][px], py 1..9, px 1..2*width; font rows go to py 2..8.
  local pixel = {}
  for py = 1, 9 do
    pixel[py] = {}
  end
  for i = 1, #s do
    local glyph = FONT[key(s:sub(i, i))]
    local px0 = (i - 1) * (GLYPH_CELLS + 1) * 2
    for r = 1, 7 do
      for c = 1, 4 do
        if glyph[r]:sub(c, c) == "#" then
          pixel[r + 1][px0 + c] = true
        end
      end
    end
  end
  local rows = { {}, {}, {} }
  for cr = 1, 3 do
    for cx = 1, width do
      local bits = 0
      for sub = 1, 3 do
        local py = (cr - 1) * 3 + sub
        if pixel[py][2 * cx - 1] then
          bits = bits + LEFT[sub]
        end
        if pixel[py][2 * cx] then
          bits = bits + RIGHT[sub]
        end
      end
      local ch, inverted = M.cell(bits)
      rows[cr][cx] = { ch, inverted }
    end
  end
  return rows
end

return M

local M = {}

local MAX_SLOTS = 16

local function isWhole(v)
  return type(v) == "number" and v == math.floor(v) and v - v == 0
end

-- Real turtles have 16 slots. A smaller fake can reject an out-of-range count.
function M.slotCount(turtle)
  for i = 1, MAX_SLOTS do
    local ok, count = pcall(turtle.getItemCount, i)
    if not ok then
      local message = type(count) == "string" and (count:match("^.-:%d+: (.*)$") or count)
      if message == "Slot out of range" or message == "Slot number " .. i .. " out of range" then
        return i - 1
      end
      error(count, 0)
    end
    if type(count) ~= "number" then
      error("getItemCount did not return a number for slot " .. i, 2)
    end
  end
  return MAX_SLOTS
end

-- slots holds details at their original indices. free counts confirmed empty slots,
-- including when an occupied slot could not supply item detail.
function M.scan(turtle)
  local size = M.slotCount(turtle)
  local scan = { slots = {}, free = 0, size = size }
  for i = 1, size do
    if turtle.getItemCount(i) == 0 then
      scan.free = scan.free + 1
    else
      local detail = turtle.getItemDetail(i, true) or turtle.getItemDetail(i)
      if detail then
        local item = {
          name = detail.name,
          count = detail.count,
          tags = detail.tags or {},
          nbt = detail.nbt,
          maxCount = detail.maxCount,
        }
        -- optional durability evidence, only as the detailed data shows it (whole numbers; nothing is invented)
        if isWhole(detail.damage) and detail.damage >= 0 then item.damage = detail.damage end
        if isWhole(detail.maxDamage) and detail.maxDamage >= 0 then item.maxDamage = detail.maxDamage end
        if type(turtle.getItemSpace) == "function" then
          item.space = turtle.getItemSpace(i)
        end
        scan.slots[i] = item
      end
    end
  end
  return scan
end

function M.count(scan, predicate)
  local n = 0
  for i = 1, scan.size or MAX_SLOTS do
    local item = scan.slots[i]
    if item and predicate(item) then
      n = n + item.count
    end
  end
  return n
end

-- Whether `stacks` fit into `slots`: one bounded pass, O(slots x stacks), no search and no yielding. A turtle slot
-- holds one identity and an empty slot takes any item up to that item's stack limit, so empty slots are
-- interchangeable. Pure and total: a malformed stack makes the answer false, a malformed slot is no capacity.
--   Stack = { name, nbt?, count, stackLimit, identityKnown }   (count >= 0, stackLimit >= 1)
--   slots = sparse map slot -> { space, name?, nbt?, identityKnown }: the usable slots only (the caller omits
--     reserved and unproven ones). `name` absent means an empty slot; `space` of an occupied slot is what it still takes.
-- Stacks of one proven identity (name and nbt, an absent nbt being its own value) are one demand. It first fills the
-- partial slots of the SAME identity (their `space`); the rest needs ceil(rest / stackLimit) empty slots. A stack of
-- unproven identity never merges into a stack and only uses empty slots (each its own); an occupied slot of unproven
-- identity is not capacity. An empty slot whose `space` is below the demand's stack limit is not usable for it
-- (conservative). Demands with a lower limit may also use the slots that only a higher limit could not, so the check
-- is a nested one: for every limit L, the empties the demands of limit >= L need must not exceed the empties of space >= L.
local function identityKey(name, nbt)
  if nbt == nil then return "n\0" .. name end
  return "s\0" .. #name .. "\0" .. name .. nbt
end

-- Readable usable slots as plain tuples: { space, name, nbt } (name nil for an empty slot).
local function readSlots(slots)
  local out = {}
  for _, slot in pairs(slots) do
    local readable, space, name, nbt = pcall(function()
      if type(slot) == "table" and isWhole(slot.space) and slot.space >= 0 and slot.identityKnown == true
        and (slot.name == nil or type(slot.name) == "string") and (slot.nbt == nil or type(slot.nbt) == "string") then
        return slot.space, slot.name, slot.nbt
      end
    end)
    if readable and space then out[#out + 1] = { space = space, name = name, nbt = nbt } end
  end
  return out
end

-- Room left in the partial slots of one proven identity.
function M.partialRoom(slots, name, nbt)
  local room = 0
  for _, s in ipairs(readSlots(slots)) do
    if s.name == name and s.nbt == nbt then room = room + s.space end
  end
  return room
end

-- Empty usable slots that take a whole stack of `limit`.
function M.emptySlots(slots, limit)
  local n = 0
  for _, s in ipairs(readSlots(slots)) do
    if s.name == nil and s.space >= limit then n = n + 1 end
  end
  return n
end

-- Whether `needs` (each { limit, empties }) fit the empties of `slots`: the nested check above.
function M.emptiesFit(needs, slots)
  local read = readSlots(slots)
  for _, probe in ipairs(needs) do
    local want, have = 0, 0
    for _, n in ipairs(needs) do
      if n.limit >= probe.limit then want = want + n.empties end
    end
    for _, s in ipairs(read) do
      if s.name == nil and s.space >= probe.limit then have = have + 1 end
    end
    if want > have then return false end
  end
  return true
end

local function fitsInner(stacks, slots)
  if type(stacks) ~= "table" or type(slots) ~= "table" then return false end
  local groups, order = {}, {}
  for _, st in ipairs(stacks) do
    if type(st) ~= "table" or type(st.name) ~= "string" or st.name == "" or not isWhole(st.count) or st.count < 0
      or not isWhole(st.stackLimit) or st.stackLimit < 1 or type(st.identityKnown) ~= "boolean"
      or (st.nbt ~= nil and type(st.nbt) ~= "string") then
      return false
    end
    if st.count > 0 then
      local key = st.identityKnown and identityKey(st.name, st.nbt) or {}
      local group = groups[key]
      if group then
        group.need = group.need + st.count
        if st.stackLimit < group.limit then group.limit = st.stackLimit end
      else
        group = { name = st.name, nbt = st.nbt, need = st.count, limit = st.stackLimit, known = st.identityKnown }
        groups[key] = group
        order[#order + 1] = group
      end
    end
  end
  if #order == 0 then return true end
  local needs = {}
  for _, group in ipairs(order) do
    local rest = group.need
    if group.known then rest = rest - math.min(rest, M.partialRoom(slots, group.name, group.nbt)) end
    if rest > 0 then needs[#needs + 1] = { limit = group.limit, empties = math.ceil(rest / group.limit) } end
  end
  return M.emptiesFit(needs, slots)
end

function M.fits(stacks, slots)
  local ok, answer = pcall(fitsInner, stacks, slots)
  if not ok then
    if answer == "Terminated" then error(answer, 0) end
    return false
  end
  return answer == true
end

return M

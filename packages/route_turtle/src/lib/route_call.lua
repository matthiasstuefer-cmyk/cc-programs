-- Route turtle `call { job, inputs }`: runs another saved job inside the current one.
--
-- Validation resolves the call completely: the inputs given to call (literals, or the
-- caller's own inputs passed through as { input = name }) are checked against the called
-- job's declarations, and the called job's steps are resolved with them into s.steps. So
-- at run time a call is a nested step list like the body of an if: the job state's step
-- path holds one frame (index) per call level, resume continues inside the called job,
-- and the job fingerprint (which covers the resolved steps) changes when a called job
-- does. Calls count toward cfg.maxDepth together with repeat/if, and must not recurse.
-- The running job's permissions apply: a called job that needs allowDig or allowAttack
-- needs the caller to allow it too.
-- Requires nothing from route_library (it passes its checkers in: no cycle).
local route_inputs = require("src.lib.route_inputs")

local M = {}

-- nil, or an error for call step s of job `caller`; fills s.inputs (resolved values) and
-- s.steps (the called job's resolved steps). cx: route_library's check context (decls,
-- values, maxDepth, depth, calls = names of the jobs being called, outermost first).
-- h = { checkSteps(lib, job, steps, cx, out), checkInput(name, decl, value), childCx(cx) }.
function M.check(lib, caller, s, cx, h)
  local name = s.job
  local callee = type(name) == "string" and lib.jobs[name]
  if type(callee) ~= "table" then
    return "missing job " .. tostring(name)
  end
  for _, open in ipairs(cx.calls or {}) do
    if open == name then
      local chain = table.concat(cx.calls, " -> ")
      return "call cycle: " .. chain .. " -> " .. name
    end
  end
  if cx.depth + 1 > cx.maxDepth then
    return "steps nested too deep (limit " .. cx.maxDepth .. ")"
  end
  for _, perm in ipairs({ "allowDig", "allowAttack" }) do
    if callee[perm] == true and caller[perm] ~= true then
      return "call " .. name .. " needs " .. perm
    end
  end
  local given = s.inputs == nil and {} or s.inputs
  if type(given) ~= "table" then
    return "call inputs must be a table"
  end
  local decls = type(callee.inputs) == "table" and callee.inputs or {}
  for input, decl in pairs(decls) do
    local err = route_inputs.checkDecl(input, decl)
    if err then
      return "call " .. name .. ": " .. err
    end
  end
  local values = {}
  for input, v in pairs(given) do
    local decl = type(input) == "string" and decls[input]
    if type(decl) ~= "table" then
      return "call " .. name .. ": unknown input " .. tostring(input)
    end
    if type(v) == "table" then
      local from = v.input
      local mine = type(from) == "string" and cx.decls[from]
      if type(mine) ~= "table" or mine.type ~= decl.type then
        return "call " .. name .. ": input " .. input .. " needs a declared " .. tostring(decl.type) .. " input"
      end
      v = cx.values[from]
    end
    values[input] = v
  end
  for input, decl in pairs(decls) do
    if values[input] == nil and given[input] == nil and type(decl) == "table" and decl.slot ~= nil then
      -- A default slot is read only for the job the turtle was asked to run.
      return "call " .. name .. ": input " .. tostring(input) .. " of " .. name
        .. " needs a name or pass-through: slots resolve only on the top job"
    elseif values[input] == nil then
      return "call " .. name .. ": missing input " .. tostring(input)
    end
    local err = h.checkInput(tostring(input), decl, values[input])
    if err then
      return "call " .. name .. ": " .. err
    end
  end
  local sub = h.childCx(cx)
  sub.decls, sub.values, sub.inLoop = decls, values, false
  sub.calls = { table.unpack(cx.calls or {}) }
  sub.calls[#sub.calls + 1] = name
  local out = {}
  local err = h.checkSteps(lib, callee, callee.steps, sub, out)
  if err then
    return "call " .. name .. ": " .. err
  end
  s.inputs, s.steps = values, out
  return nil
end

return M

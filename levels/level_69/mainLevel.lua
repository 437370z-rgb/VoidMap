-- Bootstrap for level-69: loads the level69 GE extension and starts generation.
local M = {}
local started = false

local function startGenerator()
  if started then return end
  if not extensions.isExtensionLoaded("level69") then
    extensions.load("level69")
  end
  local gen = extensions.level69
  if gen and gen.start then
    started = gen.start() == true
  else
    log("E","level69","GE extension 'level69' did not load")
  end
end

M.onClientStartMission = startGenerator
M.onClientPostStartMission = startGenerator
return M

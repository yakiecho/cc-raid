local function bootstrapPaths()
  local cached = rawget(_G, "__ccraid_paths")
  if type(cached) == "table" then return cached end

  local candidates = {}
  local running = shell and shell.getRunningProgram and shell.getRunningProgram()
  if type(running) == "string" and running ~= "" then
    candidates[#candidates + 1] = fs.getDir(running)
  end
  candidates[#candidates + 1] = "/usr/lib/ccraid"
  candidates[#candidates + 1] = "usr/lib/ccraid"
  candidates[#candidates + 1] = ""

  local seen = {}
  for _, root in ipairs(candidates) do
    if not seen[root] then
      seen[root] = true
      local path = root == "" and "lib/path.lua" or fs.combine(root, "lib/path.lua")
      if fs.exists(path) then
        local paths = dofile(path)
        paths.setRoot(root)
        rawset(_G, "__ccraid_paths", paths)
        return paths
      end
    end
  end

  error("CC-RAID path helper not found. Run the package from its installation directory.", 0)
end

local Paths = bootstrapPaths()
local config = Paths.load("config.lua")

if config.role == "master" then
  Paths.load("master.lua")
elseif config.role == "node" then
  Paths.load("node.lua")
elseif config.role == "client" then
  Paths.load("raid-shell.lua")
else
  error("Unknown role in config.lua: " .. tostring(config.role), 0)
end

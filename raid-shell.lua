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

  error("CC-RAID path helper not found.", 0)
end

local Paths = bootstrapPaths()
local UnFS = Paths.load("unfs.lua")
local status = UnFS.status()

if status.installed then
  print("CC-RAID filesystem active at " .. status.mountpoint)
  print("Mode: " .. status.mode)
  print("Hooks installed in the current Lua environment.")
else
  print("CC-RAID filesystem hooks are disabled.")
end

-- Do not start a second shell here. CraftOS launches its normal shell
-- automatically after startup.lua returns. Starting shell.lua from inside
-- startup creates a nested shell and prevents the normal boot flow.

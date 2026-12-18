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

if not status.installed then
  error("CC-RAID filesystem hook is disabled in config.lua", 0)
end

print("CC-RAID client filesystem mounted at " .. status.mountpoint)

-- Radiance can launch this as a background service. The fs API table is
-- patched in place, so other programs in this runtime use the same adapter.
while true do
  local event = os.pullEventRaw()
  if event == "terminate" then
    UnFS.uninstall()
    break
  end
end

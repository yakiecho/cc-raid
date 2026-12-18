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

  error("CC-RAID path helper not found. Run the CC-RAID installer first.", 0)
end

local Paths = bootstrapPaths()
local Common = Paths.load("lib/common.lua")
local config = Common.loadConfig()

if config.role ~= "client" then
  error("CC-RAID Radiance service requires role = \"client\" in config.lua.", 0)
end

local filesystem = type(config.filesystem) == "table" and config.filesystem or {}
if filesystem.enabled == false or filesystem.mode == "disabled" then
  error("CC-RAID filesystem is disabled in config.lua.", 0)
end

-- Loading unfs.lua installs the filesystem hooks in the shared CraftOS fs table.
-- The Client performs its single startup handshake here; no extra launch delay is added.
local UnFS = Paths.load("unfs.lua")
local status = UnFS.status()

if not status.installed then
  error("CC-RAID filesystem hooks were not installed. Check the modem and config.lua.", 0)
end

print("CC-RAID client service active.")
print("Master: " .. tostring(config.master_id))
print("Mount: " .. tostring(status.mountpoint))

while true do
  local event = os.pullEventRaw()
  if event == "terminate" then
    UnFS.uninstall()
    print("CC-RAID filesystem hooks removed.")
    return
  end
end

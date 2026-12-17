local UnFS = dofile("unfs.lua")
local status = UnFS.status()

if status.installed then
  print("CC-RAID filesystem active at " .. status.mountpoint)
  print("Mode: " .. status.mode)
  print("Hooks installed in the current Lua environment.")
else
  print("CC-RAID filesystem hooks are disabled.")
end

local ok, err = os.run(_G, "/rom/programs/shell.lua")
if not ok and err then printError(err) end

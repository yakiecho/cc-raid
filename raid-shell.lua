local UnFS = dofile("unfs.lua")
local status = UnFS.status()

print("CC-RAID filesystem active at " .. status.mountpoint)
print("Mode: " .. status.mode)
print("Filesystem hooks installed in the current Lua environment.")
print("Note: isolated environments and previously saved fs function references are outside this hook.")

local ok, err = os.run(_G, "/rom/programs/shell.lua")
if not ok and err then printError(err) end

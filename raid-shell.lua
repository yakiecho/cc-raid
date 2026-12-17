local api = dofile("raidfs.lua")
local env = setmetatable({ fs = api.wrap() }, { __index = _G })
env._G = env
print("CC-RAID filesystem active at /raid")
print("This shell routes /raid paths to the configured RAID master.")
os.run(env, "/rom/programs/shell.lua")

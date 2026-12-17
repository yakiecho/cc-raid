local ok, config = pcall(dofile, "config.lua")
if not ok or type(config) ~= "table" then
  error("Missing config.lua. Run setup.lua first.", 0)
end

if config.role == "master" then
  shell.run("master.lua")
elseif config.role == "node" then
  shell.run("node.lua")
elseif config.role == "client" then
  print("CC-RAID client library: dofile('client.lua')")
else
  error("Unknown role in config.lua: " .. tostring(config.role), 0)
end

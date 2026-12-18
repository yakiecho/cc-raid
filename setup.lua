local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local candidates = {}
  local running = shell and shell.getRunningProgram and shell.getRunningProgram()
  if type(running) == "string" and running ~= "" then candidates[#candidates + 1] = fs.getDir(running) end
  candidates[#candidates + 1] = "/usr/lib/ccraid"
  candidates[#candidates + 1] = "usr/lib/ccraid"
  candidates[#candidates + 1] = ""
  for _, root in ipairs(candidates) do
    local path = root == "" and "lib/path.lua" or fs.combine(root, "lib/path.lua")
    if fs.exists(path) then
      Paths = dofile(path)
      Paths.setRoot(root)
      rawset(_G, "__ccraid_paths", Paths)
      break
    end
  end
end
if type(Paths) ~= "table" then error("CC-RAID path helper not found", 0) end

local function ask(prompt, default)
  write(prompt .. " [" .. tostring(default) .. "]: ")
  local value = read()
  if value == "" then return default end
  return value
end

print("CC-RAID setup")
print("Choose role: master / node / client")
local role = ask("Role", "master")
if role ~= "master" and role ~= "node" and role ~= "client" then error("Invalid role", 0) end

print("Security: off / token / allowlist")
local mode = ask("Security mode", "token")
if mode ~= "off" and mode ~= "token" and mode ~= "allowlist" then error("Invalid security mode", 0) end

local token = ""
if mode ~= "off" then
  token = ask("Shared token (same on every participant, 32+ characters)", "")
  if #token < 32 then error("Token must contain at least 32 characters", 0) end
end

local masterId = tonumber(ask("Master computer ID", "0")) or 0
local chunkSize = tonumber(ask("Chunk size in bytes", "16384")) or 16384
if chunkSize < 1024 or chunkSize > 32768 then error("Chunk size must be 1024..32768", 0) end

local allowed, allowedNodes = {}, {}
if mode == "allowlist" and role == "master" then
  print("Allowed CLIENT IDs, comma-separated.")
  for part in ask("Client IDs", ""):gmatch("[^,]+") do
    local id = tonumber(part:match("^%s*(.-)%s*$"))
    if id then allowed[#allowed + 1] = id end
  end
  print("Allowed STORAGE NODE IDs, comma-separated.")
  for part in ask("Node IDs", ""):gmatch("[^,]+") do
    local id = tonumber(part:match("^%s*(.-)%s*$"))
    if id then allowedNodes[#allowedNodes + 1] = id end
  end
end

print("Filesystem mode: transparent / strict / disabled")
local fsMode = ask("Filesystem mode", "transparent")
if fsMode ~= "transparent" and fsMode ~= "strict" and fsMode ~= "disabled" then error("Invalid filesystem mode", 0) end

local mountpoint = ask("RAID mountpoint", "/raid")
if mountpoint == "" or mountpoint:sub(1, 1) ~= "/" or mountpoint == "/" then error("Mountpoint must be an absolute non-root path", 0) end

local config = {
  role = role,
  protocol = "ccraid-v1",
  chunk_size = chunkSize,
  worker_count = 4,
  lock_timeout = 0,
  request_timeout = 30,
  query_timeout = 2.5,
  connect_timeout = 2.5,
  startup_delay = 3, -- minimum response window for the one startup Master handshake
  filesystem = { enabled = fsMode ~= "disabled", mode = fsMode, mountpoint = mountpoint },
  master_id = masterId,
  security = {
    mode = mode,
    token = token,
    window_ms = 60000,
    allowed_ids = allowed,
    allowed_node_ids = allowedNodes
  },
}
local h = fs.open(Paths.resolve("config.lua"), "w")
h.write("return " .. textutils.serialize(config) .. "\n")
h.close()
print("Saved config.lua. Run startup.lua.")

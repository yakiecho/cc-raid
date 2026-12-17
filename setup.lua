local function ask(prompt, default)
  write(prompt .. " [" .. tostring(default) .. "]: ")
  local value = read()
  if value == "" then return default end
  return value
end

print("CC-RAID setup")
print("Choose role: master / node / client")
local role = ask("Role", "master")
if role ~= "master" and role ~= "node" and role ~= "client" then
  error("Invalid role", 0)
end

print("Security: off / token / allowlist")
local mode = ask("Security mode", "token")
if mode ~= "off" and mode ~= "token" and mode ~= "allowlist" then
  error("Invalid security mode", 0)
end

local token = ""
if mode ~= "off" then
  token = ask("Shared token (use the same value on all clients/nodes)", "CHANGE-ME")
  if #token < 16 then error("Token must contain at least 16 characters", 0) end
end

local masterId = tonumber(ask("Master computer ID", "0")) or 0
local chunkSize = tonumber(ask("Chunk size in bytes", "16384")) or 16384
if chunkSize < 1024 or chunkSize > 32768 then error("Chunk size must be 1024..32768", 0) end

local allowed = {}
if mode == "allowlist" then
  print("Enter allowed client IDs separated by commas. Empty means nobody.")
  local raw = ask("Allowed IDs", "")
  for part in raw:gmatch("[^,]+") do
    local id = tonumber(part:match("^%s*(.-)%s*$"))
    if id then allowed[#allowed + 1] = id end
  end
end

local config = {
  role = role,
  protocol = "ccraid-v1",
  chunk_size = chunkSize,
  worker_count = 4,
  lock_timeout = 0,
  master_id = masterId,
  security = { mode = mode, token = token, allowed_ids = allowed },
}
local h = fs.open("config.lua", "w")
h.write("return " .. textutils.serialize(config) .. "\n")
h.close()
print("Saved config.lua. Run startup.lua.")

local M = {}
M.PROTOCOL = "ccraid-v1"
M.NODE_PROTOCOL = "ccraid-node-v1"

local function configPath()
  local paths = rawget(_G, "__ccraid_paths")
  if type(paths) == "table" and type(paths.resolve) == "function" then
    return paths.resolve("config.lua")
  end
  return "config.lua"
end

function M.loadConfig()
  local ok, cfg = pcall(dofile, configPath())
  if not ok or type(cfg) ~= "table" then
    error("config.lua missing or invalid. Run setup.lua.", 0)
  end
  cfg.protocol = cfg.protocol or M.PROTOCOL
  cfg.security = cfg.security or { mode = "off" }
  cfg.security.mode = cfg.security.mode or "off"
  return cfg
end

function M.openRednet()
  local found = false
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.getType(name) == "modem" then
      rednet.open(name)
      found = true
    end
  end
  if not found then error("No modem attached", 0) end
end

function M.safePath(path)
  if type(path) ~= "string" or path == "" then return nil end
  path = path:gsub("\\", "/")
  if path:find("%z") then return nil end
  path = path:gsub("^/+", ""):gsub("/+", "/")
  if path == "" then return nil end
  for segment in path:gmatch("[^/]+") do
    if segment == ".." or segment == "." then return nil end
  end
  return path
end

function M.authorized(cfg, sender, packet)
  local security = cfg.security or { mode = "off" }
  if security.mode == "off" then return true end
  if type(packet) ~= "table" or packet.token ~= security.token then return false end
  if security.mode == "token" then return true end
  if security.mode == "allowlist" then
    for _, id in ipairs(security.allowed_ids or {}) do
      if id == sender then return true end
    end
    return false
  end
  return false
end

function M.readTable(path, fallback)
  if not fs.exists(path) then return fallback end
  local h = fs.open(path, "r")
  if not h then return fallback end
  local raw = h.readAll()
  h.close()
  local ok, value = pcall(textutils.unserialize, raw)
  if ok and type(value) == "table" then return value end
  return fallback
end

function M.writeTable(path, value)
  local parent = fs.getDir(path)
  if parent ~= "" and not fs.exists(parent) then fs.makeDir(parent) end
  local tmp = path .. ".tmp"
  local h = fs.open(tmp, "w")
  if not h then error("cannot write " .. tmp, 0) end
  h.write(textutils.serialize(value))
  h.close()
  if fs.exists(path) then fs.delete(path) end
  fs.move(tmp, path)
end

return M

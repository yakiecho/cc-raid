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

function M.loadConfig(path)
  local ok, cfg = pcall(dofile, path or configPath())
  if not ok or type(cfg) ~= "table" then
    error("config.lua missing or invalid. Run setup.lua.", 0)
  end
  cfg.protocol = cfg.protocol or M.PROTOCOL
  cfg.security = cfg.security or { mode = "off" }
  cfg.security.mode = cfg.security.mode or "off"
  cfg.security.window_ms = tonumber(cfg.security.window_ms) or 60000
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

local blake3
local function loadBlake3()
  if blake3 then return blake3 end
  if type(package) ~= "table" or type(package.path) ~= "string" then
    error("BLAKE3 unavailable: Lua package.path is missing", 0)
  end

  local paths = rawget(_G, "__ccraid_paths")
  local root = paths and paths.root and paths.root() or ""
  root = tostring(root):gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
  local prefix = "/" .. (root ~= "" and (root .. "/") or "") .. "vendor/?.lua"
  local oldPath = package.path
  package.path = prefix .. ";" .. oldPath

  local ok, result = pcall(require, "ccryptolib.blake3")
  package.path = oldPath
  if not ok or type(result) ~= "table"
    or type(result.deriveKey) ~= "function"
    or type(result.digestKeyed) ~= "function" then
    error("BLAKE3 load failed: " .. tostring(result), 0)
  end

  blake3 = result
  return blake3
end

local authKeys = {}
local function getAuthKey(secret)
  if type(secret) ~= "string" or #secret < 32 then
    error("security.token must contain at least 32 bytes", 3)
  end
  if authKeys[secret] then return authKeys[secret] end
  local api = loadBlake3()
  local derive = api.deriveKey("CC-RAID Rednet packet authentication v1")
  local key = derive(secret, 32)
  authKeys[secret] = key
  return key
end

local function encodeValue(value, seen, depth, isRoot)
  if depth > 32 then error("packet nesting is too deep", 0) end

  local kind = type(value)
  if kind == "nil" then
    return "z"
  elseif kind == "boolean" then
    return value and "b1" or "b0"
  elseif kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      error("non-finite number in packet", 0)
    end
    return "d" .. string.format("%.17g", value) .. ";"
  elseif kind == "string" then
    if #value > 1024 then
      local digest = loadBlake3().digest(value, 32)
      local hex = {}
      for i = 1, #digest do
        hex[i] = string.format("%02x", string.byte(digest, i))
      end
      return "h" .. tostring(#value) .. ":" .. table.concat(hex)
    end
    return "s" .. tostring(#value) .. ":" .. value
  elseif kind ~= "table" then
    error("unsupported packet value: " .. kind, 0)
  end

  if seen[value] then error("cyclic packet table", 0) end
  seen[value] = true
  local keys = {}
  for key in pairs(value) do
    if not (isRoot and key == "auth") then
      local keyType = type(key)
      if keyType ~= "string" and keyType ~= "number" then
        error("unsupported packet table key: " .. keyType, 0)
      end
      if keyType == "number"
        and (key ~= key or key == math.huge or key == -math.huge) then
        error("non-finite packet table key", 0)
      end
      keys[#keys + 1] = key
    end
  end

  table.sort(keys, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta < tb end
    return a < b
  end)

  local output = { "t", tostring(#keys), ":" }
  for _, key in ipairs(keys) do
    output[#output + 1] = encodeValue(key, seen, depth + 1, false)
    output[#output + 1] = encodeValue(value[key], seen, depth + 1, false)
  end
  seen[value] = nil
  return table.concat(output)
end

local function packetMessage(packet, protocol)
  if type(protocol) ~= "string" or protocol == "" then
    error("invalid authentication protocol", 0)
  end
  return "CC-RAID-AUTH\0v1\0" .. #protocol .. ":" .. protocol
    .. encodeValue(packet, {}, 0, true)
end

local function toHex(value)
  local output = {}
  for i = 1, #value do
    output[i] = string.format("%02x", string.byte(value, i))
  end
  return table.concat(output)
end

local function constantTimeEqual(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
  local difference = 0
  for i = 1, #a do
    difference = difference + math.abs(string.byte(a, i) - string.byte(b, i))
  end
  return difference == 0
end

local replaySeen = rawget(_G, "__ccraid_auth_replay")
if type(replaySeen) ~= "table" then
  replaySeen = { entries = {}, count = 0, checks = 0 }
  rawset(_G, "__ccraid_auth_replay", replaySeen)
end

local function rememberRequest(protocol, sender, requestId, timestamp, now, window)
  local cache = replaySeen.entries
  local key = protocol .. "\0" .. tostring(sender) .. "\0" .. requestId
  if cache[key] then return false end
  cache[key] = timestamp
  replaySeen.count = replaySeen.count + 1
  replaySeen.checks = replaySeen.checks + 1

  if replaySeen.checks % 128 == 0 or replaySeen.count > 4096 then
    local oldestKey, oldestTime
    local cutoff = now - window
    for entryKey, entryTime in pairs(cache) do
      if entryTime < cutoff then
        cache[entryKey] = nil
        replaySeen.count = replaySeen.count - 1
      elseif not oldestTime or entryTime < oldestTime then
        oldestKey, oldestTime = entryKey, entryTime
      end
    end
    if replaySeen.count > 4096 and oldestKey then
      cache[oldestKey] = nil
      replaySeen.count = replaySeen.count - 1
    end
  end
  return true
end

function M.signPacket(cfg, packet, protocol)
  if type(packet) ~= "table" then error("packet must be a table", 2) end
  local security = cfg.security or { mode = "off" }
  local mode = security.mode or "off"
  if mode == "off" then return true end
  if mode ~= "token" and mode ~= "allowlist" then
    error("unsupported security mode: " .. tostring(mode), 2)
  end

  protocol = protocol or cfg.protocol or M.PROTOCOL
  if type(packet.request_id) ~= "string" or packet.request_id == ""
    or #packet.request_id > 256 then
    error("authenticated packet requires a unique request_id", 2)
  end

  packet.token = nil
  packet.auth = nil
  packet.sender_id = os.getComputerID()
  packet.timestamp = os.epoch("utc")
  local message = packetMessage(packet, protocol)
  local digest = loadBlake3().digestKeyed(getAuthKey(security.token), message, 32)
  packet.auth = toHex(digest)
  return true
end

function M.verifyPacket(cfg, sender, packet, protocol)
  local security = cfg.security or { mode = "off" }
  local mode = security.mode or "off"
  if mode == "off" then return true end
  if mode ~= "token" and mode ~= "allowlist" then return false, "unsupported security mode" end
  if type(packet) ~= "table" then return false, "invalid packet" end
  if type(security.token) ~= "string" or #security.token < 32 then
    return false, "security.token must contain at least 32 bytes"
  end
  if type(sender) ~= "number" or packet.sender_id ~= sender then
    return false, "sender computer ID mismatch"
  end
  if type(packet.timestamp) ~= "number" or packet.timestamp % 1 ~= 0 then
    return false, "missing or invalid timestamp"
  end
  if type(packet.request_id) ~= "string" or packet.request_id == ""
    or #packet.request_id > 256 then
    return false, "missing or invalid request_id"
  end
  if type(packet.auth) ~= "string" or #packet.auth ~= 64 then
    return false, "missing or invalid packet authentication"
  end

  local now = os.epoch("utc")
  local window = tonumber(security.window_ms) or 60000
  if window < 1000 or window > 300000 then
    return false, "security.window_ms must be between 1000 and 300000"
  end
  if math.abs(now - packet.timestamp) > window then
    return false, "packet timestamp is outside the accepted window"
  end

  protocol = protocol or cfg.protocol or M.PROTOCOL
  local ok, expected = pcall(function()
    local message = packetMessage(packet, protocol)
    local digest = loadBlake3().digestKeyed(getAuthKey(security.token), message, 32)
    return toHex(digest)
  end)
  if not ok then return false, "packet verification failed: " .. tostring(expected) end
  if not constantTimeEqual(packet.auth, expected) then return false, "invalid packet authentication" end
  if not rememberRequest(protocol, sender, packet.request_id, packet.timestamp, now, window) then
    return false, "replayed request"
  end
  return true
end

function M.authorized(cfg, sender, packet, protocol)
  local valid = M.verifyPacket(cfg, sender, packet, protocol)
  if not valid then return false end
  local security = cfg.security or { mode = "off" }
  if security.mode == "allowlist" then
    for _, id in ipairs(security.allowed_ids or {}) do
      if tonumber(id) == sender then return true end
    end
    return false
  end
  return security.mode == "off" or security.mode == "token"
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

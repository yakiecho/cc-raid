local function fail(message)
  error("CC-RAID authentication test: " .. message, 0)
end

local function expect(condition, message)
  if not condition then fail(message) end
end

local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local candidates = { "/usr/lib/ccraid", "usr/lib/ccraid", "" }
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
if type(Paths) ~= "table" then fail("lib/path.lua not found") end

local previousPackage = rawget(_G, "package")
rawset(_G, "package", nil)
local ok, Blake3 = pcall(dofile, Paths.resolve("vendor/ccryptolib/blake3.lua"))
rawset(_G, "package", previousPackage)
if not ok then fail("cannot load vendored BLAKE3 without package.path: " .. tostring(Blake3)) end

local function toHex(value)
  local output = {}
  for i = 1, #value do
    output[i] = string.format("%02x", string.byte(value, i))
  end
  return table.concat(output)
end

expect(
  toHex(Blake3.digest("")) ==
    "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262",
  "BLAKE3 empty-message test vector failed"
)

local Common = Paths.load("lib/common.lua")
local protocol = "ccraid-auth-test-v1"
local secret = string.rep("R", 32)
local cfg = {
  protocol = protocol,
  security = { mode = "token", token = secret, window_ms = 60000 }
}

-- Regression check: packet authentication must work even when this Lua
-- environment has no global package table and therefore no package.path.
local savedPackage = rawget(_G, "package")
rawset(_G, "package", nil)
local loaderOk, loaderError = pcall(function()
  local probe = { op = "loader-test", request_id = "ccraid-no-package-path" }
  Common.signPacket(cfg, probe, protocol)
  expect(type(probe.auth) == "string" and #probe.auth == 64,
    "BLAKE3 did not produce an authentication tag")
end)
rawset(_G, "package", savedPackage)
if not loaderOk then
  fail("authentication requires package.path: " .. tostring(loaderError))
end

local requestId = table.concat({
  "auth-test", tostring(os.getComputerID()), tostring(os.epoch("utc")),
  tostring(math.random(1, 1000000))
}, ":")

local packet = {
  op = "read",
  path = "documents/report.txt",
  request_id = requestId,
  payload = { count = 2, options = { "first", "second" } }
}

expect(Common.signPacket(cfg, packet, protocol), "signPacket failed")
expect(packet.token == nil, "shared secret was placed in the packet")
expect(packet.sender_id == os.getComputerID(), "sender ID was not attached")
expect(type(packet.timestamp) == "number", "timestamp was not attached")
expect(type(packet.auth) == "string" and #packet.auth == 64, "BLAKE3 MAC has wrong format")

local wrongPayload = {}
for key, value in pairs(packet) do wrongPayload[key] = value end
wrongPayload.path = "documents/other.txt"
local valid = Common.verifyPacket(cfg, os.getComputerID(), wrongPayload, protocol)
expect(not valid, "modified packet payload was accepted")

local wrongTimestamp = {}
for key, value in pairs(packet) do wrongTimestamp[key] = value end
wrongTimestamp.timestamp = wrongTimestamp.timestamp + 1
valid = Common.verifyPacket(cfg, os.getComputerID(), wrongTimestamp, protocol)
expect(not valid, "modified timestamp was accepted")

valid = Common.verifyPacket(cfg, os.getComputerID() + 1, packet, protocol)
expect(not valid, "packet with a different Rednet sender ID was accepted")

valid = Common.verifyPacket(cfg, os.getComputerID(), packet, protocol .. "-other")
expect(not valid, "packet was accepted on a different protocol")

valid = Common.verifyPacket(cfg, os.getComputerID(), packet, protocol)
expect(valid, "valid signed packet was rejected")

local replay = {}
for key, value in pairs(packet) do replay[key] = value end
valid = Common.verifyPacket(cfg, os.getComputerID(), replay, protocol)
expect(not valid, "duplicate request ID was accepted")

-- Large payloads are pre-hashed while building the authenticated envelope.
local largePacket = {
  op = "write",
  request_id = requestId .. ":large",
  data = string.rep("x", 4096)
}
Common.signPacket(cfg, largePacket, protocol)
local alteredLargePacket = {}
for key, value in pairs(largePacket) do alteredLargePacket[key] = value end
alteredLargePacket.data = alteredLargePacket.data:sub(1, 2048) .. "y"
  .. alteredLargePacket.data:sub(2050)
valid = Common.verifyPacket(cfg, os.getComputerID(), alteredLargePacket, protocol)
expect(not valid, "modified large payload was accepted")
valid = Common.verifyPacket(cfg, os.getComputerID(), largePacket, protocol)
expect(valid, "valid large payload was rejected")

local allowCfg = {
  protocol = protocol,
  security = {
    mode = "allowlist",
    token = secret,
    allowed_ids = { os.getComputerID() },
    window_ms = 60000
  }
}
local allowPacket = { op = "list", request_id = requestId .. ":allow", path = "" }
Common.signPacket(allowCfg, allowPacket, protocol)
expect(Common.authorized(allowCfg, os.getComputerID(), allowPacket, protocol),
  "allowlisted sender was rejected")

local deniedCfg = {
  protocol = protocol,
  security = { mode = "allowlist", token = secret, allowed_ids = {}, window_ms = 60000 }
}
local deniedPacket = { op = "list", request_id = requestId .. ":denied", path = "" }
Common.signPacket(deniedCfg, deniedPacket, protocol)
expect(not Common.authorized(deniedCfg, os.getComputerID(), deniedPacket, protocol),
  "sender outside allowlist was accepted")

local offCfg = { security = { mode = "off" } }
expect(Common.verifyPacket(offCfg, 123, { op = "test" }, protocol),
  "off mode unexpectedly requires packet authentication")

print("CC-RAID authentication checks passed.")

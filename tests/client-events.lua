local function fail(message)
  error("CC-RAID client event test: " .. message, 0)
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

local originalLoad = Paths.load
local originalRednet = rednet

local cfg = {
  master_id = 20,
  protocol = "ccraid-client-event-test-offline",
  request_timeout = 1,
  query_timeout = 0.1,
  connect_timeout = 0.1,
  security = { mode = "off" }
}

local Common = {
  PROTOCOL = cfg.protocol,
  loadConfig = function() return cfg end,
  openRednet = function() return true end,
  signPacket = function() return true end,
  verifyPacket = function() return true end
}

Paths.load = function(path)
  if path == "lib/common.lua" then return Common end
  return originalLoad(path)
end

local silent = true
local sends = 0
rednet = {
  send = function(master, packet, protocol)
    sends = sends + 1
    if not silent then
      local response = { ok = true, request_id = packet.request_id }
      if packet.op == "hello" then
        response.master_id = master
        response.raid = "RAID0"
        response.nodes = 1
      elseif packet.op == "exists" then
        response.exists = true
      end
      os.queueEvent("rednet_message", master, response, protocol .. "-reply")
    end
    return true
  end
}

local ok, Client = pcall(dofile, Paths.resolve("client.lua"))
if not ok then
  Paths.load = originalLoad
  rednet = originalRednet
  fail("could not load client.lua: " .. tostring(Client))
end

-- The startup probe must preserve keyboard input even when the Master is down.
os.queueEvent("char", "x")
local client = Client.new()
expect(sends == 1, "client did not perform exactly one startup probe")
local connected = client:status()
expect(not connected, "offline Master was reported as connected")

local event, value = os.pullEventRaw()
expect(event == "char" and value == "x", "startup check consumed keyboard input")

-- Repeated filesystem queries while offline must not send more packets.
local exists, err = client:exists("notes/test.txt")
expect(exists == false and type(err) == "string", "offline query did not fail cleanly")
expect(sends == 1, "offline client sent another request")

-- Simulate reconnecting the cable. This runtime must stay offline and must
-- not attempt a second hello or silently reconnect.
silent = false
exists, err = client:exists("notes/test.txt")
expect(exists == false and type(err) == "string", "offline client unexpectedly recovered")
expect(sends == 1, "client attempted automatic reconnection")

-- A fresh Client runtime performs one new startup check and works when the
-- Master is already online. Input received during that check is preserved.
cfg.protocol = "ccraid-client-event-test-online"
os.queueEvent("char", "y")
local onlineClient = Client.new()
connected = onlineClient:status()
expect(connected, "startup check did not detect the online Master")
expect(sends == 2, "online client did not perform exactly one startup probe")

event, value = os.pullEventRaw()
expect(event == "char" and value == "y", "online startup check consumed keyboard input")

exists, err = onlineClient:exists("notes/test.txt")
expect(exists == true and err == nil, "online client request failed")
expect(sends == 3, "online query did not send exactly one request")

Paths.load = originalLoad
rednet = originalRednet
print("CC-RAID client event checks passed.")

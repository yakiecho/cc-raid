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
  startup_delay = 0,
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
      elseif packet.op == "capacity" then
        response.available = true
        response.complete = true
        response.capacity = 4096
        response.free = 1024
        response.used = 3072
        response.used_percent = 75
        response.online_nodes = 2
        response.registered_nodes = 2
        response.disks = 4
        response.verified_disks = 4
        response.unverified_disks = 0
      elseif packet.op == "admin_status" then
        response.master_id = master
        response.security_mode = "token"
        response.known_nodes = 2
        response.known_clients = 1
        response.active_clients = 1
        response.storage = {
          available = true,
          complete = true,
          capacity = 4096,
          free = 1024,
          used = 3072,
          used_percent = 75,
          online_nodes = 2,
          registered_nodes = 2,
          disks = 4,
          verified_disks = 4,
          unverified_disks = 0
        }
      elseif packet.op == "admin_access" then
        response.security_mode = "allowlist"
        response.allowed_clients = { 31, 32 }
        response.allowed_nodes = { 11 }
        response.administrators = { 31 }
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
expect(client.startupDelay == 0 and client.startupTimeout == 0.1,
  "startup connection timeout configuration is incorrect")
client:check()
expect(sends == 1, "manual check repeated the failed startup probe")

local event, value = os.pullEventRaw()
expect(event == "char" and value == "x", "startup check consumed keyboard input")

-- Repeated filesystem queries while offline must not send more packets.
local exists, err = client:exists("notes/test.txt")
expect(exists == false and type(err) == "string", "offline query did not fail cleanly")
local offlineStorage, storageError = client:storage()
expect(offlineStorage == nil and type(storageError) == "string", "offline storage check did not fail cleanly")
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
cfg.startup_delay = 0.2
os.queueEvent("char", "y")
local onlineClient = Client.new()
connected = onlineClient:status()
expect(connected, "startup check did not detect the online Master")
expect(onlineClient.startupTimeout == 0.2,
  "startup delay was not applied to the Master handshake window")
expect(sends == 2, "online client did not perform exactly one startup probe")

event, value = os.pullEventRaw()
expect(event == "char" and value == "y", "online startup check consumed keyboard input")

exists, err = onlineClient:exists("notes/test.txt")
expect(exists == true and err == nil, "online client request failed")
expect(sends == 3, "online query did not send exactly one request")

local storage = onlineClient:storage()
expect(type(storage) == "table", "storage API did not return a statistics table")
expect(storage.capacity == 4096, "storage capacity is incorrect")
expect(storage.free == 1024, "storage free space is incorrect")
expect(storage.used == 3072, "storage used space is incorrect")
expect(storage.used_percent == 75, "storage occupancy percentage is incorrect")
expect(storage.online_nodes == 2 and storage.disks == 4, "storage node or disk counts are incorrect")
expect(storage.verified_disks == 4 and storage.unverified_disks == 0,
  "storage marker verification totals are incorrect")
expect(sends == 4, "storage check did not use exactly one request")

local capacity, free, used, percent, details = onlineClient:capacity()
expect(capacity == 4096 and free == 1024, "capacity compatibility API returned incorrect values")
expect(used == 3072 and percent == 75 and details.used == 3072, "capacity API did not expose usage details")
expect(sends == 5, "capacity compatibility API did not use exactly one request")

local adminStatus, adminError = onlineClient:admin("status")
expect(adminStatus ~= nil and adminError == nil,
  "authenticated administration request failed: " .. tostring(adminError))
expect(adminStatus.master_id == 20 and adminStatus.storage.verified_disks == 4,
  "administration status response is incorrect")
expect(sends == 6, "administration request did not use exactly one Rednet packet")

local unsupportedAdmin, unsupportedError = onlineClient:admin("unsupported")
expect(unsupportedAdmin == nil and type(unsupportedError) == "string",
  "unsupported administration command was not rejected")
expect(sends == 6, "unsupported administration command sent a Rednet packet")

local access, accessError = onlineClient:admin("access")
expect(access ~= nil and accessError == nil,
  "administration access-list request failed: " .. tostring(accessError))
expect(access.security_mode == "allowlist"
  and access.allowed_clients[1] == 31
  and access.allowed_nodes[1] == 11
  and access.administrators[1] == 31,
  "administration access-list response is incorrect")
expect(sends == 7, "access-list request did not use exactly one Rednet packet")

-- A client which was online also becomes permanently offline after one
-- unanswered operation. Reconnecting must not produce another Rednet packet.
silent = true
exists, err = onlineClient:exists("notes/lost-master.txt")
expect(exists == false and type(err) == "string", "timed-out request did not fail cleanly")
expect(sends == 8, "timed-out request did not send exactly one packet")
connected = onlineClient:status()
expect(not connected, "client remained online after a request timeout")

silent = false
exists, err = onlineClient:exists("notes/test.txt")
expect(exists == false and type(err) == "string", "offline client unexpectedly recovered")
expect(sends == 8, "client retried after a request timeout")

-- The filesystem driver must keep offline paths quiet and return safe
-- filesystem values instead of printing transport errors.
local originalPrintError = printError
local printErrors = {}
printError = function(message)
  printErrors[#printErrors + 1] = tostring(message)
end

local loaded, RAIDFS = pcall(dofile, Paths.resolve("raidfs.lua"))
expect(loaded and type(RAIDFS) == "table", "could not load raidfs.lua")
local adapter = RAIDFS.wrap()
exists, err = adapter.exists("/raid/notes/test.txt")
expect(exists == false and err == nil, "offline fs.exists did not return a quiet fallback")
local entries = adapter.list("/raid")
expect(type(entries) == "table" and #entries == 0, "offline fs.list did not return an empty list")

local handle, openError = adapter.open("/raid/missing.txt", "r")
expect(handle == nil and openError == nil, "offline fs.open did not return a quiet fallback")
expect(adapter.getSize("/raid/missing.txt") == 0, "offline fs.getSize did not return a quiet fallback")
expect(adapter.getFreeSpace("/raid") == 0, "offline fs.getFreeSpace did not return a quiet fallback")
expect(adapter.getCapacity("/raid") == 0, "offline fs.getCapacity did not return a quiet fallback")
expect(adapter.delete("/raid/missing.txt") == false, "offline fs.delete did not return a quiet fallback")
expect(adapter.makeDir("/raid/new-folder") == false, "offline fs.makeDir did not return a quiet fallback")
expect(#printErrors == 0, "offline filesystem operations printed an error")
expect(sends == 8, "offline filesystem operations attempted another connection")

printError = originalPrintError
Paths.load = originalLoad
rednet = originalRednet
print("CC-RAID client event checks passed.")

local function fail(message)
  error("CC-RAID client event test: " .. message, 0)
end

local function expect(condition, message)
  if not condition then fail(message) end
end

local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local candidates = {}
  local running = shell and shell.getRunningProgram and shell.getRunningProgram()
  if type(running) == "string" and running ~= "" then
    local dir = fs.getDir(running)
    candidates[#candidates + 1] = dir
    candidates[#candidates + 1] = fs.getDir(dir)
  end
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
if type(Paths) ~= "table" then fail("lib/path.lua not found") end

local originalLoad = Paths.load
local originalRednet = rednet

local cfg = {
  master_id = 20,
  protocol = "ccraid-client-event-test",
  request_timeout = 1,
  query_timeout = 0.1,
  connect_timeout = 0.1,
  offline_retry_interval = 10,
  security = { mode = "off" }
}

local Common = {
  PROTOCOL = cfg.protocol,
  loadConfig = function() return cfg end,
  openRednet = function() end,
  signPacket = function() return true end,
  verifyPacket = function() return true end
}

Paths.load = function(path)
  if path == "lib/common.lua" then return Common end
  return originalLoad(path)
end

local silent = true
rednet = {
  send = function(master, packet, protocol)
    if not silent then
      local response = { ok = true, request_id = packet.request_id }
      if packet.op == "exists" then response.exists = true end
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

local client = Client.new()
os.queueEvent("char", "x")
local exists, err = client:exists("notes/test.txt")
expect(exists == false and type(err) == "string", "offline query did not fail cleanly")

local event, value = os.pullEventRaw()
expect(event == "char" and value == "x", "keyboard char event was consumed by network wait")

-- Requests during the offline cooldown must return immediately and must not
-- pull pending keyboard events out of the system queue.
os.queueEvent("char", "y")
local started = os.clock()
client:exists("notes/test.txt")
expect(os.clock() - started < 0.05, "offline circuit breaker waited for another timeout")
event, value = os.pullEventRaw()
expect(event == "char" and value == "y", "offline fast path consumed keyboard input")

-- Simulate reconnecting the cable. The next retry performs hello and the real
-- query, then returns the keyboard event to the caller.
client._health.retry_at = 0
silent = false
os.queueEvent("char", "z")
exists, err = client:exists("notes/test.txt")
expect(exists == true and err == nil, "client did not recover after the Master returned")
event, value = os.pullEventRaw()
expect(event == "char" and value == "z", "keyboard event was lost during reconnect")

Paths.load = originalLoad
rednet = originalRednet
print("CC-RAID client event checks passed.")

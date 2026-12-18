local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local pathFile = fs.exists("lib/path.lua") and "lib/path.lua" or "/usr/lib/ccraid/lib/path.lua"
  if not fs.exists(pathFile) then error("CC-RAID path helper not found", 0) end
  Paths = dofile(pathFile)
  Paths.setRoot(Paths.root())
  rawset(_G, "__ccraid_paths", Paths)
end

local Common = Paths.load("lib/common.lua")
local Client = {}
Client.__index = Client

local QUERY_OPERATIONS = {
  list = true,
  exists = true,
  isDir = true,
  stat = true,
  capacity = true
}

local function positiveNumber(value, fallback)
  value = tonumber(value)
  if not value or value <= 0 then return fallback end
  return value
end

local function nonNegativeNumber(value, fallback)
  value = tonumber(value)
  if not value or value < 0 or value ~= value or value == math.huge then
    return fallback
  end
  return value
end

local function replayEvents(events)
  for i = 1, #events do
    local event = events[i]
    pcall(os.queueEvent, event[1], table.unpack(event, 2, event.n))
  end
end

-- Wait for the shared Rednet receive lock without consuming keyboard,
-- mouse, paste, timer or terminal events.
local function withRequestLock(lock, callback)
  lock.waiters = tonumber(lock.waiters) or 0
  while lock.busy do
    lock.waiters = lock.waiters + 1
    local deferred = {}
    local acquired = false
    while not acquired do
      local event = table.pack((os.pullEventRaw or os.pullEvent)())
      if event[1] == "terminate" then
        lock.waiters = math.max(0, lock.waiters - 1)
        replayEvents(deferred)
        error("Terminated", 0)
      elseif event[1] == "ccraid_client_request_slot" then
        acquired = true
      else
        deferred[#deferred + 1] = event
      end
    end
    lock.waiters = math.max(0, lock.waiters - 1)
    replayEvents(deferred)
  end

  lock.busy = true
  local result = table.pack(pcall(callback))
  lock.busy = false
  if lock.waiters > 0 then os.queueEvent("ccraid_client_request_slot") end

  if not result[1] then
    if result[2] == "Terminated" then error("Terminated", 0) end
    return nil, tostring(result[2])
  end
  return table.unpack(result, 2, result.n)
end

local function markOffline(self, message)
  self._health.online = false
  self._health.checked = true
  self._health.last_error = tostring(message or "master timeout")
end

local function markOnline(self)
  self._health.online = true
  self._health.checked = true
  self._health.last_error = nil
end

function Client.new(options)
  options = options or {}
  local cfg = Common.loadConfig()

  local self = setmetatable({}, Client)
  self.master = tonumber(options.master_id or cfg.master_id)
  self.timeout = positiveNumber(options.timeout or cfg.request_timeout, 15)
  self.queryTimeout = positiveNumber(options.query_timeout or cfg.query_timeout, 2.5)
  self.connectTimeout = positiveNumber(
    options.connect_timeout or cfg.connect_timeout,
    self.queryTimeout
  )
  self.startupDelay = nonNegativeNumber(
    options.startup_delay ~= nil and options.startup_delay or cfg.startup_delay,
    3
  )
  -- startup_delay is a connection-check grace window, not a sleep before
  -- initializing Rednet. The larger configured timeout is used for the one
  -- startup handshake so a Master which is still starting can answer.
  self.startupTimeout = math.max(self.connectTimeout, self.startupDelay)
  self.protocol = cfg.protocol or Common.PROTOCOL
  self.authConfig = cfg

  if options.token ~= nil then
    local security = {}
    for key, value in pairs(cfg.security or {}) do security[key] = value end
    security.token = options.token
    self.authConfig = { protocol = self.protocol, security = security }
  end

  if not self.master or self.master == 0 then
    error("Set master_id in config.lua or pass master_id", 0)
  end

  local locks = rawget(rednet, "__ccraid_request_locks")
  if type(locks) ~= "table" then
    locks = {}
    rawset(rednet, "__ccraid_request_locks", locks)
  end
  if type(locks[self.protocol]) ~= "table" then
    locks[self.protocol] = { busy = false, waiters = 0 }
  end
  self._lock = locks[self.protocol]
  self._lock.waiters = tonumber(self._lock.waiters) or 0

  local healthStates = rawget(rednet, "__ccraid_health_states")
  if type(healthStates) ~= "table" then
    healthStates = {}
    rawset(rednet, "__ccraid_health_states", healthStates)
  end
  local healthKey = tostring(self.master) .. "\0" .. self.protocol
  if type(healthStates[healthKey]) ~= "table" then
    healthStates[healthKey] = {
      checked = false,
      online = false,
      last_error = nil
    }
  end
  self._health = healthStates[healthKey]

  -- Initialize Rednet immediately. The startup grace window is used by the
  -- hello request itself, rather than delaying all client initialization.
  -- Later Client objects reuse the shared state without reconnecting.
  if not self._health.checked then
    local opened, openError = pcall(Common.openRednet)
    self._rednetReady = opened
    if not opened then self._rednetError = tostring(openError) end

    -- Exactly one startup probe per Master/protocol in this Lua runtime.
    -- If it fails, this client stays offline until it is restarted.
    self:check()
  else
    self._rednetReady = self._health.online == true
  end
  return self
end

-- Preserve every unrelated event while waiting for a matching Rednet reply.
-- rednet.receive(protocol, timeout) uses an unfiltered event wait and can
-- consume keyboard input while the Master is unavailable.
function Client:_exchange(op, args, timeout)
  local packet = {}
  for key, value in pairs(args or {}) do packet[key] = value end

  packet.op = op
  packet.request_id = table.concat({
    tostring(os.getComputerID()),
    tostring(os.epoch and os.epoch("utc") or os.clock()),
    tostring(math.random(1, 1000000))
  }, "-")

  Common.signPacket(self.authConfig, packet, self.protocol)

  if not self._rednetReady then
    return nil, self._rednetError or "No modem attached", false, false
  end

  local sent, sendResult = pcall(rednet.send, self.master, packet, self.protocol)
  if not sent or not sendResult then
    local message = sent and "Rednet send failed: modem is unavailable"
      or ("Rednet send failed: " .. tostring(sendResult))
    return nil, message, false, false
  end

  local deferred = {}
  local timer
  local replyProtocol = self.protocol .. "-reply"
  local result = table.pack(pcall(function()
    timer = os.startTimer(positiveNumber(timeout, self.timeout))

    while true do
      local event = table.pack((os.pullEventRaw or os.pullEvent)())
      local eventName = event[1]

      if eventName == "terminate" then
        error("Terminated", 0)
      elseif eventName == "timer" and event[2] == timer then
        return nil, "master timeout", false, true
      elseif eventName == "rednet_message" then
        local sender, response, protocol = event[2], event[3], event[4]

        if sender == self.master
          and protocol == replyProtocol
          and type(response) == "table"
          and response.request_id == packet.request_id then

          if response.auth_rejected == true and response.ok == false then
            return nil, response.error or "access denied", true, false
          end

          local verified, authenticated = pcall(
            Common.verifyPacket, self.authConfig, sender, response, self.protocol
          )
          if verified and authenticated then
            if not response.ok then
              return nil, response.error or "request failed", true, false
            end
            return response, nil, true, false
          end

          -- Ignore a response with an invalid authenticator and keep waiting
          -- for a valid reply or this request's own timeout.
        else
          deferred[#deferred + 1] = event
        end
      else
        deferred[#deferred + 1] = event
      end
    end
  end))

  if timer then pcall(os.cancelTimer, timer) end
  replayEvents(deferred)

  if not result[1] then
    if result[2] == "Terminated" then error("Terminated", 0) end
    return nil, tostring(result[2]), false, false
  end

  return result[2], result[3], result[4], result[5]
end

function Client:check()
  if self._health.checked then
    return self._health.online, self._health.last_error
  end

  local online, err = withRequestLock(self._lock, function()
    if self._health.checked then
      return self._health.online, self._health.last_error
    end

    if not self._rednetReady then
      markOffline(self, self._rednetError or "No modem attached")
      return false, self._health.last_error
    end

    local response, requestError, reachedMaster, timedOut =
      self:_exchange("hello", {}, self.startupTimeout)

    if response or reachedMaster then
      markOnline(self)
      return true
    end

    markOffline(self, requestError or (timedOut and "master timeout") or "connection failed")
    return false, self._health.last_error
  end)

  -- Unexpected initialization/transport errors also consume the one startup
  -- check. This prevents a later filesystem call from starting another probe.
  if not self._health.checked then
    markOffline(self, err or "connection check failed")
  end

  return self._health.online, self._health.last_error
end

function Client:status()
  return self._health.online == true, self._health.last_error
end

function Client:_request(op, args, timeout)
  if not self._health.checked then
    return nil, "RAID startup check has not completed"
  end
  if not self._health.online then
    return nil, "RAID not found. Check connection."
  end

  local requestTimeout = timeout
  if requestTimeout == nil then
    requestTimeout = QUERY_OPERATIONS[op] and self.queryTimeout or self.timeout
  end

  local response, err, reachedMaster =
    self:_exchange(op, args, requestTimeout)

  if reachedMaster then
    markOnline(self)
  elseif not response then
    -- Do not reconnect or probe again during this runtime. A restart is
    -- required to perform the next and only startup connection check.
    markOffline(self, err)
  end

  return response, err
end

function Client:request(op, args, timeout)
  return withRequestLock(self._lock, function()
    return self:_request(op, args, timeout)
  end)
end

function Client:write(path, data)
  return self:request("write", { path = path, data = data })
end

function Client:read(path)
  local response, err = self:request("read", { path = path })
  if not response then return nil, err end
  return response.data
end

function Client:delete(path)
  return self:request("delete", { path = path })
end

function Client:list(path)
  local response, err = self:request("list", { path = path or "" }, self.queryTimeout)
  if not response then return nil, err end
  return response.entries
end

function Client:exists(path)
  local response, err = self:request("exists", { path = path }, self.queryTimeout)
  if not response then return false, err end
  return response.exists
end

function Client:isDir(path)
  local response, err = self:request("isDir", { path = path }, self.queryTimeout)
  if not response then return false, err end
  return response.is_dir
end

function Client:mkdir(path)
  return self:request("mkdir", { path = path })
end

function Client:move(path, dest)
  return self:request("move", { path = path, dest = dest })
end

function Client:copy(path, dest)
  return self:request("copy", { path = path, dest = dest })
end

function Client:stat(path)
  local response, err = self:request("stat", { path = path }, self.queryTimeout)
  if not response then return nil, err end
  return response.stat
end

function Client:storage()
  local response, err = self:request("capacity", {}, self.queryTimeout)
  if not response then return nil, err end

  local capacity = tonumber(response.capacity)
  local free = tonumber(response.free)
  if not capacity or not free
    or capacity < 0 or free < 0
    or capacity ~= capacity or free ~= free
    or capacity == math.huge or free == math.huge then
    return nil, "invalid RAID storage statistics"
  end

  free = math.min(free, capacity)
  local used = math.max(0, capacity - free)
  local usedPercent = capacity > 0 and (used / capacity) * 100 or 0

  return {
    available = response.available == true,
    complete = response.complete == true,
    capacity = capacity,
    free = free,
    used = used,
    used_percent = usedPercent,
    online_nodes = tonumber(response.online_nodes) or 0,
    registered_nodes = tonumber(response.registered_nodes) or 0,
    disks = tonumber(response.disks) or 0,
    verified_disks = tonumber(response.verified_disks) or 0,
    unverified_disks = tonumber(response.unverified_disks)
      or math.max(0, (tonumber(response.disks) or 0) - (tonumber(response.verified_disks) or 0))
  }
end

local ADMIN_COMMANDS = {
  status = true,
  nodes = true,
  clients = true,
  access = true,
  node_refresh = true,
  acl = true,
  backup = true
}

function Client:admin(command, fields, timeout)
  if not ADMIN_COMMANDS[command] then
    return nil, "unsupported administration command"
  end
  local args = {}
  for key, value in pairs(fields or {}) do args[key] = value end
  return self:request("admin_" .. command, args, timeout)
end

-- Keep the original first two return values for existing callers.
-- Additional values expose used bytes, occupancy percentage and full stats.
function Client:capacity()
  local storage, err = self:storage()
  if not storage then return nil, err end
  if not storage.available then
    return nil, "RAID storage statistics are incomplete"
  end
  return storage.capacity, storage.free, storage.used,
    storage.used_percent, storage
end

return Client

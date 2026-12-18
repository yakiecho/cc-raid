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

function Client.new(options)
  options = options or {}
  local cfg = Common.loadConfig()
  Common.openRednet()

  local self = setmetatable({}, Client)
  self.master = tonumber(options.master_id or cfg.master_id)
  self.timeout = tonumber(options.timeout or cfg.request_timeout) or 15
  self.protocol = cfg.protocol or Common.PROTOCOL
  self.authConfig = cfg
  if options.token ~= nil then
    local security = {}
    for key, value in pairs(cfg.security or {}) do security[key] = value end
    security.token = options.token
    self.authConfig = { protocol = self.protocol, security = security }
  end

  -- Share a receive lock between all CC-RAID client objects using this protocol.
  local locks = rawget(rednet, "__ccraid_request_locks")
  if type(locks) ~= "table" then
    locks = {}
    rawset(rednet, "__ccraid_request_locks", locks)
  end
  if type(locks[self.protocol]) ~= "table" then
    locks[self.protocol] = { busy = false }
  end
  self._lock = locks[self.protocol]

  if not self.master or self.master == 0 then
    error("Set master_id in config.lua or pass master_id", 0)
  end

  return self
end

function Client:_request(op, args)
  local packet = {}
  for key, value in pairs(args or {}) do packet[key] = value end

  packet.op = op
  packet.request_id = table.concat({
    tostring(os.getComputerID()),
    tostring(os.epoch and os.epoch("utc") or os.clock()),
    tostring(math.random(1, 1000000))
  }, "-")

  Common.signPacket(self.authConfig, packet, self.protocol)
  rednet.send(self.master, packet, self.protocol)

  local deadline = os.clock() + self.timeout
  while os.clock() < deadline do
    local remaining = math.max(0.1, deadline - os.clock())
    local sender, response = rednet.receive(self.protocol .. "-reply", remaining)

    if sender == self.master and type(response) == "table"
      and response.request_id == packet.request_id then
      if response.auth_rejected == true and response.ok == false then
        return nil, response.error or "access denied"
      end

      local authenticated = Common.verifyPacket(
        self.authConfig, sender, response, self.protocol
      )
      if authenticated then
        if not response.ok then
          return nil, response.error or "request failed"
        end
        return response
      end

      -- A reply with a bad authenticator may be forged or modified.
      -- Ignore it and keep waiting for a valid reply or the request timeout.
    end
  end

  return nil, "master timeout"
end

function Client:request(op, args)
  -- A single rednet.receive channel is shared by all calls using this client.
  -- Serialize requests so concurrent programs cannot consume each other's replies.
  while self._lock.busy do
    os.pullEvent("ccraid_client_request_slot")
  end

  self._lock.busy = true
  local result = table.pack(pcall(self._request, self, op, args))
  self._lock.busy = false
  os.queueEvent("ccraid_client_request_slot")

  if not result[1] then
    if result[2] == "Terminated" then error("Terminated", 0) end
    return nil, tostring(result[2])
  end

  return table.unpack(result, 2, result.n)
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
  local response, err = self:request("list", { path = path or "" })
  if not response then return nil, err end
  return response.entries
end

function Client:exists(path)
  local response, err = self:request("exists", { path = path })
  if not response then return false, err end
  return response.exists
end

function Client:isDir(path)
  local response, err = self:request("isDir", { path = path })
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
  local response, err = self:request("stat", { path = path })
  if not response then return nil, err end
  return response.stat
end

function Client:capacity()
  local response, err = self:request("capacity", {})
  if not response then return nil, err end
  return response.capacity, response.free
end

return Client

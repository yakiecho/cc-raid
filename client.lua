local Common = dofile("lib/common.lua")
local Client = {}
Client.__index = Client

function Client.new(options)
  options = options or {}
  local cfg = Common.loadConfig()
  Common.openRednet()
  local self = setmetatable({}, Client)
  self.master = options.master_id or cfg.master_id
  self.token = options.token or (cfg.security and cfg.security.token)
  self.timeout = options.timeout or 15
  self.protocol = cfg.protocol or Common.PROTOCOL
  if not self.master or self.master == 0 then error("Set master_id in config.lua or pass master_id", 0) end
  return self
end

function Client:request(op, args)
  local packet = args or {}
  packet.op = op
  packet.token = self.token
  packet.request_id = tostring(os.getComputerID()) .. "-" .. tostring(os.clock()) .. "-" .. tostring(math.random(1, 1000000))
  rednet.send(self.master, packet, self.protocol)
  local deadline = os.clock() + self.timeout
  while os.clock() < deadline do
    local sender, response = rednet.receive(self.protocol .. "-reply", math.max(0.1, deadline - os.clock()))
    if sender == self.master and type(response) == "table" and response.request_id == packet.request_id then
      if not response.ok then return nil, response.error or "request failed" end
      return response
    end
  end
  return nil, "master timeout"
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

local Common = dofile("lib/common.lua")
local Locks = dofile("lib/locks.lua")
local cfg = Common.loadConfig()
if cfg.role ~= "master" then error("config role must be master", 0) end
Common.openRednet()

local META = ".ccraid/metadata.db"
local metadata = Common.readTable(META, { files = {}, nodes = {} })
metadata.files, metadata.nodes = metadata.files or {}, metadata.nodes or {}
local locks = Locks.new(cfg.lock_timeout or 0)
local rpcLock = Locks.new(0)
local nodeSequence, requestSequence = 0, 0
local queue = {}
local chunkSize = cfg.chunk_size or 16384

local function save()
  Common.writeTable(META, metadata)
end

local function nodeCall(nodeId, op, fields)
  return rpcLock:with("node-rpc", function()
    requestSequence = requestSequence + 1
    local id = tostring(os.getComputerID()) .. ":" .. tostring(requestSequence)
    local packet = fields or {}
    packet.op, packet.request_id, packet.node_id = op, id, nodeId
    packet.token = cfg.security and cfg.security.token
    rednet.send(nodeId, packet, Common.NODE_PROTOCOL)
    local deadline = os.clock() + 10
    while os.clock() < deadline do
      local sender, response = rednet.receive(Common.NODE_PROTOCOL .. "-reply", math.max(0.1, deadline - os.clock()))
      if sender == nodeId and type(response) == "table" and response.request_id == id then
        if response.ok then return response end
        return nil, response.error or "storage node error"
      end
    end
    return nil, "storage node timeout"
  end)
end

local function allowedNode(sender)
  local security = cfg.security or { mode = "off" }
  if security.mode == "off" or security.mode == "token" then return true end
  for _, id in ipairs(security.allowed_node_ids or {}) do
    if id == sender then return true end
  end
  return false
end

local function discoverNode(sender, packet)
  local security = cfg.security or { mode = "off" }
  if packet.op ~= "hello" or not allowedNode(sender) then return end
  if security.mode ~= "off" and packet.token ~= security.token then return end
  local response = nodeCall(sender, "hello", {})
  if response and response.disks > 0 then
    metadata.nodes[tostring(sender)] = { id = sender, disks = response.disks, last_seen = os.epoch("utc") }
    save()
    print("Storage node online: " .. sender .. " (" .. response.disks .. " disks)")
  end
end

local function activeNodes()
  local result = {}
  for _, node in pairs(metadata.nodes) do result[#result + 1] = node.id end
  table.sort(result)
  return result
end

local function stripeWrite(data)
  local nodes = activeNodes()
  if #nodes == 0 then return nil, "no storage nodes registered" end
  nodeSequence = nodeSequence + 1
  local id = tostring(os.getComputerID()) .. "-" .. tostring(os.epoch("utc")) .. "-" .. tostring(nodeSequence)
  local chunks, offset, index = {}, 1, 1
  repeat
    local piece = data:sub(offset, offset + chunkSize - 1)
    local nodeId = nodes[((index - 1) % #nodes) + 1]
    local key = id .. "-" .. tostring(index)
    local response, err = nodeCall(nodeId, "put", { key = key, data = piece })
    if not response then
      for _, chunk in ipairs(chunks) do nodeCall(chunk.node, "delete", { key = chunk.key }) end
      return nil, err
    end
    chunks[#chunks + 1] = { node = nodeId, key = key, size = #piece }
    offset, index = offset + #piece, index + 1
  until offset > #data or #data == 0
  return { id = id, size = #data, chunks = chunks, updated = os.epoch("utc") }
end

local function stripeRead(entry)
  local out = {}
  for _, chunk in ipairs(entry.chunks or {}) do
    local response, err = nodeCall(chunk.node, "get", { key = chunk.key })
    if not response then return nil, err end
    out[#out + 1] = response.data or ""
  end
  return table.concat(out)
end

local function handle(sender, packet)
  if type(packet) ~= "table" or type(packet.op) ~= "string" then return { ok = false, error = "invalid request" } end
  if not Common.authorized(cfg, sender, packet) then return { ok = false, error = "access denied" } end
  local op = packet.op
  if op == "hello" then return { ok = true, master_id = os.getComputerID(), raid = "RAID0", nodes = #activeNodes() } end
  local path = Common.safePath(packet.path)
  if op ~= "list" and not path then return { ok = false, error = "invalid path" } end

  if op == "write" then
    if type(packet.data) ~= "string" then return { ok = false, error = "data must be a string" } end
    local result, err = locks:with("file:" .. path, function()
      local entry, writeErr = stripeWrite(packet.data)
      if not entry then error(writeErr, 0) end
      local old = metadata.files[path]
      metadata.files[path] = entry
      save()
      if old then
        for _, chunk in ipairs(old.chunks or {}) do nodeCall(chunk.node, "delete", { key = chunk.key }) end
      end
      return { ok = true, size = entry.size }
    end)
    if not result then return { ok = false, error = err } end
    return result
  elseif op == "read" then
    local result, err = locks:with("file:" .. path, function()
      local entry = metadata.files[path]
      if not entry then error("file not found", 0) end
      local data, readErr = stripeRead(entry)
      if not data then error(readErr, 0) end
      return { ok = true, data = data }
    end)
    if not result then return { ok = false, error = err } end
    return result
  elseif op == "delete" then
    local result, err = locks:with("file:" .. path, function()
      local entry = metadata.files[path]
      if not entry then error("file not found", 0) end
      metadata.files[path] = nil
      save()
      for _, chunk in ipairs(entry.chunks or {}) do nodeCall(chunk.node, "delete", { key = chunk.key }) end
      return { ok = true }
    end)
    if not result then return { ok = false, error = err } end
    return result
  elseif op == "stat" then
    local entry = metadata.files[path]
    if not entry then return { ok = false, error = "file not found" } end
    return { ok = true, stat = { size = entry.size, chunks = #entry.chunks, updated = entry.updated } }
  elseif op == "list" then
    local files = {}
    for name, entry in pairs(metadata.files) do files[#files + 1] = { path = name, size = entry.size } end
    table.sort(files, function(a, b) return a.path < b.path end)
    return { ok = true, files = files }
  end
  return { ok = false, error = "unknown operation" }
end

local function receiver()
  while true do
    local _, sender, message, protocol = os.pullEvent("rednet_message")
    if protocol == cfg.protocol and type(message) == "table" then
      queue[#queue + 1] = { sender = sender, packet = message, kind = "client" }
      os.queueEvent("ccraid_work")
    elseif protocol == Common.NODE_PROTOCOL and type(message) == "table" and message.op == "hello" then
      queue[#queue + 1] = { sender = sender, packet = message, kind = "node" }
      os.queueEvent("ccraid_work")
    end
  end
end

local function worker()
  while true do
    if #queue == 0 then os.pullEvent("ccraid_work") end
    local item = table.remove(queue, 1)
    if item then
      if item.kind == "node" then
        discoverNode(item.sender, item.packet)
      else
        local ok, response = pcall(handle, item.sender, item.packet)
        if not ok and response == "Terminated" then error("Terminated", 0) end
        if not ok then response = { ok = false, error = tostring(response) } end
        response.request_id = item.packet.request_id
        rednet.send(item.sender, response, cfg.protocol .. "-reply")
      end
    end
  end
end

print("CC-RAID Master " .. os.getComputerID() .. " | RAID-0")
print("Waiting for storage nodes and clients...")
local tasks = { receiver }
for _ = 1, math.max(1, tonumber(cfg.worker_count) or 4) do
  tasks[#tasks + 1] = worker
end
parallel.waitForAll(table.unpack(tasks))

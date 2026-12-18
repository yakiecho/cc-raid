local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local candidates = {}
  local running = shell and shell.getRunningProgram and shell.getRunningProgram()
  if type(running) == "string" and running ~= "" then candidates[#candidates + 1] = fs.getDir(running) end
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
if type(Paths) ~= "table" then error("CC-RAID path helper not found", 0) end

local Common = Paths.load("lib/common.lua")
local Locks = Paths.load("lib/locks.lua")
local cfg = Common.loadConfig()
if cfg.role ~= "master" then error("config role must be master", 0) end
Common.openRednet()

local META = ".ccraid/metadata.db"
local metadata = Common.readTable(META, { files = {}, nodes = {} })
metadata.files, metadata.nodes = metadata.files or {}, metadata.nodes or {}
metadata.dirs = metadata.dirs or {}

-- Storage nodes announce every five seconds. Cached capacity is considered
-- current for three announcement intervals. Clear persisted timestamps on
-- master startup: old disk statistics must not be reported as live.
local NODE_STATS_TTL = 15000
for _, node in pairs(metadata.nodes) do
  if type(node) == "table" then node.last_seen = 0 end
end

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
    local id = table.concat({
      tostring(os.getComputerID()), tostring(os.epoch("utc")),
      tostring(requestSequence)
    }, ":")
    local packet = fields or {}
    packet.op, packet.request_id, packet.node_id = op, id, nodeId
    Common.signPacket(cfg, packet, Common.NODE_PROTOCOL)
    rednet.send(nodeId, packet, Common.NODE_PROTOCOL)
    local deadline = os.clock() + 10
    while os.clock() < deadline do
      local sender, response = rednet.receive(Common.NODE_PROTOCOL .. "-reply", math.max(0.1, deadline - os.clock()))
      if sender == nodeId and type(response) == "table" and response.request_id == id then
        local authenticated, authError = Common.verifyPacket(
          cfg, sender, response, Common.NODE_PROTOCOL
        )
        if not authenticated then
          return nil, "storage node authentication failed: " .. tostring(authError)
        end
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
  if packet.op ~= "hello" or not allowedNode(sender) then return end
  local authenticated = Common.verifyPacket(cfg, sender, packet, Common.NODE_PROTOCOL)
  if not authenticated then return end
  local response = nodeCall(sender, "hello", {})
  if response and (tonumber(response.disks) or 0) > 0 then
    local key = tostring(sender)
    local previous = metadata.nodes[key]
    local now = os.epoch("utc")
    local wasOffline = not previous
      or not tonumber(previous.last_seen)
      or now - previous.last_seen > NODE_STATS_TTL

    local node = {
      id = sender,
      disks = tonumber(response.disks) or 0,
      capacity = tonumber(response.capacity) or 0,
      free = tonumber(response.free) or 0,
      stats_complete = response.stats_complete == true,
      last_seen = now
    }

    local changed = not previous
      or previous.disks ~= node.disks
      or previous.capacity ~= node.capacity
      or previous.free ~= node.free
      or previous.stats_complete ~= node.stats_complete

    metadata.nodes[key] = node
    if changed then save() end

    if wasOffline then
      print("Storage node online: " .. sender .. " (" .. node.disks .. " disks)")
    end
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

local function pathExists(path)
  if metadata.files[path] or metadata.dirs[path] then return true end
  local prefix = path .. "/"
  for name in pairs(metadata.files) do if name:sub(1, #prefix) == prefix then return true end end
  for name in pairs(metadata.dirs) do if name:sub(1, #prefix) == prefix then return true end end
  return false
end

local function isDirectory(path)
  if path == "" then return true end
  if metadata.dirs[path] then return true end
  local prefix = path .. "/"
  for name in pairs(metadata.files) do if name:sub(1, #prefix) == prefix then return true end end
  for name in pairs(metadata.dirs) do if name:sub(1, #prefix) == prefix then return true end end
  return false
end

local function ensureParents(path)
  local parent = path:match("^(.*)/[^/]+$")
  local chain = {}
  while parent and parent ~= "" do
    table.insert(chain, 1, parent)
    parent = parent:match("^(.*)/[^/]+$")
  end

  for _, directory in ipairs(chain) do
    if metadata.files[directory] then
      return nil, "parent is a file: " .. directory
    end
  end
  return chain
end

local function commitParents(chain)
  for _, directory in ipairs(chain or {}) do
    metadata.dirs[directory] = true
  end
end

local function listDirectory(path)
  if path ~= "" and not isDirectory(path) then return nil, "not a directory" end
  local prefix = path == "" and "" or path .. "/"
  local found = {}
  local function add(name, kind)
    local rest = name:sub(#prefix + 1)
    local child = rest:match("^[^/]+")
    if child then
      local full = prefix .. child
      if rest:find("/", 1, true) or metadata.dirs[full] or isDirectory(full) then kind = "directory" end
      found[child] = kind
    end
  end
  for name in pairs(metadata.files) do if name:sub(1, #prefix) == prefix then add(name, "file") end end
  for name in pairs(metadata.dirs) do if name:sub(1, #prefix) == prefix then add(name, "directory") end end
  local result = {}
  for name, kind in pairs(found) do result[#result + 1] = { name = name, type = kind } end
  table.sort(result, function(a, b) return a.name < b.name end)
  return result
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
  if not Common.authorized(cfg, sender, packet) then
    return { ok = false, error = "access denied", auth_rejected = true }
  end
  local op = packet.op
  if op == "hello" then return { ok = true, master_id = os.getComputerID(), raid = "RAID0", nodes = #activeNodes() } end
  local path = packet.path == "" and "" or Common.safePath(packet.path)
  if op ~= "list" and op ~= "capacity" and not path then return { ok = false, error = "invalid path" } end

  if op == "write" then
    if type(packet.data) ~= "string" or path == "" then return { ok = false, error = "invalid write" } end
    if isDirectory(path) then return { ok = false, error = "path is a directory" } end
    local result, err = locks:with("file:" .. path, function()
      local parentDirs, parentErr = ensureParents(path)
      if not parentDirs then error(parentErr, 0) end
      local entry, writeErr = stripeWrite(packet.data)
      if not entry then error(writeErr, 0) end
      local old = metadata.files[path]
      entry.created = old and (old.created or old.updated) or entry.updated
      commitParents(parentDirs)
      metadata.files[path] = entry
      save()
      if old then for _, chunk in ipairs(old.chunks or {}) do nodeCall(chunk.node, "delete", { key = chunk.key }) end end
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
    if path == "" then return { ok = false, error = "cannot delete root" } end
    local prefix, remove = path .. "/", {}
    for name, entry in pairs(metadata.files) do if name == path or name:sub(1,#prefix)==prefix then remove[#remove+1]={path=name,entry=entry} end end
    for _, item in ipairs(remove) do
      metadata.files[item.path] = nil
      for _, chunk in ipairs(item.entry.chunks or {}) do nodeCall(chunk.node, "delete", { key = chunk.key }) end
    end
    for name in pairs(metadata.dirs) do if name == path or name:sub(1,#prefix)==prefix then metadata.dirs[name]=nil end end
    save()
    return { ok = true }
  elseif op == "list" then
    local entries, err = listDirectory(path)
    if not entries then return { ok = false, error = err } end
    return { ok = true, entries = entries }
  elseif op == "exists" then
    return { ok = true, exists = pathExists(path) }
  elseif op == "isDir" then
    return { ok = true, is_dir = pathExists(path) and isDirectory(path) }
  elseif op == "mkdir" then
    if path == "" then return { ok = true } end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then
      local chain = {}
      while parent and parent ~= "" do table.insert(chain, 1, parent); parent = parent:match("^(.*)/[^/]+$") end
      for _, dir in ipairs(chain) do
        if metadata.files[dir] then return { ok = false, error = "parent is a file" } end
        metadata.dirs[dir] = true
      end
    end
    if metadata.files[path] then return { ok = false, error = "path is a file" } end
    metadata.dirs[path] = true; save()
    return { ok = true }
  elseif op == "stat" then
    if path == "" then return { ok = true, stat = { type = "directory", size = 0 } } end
    local entry = metadata.files[path]
    if entry then
      return {
        ok = true,
        stat = {
          type = "file",
          size = entry.size,
          created = entry.created or entry.updated,
          updated = entry.updated
        }
      }
    end
    if pathExists(path) and isDirectory(path) then return { ok = true, stat = { type = "directory", size = 0 } } end
    return { ok = false, error = "file not found" }
  elseif op == "move" then
    local dest = Common.safePath(packet.dest)
    if not dest or dest == "" or path == "" or path == dest or pathExists(dest) then return { ok = false, error = "invalid or existing destination" } end
    if dest:sub(1,#path+1)==path.."/" then return { ok = false, error = "cannot move directory into itself" } end
    if not pathExists(path) then return { ok = false, error = "source not found" } end
    local parentDirs, parentErr = ensureParents(dest)
    if not parentDirs then return { ok = false, error = parentErr } end
    if metadata.files[path] then metadata.files[dest]=metadata.files[path]; metadata.files[path]=nil
    else
      local prefix, destPrefix = path.."/", dest.."/"
      local movedFiles, movedDirs = {}, {}
      for name,entry in pairs(metadata.files) do if name:sub(1,#prefix)==prefix then movedFiles[#movedFiles+1]={name=name,entry=entry} end end
      for name in pairs(metadata.dirs) do if name==path or name:sub(1,#prefix)==prefix then movedDirs[#movedDirs+1]=name end end
      metadata.dirs[dest]=true
      for _,v in ipairs(movedFiles) do metadata.files[destPrefix..v.name:sub(#prefix+1)]=v.entry; metadata.files[v.name]=nil end
      for _,v in ipairs(movedDirs) do metadata.dirs[destPrefix..v:sub(#prefix+1)]=true; metadata.dirs[v]=nil end
    end
    commitParents(parentDirs)
    save(); return { ok = true }
  elseif op == "copy" then
    local dest = Common.safePath(packet.dest)
    if not dest or dest == "" or path == "" or pathExists(dest) then return { ok = false, error = "invalid or existing destination" } end
    if not pathExists(path) then return { ok = false, error = "source not found" } end
    if dest:sub(1, #path + 1) == path .. "/" then
      return { ok = false, error = "cannot copy a directory into itself" }
    end
    local parentDirs, parentErr = ensureParents(dest)
    if not parentDirs then return { ok = false, error = parentErr } end
    if metadata.files[path] then
      local data, readErr = stripeRead(metadata.files[path]); if not data then return { ok=false,error=readErr } end
      local entry, writeErr = stripeWrite(data); if not entry then return { ok=false,error=writeErr } end
      metadata.files[dest]=entry
    else
      local prefix,destPrefix=path.."/",dest.."/"
      local dirs,copies,staged={}, {}, {}
      for name in pairs(metadata.dirs) do
        if name:sub(1,#prefix)==prefix then dirs[#dirs+1]=name end
      end
      for name,entry in pairs(metadata.files) do
        if name:sub(1,#prefix)==prefix then copies[#copies+1]={name=name,entry=entry} end
      end

      for _,item in ipairs(copies) do
        local data,readErr=stripeRead(item.entry)
        if not data then
          for _,entry in ipairs(staged) do
            for _,chunk in ipairs(entry.chunks or {}) do
              nodeCall(chunk.node, "delete", { key = chunk.key })
            end
          end
          return {ok=false,error=readErr}
        end

        local entry,writeErr=stripeWrite(data)
        if not entry then
          for _,stagedEntry in ipairs(staged) do
            for _,chunk in ipairs(stagedEntry.chunks or {}) do
              nodeCall(chunk.node, "delete", { key = chunk.key })
            end
          end
          return {ok=false,error=writeErr}
        end

        staged[#staged+1] = {
          path = destPrefix .. item.name:sub(#prefix+1),
          entry = entry
        }
      end

      commitParents(parentDirs)
      metadata.dirs[dest] = true
      for _,name in ipairs(dirs) do
        metadata.dirs[destPrefix..name:sub(#prefix+1)]=true
      end
      for _,item in ipairs(staged) do
        metadata.files[item.path] = item.entry
      end
    end
    commitParents(parentDirs)
    save(); return { ok = true }
  elseif op == "capacity" then
    local capacity, free = 0, 0
    local onlineNodes, disks, complete = 0, 0, true
    local registeredNodes = 0
    local now = os.epoch("utc")

    for _, node in pairs(metadata.nodes) do
      if type(node) == "table" then
        registeredNodes = registeredNodes + 1
        local lastSeen = tonumber(node.last_seen) or 0

        if lastSeen > 0 and now >= lastSeen
          and now - lastSeen <= NODE_STATS_TTL then
          onlineNodes = onlineNodes + 1
          disks = disks + (tonumber(node.disks) or 0)

          if node.stats_complete == true then
            local nodeCapacity = tonumber(node.capacity) or 0
            local nodeFree = tonumber(node.free) or 0

            if nodeCapacity >= 0 and nodeFree >= 0
              and nodeCapacity < math.huge and nodeFree < math.huge then
              capacity = capacity + nodeCapacity
              free = free + math.min(nodeFree, nodeCapacity)
            else
              complete = false
            end
          else
            complete = false
          end
        end
      end
    end

    if onlineNodes < registeredNodes then complete = false end
    free = math.min(free, capacity)
    local used = math.max(0, capacity - free)
    local usedPercent = capacity > 0 and (used / capacity) * 100 or 0

    return {
      ok = true,
      available = onlineNodes > 0 and complete,
      complete = complete and onlineNodes > 0,
      capacity = capacity,
      free = free,
      used = used,
      used_percent = usedPercent,
      online_nodes = onlineNodes,
      registered_nodes = registeredNodes,
      disks = disks
    }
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
        if response.auth_rejected == true then
          rednet.send(item.sender, response, cfg.protocol .. "-reply")
        else
          local signed, signError = pcall(Common.signPacket, cfg, response, cfg.protocol)
          if signed then
            rednet.send(item.sender, response, cfg.protocol .. "-reply")
          else
            printError("CC-RAID: could not sign client response: " .. tostring(signError))
          end
        end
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

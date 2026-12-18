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
local cfg = Common.loadConfig()
if cfg.role ~= "node" then error("config role must be node", 0) end
Common.openRednet()

local nodeId = os.getComputerID()

local function getMounts()
  local mounts = {}
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.getType(name) == "drive" then
      local drive = peripheral.wrap(name)
      if drive and drive.isDiskPresent() and drive.hasData() then
        local path = drive.getMountPath()
        if path and fs.exists(path) and fs.isDir(path) then
          mounts[#mounts + 1] = { name = name, path = path, id = drive.getDiskID() }
        end
      end
    end
  end
  return mounts
end

local function authorized(sender, packet)
  local valid = Common.verifyPacket(cfg, sender, packet, Common.NODE_PROTOCOL)
  if not valid then return false end
  local security = cfg.security or { mode = "off" }
  if security.mode == "allowlist" then
    return tonumber(cfg.master_id) == sender
  end
  return security.mode == "off" or security.mode == "token"
end

local function validSpace(value)
  return type(value) == "number"
    and value >= 0
    and value == value
    and value < math.huge
end

local function diskStats()
  local capacity, free = 0, 0
  local complete = true

  for _, mount in ipairs(getMounts()) do
    local capacityOk, diskCapacity = pcall(fs.getCapacity, mount.path)
    local freeOk, diskFree = pcall(fs.getFreeSpace, mount.path)

    if capacityOk and freeOk and validSpace(diskCapacity) and validSpace(diskFree) then
      capacity = capacity + diskCapacity
      free = free + math.min(diskFree, diskCapacity)
    else
      complete = false
    end
  end

  return capacity, free, complete
end

local mountSequence = 0
local function chooseMount()
  local mounts = getMounts()
  if #mounts == 0 then return nil end
  mountSequence = mountSequence + 1
  local index = ((mountSequence - 1) % #mounts) + 1
  return mounts[index]
end

local function validKey(key)
  return type(key) == "string" and key:match("^[%w_%-]+$") ~= nil
end

local function handle(packet)
  if type(packet) ~= "table" or type(packet.op) ~= "string" then return { ok = false, error = "bad packet" } end
  if packet.op == "hello" then
    local mounts = getMounts()
    local capacity, free, statsComplete = diskStats()
    return {
      ok = #mounts > 0,
      node_id = nodeId,
      disks = #mounts,
      capacity = capacity,
      free = free,
      stats_complete = statsComplete,
      computer_id = os.getComputerID()
    }
  elseif packet.op == "put" then
    if not validKey(packet.key) or type(packet.data) ~= "string" then return { ok = false, error = "invalid chunk" } end
    local mount = chooseMount()
    if not mount then return { ok = false, error = "no mounted data disk" } end
    local dir = fs.combine(mount.path, ".ccraid")
    if not fs.exists(dir) then fs.makeDir(dir) end
    local target = fs.combine(dir, packet.key .. ".bin")
    local temp = target .. ".tmp"
    local h = fs.open(temp, "wb")
    if not h then return { ok = false, error = "disk is not writable" } end
    h.write(packet.data)
    h.close()
    if fs.exists(target) then fs.delete(target) end
    fs.move(temp, target)
    return { ok = true, disk = mount.id, node_id = nodeId }
  elseif packet.op == "get" then
    if not validKey(packet.key) then return { ok = false, error = "invalid key" } end
    for _, mount in ipairs(getMounts()) do
      local path = fs.combine(fs.combine(mount.path, ".ccraid"), packet.key .. ".bin")
      if fs.exists(path) and not fs.isDir(path) then
        local h = fs.open(path, "rb")
        if not h then return { ok = false, error = "cannot read chunk" } end
        local data = h.readAll()
        h.close()
        return { ok = true, data = data }
      end
    end
    return { ok = false, error = "chunk not found" }
  elseif packet.op == "delete" then
    if not validKey(packet.key) then return { ok = false, error = "invalid key" } end
    for _, mount in ipairs(getMounts()) do
      local path = fs.combine(fs.combine(mount.path, ".ccraid"), packet.key .. ".bin")
      if fs.exists(path) then fs.delete(path) end
    end
    return { ok = true }
  elseif packet.op == "status" then
    local capacity, free, statsComplete = diskStats()
    return {
      ok = true,
      node_id = nodeId,
      disks = #getMounts(),
      capacity = capacity,
      free = free,
      stats_complete = statsComplete
    }
  end
  return { ok = false, error = "unknown operation" }
end

local announceSequence = 0
local function announce()
  while true do
    announceSequence = announceSequence + 1
    local packet = {
      op = "hello",
      node_id = nodeId,
      request_id = table.concat({
        tostring(nodeId), "hello", tostring(os.epoch("utc")),
        tostring(announceSequence)
      }, ":")
    }
    Common.signPacket(cfg, packet, Common.NODE_PROTOCOL)
    rednet.broadcast(packet, Common.NODE_PROTOCOL)
    sleep(5)
  end
end

local function listen()
  while true do
    local sender, packet = rednet.receive(Common.NODE_PROTOCOL)
    if type(packet) == "table" and packet.node_id == nodeId and authorized(sender, packet) then
      local ok, response = pcall(handle, packet)
      if not ok then response = { ok = false, error = tostring(response) } end
      response.request_id = packet.request_id
      Common.signPacket(cfg, response, Common.NODE_PROTOCOL)
      rednet.send(sender, response, Common.NODE_PROTOCOL .. "-reply")
    end
  end
end

print("CC-RAID storage node " .. tostring(nodeId))
print("Mounted data disks: " .. tostring(#getMounts()))
parallel.waitForAll(announce, listen)

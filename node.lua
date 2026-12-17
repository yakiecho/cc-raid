local Common = dofile("lib/common.lua")
local cfg = Common.loadConfig()
if cfg.role ~= "node" then error("config role must be node", 0) end
Common.openRednet()

local nodeId = cfg.node_id or os.getComputerID()
local root = ".ccraid"
if not fs.exists(root) then fs.makeDir(root) end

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

local function chooseMount()
  local mounts = getMounts()
  if #mounts == 0 then return nil end
  local idx = (os.clock() * 1000 % #mounts) + 1
  return mounts[math.floor(idx)]
end

local function handle(packet)
  if type(packet) ~= "table" or type(packet.op) ~= "string" then return { ok = false, error = "bad packet" } end
  if packet.op == "hello" then
    local mounts = getMounts()
    return { ok = #mounts > 0, node_id = nodeId, disks = #mounts, computer_id = os.getComputerID() }
  end

  if packet.op == "put" then
    if type(packet.key) ~= "string" or type(packet.data) ~= "string" then return { ok = false, error = "invalid chunk" } end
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
    if type(packet.key) ~= "string" then return { ok = false, error = "invalid key" } end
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
    for _, mount in ipairs(getMounts()) do
      local path = fs.combine(fs.combine(mount.path, ".ccraid"), tostring(packet.key) .. ".bin")
      if fs.exists(path) then fs.delete(path) end
    end
    return { ok = true }
  elseif packet.op == "status" then
    return { ok = true, node_id = nodeId, disks = #getMounts() }
  end
  return { ok = false, error = "unknown operation" }
end

print("CC-RAID storage node " .. tostring(nodeId))
while true do
  local sender, packet = rednet.receive(Common.NODE_PROTOCOL)
  if type(packet) == "table" and packet.node_id == nodeId and Common.authorized(cfg, sender, packet) then
    local response = handle(packet)
    response.request_id = packet.request_id
    rednet.send(sender, response, Common.NODE_PROTOCOL .. "-reply")
  end
end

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
      if drive then
        local presentOk, present = pcall(drive.isDiskPresent)
        local dataOk, hasData = pcall(drive.hasData)
        if presentOk and present and dataOk and hasData then
          local pathOk, path = pcall(drive.getMountPath)
          local idOk, diskId = pcall(drive.getDiskID)
          -- Keep a present data disk in the report even when its mount path
          -- cannot currently be accessed. diskStats will count it as failed
          -- instead of silently omitting it from the array.
          mounts[#mounts + 1] = {
            name = name,
            path = pathOk and type(path) == "string" and path ~= "" and path or nil,
            id = idOk and diskId or nil
          }
        end
      end
    end
  end
  return mounts
end

-- Every data disk receives a persistent, hidden marker in the node's private
-- .ccraid directory. The marker is created on first mount and read back.
-- A disk is counted as verified only when its marker and capacity are readable.
local function verifyMount(mount, testWrite)
  local ok, result = pcall(function()
    local dir = fs.combine(mount.path, ".ccraid")
    local markerPath = fs.combine(dir, ".mount-check")
    local identity = tostring(mount.id or mount.name)
    local expected = table.concat({
      "CC-RAID-MOUNT",
      "1",
      tostring(nodeId),
      identity
    }, "\n") .. "\n"

    if not fs.exists(dir) then fs.makeDir(dir) end
    if not fs.exists(dir) or not fs.isDir(dir) then
      error("cannot access the private .ccraid directory", 0)
    end

    local current
    if fs.exists(markerPath) then
      local handle = fs.open(markerPath, "rb")
      if handle then
        current = handle.readAll()
        handle.close()
      end
    end

    -- Create or repair only CC-RAID's own marker. User files are untouched.
    if testWrite or current ~= expected then
      local handle = fs.open(markerPath, "wb")
      if not handle then error("disk is not writable", 0) end
      handle.write(expected)
      handle.close()
    end

    local handle = fs.open(markerPath, "rb")
    if not handle then error("mount marker cannot be read back", 0) end
    local actual = handle.readAll()
    handle.close()
    if actual ~= expected then
      error("mount marker read-back does not match", 0)
    end
    return true
  end)

  if not ok then return false, tostring(result) end
  return result == true
end

local function authorized(sender, packet)
  local valid = Common.verifyPacket(cfg, sender, packet, Common.NODE_PROTOCOL)
  if not valid then return false end

  local security = cfg.security or { mode = "off" }
  if security.mode == "off" then return true end

  -- In every authenticated mode, storage commands are accepted only from
  -- the configured Master. Sharing the packet secret with a Client must not
  -- let that Client send put/get/delete directly to a Storage Node.
  return tonumber(cfg.master_id) ~= nil
    and tonumber(cfg.master_id) > 0
    and tonumber(cfg.master_id) == sender
end

local function validSpace(value)
  return type(value) == "number"
    and value >= 0
    and value == value
    and value < math.huge
end

local function diskStats()
  local mounts = getMounts()
  local capacity, free = 0, 0
  local verifiedDisks = 0

  for _, mount in ipairs(mounts) do
    -- Rewrite and read back the marker during each node health report. This
    -- catches disks which have become read-only after the initial mount.
    local markerOk = verifyMount(mount, true)
    local capacityOk, diskCapacity = pcall(fs.getCapacity, mount.path)
    local freeOk, diskFree = pcall(fs.getFreeSpace, mount.path)
    local statsOk = capacityOk and freeOk
      and validSpace(diskCapacity) and validSpace(diskFree)

    if statsOk then
      capacity = capacity + diskCapacity
      free = free + math.min(diskFree, diskCapacity)
    end

    if markerOk and statsOk then
      verifiedDisks = verifiedDisks + 1
    end
  end

  local complete = #mounts > 0 and verifiedDisks == #mounts
  return capacity, free, complete, #mounts, verifiedDisks
end

local mountSequence = 0
local function chooseMount()
  local available = {}
  for _, mount in ipairs(getMounts()) do
    if verifyMount(mount, false) then
      available[#available + 1] = mount
    end
  end
  if #available == 0 then return nil end
  mountSequence = mountSequence + 1
  local index = ((mountSequence - 1) % #available) + 1
  return available[index]
end

local function validKey(key)
  return type(key) == "string" and key:match("^[%w_%-]+$") ~= nil
end

local function handle(packet)
  if type(packet) ~= "table" or type(packet.op) ~= "string" then return { ok = false, error = "bad packet" } end
  if packet.op == "hello" then
    local capacity, free, statsComplete, disks, verifiedDisks = diskStats()
    return {
      ok = disks > 0,
      node_id = nodeId,
      disks = disks,
      verified_disks = verifiedDisks,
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
    local capacity, free, statsComplete, disks, verifiedDisks = diskStats()
    return {
      ok = true,
      node_id = nodeId,
      disks = disks,
      verified_disks = verifiedDisks,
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

local _, _, initialComplete, initialDisks, initialVerified = diskStats()
print("CC-RAID storage node " .. tostring(nodeId))
print("Mounted data disks: " .. tostring(initialDisks))
print("Verified data disks: " .. tostring(initialVerified) .. "/" .. tostring(initialDisks))
if not initialComplete then
  print("Warning: one or more disks failed the CC-RAID mount check.")
end
parallel.waitForAll(announce, listen)

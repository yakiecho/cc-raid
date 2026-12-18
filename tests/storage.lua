local function fail(message)
  error("CC-RAID storage test: " .. tostring(message), 0)
end

local function expect(condition, message)
  if not condition then fail(message) end
end

local function bootstrapPaths()
  local cached = rawget(_G, "__ccraid_paths")
  if type(cached) == "table" then return cached end

  local candidates = { "/usr/lib/ccraid", "usr/lib/ccraid", "" }
  for _, root in ipairs(candidates) do
    local path = root == "" and "lib/path.lua" or fs.combine(root, "lib/path.lua")
    if fs.exists(path) then
      local paths = dofile(path)
      paths.setRoot(root)
      rawset(_G, "__ccraid_paths", paths)
      return paths
    end
  end

  fail("lib/path.lua not found")
end

local Paths = bootstrapPaths()
local Storage = Paths.load("lib/storage.lua")

-- Pure checks for current, stale and incomplete storage-node reports.
local function testAvailabilityAggregation()
  local now = 100000
  local allOnline = Storage.aggregate({
    [10] = {
      last_seen = now - 1000,
      disks = 1,
      verified_disks = 1,
      capacity = 1000,
      free = 400,
      stats_complete = true
    },
    [11] = {
      last_seen = now - 2000,
      disks = 2,
      verified_disks = 2,
      capacity = 3000,
      free = 1500,
      stats_complete = true
    }
  }, now, 15000)

  expect(allOnline.available and allOnline.complete,
    "all online nodes were not reported as available")
  expect(allOnline.capacity == 4000, "aggregate capacity is incorrect")
  expect(allOnline.free == 1900, "aggregate free space is incorrect")
  expect(allOnline.used == 2100, "aggregate used space is incorrect")
  expect(math.abs(allOnline.used_percent - 52.5) < 0.001,
    "aggregate occupancy percentage is incorrect")
  expect(allOnline.online_nodes == 2 and allOnline.registered_nodes == 2,
    "aggregate node counts are incorrect")
  expect(allOnline.disks == 3, "aggregate disk count is incorrect")
  expect(allOnline.verified_disks == 3 and allOnline.unverified_disks == 0,
    "aggregate verified disk count is incorrect")

  local oneOffline = Storage.aggregate({
    [10] = {
      last_seen = now - 1000,
      disks = 1,
      verified_disks = 1,
      capacity = 1000,
      free = 400,
      stats_complete = true
    },
    [11] = {
      last_seen = now - 16000,
      disks = 2,
      verified_disks = 2,
      capacity = 3000,
      free = 1500,
      stats_complete = true
    }
  }, now, 15000)

  expect(not oneOffline.available and not oneOffline.complete,
    "a stale node was incorrectly reported as available")
  expect(oneOffline.online_nodes == 1 and oneOffline.registered_nodes == 2,
    "offline node counts are incorrect")

  local incomplete = Storage.aggregate({
    [10] = {
      last_seen = now - 1000,
      disks = 1,
      verified_disks = 0,
      capacity = 1000,
      free = 400,
      stats_complete = false
    }
  }, now, 15000)
  expect(not incomplete.available,
    "a node with invalid disk statistics was reported as available")
  expect(incomplete.verified_disks == 0 and incomplete.unverified_disks == 1,
    "unverified disk totals are incorrect")

  local noneOnline = Storage.aggregate({}, now, 15000)
  expect(not noneOnline.available and noneOnline.capacity == 0,
    "empty storage was reported as available")
end

testAvailabilityAggregation()
print("Storage availability unit checks passed.")

-- This integration test writes a bounded amount of temporary data and
-- removes it afterwards. It deliberately keeps a free-space reserve.
local MAX_FILL_BYTES = 512 * 1024
local RESERVE_BYTES = 256 * 1024
local MAX_FILE_BYTES = 64 * 1024
local STATS_REFRESH_TIMEOUT = 25
local FREE_SPACE_TOLERANCE = 8192

local Common = Paths.load("lib/common.lua")
local config = Common.loadConfig()
if config.role ~= "client" then
  fail('run this test on a client computer (config.role = "client")')
end

local Client = Paths.load("client.lua")
local raid = Client.new()
local connected, connectionError = raid:status()
expect(connected, "Master is unavailable: " .. tostring(connectionError))

local function readAvailableStats(label)
  local stats, err = raid:storage()
  expect(stats ~= nil, label .. ": cannot read storage statistics: " .. tostring(err))
  expect(stats.verified_disks == stats.disks and stats.unverified_disks == 0,
    label .. ": only " .. tostring(stats.verified_disks) .. "/"
      .. tostring(stats.disks) .. " mounted disks passed the marker check")
  expect(stats.available and stats.complete,
    label .. ": not all registered storage nodes are available")
  expect(stats.capacity > 0, label .. ": RAID capacity is zero")
  expect(stats.free >= 0 and stats.free <= stats.capacity,
    label .. ": free space is outside valid bounds")
  expect(stats.online_nodes > 0
    and stats.online_nodes == stats.registered_nodes,
    label .. ": storage node availability check failed")
  expect(stats.verified_disks == stats.disks and stats.unverified_disks == 0,
    label .. ": one or more physical RAID disks failed the mount marker check")
  return stats
end

local function waitForStats(predicate, label)
  for _ = 1, STATS_REFRESH_TIMEOUT do
    local stats = raid:storage()
    if stats and stats.available and stats.complete and predicate(stats) then
      return stats
    end
    sleep(1)
  end
  fail(label .. ": storage statistics did not refresh in time")
end

local before = readAvailableStats("initial check")
local configuredChunk = tonumber(config.chunk_size) or 16384
local stripeNodes = math.max(1, math.min(before.online_nodes, 4))
local fileSize = math.min(MAX_FILE_BYTES,
  math.max(4096, configuredChunk) * stripeNodes)
local writable = math.max(0, before.free - RESERVE_BYTES)
local fillBytes = math.min(MAX_FILL_BYTES, writable)

expect(fillBytes >= 4096,
  "not enough free space for a safe test; keep at least "
    .. tostring(RESERVE_BYTES) .. " bytes reserved")
fileSize = math.min(fileSize, fillBytes)

local id = table.concat({
  tostring(os.getComputerID()),
  tostring(os.epoch and os.epoch("utc") or math.floor(os.clock() * 1000)),
  tostring(math.random(100000, 999999))
}, "-")
local base = ".ccraid-storage-test-" .. id
local created = false
local writtenFiles = {}
local cleanupError

local function cleanup()
  if not created then return end

  local callOk, response, requestError = pcall(raid.delete, raid, base)
  if not callOk then
    cleanupError = tostring(response)
    return
  end
  if not response then
    cleanupError = tostring(requestError or "Master rejected temporary directory deletion")
    return
  end

  local exists, existsError = raid:exists(base)
  if exists or existsError then
    cleanupError = "temporary test directory remains: " .. tostring(existsError)
  end
end

local function runFillTest()
  local exists, existsError = raid:exists(base)
  expect(exists == false and existsError == nil,
    "temporary path already exists or cannot be checked: " .. tostring(existsError))

  local made, makeError = raid:mkdir(base)
  expect(made ~= nil, "cannot create temporary directory: " .. tostring(makeError))
  created = true

  local totalWritten = 0
  local fileIndex = 0
  local lastData, lastPath

  while totalWritten < fillBytes do
    fileIndex = fileIndex + 1
    local currentSize = math.min(fileSize, fillBytes - totalWritten)
    local byte = string.char(65 + ((fileIndex - 1) % 26))
    local data = string.rep(byte, currentSize)
    local path = base .. "/fill-" .. string.format("%04d", fileIndex) .. ".bin"

    local response, writeError = raid:write(path, data)
    expect(response ~= nil,
      "write failed after " .. tostring(totalWritten) .. " bytes: " .. tostring(writeError))

    totalWritten = totalWritten + currentSize
    writtenFiles[#writtenFiles + 1] = path
    lastData, lastPath = data, path
  end

  expect(#writtenFiles > 0, "no test files were written")

  local firstData, readError = raid:read(writtenFiles[1])
  expect(firstData ~= nil, "cannot read first test file: " .. tostring(readError))
  expect(#firstData == math.min(fileSize, fillBytes),
    "read-back size does not match the written data")

  local lastRead, lastReadError = raid:read(lastPath)
  expect(lastRead == lastData,
    "last test file did not survive a read-back: " .. tostring(lastReadError))

  local entries, listError = raid:list(base)
  expect(entries ~= nil, "cannot list temporary directory: " .. tostring(listError))
  expect(#entries == #writtenFiles, "temporary directory listing is incomplete")

  local afterFill = waitForStats(function(stats)
    return stats.used > before.used
      and stats.free < before.free
      and stats.used_percent >= before.used_percent
  end, "filled storage check")

  print("Temporary data written: " .. tostring(totalWritten) .. " bytes")
  print("RAID used: " .. tostring(afterFill.used) .. " / "
    .. tostring(afterFill.capacity) .. " bytes")
  print("RAID occupancy: " .. string.format("%.2f%%", afterFill.used_percent))
  print("Available nodes: " .. tostring(afterFill.online_nodes)
    .. "/" .. tostring(afterFill.registered_nodes))
  print("Verified disks: " .. tostring(afterFill.verified_disks)
    .. "/" .. tostring(afterFill.disks))

  return totalWritten
end

local ok, result = pcall(runFillTest)
cleanup()

if not ok then
  if cleanupError then
    fail(tostring(result) .. "; cleanup also failed: " .. cleanupError)
  end
  fail(result)
end

expect(not cleanupError, "cleanup failed: " .. tostring(cleanupError))

local restored = waitForStats(function(stats)
  return stats.free >= before.free - FREE_SPACE_TOLERANCE
    and stats.used <= before.used + FREE_SPACE_TOLERANCE
end, "post-cleanup storage check")

print("Storage fill test passed.")
print("Temporary data removed: " .. tostring(result) .. " bytes")
print("Free space restored: " .. tostring(restored.free) .. " bytes")
print("Storage availability: OK")

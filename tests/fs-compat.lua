local function fail(message)
  error("CC-RAID fs compatibility: " .. message, 0)
end

local function expect(condition, message)
  if not condition then fail(message) end
end

local function contains(items, value)
  for _, item in ipairs(items) do
    if item == value then return true end
  end
  return false
end

local config
do
  local h = fs.open("/usr/lib/ccraid/config.lua", "r")
  if not h then
    h = fs.open("config.lua", "r")
  end
  if not h then fail("config.lua not found") end
  local source = h.readAll()
  h.close()
  local chunk, err = load(source, "@config.lua", "t", {})
  if not chunk then fail("cannot parse config.lua: " .. tostring(err)) end
  local ok, value = pcall(chunk)
  if not ok or type(value) ~= "table" then fail("invalid config.lua") end
  config = value
end

local mountpoint = (config.filesystem and config.filesystem.mountpoint) or "/raid"
mountpoint = mountpoint:gsub("\\", "/"):gsub("/+", "/"):gsub("/+$", "")
local mountRelative = mountpoint:gsub("^/+", "")
local firstMountPart = mountRelative:match("^[^/]+")
local mountParent = mountRelative:match("^(.*)/[^/]+$")

print("Testing CC-RAID filesystem at " .. mountpoint)

-- fs.combine must follow native path semantics at the mount boundary.
-- Leaving the RAID root with ".." is directory navigation; direct raw paths
-- which cross the mount boundary must still be rejected.
if config.filesystem.mode ~= "strict" then
  local expectedMountParent = mountParent or ""
  expect(fs.combine(mountRelative, "..") == expectedMountParent,
    "fs.combine cannot resolve the parent of the RAID mount")
  expect(fs.combine(mountRelative, "temporary", "..") == mountRelative,
    "fs.combine mishandled traversal within the mount")

  local rawTraversalOk = pcall(fs.exists, mountpoint .. "/../outside")
  expect(not rawTraversalOk, "a raw path escaped the RAID mount")

  local oldDirectory = shell.dir()
  shell.setDir(mountpoint)
  local cdOk = shell.run("cd", "..")
  expect(cdOk ~= false, "cd .. failed at the RAID mount root")
  expect(shell.dir() == fs.combine(expectedMountParent, ""),
    "cd .. did not move to the parent of the RAID mount")
  shell.setDir(oldDirectory)
end
if mountParent and mountParent ~= "" and config.filesystem.mode ~= "strict" then
  expect(fs.combine(mountParent, "temporary", "..") == mountParent,
    "fs.combine mishandled parent traversal before the mountpoint")
end

-- The virtual mount must be visible from the local root.
expect(fs.exists(mountpoint), "mountpoint does not exist")
expect(fs.isDir(mountpoint), "mountpoint is not a directory")
expect(contains(fs.list("/"), firstMountPart), "mountpoint is missing from fs.list('/')")
expect(fs.isDriveRoot(mountpoint), "mountpoint is not reported as a drive root")
expect(fs.getDrive(mountpoint) == "raid", "getDrive returned the wrong mount name")

local parent = ""
for segment in mountRelative:gmatch("[^/]+") do
  local nextPath = parent == "" and segment or parent .. "/" .. segment
  if nextPath ~= mountRelative then
    expect(fs.exists(nextPath), "virtual mount parent is missing: " .. nextPath)
    expect(fs.isDir(nextPath), "virtual mount parent is not a directory: " .. nextPath)
  end
  expect(contains(fs.list(parent == "" and "/" or parent), segment),
    "virtual mount path is not listed: " .. nextPath)
  parent = nextPath
end

local id = tostring(os.getComputerID()) .. "-" .. tostring(os.epoch and os.epoch("utc") or os.clock())
local base = mountpoint .. "/.ccraid-fs-compat-" .. id
local file = base .. "/sample.txt"
local binaryFile = base .. "/bytes.bin"
local copied = base .. "/deep/copy.txt"
local moved = base .. "/moved/final.txt"
local missing = base .. "/missing.txt"

expect(not fs.exists(base), "temporary test directory already exists")
fs.makeDir(base)
expect(fs.isDir(base), "makeDir did not create the RAID directory")

-- Text-mode writes must stringify numbers, and normal reads must work.
local h, err = fs.open(file, "w")
if not h then fail("cannot create RAID file: " .. tostring(err)) end
h.write(123)
h.writeLine("alpha")
h.close()

h, err = fs.open(file, "r")
if not h then fail("cannot reopen RAID file: " .. tostring(err)) end
expect(h.read(3) == "123", "read(count) returned wrong data")
expect(h.readLine() == "alpha", "readLine returned wrong data")
expect(h.readAll() == "", "readAll at EOF did not return an empty string")
h.close()

-- r+ and seek must preserve and overwrite the requested bytes.
h, err = fs.open(file, "r+")
if not h then fail("r+ open failed: " .. tostring(err)) end
expect(h.seek("set", 0) == 0, "seek(set) returned wrong offset")
h.write("ABC")
expect(h.seek("set", 0) == 0, "second seek(set) returned wrong offset")
expect(h.read(3) == "ABC", "r+ did not overwrite the beginning of the file")
h.close()

-- Binary writes use numeric byte values, not their text representation.
h, err = fs.open(binaryFile, "wb")
if not h then fail("binary open failed: " .. tostring(err)) end
h.write(65)
h.write("B")
h.close()

h, err = fs.open(binaryFile, "rb")
if not h then fail("binary reopen failed: " .. tostring(err)) end
expect(h.read() == 65 and h.read() == 66, "binary byte read/write failed")
expect(h.read() == nil, "binary read did not return EOF")
h.close()

local attributes = fs.attributes(file)
expect(attributes.isDir == false, "file attributes report a directory")
expect(attributes.size == 9, "file size is incorrect")
expect(attributes.modification == attributes.modified, "attributes.modification alias is missing")
expect(fs.getSize(file) == 9, "getSize returned the wrong size")
expect(fs.getDrive(file) == "raid", "getDrive failed for a RAID file")
expect(fs.isDriveRoot(file) == false, "a file was reported as a drive root")

-- find must support exact paths, missing paths, and wildcard segments.
expect(#fs.find(file) == 1, "find(exact) did not find the file")
expect(#fs.find(missing) == 0, "find(missing) should return an empty list")
expect(#fs.find(base .. "/*.txt") == 1, "find(wildcard) did not find the text file")

-- Completion returns the untyped suffix, like the stock CC:Tweaked API.
local completions = fs.complete("sam", base, true, false)
expect(contains(completions, "ple.txt"), "complete did not return the expected suffix")

-- copy/move must create missing destination parents.
fs.copy(file, copied)
expect(fs.exists(copied), "copy to a nested RAID directory failed")
fs.move(copied, moved)
expect(not fs.exists(copied) and fs.exists(moved), "move to a nested RAID directory failed")

-- Local paths must still use the computer's native filesystem.
local localSource = ".ccraid-fs-local-" .. id .. ".txt"
local localCopy = localSource .. ".copy"
h, err = fs.open(localSource, "w")
if not h then fail("cannot create local test file: " .. tostring(err)) end
h.write(456)
h.close()
expect(fs.getDrive(localSource) ~= "raid", "local file was routed to RAID")
fs.copy(localSource, base .. "/from-local.txt")
expect(fs.exists(base .. "/from-local.txt"), "copy from local storage to RAID failed")
fs.copy(base .. "/from-local.txt", localCopy)
expect(fs.exists(localCopy), "copy from RAID to local storage failed")

local localHandle = fs.open(localCopy, "r")
expect(localHandle.readAll() == "456", "local copy contents are wrong")
localHandle.close()

-- Missing remote paths follow the native API's non-throwing query semantics.
expect(fs.exists(missing) == false, "exists(missing) should return false")
expect(fs.isDir(missing) == false, "isDir(missing) should return false")
expect(fs.getDrive(missing) == nil, "getDrive(missing) should return nil")
expect(fs.isDriveRoot(missing) == false, "isDriveRoot(missing) should return false")

fs.delete(base)
fs.delete(localSource)
fs.delete(localCopy)

expect(not fs.exists(base), "test directory cleanup failed")
expect(not fs.exists(localSource) and not fs.exists(localCopy), "local test cleanup failed")

print("CC-RAID fs compatibility checks passed.")

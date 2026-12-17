local Client = dofile("client.lua")
local cfg = dofile("lib/common.lua").loadConfig()
local client = Client.new({ master_id = cfg.master_id, timeout = cfg.request_timeout or 30 })
local native = {}
for key, value in pairs(fs) do native[key] = value end
local PREFIX = (cfg.filesystem and cfg.filesystem.mountpoint) or "/raid"
PREFIX = PREFIX:gsub("\\", "/"):gsub("/+", "/")
if PREFIX:sub(1, 1) ~= "/" then PREFIX = "/" .. PREFIX end
if #PREFIX > 1 then PREFIX = PREFIX:gsub("/+$", "") end
if PREFIX == "/" then error("RAID mountpoint cannot be root", 0) end
local PREFIX_REL = PREFIX:gsub("^/", "")
local PREFIX_PARTS = {}
for part in PREFIX_REL:gmatch("[^/]+") do PREFIX_PARTS[#PREFIX_PARTS + 1] = part end
local INVALID = {}
local STRICT = cfg.filesystem and cfg.filesystem.mode == "strict"

local function remote(path)
  if type(path) ~= "string" then return nil end
  path = path:gsub("\\", "/")
  local parts, enteredMount, hadDot = {}, false, false
  for part in path:gmatch("[^/]+") do
    if part == "." then
      hadDot = true
    elseif part == ".." then
      hadDot = true
      if enteredMount and #parts == #PREFIX_PARTS then return INVALID end
      if #parts > 0 then parts[#parts] = nil end
    else
      parts[#parts + 1] = part
      if #parts >= #PREFIX_PARTS and table.concat(parts, "/", 1, #PREFIX_PARTS) == PREFIX_REL then
        enteredMount = true
      end
    end
  end
  local normalized = "/" .. table.concat(parts, "/")
  local isRemote = normalized == PREFIX or normalized:sub(1, #PREFIX + 1) == PREFIX .. "/"
  if STRICT and isRemote and hadDot then return INVALID end
  if not isRemote then return nil end
  if normalized == PREFIX then return "" end
  return normalized:sub(#PREFIX + 2)
end

local function rejectInvalid(target)
  if target == INVALID then error("path escapes RAID mount", 3) end
end

local function check(ok, err)
  if not ok then error(err or "RAID filesystem operation failed", 3) end
  return ok
end

local function openRemote(path, mode)
  mode = mode or "r"
  local writing = mode:find("w", 1, true) or mode:find("a", 1, true) or mode:find("+", 1, true)
  local binary = mode:sub(-1) == "b"
  local data = ""
  if mode:find("a", 1, true) or mode:find("r", 1, true) or mode:find("+", 1, true) then
    local exists = client:exists(path)
    if exists then
      local result, err = client:read(path)
      if not result then return nil, err end
      data = result
    elseif mode:find("r", 1, true) then
      return nil
    end
  end
  if mode:find("w", 1, true) then data = "" end
  local position = mode:find("a", 1, true) and (#data + 1) or 1
  local dirty, closed = (mode:find("w", 1, true) ~= nil or mode:find("a", 1, true) ~= nil), false

  local handle = {}
  function handle.read(count)
    if closed then error("attempt to use a closed file", 2) end
    if count == nil then
      if position > #data then return nil end
      local byte = data:byte(position)
      position = position + 1
      if binary then return byte end
      return string.char(byte)
    end
    if count < 0 then error("count must be non-negative", 2) end
    if position > #data then return nil end
    local value = data:sub(position, position + count - 1)
    position = position + #value
    return value
  end
  function handle.readAll()
    if closed then error("attempt to use a closed file", 2) end
    local value = data:sub(position)
    position = #data + 1
    return value
  end
  function handle.readLine(withTrailing)
    if closed then error("attempt to use a closed file", 2) end
    if position > #data then return nil end
    local ending = data:find("\n", position, true)
    local value
    if ending then
      local last = withTrailing and ending or ending - 1
      value = data:sub(position, last)
      position = ending + 1
    else
      value = data:sub(position)
      position = #data + 1
    end
    if not withTrailing and value:sub(-1) == "\r" then value = value:sub(1, -2) end
    return value
  end
  local function append(value)
    if closed then error("attempt to use a closed file", 2) end
    if not writing then error("attempt to write to a file opened for reading", 2) end
    if type(value) == "number" then value = string.char(value) end
    if type(value) ~= "string" then error("bad argument #1 (string expected)", 2) end
    data = data:sub(1, position - 1) .. value .. data:sub(position + #value)
    position = position + #value
    dirty = true
  end
  function handle.write(value) append(value) end
  function handle.writeLine(value) append(tostring(value) .. "\n") end
  function handle.flush()
    if closed then error("attempt to use a closed file", 2) end
    if writing and dirty then
      check(client:write(path, data))
      dirty = false
    end
  end
  function handle.close()
    if closed then return end
    if writing and dirty then handle.flush() end
    closed = true
  end
  return handle
end

local proxy = {}
setmetatable(proxy, { __index = native })

function proxy.open(path, mode)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.open(path, mode) end
  if target == "" then return nil, "is a directory" end
  return openRemote(target, mode)
end
function proxy.exists(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.exists(path) end
  if target == "" then return true end
  local value, err = client:exists(target)
  if err then return false end
  return value
end
function proxy.isDir(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.isDir(path) end
  if target == "" then return true end
  local value, err = client:isDir(target)
  if err then return false end
  return value
end
function proxy.list(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.list(path) end
  local entries, err = client:list(target)
  check(entries, err)
  local names = {}
  for _, item in ipairs(entries) do names[#names + 1] = item.name end
  return names
end
function proxy.makeDir(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.makeDir(path) end
  check(client:mkdir(target))
end
function proxy.delete(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.delete(path) end
  check(client:delete(target))
end
function proxy.move(path, dest)
  local source, target = remote(path), remote(dest)
  rejectInvalid(source); rejectInvalid(target)
  if source == nil and target == nil then return native.move(path, dest) end
  if source == nil or target == nil then error("cannot move files between local and RAID filesystems", 2) end
  check(client:move(source, target))
end
function proxy.copy(path, dest)
  local source, target = remote(path), remote(dest)
  rejectInvalid(source); rejectInvalid(target)
  if source == nil and target == nil then return native.copy(path, dest) end
  if source == nil or target == nil then error("cannot copy files between local and RAID filesystems", 2) end
  check(client:copy(source, target))
end
function proxy.getSize(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.getSize(path) end
  local stat, err = client:stat(target)
  check(stat, err)
  return stat.size or 0
end
function proxy.getDrive(path)
  local target = remote(path)
  rejectInvalid(target)
  if target ~= nil then return "raid" end
  return native.getDrive(path)
end
function proxy.isReadOnly(path)
  local target = remote(path)
  rejectInvalid(target)
  if target ~= nil then return false end
  return native.isReadOnly(path)
end
function proxy.getFreeSpace(path)
  local target = remote(path)
  rejectInvalid(target)
  if target ~= nil then
    local _, free = client:capacity()
    if type(free) ~= "number" then return 0 end
    return free
  end
  return native.getFreeSpace(path)
end
function proxy.getCapacity(path)
  local target = remote(path)
  rejectInvalid(target)
  if target ~= nil then
    local capacity = client:capacity()
    return capacity or 0
  end
  return native.getCapacity(path)
end
function proxy.isDriveRoot(path)
  local target = remote(path)
  rejectInvalid(target)
  if target ~= nil then return target == "" end
  return native.isDriveRoot(path)
end
function proxy.attributes(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then return native.attributes(path) end
  local stat, err = client:stat(target)
  check(stat, err)
  return {
    isDir = stat.type == "directory",
    size = stat.size or 0,
    isReadOnly = false,
    created = stat.updated or 0,
    modified = stat.updated or 0,
  }
end
function proxy.find(pattern)
  local target = remote(pattern)
  rejectInvalid(target)
  if target == nil then return native.find(pattern) end
  local directory, mask = target:match("^(.*)/([^/]*)$")
  if directory == nil then directory, mask = "", target end
  local function toLuaPattern(value)
    local escaped = value:gsub("([%^%$%(%)%%%.%[%]%+%-])", "%%%1")
    return "^" .. escaped:gsub("%*", ".*"):gsub("%?", ".") .. "$"
  end
  local matcher = toLuaPattern(mask)
  local results = {}
  local function walk(dir)
    local entries, err = client:list(dir)
    check(entries, err)
    for _, item in ipairs(entries) do
      if item.name:match(matcher) then
        local child = dir == "" and item.name or dir .. "/" .. item.name
        results[#results + 1] = PREFIX .. "/" .. child
        if item.type == "directory" then walk(child) end
      end
    end
  end
  walk(directory)
  return results
end


function proxy.complete(path, location, options, includeDirs)
  local includeFiles, includeDirectories, includeHidden = true, true, true
  if type(options) == "table" then
    includeFiles = options.include_files ~= false
    includeDirectories = options.include_dirs ~= false
    includeHidden = options.include_hidden ~= false
  else
    includeFiles = options ~= false
    includeDirectories = includeDirs ~= false
  end
  local absolute = path:sub(1, 1) == "/" and path or native.combine(location or "", path)
  local target = remote(absolute)
  rejectInvalid(target)
  if target == nil then return native.complete(path, location, options, includeDirs) end
  local directory, partial = target:match("^(.*)/([^/]*)$")
  if directory == nil then directory, partial = "", target end
  local entries, err = client:list(directory)
  check(entries, err)
  local results = {}
  local showHidden = includeHidden or partial:sub(1, 1) == "."
  for _, item in ipairs(entries) do
    if item.name:sub(1, #partial) == partial and (showHidden or item.name:sub(1, 1) ~= ".") then
      if item.type == "directory" then
        if includeDirectories then results[#results + 1] = item.name end
        results[#results + 1] = item.name .. "/"
      elseif includeFiles then
        results[#results + 1] = item.name
      end
    end
  end
  return results
end


return {
  wrap = function() return proxy end,
  client = client,
}

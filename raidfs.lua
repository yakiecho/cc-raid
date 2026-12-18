local Paths = rawget(_G, "__ccraid_paths")
if type(Paths) ~= "table" then
  local pathFile = fs.exists("lib/path.lua") and "lib/path.lua" or "/usr/lib/ccraid/lib/path.lua"
  if not fs.exists(pathFile) then error("CC-RAID path helper not found", 0) end
  Paths = dofile(pathFile)
  Paths.setRoot(Paths.root())
  rawset(_G, "__ccraid_paths", Paths)
end

local Client = Paths.load("client.lua")
local cfg = Paths.load("lib/common.lua").loadConfig()
local client = Client.new({
  master_id = cfg.master_id,
  timeout = cfg.request_timeout or 30
})

local native = {}
for key, value in pairs(fs) do native[key] = value end

local PREFIX = (cfg.filesystem and cfg.filesystem.mountpoint) or "/raid"
PREFIX = PREFIX:gsub("\\", "/"):gsub("/+", "/")
if PREFIX:sub(1, 1) ~= "/" then PREFIX = "/" .. PREFIX end
if #PREFIX > 1 then PREFIX = PREFIX:gsub("/+$", "") end
if PREFIX == "/" then error("RAID mountpoint cannot be root", 0) end

local PREFIX_REL = PREFIX:gsub("^/", "")
local PREFIX_PARTS = {}
for part in PREFIX_REL:gmatch("[^/]+") do
  PREFIX_PARTS[#PREFIX_PARTS + 1] = part
end

local INVALID = {}
local STRICT = cfg.filesystem and cfg.filesystem.mode == "strict"

local function split(path)
  local result = {}
  for part in path:gmatch("[^/]+") do
    result[#result + 1] = part
  end
  return result
end

local function startsWithMount(parts)
  if #parts < #PREFIX_PARTS then return false end
  for i = 1, #PREFIX_PARTS do
    if parts[i] ~= PREFIX_PARTS[i] then return false end
  end
  return true
end

local function remote(path)
  if type(path) ~= "string" then return nil end
  path = path:gsub("\\", "/")

  local parts, hadDot = {}, false
  for part in path:gmatch("[^/]+") do
    if part == "." then
      hadDot = true
    elseif part == ".." then
      hadDot = true
      if startsWithMount(parts) and #parts == #PREFIX_PARTS then
        return INVALID
      end
      if #parts > 0 then parts[#parts] = nil end
    else
      parts[#parts + 1] = part
    end
  end

  local normalized = "/" .. table.concat(parts, "/")
  local isRemote = normalized == PREFIX
    or normalized:sub(1, #PREFIX + 1) == PREFIX .. "/"

  if STRICT and isRemote and hadDot then return INVALID end
  if not isRemote then return nil end
  if normalized == PREFIX then return "" end
  return normalized:sub(#PREFIX + 2)
end

local function rejectInvalid(target)
  if target == INVALID then error("path escapes RAID mount", 3) end
end

local function aliasMatch(path)
  if type(path) ~= "string" then return nil end
  path = path:gsub("\\", "/"):gsub("/+", "/")
  while path:sub(1, 2) == "./" do path = path:sub(3) end
  path = path:gsub("^/+", "")

  local parts = split(path)
  if #parts == 0 then return nil end

  local matched = math.min(#parts, #PREFIX_PARTS)
  for i = 1, matched do
    if parts[i] ~= PREFIX_PARTS[i] then return nil end
  end

  local suffix = {}
  for i = matched + 1, #parts do suffix[#suffix + 1] = parts[i] end
  return matched, table.concat(suffix, "/")
end

local function combineMountAlias(args, index, matched, remainder)
  local parts = {}
  for i = 1, matched do parts[#parts + 1] = PREFIX_PARTS[i] end

  local suffix = remainder or ""
  for i = index + 1, #args do
    if type(args[i]) ~= "string" then return nil end
    suffix = suffix .. "/" .. args[i]:gsub("\\", "/")
  end

  for segment in suffix:gmatch("[^/]+") do
    if segment == "." then
      if STRICT then error("dot segments are disabled in strict RAID mode", 3) end
    elseif segment == ".." then
      if STRICT then error("dot segments are disabled in strict RAID mode", 3) end
      -- fs.combine is a lexical normalizer. The mount root behaves like any
      -- other directory here: ".." moves to its parent, including outside
      -- the mountpoint. Direct filesystem calls still validate raw paths in
      -- remote(), so this does not expose RAID paths beyond the mount.
      if #parts > 0 then parts[#parts] = nil end
    else
      parts[#parts + 1] = segment
    end
  end

  return native.combine(table.concat(parts, "/"))
end

local function mountChild(path)
  if type(path) ~= "string" then return nil end
  local normalized = native.combine(path):gsub("^/+", "")
  local parts = split(normalized)
  if #parts >= #PREFIX_PARTS then return nil end
  for i = 1, #parts do
    if parts[i] ~= PREFIX_PARTS[i] then return nil end
  end
  return PREFIX_PARTS[#parts + 1]
end

local lastReportedError
local lastReportedAt = -math.huge

local function isClientOnline()
  local online = client:status()
  return online == true
end

local function reportFilesystemError(operation, message)
  -- A missing startup reply or a later transport timeout permanently marks
  -- this runtime offline. Never turn that state into terminal noise.
  if not isClientOnline() then return end

  message = tostring(message)
  local now = os.clock()
  local key = operation .. "\0" .. message

  -- Completion and directory probing can repeat the same failing request
  -- many times per second. Suppress only immediate duplicate messages.
  if key == lastReportedError and now - lastReportedAt < 1 then return end
  lastReportedError = key
  lastReportedAt = now

  local line = "CC-RAID " .. operation .. ": " .. message
  if type(printError) == "function" then
    printError(line)
  else
    print(line)
  end
end

local REMOTE_ERROR_PREFIX = "\0CCRAID_REMOTE_ERROR\0"

local function remoteFailure(message)
  error(REMOTE_ERROR_PREFIX .. tostring(message or "RAID filesystem operation failed"), 0)
end

local function check(value, err, level)
  if not value then remoteFailure(err) end
  return value
end

local function checkRemoteRoot()
  local entries, err = client:list("")
  if not entries then remoteFailure(err or "master unavailable") end
  return true
end

local function remoteExists(path)
  if path == "" then return checkRemoteRoot() end
  local exists, err = client:exists(path)
  if err then remoteFailure(err) end
  return exists
end

local function remoteIsDir(path)
  if path == "" then return checkRemoteRoot() end
  local isDir, err = client:isDir(path)
  if err then remoteFailure(err) end
  return isDir
end

local function getStat(path)
  local stat, err = client:stat(path)
  return check(stat, err, 3)
end

local function validMode(mode)
  if mode == nil then mode = "r" end
  if type(mode) ~= "string" then error("bad file mode", 3) end

  local binary = mode:sub(-1) == "b"
  local base = binary and mode:sub(1, -2) or mode
  if base ~= "r" and base ~= "w" and base ~= "a"
    and base ~= "r+" and base ~= "w+" then
    error("bad file mode", 3)
  end

  return base, binary
end

local function openRemote(path, mode)
  local baseMode, binary = validMode(mode)
  local readable = baseMode == "r" or baseMode == "r+" or baseMode == "w+"
  local writable = baseMode ~= "r"
  local truncate = baseMode == "w" or baseMode == "w+"
  local appendMode = baseMode == "a"

  local exists = remoteExists(path)
  if exists then
    local stat, statErr = client:stat(path)
    if not stat then remoteFailure(statErr or "cannot stat remote file") end
    if stat.type == "directory" then return nil, "is a directory" end
  elseif baseMode == "r" or baseMode == "r+" then
    return nil, "file not found"
  end

  if writable then
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and not remoteIsDir(parent) then
      return nil, "parent directory does not exist"
    end
  end

  local data = ""
  if exists and not truncate then
    local result, err = client:read(path)
    if result == nil then remoteFailure(err or "cannot read file") end
    data = result
  end

  local position = appendMode and (#data + 1) or 1
  local dirty = truncate or (appendMode and not exists)
  local closed = false

  local handle = {}

  local function ensureOpen()
    if closed then error("attempt to use a closed file", 3) end
  end

  local function ensureReadable()
    ensureOpen()
    if not readable then error("attempt to read a file opened for writing", 3) end
  end

  local function ensureWritable()
    ensureOpen()
    if not writable then error("attempt to write to a file opened for reading", 3) end
  end

  if readable then
    function handle.read(count)
      ensureReadable()

      if count == nil then
        if position > #data then return nil end
        local byte = data:byte(position)
        position = position + 1
        if binary then return byte end
        return string.char(byte)
      end

      if type(count) ~= "number" then
        error("count must be a number", 2)
      end
      if count < 0 then
        error("Cannot read a negative number of bytes", 2)
      end
      count = math.floor(count)
      if count == 0 then return "" end
      if position > #data then return nil end

      local value = data:sub(position, position + count - 1)
      position = position + #value
      return value
    end

    function handle.readAll()
      ensureReadable()
      local value = data:sub(position)
      position = #data + 1
      return value
    end

    function handle.readLine(withTrailing)
      ensureReadable()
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

      if not withTrailing and value:sub(-1) == "\r" then
        value = value:sub(1, -2)
      end
      return value
    end
  end

  if writable then
    local function append(value)
      ensureWritable()

      if type(value) == "number" then
        if binary then
          if value < 0 or value > 255 or value % 1 ~= 0 then
            error("byte must be an integer in range 0..255", 3)
          end
          value = string.char(value)
        else
          value = tostring(value)
        end
      elseif type(value) ~= "string" then
        error("bad argument #1 (string or number expected)", 3)
      end

      if appendMode then position = #data + 1 end
      if position > #data + 1 then
        data = data .. string.rep("\0", position - #data - 1)
      end

      data = data:sub(1, position - 1)
        .. value
        .. data:sub(position + #value)
      position = position + #value
      dirty = true
    end

    function handle.write(value)
      append(value)
    end

    function handle.writeLine(value)
      if type(value) ~= "string" then
        error("bad argument #1 (string expected)", 2)
      end
      append(value .. "\n")
    end

    function handle.flush()
      ensureOpen()
      if not dirty then return true end

      local result = table.pack(pcall(client.write, client, path, data))
      if not result[1] then
        local message = tostring(result[2])
        if not isClientOnline() then return nil end
        reportFilesystemError("write " .. path, message)
        return nil, message
      end

      if not result[2] then
        local message = tostring(result[3] or "remote write failed")
        if not isClientOnline() then return nil end
        reportFilesystemError("write " .. path, message)
        return nil, message
      end

      dirty = false
      return true
    end
  end

  function handle.seek(whence, offset)
    ensureOpen()

    if type(whence) == "number" then
      offset, whence = whence, "cur"
    end
    whence = whence or "cur"
    offset = offset or 0

    if type(offset) ~= "number" or offset % 1 ~= 0 then
      return nil, "offset must be an integer"
    end

    local base
    if whence == "set" then
      base = 0
    elseif whence == "cur" then
      base = position - 1
    elseif whence == "end" then
      base = #data
    else
      return nil, "invalid whence"
    end

    local nextPosition = base + offset
    if nextPosition < 0 then return nil, "position is before the start of the file" end
    position = nextPosition + 1
    return nextPosition
  end

  function handle.close()
    ensureOpen()
    if writable and dirty then
      local flushed, flushError = handle.flush()
      if not flushed then
        closed = true
        return nil, flushError
      end
    end
    closed = true
    return true
  end

  return handle
end

local proxy = {}
setmetatable(proxy, { __index = native })

function proxy.combine(path, ...)
  if type(path) ~= "string" then return native.combine(path, ...) end

  local args = { path }
  local count = select("#", ...)
  for i = 1, count do
    local part = select(i, ...)
    if type(part) ~= "string" then return native.combine(path, ...) end
    args[#args + 1] = part
  end

  for i, part in ipairs(args) do
    local matched, remainder = aliasMatch(part)
    if matched then
      local combined = combineMountAlias(args, i, matched, remainder)
      if combined ~= nil then return combined end
    end
  end

  local combined = native.combine(path, ...)
  if STRICT then
    local normalized = combined:gsub("^/+", "")
    local isRaidPath = normalized == PREFIX_REL
      or normalized:sub(1, #PREFIX_REL + 1) == PREFIX_REL .. "/"
    if isRaidPath then
      for _, value in ipairs(args) do
        for segment in value:gmatch("[^/\\]+") do
          if segment == "." or segment == ".." then
            error("dot segments are disabled in strict RAID mode", 3)
          end
        end
      end
    end
  end
  return combined
end

local function makeRemoteParents(path)
  local parent = path:match("^(.*)/[^/]+$")
  if parent and parent ~= "" then check(client:mkdir(parent)) end
end

local function makeLocalParents(path)
  local parent = native.getDir(path)
  if parent ~= "" and not native.exists(parent) then
    native.makeDir(parent)
  end
end

local function copyLocalToRemote(source, destination)
  if native.isDir(source) then
    check(client:mkdir(destination))
    for _, name in ipairs(native.list(source)) do
      copyLocalToRemote(
        native.combine(source, name),
        destination == "" and name or destination .. "/" .. name
      )
    end
  else
    local input = native.open(source, "rb")
    if not input then error("cannot read local source: " .. source, 3) end
    local data = input.readAll()
    input.close()
    makeRemoteParents(destination)
    check(client:write(destination, data))
  end
end

local function copyRemoteToLocal(source, destination)
  if remoteIsDir(source) then
    if not native.exists(destination) then native.makeDir(destination) end
    for _, item in ipairs(check(client:list(source))) do
      copyRemoteToLocal(
        source == "" and item.name or source .. "/" .. item.name,
        native.combine(destination, item.name)
      )
    end
  else
    local data, err = client:read(source)
    if data == nil then remoteFailure(err or "cannot read RAID source: " .. source) end
    makeLocalParents(destination)
    local output = native.open(destination, "wb")
    if not output then error("cannot write local destination: " .. destination, 3) end
    output.write(data)
    output.close()
  end
end

local function copyAcross(sourcePath, source, destPath, destination)
  local destinationExists
  if destination == nil then
    destinationExists = native.exists(destPath)
  else
    destinationExists = remoteExists(destination)
  end
  if destinationExists then error("destination already exists", 3) end

  if source == nil then
    if not native.exists(sourcePath) then error("source not found", 3) end
  elseif not remoteExists(source) then
    error("source not found", 3)
  end

  if source == nil then
    local ok, err = pcall(copyLocalToRemote, sourcePath, destination)
    if not ok then
      pcall(client.delete, client, destination)
      error(err, 0)
    end
  elseif destination == nil then
    local ok, err = pcall(copyRemoteToLocal, source, destPath)
    if not ok then
      if native.exists(destPath) then pcall(native.delete, destPath) end
      error(err, 0)
    end
  end
end

function proxy.open(path, mode)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then return nil, "is a directory" end
    return native.open(path, mode)
  end
  if target == "" then return nil, "is a directory" end
  return openRemote(target, mode)
end

function proxy.exists(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then return true end
    return native.exists(path)
  end
  return remoteExists(target)
end

function proxy.isDir(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then return true end
    return native.isDir(path)
  end
  return remoteIsDir(target)
end

function proxy.list(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    local child = mountChild(path)
    local names
    if native.exists(path) then
      names = native.list(path)
    elseif child then
      names = {}
    else
      return native.list(path)
    end

    if child then
      local found = false
      for _, name in ipairs(names) do
        if name == child then found = true; break end
      end
      if not found then names[#names + 1] = child end
      table.sort(names)
    end
    return names
  end

  local entries, err = client:list(target)
  check(entries, err)
  local names = {}
  for _, item in ipairs(entries) do
    names[#names + 1] = item.name
  end
  return names
end

function proxy.makeDir(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then return end
    return native.makeDir(path)
  end
  if target == "" then return end
  check(client:mkdir(target))
end

function proxy.delete(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then error("cannot delete a RAID mount parent", 2) end
    return native.delete(path)
  end
  if target == "" then error("cannot delete RAID mount root", 2) end
  check(client:delete(target))
end

function proxy.move(path, dest)
  local source, target = remote(path), remote(dest)
  rejectInvalid(source)
  rejectInvalid(target)

  if source == nil and target == nil then
    if mountChild(path) or mountChild(dest) then
      error("cannot move a RAID mount parent", 2)
    end
    return native.move(path, dest)
  end
  if mountChild(path) or mountChild(dest) then
    error("cannot move a RAID mount parent", 2)
  end
  if source == "" then error("cannot move the RAID mount root", 2) end
  if source ~= nil and target ~= nil then
    if target == "" then error("cannot move the RAID mount root", 2) end
    if source == target or target:sub(1, #source + 1) == source .. "/" then
      error("invalid move destination", 2)
    end
    check(client:move(source, target))
    return
  end

  if source == nil then
    copyAcross(path, nil, dest, target)
    native.delete(path)
  else
    copyAcross(path, source, dest, nil)
    check(client:delete(source))
  end
end

function proxy.copy(path, dest)
  local source, target = remote(path), remote(dest)
  rejectInvalid(source)
  rejectInvalid(target)

  if source == nil and target == nil then
    if mountChild(path) or mountChild(dest) then
      error("cannot copy a RAID mount parent", 2)
    end
    return native.copy(path, dest)
  end
  if mountChild(path) or mountChild(dest) then
    error("cannot copy a RAID mount parent", 2)
  end
  if source ~= nil and target ~= nil then
    if source == "" or target == "" then error("cannot copy the RAID mount root", 2) end
    if source == target or target:sub(1, #source + 1) == source .. "/" then
      error("invalid copy destination", 2)
    end
    check(client:copy(source, target))
    return
  end

  if source == nil then
    copyAcross(path, nil, dest, target)
  else
    copyAcross(path, source, dest, nil)
  end
end

function proxy.getSize(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then return 0 end
    return native.getSize(path)
  end
  local stat = getStat(target)
  return stat.size or 0
end

function proxy.getDrive(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then
      if native.exists(path) then return native.getDrive(path) end
      return native.getDrive("/")
    end
    return native.getDrive(path)
  end
  if target ~= "" and not remoteExists(target) then return end
  return "raid"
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
  if target == nil then
    if mountChild(path) then
      if native.exists(path) then return native.getFreeSpace(path) end
      return native.getFreeSpace("/")
    end
    return native.getFreeSpace(path)
  end
  local _, freeOrError = client:capacity()
  if type(freeOrError) ~= "number" then
    remoteFailure(freeOrError or "cannot determine RAID free space")
  end
  return freeOrError
end

function proxy.getCapacity(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) then
      if native.exists(path) then return native.getCapacity(path) end
      return native.getCapacity("/")
    end
    return native.getCapacity(path)
  end
  local capacity, capacityError = client:capacity()
  if type(capacity) ~= "number" then
    remoteFailure(capacityError or "cannot determine RAID capacity")
  end
  return capacity
end

function proxy.isDriveRoot(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) and not native.exists(path) then return false end
    return native.isDriveRoot(path)
  end
  if target == "" then return true end
  if not remoteExists(target) then return false end
  return false
end

function proxy.attributes(path)
  local target = remote(path)
  rejectInvalid(target)
  if target == nil then
    if mountChild(path) and not native.exists(path) then
      return {
        isDir = true,
        size = 0,
        isReadOnly = false,
        created = 0,
        modified = 0,
        modification = 0
      }
    end
    return native.attributes(path)
  end
  local stat = getStat(target)
  local modified = stat.updated or 0
  return {
    isDir = stat.type == "directory",
    size = stat.size or 0,
    isReadOnly = false,
    created = stat.created or modified,
    modified = modified,
    modification = modified
  }
end

local function luaPattern(mask)
  local escaped = mask:gsub("([%^%$%(%)%%%.%[%]%+%-])", "%%%1")
  return "^" .. escaped:gsub("%*", ".*"):gsub("%?", ".") .. "$"
end

function proxy.find(pattern)
  if type(pattern) ~= "string" then error("bad argument #1 (string expected)", 2) end

  pattern = proxy.combine(pattern)
  if pattern == ".." or pattern:sub(1, 3) == "../" then
    error("/" .. pattern .. ": Invalid Path", 2)
  end

  local parts = split(pattern)
  local results = {}

  local function walk(directory, index)
    local part = parts[index]
    if part == nil then
      if proxy.exists(directory) then
        results[#results + 1] = directory
      end
      return
    end

    if not part:find("[*?]") then
      local child = proxy.combine(directory, part)
      walk(child, index + 1)
      return
    end

    if not proxy.isDir(directory) then return end

    local ok, entries = pcall(proxy.list, directory)
    if not ok then return end

    local matcher = luaPattern(part)
    for _, name in ipairs(entries) do
      if name:match(matcher) then
        local child = proxy.combine(directory, name)
        walk(child, index + 1)
      end
    end
  end

  walk("", 1)
  return results
end

function proxy.complete(path, location, options, includeDirs)
  if type(path) ~= "string" then error("bad argument #1 (string expected)", 2) end
  if type(location) ~= "string" then error("bad argument #2 (string expected)", 2) end

  local includeFiles, includeDirectories, includeHidden
  if type(options) == "table" then
    for _, key in ipairs({ "include_files", "include_dirs", "include_hidden" }) do
      local value = options[key]
      if value ~= nil and type(value) ~= "boolean" then
        error("bad argument #3 (option '" .. key .. "' must be a boolean)", 2)
      end
    end
    includeFiles = options.include_files ~= false
    includeDirectories = options.include_dirs ~= false
    includeHidden = options.include_hidden ~= false
  else
    if options ~= nil and type(options) ~= "boolean" then
      error("bad argument #3 (boolean or table expected)", 2)
    end
    if includeDirs ~= nil and type(includeDirs) ~= "boolean" then
      error("bad argument #4 (boolean expected)", 2)
    end
    includeFiles = options ~= false
    includeDirectories = includeDirs ~= false
    includeHidden = true
  end

  local directory = location
  local start = 1
  local firstSlash = path:find("[/\\\\]", start)
  if firstSlash == 1 then
    directory = ""
    start = 2
  end

  local partial
  while partial == nil do
    local slash = path:find("[/\\\\]", start)
    if slash then
      local segment = path:sub(start, slash - 1)
      directory = proxy.combine(directory, segment)
      start = slash + 1
    else
      partial = path:sub(start)
    end
  end

  if not proxy.isDir(directory) then return {} end
  local entries = proxy.list(directory)

  -- The mount alias is rooted at the computer root, regardless of the
  -- current shell directory. Offer its first component while typing "raid".
  if not path:find("[/\\\\]") and directory == location then
    local first = PREFIX_PARTS[1]
    if first:sub(1, #partial) == partial then
      local found = false
      for _, name in ipairs(entries) do
        if name == first then found = true; break end
      end
      if not found then entries[#entries + 1] = first end
    end
  end

  local results = {}
  if path == "" and includeDirectories then
    results[#results + 1] = "."
  end
  if directory ~= "" and path == "" then
    results[#results + 1] = includeDirectories and ".." or "../"
  elseif path == "." then
    results[#results + 1] = includeDirectories and "." or "./"
  end

  local showHidden = includeHidden or partial:sub(1, 1) == "."
  for _, name in ipairs(entries) do
    if name:sub(1, #partial) == partial
      and (showHidden or name:sub(1, 1) ~= ".") then
      local remainder = name:sub(#partial + 1)
      local child = proxy.combine(directory, name)
      if proxy.isDir(child) then
        results[#results + 1] = remainder .. "/"
        if includeDirectories and #remainder > 0 then
          results[#results + 1] = remainder
        end
      elseif includeFiles and #remainder > 0 then
        results[#results + 1] = remainder
      end
    end
  end

  return results
end

-- Convert filesystem operation failures into visible diagnostics rather
-- than letting a remote access error escape through the CraftOS shell/BIOS.
-- The filesystem remains mounted; the failed operation returns a safe value.
local function fallbackOpen(message)
  if message == nil then return nil end
  return nil, tostring(message)
end
local function fallbackFalse(message)
  if message == nil then return false end
  return false, tostring(message)
end

local fallbacks = {
  open = fallbackOpen,
  list = function() return {} end,
  exists = fallbackFalse,
  isDir = fallbackFalse,
  getSize = function() return 0 end,
  getFreeSpace = function() return 0 end,
  getCapacity = function() return 0 end,
  getDrive = function() return nil end,
  isReadOnly = function() return false end,
  isDriveRoot = function() return false end,
  attributes = function() return nil end,
  find = function() return {} end,
  complete = function() return {} end,
  makeDir = fallbackFalse,
  delete = fallbackFalse,
  move = fallbackFalse,
  copy = fallbackFalse,
}

for name, original in pairs(proxy) do
  if type(original) == "function" then
    -- Copy loop variables into per-iteration locals. Otherwise every wrapper
    -- could capture the final method name/function in Lua's closure semantics.
    local methodName = name
    local originalFunction = original
    local fallbackFunction = fallbacks[methodName] or function() return nil end

    proxy[methodName] = function(...)
      local result = table.pack(pcall(originalFunction, ...))
      if not result[1] then
        local message = tostring(result[2])
        if message:sub(1, #REMOTE_ERROR_PREFIX) ~= REMOTE_ERROR_PREFIX then
          error(result[2], 0)
        end

        message = message:sub(#REMOTE_ERROR_PREFIX + 1)
        if not isClientOnline() then
          return fallbackFunction(nil, ...)
        end

        reportFilesystemError(methodName, message)
        return fallbackFunction(message, ...)
      end

      local first, second = result[2], result[3]
      if (first == nil or first == false)
        and type(second) == "string"
        and second:sub(1, #REMOTE_ERROR_PREFIX) == REMOTE_ERROR_PREFIX then
        local message = second:sub(#REMOTE_ERROR_PREFIX + 1)
        if not isClientOnline() then
          return fallbackFunction(nil, ...)
        end

        reportFilesystemError(methodName, message)
        return fallbackFunction(message, ...)
      end

      return table.unpack(result, 2, result.n)
    end
  end
end

return {
  wrap = function() return proxy end,
  client = client,
  storage = function() return client:storage() end,
  mountpoint = PREFIX
}

local function bootstrapPaths()
  local cached = rawget(_G, "__ccraid_paths")
  if type(cached) == "table" then return cached end

  local candidates = {}
  local running = shell and shell.getRunningProgram and shell.getRunningProgram()
  if type(running) == "string" and running ~= "" then
    candidates[#candidates + 1] = fs.getDir(running)
  end
  candidates[#candidates + 1] = "/usr/lib/ccraid"
  candidates[#candidates + 1] = "usr/lib/ccraid"
  candidates[#candidates + 1] = ""

  local seen = {}
  for _, root in ipairs(candidates) do
    if not seen[root] then
      seen[root] = true
      local path = root == "" and "lib/path.lua" or fs.combine(root, "lib/path.lua")
      if fs.exists(path) then
        local paths = dofile(path)
        paths.setRoot(root)
        rawset(_G, "__ccraid_paths", paths)
        return paths
      end
    end
  end

  error("CC-RAID path helper not found. Expected lib/path.lua beside the installation.", 0)
end

local Paths = bootstrapPaths()
local config

local M = {}
local METHODS = {
  "open", "list", "exists", "isDir", "combine", "getSize", "getFreeSpace",
  "getCapacity", "getDrive", "isReadOnly", "isDriveRoot",
  "attributes", "find", "complete", "makeDir", "delete", "move", "copy"
}

local native = _G.fs
if type(native) ~= "table" then error("unfs: global fs table is unavailable", 0) end

local registry = rawget(_G, "__ccraid_fs_hooks")
if type(registry) ~= "table" then
  registry = setmetatable({}, { __mode = "k" })
  rawset(_G, "__ccraid_fs_hooks", registry)
end

local marker = rawget(native, "__ccraid_hook")
local previous = registry[native]
if type(marker) == "table" and type(marker.manager) == "table"
  and marker.manager.status and marker.manager.status().installed then
  return marker.manager
end
if type(previous) == "table" and previous.status and previous.status().installed then
  return previous
end

local original = {}
local adapter
local raidDriver
local installed = false
local originalShellResolve
local wrappedShellResolve

local function loadSettings(options)
  options = options or {}
  local cfg = {}
  local ok, value = pcall(Paths.load, "config.lua")
  if ok and type(value) == "table" then cfg = value end

  local settings = type(cfg.filesystem) == "table" and cfg.filesystem or {}
  local enabled = settings.enabled ~= false
  if options.enabled ~= nil then enabled = options.enabled end

  return {
    enabled = enabled,
    mode = options.mode or settings.mode or "transparent",
    mountpoint = options.mountpoint or settings.mountpoint or "/raid"
  }
end

local function validate(settings)
  if settings.mode ~= "transparent" and settings.mode ~= "strict" and settings.mode ~= "disabled" then
    error("unfs: mode must be transparent, strict or disabled", 0)
  end
  if type(settings.mountpoint) ~= "string" or settings.mountpoint == "" then
    error("unfs: invalid mountpoint", 0)
  end

  settings.mountpoint = settings.mountpoint:gsub("\\", "/"):gsub("/+", "/")
  if settings.mountpoint:sub(1, 1) ~= "/" then
    settings.mountpoint = "/" .. settings.mountpoint
  end
  if #settings.mountpoint > 1 then
    settings.mountpoint = settings.mountpoint:gsub("/+$", "")
  end
  if settings.mountpoint == "/" then
    error("unfs: root cannot be used as mountpoint", 0)
  end

  for segment in settings.mountpoint:gmatch("[^/]+") do
    if segment == "." or segment == ".." then
      error("unfs: mountpoint cannot contain dot segments", 0)
    end
  end
end

function M.install(options)
  if installed then return M end

  config = loadSettings(options)
  validate(config)
  if not config.enabled or config.mode == "disabled" then
    return M
  end

  local loaded, RAIDFS = pcall(Paths.load, "raidfs.lua")
  if not loaded then
    local message = "CC-RAID: filesystem driver could not be loaded: " .. tostring(RAIDFS)
    if type(printError) == "function" then printError(message) else print(message) end
    return M
  end
  if type(RAIDFS) ~= "table" or type(RAIDFS.wrap) ~= "function" then
    local message = "CC-RAID: filesystem driver has an invalid interface."
    if type(printError) == "function" then printError(message) else print(message) end
    return M
  end

  local created, instance = pcall(RAIDFS.wrap)
  if not created then
    local message = "CC-RAID: filesystem mount failed: " .. tostring(instance)
    if type(printError) == "function" then printError(message) else print(message) end
    return M
  end
  adapter = instance
  raidDriver = RAIDFS

  -- Patch the existing API table in place. Programs holding fs references see the hook.
  for _, name in ipairs(METHODS) do
    if type(native[name]) == "function" then
      original[name] = native[name]
    end
  end

  for name in pairs(original) do
    if type(adapter[name]) == "function" then
      native[name] = adapter[name]
    end
  end

  -- Make the mount name a root-level alias even when the shell is in another
  -- working directory. CraftOS edit.lua calls shell.resolve before fs APIs.
  if type(shell) == "table" and type(shell.resolve) == "function" then
    originalShellResolve = shell.resolve
    local mountName = config.mountpoint:gsub("^/+", "")
    wrappedShellResolve = function(path, ...)
      if type(path) == "string" and path:sub(1, 1) ~= "/" then
        local normalized = path:gsub("\\", "/"):gsub("/+", "/")
        if normalized == mountName
          or normalized:sub(1, #mountName + 1) == mountName .. "/" then
          return "/" .. normalized
        end
      end
      return originalShellResolve(path, ...)
    end
    shell.resolve = wrappedShellResolve
  end

  installed = true
  return M
end

function M.uninstall()
  if not installed then return false end

  for name, fn in pairs(original) do
    native[name] = fn
  end

  if originalShellResolve and type(shell) == "table"
    and shell.resolve == wrappedShellResolve then
    shell.resolve = originalShellResolve
  end
  originalShellResolve = nil
  wrappedShellResolve = nil

  original = {}
  adapter = nil
  raidDriver = nil
  installed = false
  return true
end

function M.status()
  return {
    installed = installed,
    enabled = config and config.enabled or false,
    mode = config and config.mode or "disabled",
    mountpoint = config and config.mountpoint or "/raid",
    limitation = "Lua-level interception does not catch references saved before installation or isolated environments with another fs table."
  }
end

-- Return aggregate storage capacity and occupancy. This is a driver API,
-- not an additional command or a modification to CraftOS's global fs table.
function M.storage()
  if type(raidDriver) ~= "table" or type(raidDriver.storage) ~= "function" then
    return nil, "RAID filesystem driver is not installed"
  end
  return raidDriver.storage()
end

function M.native()
  if not installed then return native end
  local copy = {}
  for key, value in pairs(native) do
    if key ~= "__ccraid_hook" then copy[key] = value end
  end
  for key, fn in pairs(original) do copy[key] = fn end
  return copy
end

registry[native] = M
M.install()
rawset(native, "__ccraid_hook", { manager = M })
return M

local RAIDFS

local M = {}
local installed = false
local original = {}
local adapter
local config

local METHODS = {
  "open", "list", "exists", "isDir", "getSize", "getFreeSpace",
  "getCapacity", "getDrive", "isReadOnly", "isDriveRoot",
  "attributes", "find", "complete", "makeDir", "delete", "move", "copy"
}

local function loadSettings(options)
  options = options or {}
  local cfg = {}
  local ok, value = pcall(dofile, "config.lua")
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
  if settings.mountpoint:sub(1, 1) ~= "/" then settings.mountpoint = "/" .. settings.mountpoint end
  if #settings.mountpoint > 1 then settings.mountpoint = settings.mountpoint:gsub("/+$", "") end
  if settings.mountpoint == "/" then error("unfs: root cannot be used as mountpoint", 0) end
  for segment in settings.mountpoint:gmatch("[^/]+") do
    if segment == "." or segment == ".." then error("unfs: mountpoint cannot contain dot segments", 0) end
  end
end

function M.install(options)
  if installed then return M end
  config = loadSettings(options)
  validate(config)
  if not config.enabled or config.mode == "disabled" then return M end

  local native = _G.fs
  if type(native) ~= "table" then error("unfs: global fs table is unavailable", 0) end
  RAIDFS = dofile("raidfs.lua")
  adapter = RAIDFS.wrap()

  -- Keep the original fs table identity. Existing references to _G.fs remain valid.
  for _, name in ipairs(METHODS) do
    if type(native[name]) == "function" then original[name] = native[name] end
    if type(adapter[name]) == "function" then native[name] = adapter[name] end
  end

  installed = true
  return M
end

function M.uninstall()
  if not installed then return false end
  for name, fn in pairs(original) do _G.fs[name] = fn end
  original = {}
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

function M.native()
  if not installed then return _G.fs end
  local copy = {}
  for name, fn in pairs(original) do copy[name] = fn end
  return copy
end

M.install()
return M

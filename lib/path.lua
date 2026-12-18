local M = {}

local function join(root, path)
  if root == nil or root == "" or root == "." then return path end
  return fs.combine(root, path)
end

function M.setRoot(root)
  if type(root) ~= "string" then error("CC-RAID root must be a string", 2) end
  if root == "." then root = "" end
  rawset(_G, "__ccraid_root", root)
end

function M.root()
  local explicit = rawget(_G, "__ccraid_root")
  if explicit ~= nil then return explicit end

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
      if fs.exists(join(root, "lib/common.lua")) then return root end
    end
  end

  return candidates[1] or ""
end

function M.resolve(path)
  if type(path) ~= "string" or path == "" then
    error("CC-RAID path must be a non-empty string", 2)
  end

  local root = M.root()
  local candidate = join(root, path)
  if fs.exists(candidate) then return candidate end
  if fs.exists(path) then return path end
  return candidate
end

function M.load(path)
  return dofile(M.resolve(path))
end

return M

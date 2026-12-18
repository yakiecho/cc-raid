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

  error("CC-RAID path helper not found. Run setup.lua first.", 0)
end

local Paths = bootstrapPaths()
local Common = Paths.load("lib/common.lua")
local config = Common.loadConfig()
if config.role ~= "client" then
  error("admin.lua must run on a computer configured with role = client", 0)
end

local command, argument = ...
command = tostring(command or "help"):lower()

local function usage()
  print("CC-RAID administration")
  print("  admin.lua status")
  print("  admin.lua nodes")
  print("  admin.lua clients")
  print("  admin.lua access                   Show configured access lists")
  print("  admin.lua node <computer-id>       Refresh and verify a storage node")
  print("  admin.lua allow-client <id>        Add client to allowlist")
  print("  admin.lua deny-client <id>         Remove client access")
  print("  admin.lua allow-node <id>          Add storage node to allowlist")
  print("  admin.lua deny-node <id>           Deny a storage node")
  print("  admin.lua grant-admin <id>         Grant administrator access")
  print("  admin.lua revoke-admin <id>        Revoke administrator access")
  print("  admin.lua backup                   Back up master metadata")
  print("")
  print("ACL commands require security.mode = allowlist.")
  print("Administrator commands require token or allowlist security.")
end

local function computerId(value)
  local id = tonumber(value)
  if not id or id < 1 or id % 1 ~= 0 or id > 65535 then return nil end
  return id
end

local function bytes(value)
  value = tonumber(value) or 0
  local units = { "B", "KiB", "MiB", "GiB", "TiB" }
  local index = 1
  while value >= 1024 and index < #units do
    value = value / 1024
    index = index + 1
  end
  return string.format("%.2f %s", value, units[index])
end

local ok, err = pcall(function()
  if command == "help" or command == "--help" then
    usage()
    return
  end

  local Client = Paths.load("client.lua")
  local raid = Client.new()
  local connected, connectionError = raid:status()
  if not connected then
    error("Master unavailable: " .. tostring(connectionError), 0)
  end

  local function callAdmin(action, fields)
    local response, requestError = raid:admin(action, fields)
    if not response then
      error(tostring(requestError or "administration request failed"), 0)
    end
    return response
  end

  if command == "status" then
    local result = callAdmin("status")
    local s = result.storage or {}
    print("Master: " .. tostring(result.master_id))
    print("Security: " .. tostring(result.security_mode))
    print("Nodes: " .. tostring(result.known_nodes))
    print("Clients known / active: " .. tostring(result.known_clients)
      .. " / " .. tostring(result.active_clients))
    print("Storage: " .. (s.available and "AVAILABLE" or "INCOMPLETE"))
    print("Online nodes: " .. tostring(s.online_nodes) .. "/" .. tostring(s.registered_nodes))
    print("Verified disks: " .. tostring(s.verified_disks) .. "/" .. tostring(s.disks))
    print("Unverified disks: " .. tostring(s.unverified_disks))
    print("Capacity: " .. bytes(s.capacity))
    print("Used: " .. bytes(s.used))
    print("Free: " .. bytes(s.free))
    print("Occupancy: " .. string.format("%.2f%%", tonumber(s.used_percent) or 0))
  elseif command == "nodes" then
    local result = callAdmin("nodes")
    if #result.nodes == 0 then print("No storage nodes registered.") return end
    for _, node in ipairs(result.nodes) do
      print(string.format(
        "#%d  %s  disks %d/%d  capacity %s  free %s  last seen %ds ago",
        node.id,
        node.online and "ONLINE" or "OFFLINE",
        node.verified_disks or 0,
        node.disks or 0,
        bytes(node.capacity),
        bytes(node.free),
        math.floor((node.age_ms or 0) / 1000)
      ))
    end
  elseif command == "clients" then
    local result = callAdmin("clients")
    if #result.clients == 0 then print("No clients recorded yet.") return end
    for _, client in ipairs(result.clients) do
      print(string.format(
        "#%d  %s%s%s  requests %d  last op %s  last seen %ds ago",
        client.id,
        client.online and "ACTIVE" or "INACTIVE",
        client.allowed and "  ALLOWED" or "  DENIED",
        client.administrator and "  ADMIN" or "",
        client.requests or 0,
        client.last_operation or "unknown",
        math.floor((client.age_ms or 0) / 1000)
      ))
    end
  elseif command == "access" then
    local result = callAdmin("access")
    local function showList(label, values)
      print(label .. ":")
      if #values == 0 then print("  (empty)") return end
      print("  " .. table.concat(values, ", "))
    end
    print("Security: " .. tostring(result.security_mode))
    showList("Allowed clients", result.allowed_clients or {})
    showList("Allowed storage nodes", result.allowed_nodes or {})
    showList("Administrators", result.administrators or {})
  elseif command == "node" or command == "verify-node" then
    local id = computerId(argument)
    if not id then error("usage: admin.lua node <computer-id>", 0) end
    local result = callAdmin("node_refresh", { node_id = id })
    local node = result.node or {}
    print("Storage node #" .. tostring(id))
    print("Status: " .. (result.verified and "VERIFIED" or "INCOMPLETE"))
    print("Disks: " .. tostring(node.verified_disks or 0) .. "/" .. tostring(node.disks or 0))
    print("Capacity: " .. bytes(node.capacity))
    print("Free: " .. bytes(node.free))
    print("Stats complete: " .. tostring(node.stats_complete == true))
  elseif command == "allow-client" or command == "deny-client"
    or command == "allow-node" or command == "deny-node"
    or command == "grant-admin" or command == "revoke-admin" then
    local id = computerId(argument)
    if not id then error("usage: admin.lua " .. command .. " <computer-id>", 0) end
    local actions = {
      ["allow-client"] = "client_allow",
      ["deny-client"] = "client_deny",
      ["allow-node"] = "node_allow",
      ["deny-node"] = "node_deny",
      ["grant-admin"] = "admin_grant",
      ["revoke-admin"] = "admin_revoke"
    }
    local result = callAdmin("acl", {
      action = actions[command],
      target_id = id
    })
    print(result.message or "Access configuration updated.")
    print("Target computer: " .. tostring(result.target_id))
  elseif command == "backup" then
    local result = callAdmin("backup")
    print("Master metadata backup created: " .. tostring(result.path))
  else
    usage()
    error("unknown command: " .. command, 0)
  end
end)

if not ok then
  printError("CC-RAID admin: " .. tostring(err))
end

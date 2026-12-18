local M = {}

local function validSpace(value)
  return type(value) == "number"
    and value >= 0
    and value == value
    and value < math.huge
end

-- Aggregate only fresh node reports. Totals may contain the online subset
-- when the result is incomplete, so callers must check available/complete.
function M.aggregate(nodes, now, ttl)
  nodes = type(nodes) == "table" and nodes or {}
  now = tonumber(now) or 0
  ttl = tonumber(ttl) or 15000

  local capacity, free = 0, 0
  local onlineNodes, registeredNodes, disks, verifiedDisks = 0, 0, 0, 0
  local complete = true

  for _, node in pairs(nodes) do
    if type(node) == "table" then
      registeredNodes = registeredNodes + 1

      local lastSeen = tonumber(node.last_seen) or 0
      local isFresh = lastSeen > 0
        and now >= lastSeen
        and now - lastSeen <= ttl

      if isFresh then
        onlineNodes = onlineNodes + 1
        local nodeDisks = tonumber(node.disks) or 0
        local nodeVerified = tonumber(node.verified_disks)
        if nodeDisks >= 0 and nodeDisks < math.huge and nodeDisks % 1 == 0 then
          disks = disks + nodeDisks
          if nodeVerified and nodeVerified >= 0
            and nodeVerified <= nodeDisks
            and nodeVerified % 1 == 0 then
            verifiedDisks = verifiedDisks + nodeVerified
          else
            complete = false
          end
          if nodeVerified ~= nodeDisks then complete = false end
        else
          complete = false
        end

        if node.stats_complete == true
          and validSpace(node.capacity)
          and validSpace(node.free) then
          capacity = capacity + node.capacity
          free = free + math.min(node.free, node.capacity)
        else
          complete = false
        end
      end
    end
  end

  if onlineNodes < registeredNodes then complete = false end

  free = math.min(free, capacity)
  local used = math.max(0, capacity - free)
  local usedPercent = capacity > 0 and (used / capacity) * 100 or 0
  local available = onlineNodes > 0 and complete

  return {
    ok = true,
    available = available,
    complete = available,
    capacity = capacity,
    free = free,
    used = used,
    used_percent = usedPercent,
    online_nodes = onlineNodes,
    registered_nodes = registeredNodes,
    disks = disks,
    verified_disks = verifiedDisks,
    unverified_disks = math.max(0, disks - verifiedDisks)
  }
end

return M

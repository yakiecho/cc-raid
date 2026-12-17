local Locks = {}
Locks.__index = Locks

function Locks.new(timeout)
  return setmetatable({ states = {}, timeout = timeout or 0 }, Locks)
end

function Locks:acquire(key)
  local state = self.states[key]
  if not state then
    state = { nextTicket = 1, serving = 1, owner = nil }
    self.states[key] = state
  end

  local ticket = state.nextTicket
  state.nextTicket = ticket + 1
  local timer = self.timeout > 0 and os.startTimer(self.timeout) or nil

  while state.owner ~= nil or ticket ~= state.serving do
    local event, eventId
    if timer then
      event, eventId = os.pullEvent()
      if event == "timer" and eventId == timer then
        state.cancelled = state.cancelled or {}
        state.cancelled[ticket] = true
        while state.cancelled[state.serving] do
          state.cancelled[state.serving] = nil
          state.serving = state.serving + 1
        end
        os.queueEvent("ccraid_lock_changed", key)
        return nil, "lock timeout"
      end
    else
      os.pullEvent("ccraid_lock_changed")
    end
  end

  if timer then os.cancelTimer(timer) end
  state.owner = ticket
  return ticket
end

function Locks:release(key, ticket)
  local state = self.states[key]
  if not state or state.owner ~= ticket then
    error("invalid lock release for " .. tostring(key), 0)
  end
  state.owner = nil
  state.serving = state.serving + 1
  while state.cancelled and state.cancelled[state.serving] do
    state.cancelled[state.serving] = nil
    state.serving = state.serving + 1
  end
  os.queueEvent("ccraid_lock_changed", key)
end

function Locks:with(key, fn)
  local ticket, err = self:acquire(key)
  if not ticket then return nil, err end
  local result = table.pack(pcall(fn))
  self:release(key, ticket)
  if not result[1] then return nil, result[2] end
  return table.unpack(result, 2, result.n)
end

return Locks

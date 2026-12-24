-- Single source of truth for sender_id -> nickname resolution,
-- persistence (<dir>/names.v1), in-flight dedupe, timeout backoff, and TTL.
local M = {}

local function is_id(s)
  return type(s) == 'string' and #s == 64 and s:match('^[0-9a-f]+$') ~= nil
end

local function valid_nick(s)
  return type(s) == 'string' and #s >= 1 and #s <= 64 and not s:find('[\r\n%z]')
end

function M.new(opts)
  opts = opts or {}
  local clock = opts.clock or os.time
  local read_file = opts.read_file or (system and system.read_file)
  local write_file = opts.write_file or (system and system.write_file)
  local make_dir = opts.make_dir or (system and system.make_dir)
  local ttl = opts.ttl or 3600
  local timeout = opts.timeout or 15
  local max_inflight = opts.max_inflight or 8
  local max_entries = opts.max_entries or 4096

  local self = {
    entries = {},
    wanted = {},
    inflight = {},
    retries = {},
    backoff_until = {},
    _revision = 0,
    _dir = nil,
    _path = nil,
    _dirty = false,
  }

  function self:observe(id, now)
    if not is_id(id) then return end
    now = now or clock()
    local e = self.entries[id]
    if e and now - e.updated_at < ttl then return end
    if self.inflight[id] then return end
    self.wanted[id] = true
  end

  function self:resolve(id)
    local e = self.entries[id]
    return (e and e.nick) or id
  end

  function self:revision()
    return self._revision
  end

  function self:on_info(id, nick, now)
    if not is_id(id) or not valid_nick(nick) then return end
    now = math.floor(tonumber(now or clock()) or 0)
    self.wanted[id] = nil
    self.inflight[id] = nil
    self.retries[id] = nil
    self.backoff_until[id] = nil
    local prev = self.entries[id] and self.entries[id].nick
    self.entries[id] = { nick = nick, updated_at = now }
    if prev ~= nick then
      self._revision = self._revision + 1
    end
    self._dirty = true
  end

  function self:flush(now, send_fn)
    now = now or clock()
    local count = 0
    local timed_out = {}
    for id, sent_at in pairs(self.inflight) do
      if now - sent_at >= timeout then
        timed_out[#timed_out + 1] = id
      else
        count = count + 1
      end
    end
    for _, id in ipairs(timed_out) do
      self.inflight[id] = nil
      local r = (self.retries[id] or 0) + 1
      self.retries[id] = r
      self.backoff_until[id] = now + math.min(300, 5 * (2 ^ (r - 1)))
      self.wanted[id] = true
    end
    if count >= max_inflight or not send_fn then return end
    local ready = {}
    for id in pairs(self.wanted) do
      if now >= (self.backoff_until[id] or 0) then
        ready[#ready + 1] = id
      end
    end
    table.sort(ready)
    for _, id in ipairs(ready) do
      if count >= max_inflight then break end
      if send_fn(id) then
        self.wanted[id] = nil
        self.inflight[id] = now
        count = count + 1
      else
        break
      end
    end
  end

  function self:on_disconnect()
    for id in pairs(self.inflight) do
      self.wanted[id] = true
    end
    self.inflight = {}
    self.retries = {}
    self.backoff_until = {}
  end

  function self:bind(dir)
    if not dir or dir == self._dir then return end
    self._dir = dir
    self._path = dir .. '/names.v1'
    if not read_file then return end
    local data = read_file(self._path)
    if type(data) ~= 'string' or not data:match('^v1\n') then return end
    local changed = false
    for line in data:sub(4):gmatch('[^\n]+') do
      line = line:gsub('\r$', '')
      local id, ts_str, nick = line:match('^([0-9a-f]+) (%d+) (.+)$')
      local ts = ts_str and math.tointeger(tonumber(ts_str))
      if is_id(id) and ts and valid_nick(nick) then
        local cur = self.entries[id]
        if not cur or ts > cur.updated_at then
          if not cur or cur.nick ~= nick then changed = true end
          self.entries[id] = { nick = nick, updated_at = ts }
        end
      end
    end
    if changed then
      self._revision = self._revision + 1
    end
  end

  function self:save()
    if not self._dirty or not self._path or not write_file then return false end
    if make_dir and self._dir then
      pcall(make_dir, self._dir)
    end
    local items = {}
    for id, e in pairs(self.entries) do
      items[#items + 1] = { id = id, nick = e.nick, updated_at = e.updated_at }
    end
    if #items > max_entries then
      table.sort(items, function(a, b)
        if a.updated_at ~= b.updated_at then return a.updated_at > b.updated_at end
        return a.id < b.id
      end)
      while #items > max_entries do
        items[#items] = nil
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    local out = { 'v1\n' }
    for _, item in ipairs(items) do
      out[#out + 1] = ('%s %d %s\n'):format(item.id, math.floor(item.updated_at), item.nick)
    end
    local call_ok, write_ok = pcall(write_file, self._path, table.concat(out))
    if call_ok and write_ok then
      self._dirty = false
      return true
    end
    return false
  end

  function self:reset()
    self.entries = {}
    self.wanted = {}
    self.inflight = {}
    self.retries = {}
    self.backoff_until = {}
    self._dir = nil
    self._path = nil
    self._dirty = false
    self._revision = self._revision + 1
  end

  return self
end

return M

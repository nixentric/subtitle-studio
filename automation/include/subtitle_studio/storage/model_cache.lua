-- subtitle_studio.storage.model_cache
--
-- Model-discovery cache with expiration.
--
-- Discovery is expensive (Codex runs a whole app-server handshake) and racy
-- (a provider may be temporarily unreachable), so results are cached per
-- provider + executable + version with a TTL from settings. Verified
-- inference access is tracked separately: a model being *listed* is never
-- presented as *working*.

local hash = require("subtitle_studio.core.hash")
local json_store = require("subtitle_studio.storage.json_store")
local paths = require("subtitle_studio.core.paths")

local M = {}

local Cache = {}
Cache.__index = Cache

local SCHEMA_VERSION = 1

--- @param opts table {path=string|nil, ttl_ms=number|nil, limit=number|nil}
function M.new(opts)
  opts = opts or {}
  local store = json_store.new({
    path = opts.path or paths.model_cache_file(),
    version = SCHEMA_VERSION,
    default = function()
      return { providers = {}, tested = {} }
    end,
  })

  local data = store:load()
  if type(data.providers) ~= "table" then
    data.providers = {}
  end
  if type(data.tested) ~= "table" then
    data.tested = {}
  end

  return setmetatable({
    store = store,
    data = data,
    ttl_ms = opts.ttl_ms or (6 * 60 * 60 * 1000),
    limit = opts.limit or 32,
    dirty = false,
  }, Cache)
end

function Cache:key(provider_id, executable, version)
  return hash.short(hash.key({ provider_id or "", executable or "", version or "" }))
end

--- Read a cached listing.
-- @return models|nil, {cached=bool, age_ms=number, stale=bool}
function Cache:get(provider_id, executable, version)
  local key = self:key(provider_id, executable, version)
  local entry = self.data.providers[key]
  if type(entry) ~= "table" then
    return nil, { cached = false }
  end
  local now = os.time() * 1000
  local age = now - (entry.fetched_at_ms or 0)
  if age < 0 then
    age = 0
  end
  if self.ttl_ms > 0 and age > self.ttl_ms then
    return nil, { cached = false, stale = true, age_ms = age }
  end
  return entry.models, { cached = true, age_ms = age, stale = false }
end

--- Store a listing, evicting the oldest entries past the limit.
function Cache:put(provider_id, executable, version, models)
  local key = self:key(provider_id, executable, version)
  self.data.providers[key] = {
    provider = provider_id,
    executable = executable,
    version = version,
    fetched_at_ms = os.time() * 1000,
    models = models,
  }
  self.dirty = true
  self:evict()
  return true
end

function Cache:evict()
  local keys = {}
  for key in pairs(self.data.providers) do
    keys[#keys + 1] = key
  end
  if #keys <= self.limit then
    return
  end
  table.sort(keys, function(a, b)
    return (self.data.providers[a].fetched_at_ms or 0) < (self.data.providers[b].fetched_at_ms or 0)
  end)
  for i = 1, #keys - self.limit do
    self.data.providers[keys[i]] = nil
  end
end

--- Record that inference with this model actually worked.
function Cache:mark_tested(provider_id, model_id, ok, detail)
  local key = hash.short(hash.key({ provider_id or "", model_id or "" }))
  self.data.tested[key] = {
    provider = provider_id,
    model = model_id,
    ok = ok == true,
    detail = detail or "",
    tested_at_ms = os.time() * 1000,
  }
  self.dirty = true
end

--- True when inference with this model has been verified at least once.
function Cache:is_tested(provider_id, model_id)
  local key = hash.short(hash.key({ provider_id or "", model_id or "" }))
  local entry = self.data.tested[key]
  return entry ~= nil and entry.ok == true
end

function Cache:tested_detail(provider_id, model_id)
  local key = hash.short(hash.key({ provider_id or "", model_id or "" }))
  return self.data.tested[key]
end

function Cache:invalidate(provider_id)
  if provider_id == nil then
    self.data.providers = {}
  else
    for key, entry in pairs(self.data.providers) do
      if entry.provider == provider_id then
        self.data.providers[key] = nil
      end
    end
  end
  self.dirty = true
end

function Cache:clear()
  self.data.providers = {}
  self.data.tested = {}
  self.dirty = true
  return self:flush()
end

function Cache:flush()
  local ok, err = self.store:save(self.data)
  if ok then
    self.dirty = false
  end
  return ok, err
end

M.Cache = Cache

return M

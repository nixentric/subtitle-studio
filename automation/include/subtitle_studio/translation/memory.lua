-- subtitle_studio.translation.memory
--
-- Persistent translation memory (JSON, atomic writes).
--
-- Keys include everything that changes a translation: source text, source and
-- target language, tone, provider id, model id, user instructions, the
-- surrounding context signature and the glossary signature. A cached entry is
-- only reused when the key matches, so changing any of those inputs never
-- silently reuses an incompatible translation.
--
-- Entries store the source text as well, and a lookup verifies it: the hash is
-- short and this is a cache, not a security boundary, but a genuine mismatch
-- must never surface as a wrong translation.
--
-- Corruption is handled by `json_store`: a broken file is quarantined and the
-- cache starts empty instead of failing the macro.

local hash = require("subtitle_studio.core.hash")
local json_store = require("subtitle_studio.storage.json_store")
local paths = require("subtitle_studio.core.paths")

local M = {}

M.SCHEMA_VERSION = 1

--- Build the cache key for one translation request.
-- @param parts table {source, source_language, target_language, tone,
--   provider, model, instructions, context, glossary}
function M.cache_key(parts)
  parts = parts or {}
  return hash.short(hash.key({
    "translation-memory-v1",
    parts.source or "",
    parts.source_language or "",
    parts.target_language or "",
    parts.tone or "",
    parts.provider or "",
    parts.model or "",
    parts.instructions or "",
    parts.context or "",
    parts.glossary or "",
  }))
end

local Memory = {}
Memory.__index = Memory

--- Create a memory handle.
-- @param opts table {path=string|nil, max_entries=number|nil}
function M.new(opts)
  opts = opts or {}
  local store = json_store.new({
    path = opts.path or paths.translation_memory_file(),
    version = M.SCHEMA_VERSION,
    default = function()
      return { entries = {}, updated_at_ms = 0 }
    end,
  })

  local data = store:load()
  if type(data.entries) ~= "table" then
    data.entries = {}
  end
  if type(data.updated_at_ms) ~= "number" then
    data.updated_at_ms = 0
  end

  return setmetatable({
    store = store,
    data = data,
    max_entries = opts.max_entries or 5000,
    dirty = false,
  }, Memory)
end

--- Look up one key.
-- @param key string from `M.cache_key`
-- @param opts table {source=string|nil, approved_only=bool}
-- @return entry|nil
function Memory:lookup(key, opts)
  opts = opts or {}
  local entry = self.data.entries[key]
  if type(entry) ~= "table" then
    return nil
  end
  -- Hash collision / stale-key guard.
  if opts.source ~= nil and entry.source ~= opts.source then
    return nil
  end
  if opts.approved_only and entry.approved ~= true then
    return nil
  end
  entry.hits = (entry.hits or 0) + 1
  entry.last_used_at_ms = os.time() * 1000
  self.dirty = true
  return entry
end

--- Store one translation.
-- @param key string
-- @param entry table {source=, translation=, provider=, model=, ...}
function Memory:put(key, entry)
  assert(type(key) == "string" and key ~= "", "memory:put needs a key")
  assert(type(entry) == "table" and type(entry.translation) == "string", "memory:put needs a translation")
  local now = os.time() * 1000
  self.data.entries[key] = {
    source = entry.source or "",
    translation = entry.translation,
    source_language = entry.source_language or "",
    target_language = entry.target_language or "",
    tone = entry.tone or "",
    provider = entry.provider or "",
    model = entry.model or "",
    approved = entry.approved == true,
    created_at_ms = entry.created_at_ms or now,
    last_used_at_ms = now,
    hits = entry.hits or 0,
  }
  self.dirty = true
  self:prune()
  return true
end

--- Mark an entry as user-approved (approved entries may be the only ones
-- eligible for reuse when `translation.memory_only_approved` is on).
function Memory:approve(key)
  local entry = self.data.entries[key]
  if type(entry) ~= "table" then
    return nil, "no such entry"
  end
  entry.approved = true
  self.dirty = true
  return true
end

--- Drop the least recently used entries past `max_entries`.
function Memory:prune()
  local keys = {}
  for key in pairs(self.data.entries) do
    keys[#keys + 1] = key
  end
  local overflow = #keys - self.max_entries
  if overflow <= 0 then
    return 0
  end
  table.sort(keys, function(a, b)
    return (self.data.entries[a].last_used_at_ms or 0) < (self.data.entries[b].last_used_at_ms or 0)
  end)
  for i = 1, overflow do
    self.data.entries[keys[i]] = nil
  end
  self.dirty = true
  return overflow
end

function Memory:count()
  local n = 0
  for _ in pairs(self.data.entries) do
    n = n + 1
  end
  return n
end

function Memory:has(key)
  return self.data.entries[key] ~= nil
end

function Memory:clear()
  self.data.entries = {}
  self.data.updated_at_ms = os.time() * 1000
  self.dirty = true
  return true
end

--- Persist to disk atomically.
function Memory:flush()
  self.data.updated_at_ms = os.time() * 1000
  local ok, err = self.store:save(self.data)
  if ok then
    self.dirty = false
  end
  return ok, err
end

function Memory:stats()
  local hits = 0
  for _, entry in pairs(self.data.entries) do
    hits = hits + (entry.hits or 0)
  end
  return {
    entries = self:count(),
    hits = hits,
    updated_at_ms = self.data.updated_at_ms,
    path = self.store:path(),
    dirty = self.dirty,
  }
end

return M

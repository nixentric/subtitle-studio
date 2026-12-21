-- subtitle_studio.review.drafts
--
-- Persistent review drafts. One JSON file per draft in the plugin data
-- directory, written atomically through `storage.json_store`.
--
-- A draft is never the subtitle document: it is a snapshot of proposed
-- translations plus the source text they were generated from. Loading a draft
-- does not touch the document, and applying one is a separate, explicit step.

local fs = require("subtitle_studio.core.fs")
local hash = require("subtitle_studio.core.hash")
local json_store = require("subtitle_studio.storage.json_store")
local log = require("subtitle_studio.core.log")
local paths = require("subtitle_studio.core.paths")

local M = {}

M.SCHEMA_VERSION = 1

local Store = {}
Store.__index = Store

--- Create a draft store.
-- @param opts table {dir=string|nil}
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    dir = opts.dir or paths.drafts_dir(),
  }, Store)
end

function Store:dir_path()
  return self.dir
end

--- Stable draft id: time-ordered and unique per save.
local function draft_id(title)
  return string.format(
    "%d-%s-%04d",
    os.time(),
    hash.short(title or "draft"):sub(1, 8),
    math.random(0, 9999)
  )
end

local function file_for(dir, id)
  return fs.join(dir, "draft-" .. id .. ".json")
end

local function store_for(path)
  return json_store.new({
    path = path,
    version = M.SCHEMA_VERSION,
    default = function()
      return { lines = {} }
    end,
  })
end

--- Save a session export (see `review.session:export`).
-- @return id|nil, err
function Store:save(document)
  if type(document) ~= "table" or type(document.lines) ~= "table" then
    return nil, "draft document needs a lines array"
  end
  local ok, dir_err = fs.mkdir_p(self.dir)
  if not ok then
    return nil, dir_err or ("cannot create " .. self.dir)
  end

  local id = document.id or draft_id(document.title)
  local path = file_for(self.dir, id)
  local payload = {
    id = id,
    version = M.SCHEMA_VERSION,
    title = document.title or "Subtitle Studio translation",
    target_language = document.target_language or "",
    page_size = document.page_size or 8,
    created_at_ms = document.created_at_ms or (os.time() * 1000),
    updated_at_ms = os.time() * 1000,
    lines = document.lines,
  }

  local written, err = store_for(path):save(payload)
  if not written then
    return nil, err
  end
  return id
end

--- Update an existing draft in place.
function Store:update(id, document)
  if type(id) ~= "string" or id == "" then
    return nil, "update needs a draft id"
  end
  local existing = self:load(id)
  if not existing then
    return nil, "no such draft: " .. id
  end
  document = document or {}
  document.id = id
  document.created_at_ms = existing.created_at_ms
  return self:save(document)
end

--- Load one draft by id.
function Store:load(id)
  if type(id) ~= "string" or id == "" then
    return nil, "load needs a draft id"
  end
  local path = file_for(self.dir, id)
  if not fs.exists(path) then
    return nil, "no such draft: " .. id
  end
  local data, info = store_for(path):load()
  if info and info.status == "corrupt" then
    return nil, "draft is corrupt and was quarantined"
  end
  data.id = data.id or id
  return data
end

--- Remove one draft.
function Store:remove(id)
  if type(id) ~= "string" or id == "" then
    return nil, "remove needs a draft id"
  end
  local path = file_for(self.dir, id)
  if not fs.exists(path) then
    return nil, "no such draft: " .. id
  end
  os.remove(path)
  return true
end

--- All readable drafts, newest first.
-- @return array of {id=, title=, target_language=, lines=number, updated_at_ms=}
function Store:list()
  local names = fs.list_dir(self.dir)
  local out = {}
  if not names then
    return out
  end

  for _, name in ipairs(names) do
    local id = name:match("^draft%-(.+)%.json$")
    if id then
      local data, info = store_for(fs.join(self.dir, name)):load()
      if info and info.status ~= "corrupt" and type(data.lines) == "table" then
        out[#out + 1] = {
          id = data.id or id,
          title = data.title or "Untitled draft",
          target_language = data.target_language or "",
          provider = data.provider,
          model = data.model,
          line_count = #data.lines,
          created_at_ms = data.created_at_ms,
          updated_at_ms = data.updated_at_ms,
        }
      elseif info and info.status == "corrupt" then
        log.warn("ignoring corrupt draft %s", name)
      end
    end
  end

  table.sort(out, function(a, b)
    return (a.updated_at_ms or a.created_at_ms or 0) > (b.updated_at_ms or b.created_at_ms or 0)
  end)
  return out
end

--- Remove every draft.
function Store:clear()
  for _, entry in ipairs(self:list()) do
    self:remove(entry.id)
  end
  return true
end

return M

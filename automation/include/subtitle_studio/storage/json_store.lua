-- subtitle_studio.storage.json_store
--
-- Atomic, corruption-tolerant JSON file storage.
--
-- Every persistent file in Subtitle Studio (settings, translation memory,
-- review drafts, model cache) goes through this module so that:
--   * writes are atomic (temp file + rename), so a crash cannot truncate a
--     user's settings or drafts,
--   * a corrupt file is quarantined rather than crashing the macro, and the
--     plugin starts from defaults,
--   * file format changes are versioned.

local fs = require("subtitle_studio.core.fs")
local json = require("subtitle_studio.core.json")
local log = require("subtitle_studio.core.log")

local M = {}

local Store = {}
Store.__index = Store

--- Create a store handle.
-- @param opts table {path=string, version=number, default=function()}
function M.new(opts)
  assert(type(opts) == "table", "json_store.new requires an options table")
  assert(type(opts.path) == "string" and opts.path ~= "", "json_store.new requires a path")
  return setmetatable({
    _path = opts.path,
    _version = opts.version or 1,
    _default = opts.default or function()
      return {}
    end,
  }, Store)
end

function Store:path()
  return self._path
end

function Store:exists()
  return fs.exists(self._path)
end

--- Move an unreadable file aside so the next write can succeed.
function Store:quarantine(reason)
  if not fs.exists(self._path) then
    return nil
  end
  local target = string.format("%s.corrupt-%d", self._path, os.time())
  local ok = os.rename(self._path, target)
  if ok then
    log.warn("quarantined corrupt file %s (%s) -> %s", self._path, tostring(reason), target)
    return target
  end
  log.error("could not quarantine corrupt file %s", self._path)
  return nil
end

--- Load the file.
-- @return data table (defaults on any failure), info table {status, error}
function Store:load()
  local info = { status = "ok" }

  if not fs.exists(self._path) then
    info.status = "missing"
    return self._default(), info
  end

  local raw, read_err = fs.read(self._path)
  if raw == nil then
    info.status = "unreadable"
    info.error = read_err
    log.error("cannot read %s: %s", self._path, tostring(read_err))
    return self._default(), info
  end

  if raw:match("^%s*$") then
    info.status = "empty"
    return self._default(), info
  end

  local value, decode_err = json.decode(raw)
  if value == nil then
    info.status = "corrupt"
    info.error = json.error_message(decode_err)
    self:quarantine(info.error)
    return self._default(), info
  end

  if type(value) ~= "table" then
    info.status = "corrupt"
    info.error = "root value is not an object"
    self:quarantine(info.error)
    return self._default(), info
  end

  if value.version ~= nil and tonumber(value.version) ~= self._version then
    info.status = "migrated"
    info.from_version = value.version
  end

  return value, info
end

--- Write the file atomically.
-- @return true|nil, error|nil
function Store:save(data)
  local dir = fs.dirname(self._path)
  local ok, dir_err = fs.mkdir_p(dir)
  if not ok then
    return nil, "cannot create directory " .. tostring(dir) .. ": " .. tostring(dir_err)
  end

  local document = data or self._default()
  document.version = self._version

  local encoded, encode_err = json.encode(document, { indent = 2 })
  if not encoded then
    return nil, "cannot serialise document: " .. tostring(encode_err)
  end

  local written, write_err = fs.write_atomic(self._path, encoded .. "\n")
  if not written then
    return nil, "cannot write " .. self._path .. ": " .. tostring(write_err)
  end

  return true
end

function Store:delete()
  return fs.remove(self._path)
end

M.Store = Store

return M

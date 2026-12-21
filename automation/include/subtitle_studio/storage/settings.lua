-- subtitle_studio.storage.settings
--
-- Load/save of the settings document. Validation lives in core.config; this
-- module only deals with the file.

local config = require("subtitle_studio.core.config")
local log = require("subtitle_studio.core.log")
local paths = require("subtitle_studio.core.paths")
local util = require("subtitle_studio.core.util")
local json_store = require("subtitle_studio.storage.json_store")

local M = {}

local cached = nil

function M.path()
  return paths.settings_file()
end

local function store()
  return json_store.new({
    path = M.path(),
    version = config.SCHEMA_VERSION,
    default = function()
      return config.defaults()
    end,
  })
end

--- Load settings, applying defaults and validation.
-- @return config table, issues array, info table
function M.load(opts)
  opts = opts or {}
  if cached and not opts.force then
    return cached.config, cached.issues, cached.info
  end

  local data, info = store():load()
  local normalized, issues = config.normalize(util.merge(config.defaults(), data))

  if #issues > 0 then
    for _, issue in ipairs(issues) do
      log.warn("settings: %s", issue)
    end
  end

  cached = { config = normalized, issues = issues, info = info }
  return normalized, issues, info
end

--- Persist settings.
function M.save(cfg)
  local normalized, issues = config.normalize(util.merge(config.defaults(), cfg or {}))
  local ok, err = store():save(normalized)
  if not ok then
    return nil, err
  end
  cached = { config = normalized, issues = issues, info = { status = "ok" } }
  return true, normalized
end

--- Forget the in-memory copy (tests, or after an external edit).
function M.invalidate()
  cached = nil
end

--- Reset to defaults on disk.
function M.reset()
  return M.save(config.defaults())
end

return M

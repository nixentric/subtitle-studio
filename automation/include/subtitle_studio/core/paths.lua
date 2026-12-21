-- subtitle_studio.core.paths
--
-- Resolves every path Subtitle Studio writes to. Nothing is written inside the
-- Aegisub application bundle: all state lives in the Aegisub user directory
-- (`?user`), which on macOS is `~/Library/Application Support/Aegisub`.
--
-- Overrides exist for tests and portable installs:
--   SUBTITLE_STUDIO_AEGISUB_HOME  fake Aegisub user dir
--   SUBTITLE_STUDIO_HOME          plugin data dir directly

local env = require("subtitle_studio.core.env")
local fs = require("subtitle_studio.core.fs")

local M = {}

-- Test/portable overrides, set through `M.set_override`. Env-based overrides
-- cannot be used from a Lua process (no os.setenv in 5.1), so the override
-- table is the supported hook for the test suite.
local overrides = {}

--- Override resolved directories (tests, portable installs).
function M.set_override(tbl)
  overrides = tbl or {}
end

local function getenv(name)
  local value = os.getenv(name)
  if value == nil or value == "" then
    return nil
  end
  return value
end

function M.home_dir()
  return getenv("HOME") or getenv("USERPROFILE") or "."
end

--- Decode an Aegisub path token such as `?user`.
local function decode_token(token)
  local api = env.api()
  if api == nil or type(api.decode_path) ~= "function" then
    return nil
  end
  local ok, value = pcall(api.decode_path, token)
  if ok and type(value) == "string" and value ~= "" and value ~= token then
    return value
  end
  return nil
end

M.decode_token = decode_token

--- The Aegisub user directory.
function M.aegisub_user_dir()
  if overrides.aegisub_user_dir then
    return overrides.aegisub_user_dir
  end
  local override = getenv("SUBTITLE_STUDIO_AEGISUB_HOME")
  if override then
    return override
  end

  local from_api = decode_token("?user")
  if from_api then
    return from_api
  end

  if fs.is_windows then
    local appdata = getenv("APPDATA")
    if appdata then
      return fs.join(appdata, "Aegisub")
    end
    return fs.join(M.home_dir(), "Aegisub")
  end

  local legacy = fs.join(M.home_dir(), ".aegisub")
  local modern = fs.join(M.home_dir(), "Library", "Application Support", "Aegisub")
  -- Prefer whichever already exists; default to the modern location.
  if fs.is_dir(legacy) and not fs.is_dir(modern) then
    return legacy
  end
  return modern
end

--- Directory holding settings, caches and drafts.
function M.data_dir()
  if overrides.data_dir then
    return overrides.data_dir
  end
  local override = getenv("SUBTITLE_STUDIO_HOME")
  if override then
    return override
  end
  return fs.join(M.aegisub_user_dir(), "automation", "subtitle-studio")
end

function M.settings_file()
  return fs.join(M.data_dir(), "settings.json")
end

function M.model_cache_file()
  return fs.join(M.data_dir(), "model-cache.json")
end

function M.translation_memory_file()
  return fs.join(M.data_dir(), "translation-memory.json")
end

function M.drafts_dir()
  return fs.join(M.data_dir(), "drafts")
end

function M.jobs_dir()
  return fs.join(M.data_dir(), "jobs")
end

function M.log_file()
  return fs.join(M.data_dir(), "debug.log")
end

--- Create the directories the plugin needs. Returns true or nil, err.
function M.ensure_dirs()
  local ok, err = fs.mkdir_p(M.data_dir())
  if not ok then
    return nil, err
  end
  ok, err = fs.mkdir_p(M.drafts_dir())
  if not ok then
    return nil, err
  end
  ok, err = fs.mkdir_p(M.jobs_dir())
  if not ok then
    return nil, err
  end
  return true
end

return M

-- subtitle_studio.core.env
--
-- Single injection point for the Aegisub Automation 4 API table. Every module
-- that needs the host API goes through here so the whole plugin can be
-- exercised by the plain-Lua test suite without an Aegisub install.
--
-- Under Aegisub `aegisub` is a real global table. In tests we install a stub
-- with `env.set(stub)`.

local M = {}

local override = nil

--- Install an API table (tests / harnesses).
function M.set(api_table)
  override = api_table
end

--- Remove an installed API table.
function M.reset()
  override = nil
end

--- Return the active Aegisub API table, or nil when not running inside Aegisub.
function M.api()
  if override ~= nil then
    return override
  end
  local global = rawget(_G, "aegisub")
  if type(global) == "table" then
    return global
  end
  return nil
end

--- True when a usable Aegisub API table is present.
function M.available()
  return M.api() ~= nil
end

--- True when a specific API function exists (feature-detect, never assume).
function M.supports(name)
  local api = M.api()
  if api == nil then
    return false
  end
  return type(api[name]) == "function"
end

--- Call an API function if present; returns nil (no error) when it is absent.
function M.call(name, ...)
  local api = M.api()
  if api == nil then
    return nil
  end
  local fn = api[name]
  if type(fn) ~= "function" then
    return nil
  end
  return fn(...)
end

--- Best-effort `require` that tolerates the module being unavailable.
function M.try_require(name)
  local ok, mod = pcall(require, name)
  if ok then
    return mod
  end
  return nil
end

return M

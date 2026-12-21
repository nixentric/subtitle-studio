-- subtitle_studio.providers.registry
--
-- Provider registry. Adapters are registered here and nowhere else; the
-- translation engine only ever sees the abstract interface, so adding a new
-- CLI means adding one file plus one line below.

local discovery = require("subtitle_studio.providers.discovery")
local log = require("subtitle_studio.core.log")

local M = {}

local ORDER = { "codex", "claude", "antigravity", "opencode" }

local ADAPTERS = {
  codex = require("subtitle_studio.providers.codex"),
  claude = require("subtitle_studio.providers.claude"),
  antigravity = require("subtitle_studio.providers.antigravity"),
  opencode = require("subtitle_studio.providers.opencode"),
}

--- All adapters in display order.
function M.all()
  local out = {}
  for _, id in ipairs(ORDER) do
    out[#out + 1] = ADAPTERS[id]
  end
  return out
end

function M.ids()
  local out = {}
  for i, id in ipairs(ORDER) do
    out[i] = id
  end
  return out
end

function M.get(id)
  if type(id) ~= "string" then
    return nil
  end
  return ADAPTERS[id]
end

--- Resolve an adapter plus its executable.
-- @param settings config table (uses ai.provider and ai.executable)
-- @param opts {provider=id} to override the configured provider
-- @return adapter|nil, path|nil, error|nil
function M.resolve(settings, opts)
  opts = opts or {}
  local ai = (settings and settings.ai) or {}
  local provider_id = opts.provider or ai.provider

  if provider_id == nil or provider_id == "" then
    return nil, nil, {
      code = "config_error",
      message = "No AI provider is selected",
      detail = { hint = "Open Subtitle Studio > Settings and choose a provider." },
    }
  end

  local adapter = M.get(provider_id)
  if not adapter then
    return nil, nil, {
      code = "config_error",
      message = "Unknown AI provider: " .. tostring(provider_id),
      detail = { hint = "Choose one of: " .. table.concat(ORDER, ", ") },
    }
  end

  local custom = ai.executable
  if opts.provider and opts.provider ~= ai.provider then
    custom = nil
  end

  local path, find_err = discovery.find(adapter.binary_names, { custom = custom })
  if not path then
    return nil, nil, {
      code = "not_found",
      message = string.format("%s is not installed or not on PATH", adapter.name),
      detail = {
        executable = adapter.binary_names[1],
        hint = "Install it, or set an absolute executable path in Settings.",
        searched = find_err and find_err.detail and find_err.detail.searched or nil,
      },
    }
  end

  return adapter, path, nil
end

--- Detect every registered provider (parallel-safe, but sequential is fine).
-- @return array of {adapter, id, name, found, path, version, authenticated, error}
function M.detect_all(settings, opts)
  opts = opts or {}
  local out = {}

  for _, adapter in ipairs(M.all()) do
    local entry = {
      id = adapter.id,
      name = adapter.name,
      found = false,
      authenticated = false,
    }

    local custom = nil
    if settings and settings.ai and settings.ai.provider == adapter.id then
      custom = settings.ai.executable
    end

    local path, find_err = discovery.find(adapter.binary_names, { custom = custom })
    if path then
      entry.found = true
      entry.path = path

      local version_ok, version = pcall(adapter.version, { executable = path })
      if version_ok and version then
        entry.version = version.version
      end

      local auth_ok, auth = pcall(adapter.auth_status, { executable = path })
      if auth_ok and auth then
        entry.authenticated = auth.authenticated == true
        entry.auth_detail = auth.detail
        entry.auth_hint = auth.hint
      end
    else
      entry.error = find_err
    end

    out[#out + 1] = entry
    log.debug("provider %s found=%s version=%s authenticated=%s", adapter.id, tostring(entry.found), tostring(entry.version), tostring(entry.authenticated))
  end

  return out
end

--- First provider that is installed *and* authenticated.
function M.first_authenticated(settings)
  for _, entry in ipairs(M.detect_all(settings)) do
    if entry.found and entry.authenticated then
      return entry
    end
  end
  return nil
end

return M

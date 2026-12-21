-- subtitle_studio.providers.models
--
-- Model discovery facade: adapter + cache + settings, with explicit failure
-- reporting. Never invents a model identifier and never silently substitutes
-- one; when discovery fails the caller is told exactly why and offered the
-- provider's own default (empty model => the CLI decides).

local base = require("subtitle_studio.providers.base")
local log = require("subtitle_studio.core.log")
local model_cache = require("subtitle_studio.storage.model_cache")
local registry = require("subtitle_studio.providers.registry")

local M = {}

local shared_cache = nil

--- Shared cache instance (lazy).
function M.cache(opts)
  if shared_cache == nil or (opts and opts.reset) then
    shared_cache = model_cache.new(opts)
  end
  return shared_cache
end

--- Discover models for the configured (or given) provider.
-- @param settings config table
-- @param opts table {provider=string, refresh=bool, timeout_ms=number, is_cancelled=function}
-- @return table {
--   models = {…}, provider = id, provider_name = string, executable = string,
--   version = string, cached = bool, stale = bool, fetched_at_ms = number,
--   error = nil|{code,message,detail}, default_option = {id="", display_name="Provider default"}
-- }
function M.list(settings, opts)
  opts = opts or {}
  local ai = (settings and settings.ai) or {}
  local provider_id = opts.provider or ai.provider
  local cache = M.cache()

  local adapter, executable, resolve_err = registry.resolve(settings, { provider = provider_id })
  if not adapter then
    return {
      models = {},
      provider = provider_id,
      error = resolve_err,
      default_option = M.default_option(),
    }
  end

  local version = nil
  local version_ok, version_info = pcall(adapter.version, { executable = executable })
  if version_ok and version_info then
    version = version_info.version
  end

  if not opts.refresh then
    local cached, meta = cache:get(adapter.id, executable, version)
    if cached then
      return {
        models = M.decorate(adapter, cached, cache),
        provider = adapter.id,
        provider_name = adapter.name,
        executable = executable,
        version = version,
        cached = true,
        age_ms = meta.age_ms,
        fetched_at_ms = os.time() * 1000 - (meta.age_ms or 0),
        default_option = M.default_option(),
      }
    end
  end

  local ok, listing, listing_err = pcall(adapter.list_models, {
    executable = executable,
    version = version,
    timeout_ms = opts.timeout_ms or ai.timeout_ms,
    poll_ms = opts.poll_ms,
    is_cancelled = opts.is_cancelled,
    sandbox = ai.sandbox,
  })

  if not ok then
    log.error("model discovery crashed for %s: %s", adapter.id, tostring(listing))
    return {
      models = {},
      provider = adapter.id,
      provider_name = adapter.name,
      executable = executable,
      version = version,
      error = { code = "provider_error", message = "model discovery crashed", detail = { reason = tostring(listing) } },
      default_option = M.default_option(),
    }
  end

  if not listing then
    -- Keep the adapter's own reason: "discovery failed" on its own tells the
    -- user nothing (Claude Code, for one, has no listing command at all).
    local error_object = type(listing_err) == "table" and listing_err or nil
    if error_object == nil then
      error_object = base.exec_error(
        "provider_error",
        "model discovery failed",
        { reason = listing_err ~= nil and tostring(listing_err) or nil }
      )
    end
    return {
      models = {},
      provider = adapter.id,
      provider_name = adapter.name,
      executable = executable,
      version = version,
      error = error_object,
      default_option = M.default_option(),
    }
  end

  local models = listing.models or {}
  if #models == 0 then
    return {
      models = {},
      provider = adapter.id,
      provider_name = adapter.name,
      executable = executable,
      version = version,
      error = { code = "provider_error", message = "no models were reported" },
      default_option = M.default_option(),
    }
  end

  cache:put(adapter.id, executable, version, models)
  local flushed, flush_err = cache:flush()
  if not flushed then
    log.warn("could not persist the model cache: %s", tostring(flush_err))
  end

  return {
    models = M.decorate(adapter, models, cache),
    provider = adapter.id,
    provider_name = adapter.name,
    executable = executable,
    version = version,
    cached = false,
    fetched_at_ms = os.time() * 1000,
    default_option = M.default_option(),
  }
end

--- Annotate discovered models with provider + verification state.
function M.decorate(adapter, models, cache)
  local out = {}
  for _, model in ipairs(models) do
    local copy = base.model(model)
    copy.provider = adapter.name
    copy.provider_id = adapter.id
    copy.tested = cache and cache:is_tested(adapter.id, copy.id) or false
    out[#out + 1] = copy
  end
  return out
end

--- The "let the provider decide" entry. Never a fabricated model id.
function M.default_option()
  return {
    id = "",
    display_name = "Provider default",
    description = "No model is passed; the provider CLI uses its own configured default.",
    is_default = true,
    reasoning_efforts = {},
    input_modalities = { "text" },
    source = "provider-default",
  }
end

--- Dropdown items for a discovery result (models + default option).
function M.dropdown_items(result)
  local items = {}
  local lookup = {}

  local default = result and result.default_option or M.default_option()
  local default_label = "Provider default (recommended)"
  if result and result.provider_name then
    default_label = string.format("%s default", result.provider_name)
  end
  items[#items + 1] = default_label
  lookup[default_label] = default

  for _, model in ipairs((result and result.models) or {}) do
    local label = model.display_name
    if model.id ~= model.display_name then
      label = string.format("%s — %s", model.display_name, model.id)
    end
    if model.tested then
      label = label .. "  [verified]"
    end
    items[#items + 1] = label
    lookup[label] = model
  end

  return items, lookup
end

--- Resolve a dropdown label back to a model, rejecting unknown labels.
function M.from_label(lookup, label)
  return lookup[label]
end

--- Reasoning-effort options for a model, falling back to a documented set.
function M.effort_items(model)
  local items = { "Provider default" }
  local lookup = { ["Provider default"] = "" }
  local efforts = (model and model.reasoning_efforts) or {}
  if #efforts == 0 then
    -- Only used for display; passing an unsupported effort is prevented by
    -- leaving the choice at "Provider default".
    return items, lookup, model and model.default_effort
  end
  for _, effort in ipairs(efforts) do
    items[#items + 1] = effort
    lookup[effort] = effort
  end
  return items, lookup, model and model.default_effort
end

function M.invalidate(provider_id)
  local cache = M.cache()
  cache:invalidate(provider_id)
  cache:flush()
end

function M.clear()
  return M.cache():clear()
end

function M.mark_tested(provider_id, model_id, ok, detail)
  local cache = M.cache()
  cache:mark_tested(provider_id, model_id, ok, detail)
  cache:flush()
end

return M

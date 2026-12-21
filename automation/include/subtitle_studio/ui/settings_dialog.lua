-- subtitle_studio.ui.settings_dialog
--
-- Native settings dialog built only from supported Aegisub controls.
--
-- Everything is written back into a settings table and validated with
-- `core.config.normalize`; the dialog never persists secrets (it has no field
-- for them) and never starts provider authentication. "Refresh Models" and
-- "Test Connection" are callbacks supplied by `app.lua`, so this module stays
-- testable and free of provider specifics.

local config = require("subtitle_studio.core.config")
local env = require("subtitle_studio.core.env")
local errors = require("subtitle_studio.core.errors")
local layout = require("subtitle_studio.ui.layout")
local util = require("subtitle_studio.core.util")

local M = {}

--- Only the controls the user actually edited since the page was drawn.
-- Aegisub hands back every control on the page, including untouched ones, and
-- re-applying those would rewrite settings with whatever the widget displayed
-- (a model id from the discovery list, say) instead of what is configured.
-- Paging redraws the dialog, so "changed on this page" is all that is safe to
-- apply.
-- @param page layout.settings_page result (for the rendered control values)
-- @param result table returned by `aegisub.dialog.display`
local function changed_result(page, result)
  local changed = {}
  for _, control in ipairs(page.controls) do
    local name = control.name
    if type(name) == "string" then
      local value = result[name]
      if value ~= nil and value ~= control.value then
        changed[name] = value
      end
    end
  end
  return changed
end

local function apply_result(settings, page, result)
  local ai = settings.ai
  local translation = settings.translation
  local advanced = settings.advanced
  local transcription = settings.transcription

  local provider_label = result.provider
  if type(provider_label) == "string" then
    local id = page.maps.provider and page.maps.provider[provider_label]
    if id then
      ai.provider = id
    end
  end

  if type(result.executable) == "string" then
    ai.executable = util.trim(result.executable)
  end

  local model_label = result.model
  if type(model_label) == "string" and page.maps.model then
    local model = page.maps.model[model_label]
    if model then
      ai.model = model.id or ""
    end
  end

  -- A model id typed into the override field wins, but only when it differs
  -- from what was shown: an untouched field must not undo the dropdown choice.
  if type(result.model_id) == "string" then
    local typed = util.trim(result.model_id)
    if typed ~= (page.maps.model_id_initial or "") then
      ai.model = typed
    end
  end

  local effort_label = result.effort
  if type(effort_label) == "string" and page.maps.effort then
    ai.reasoning_effort = page.maps.effort[effort_label] or ""
  end

  if type(result.source_language) == "string" then
    translation.source_language = layout.language_code(result.source_language) or translation.source_language
  end
  if type(result.target_language) == "string" then
    translation.target_language = layout.language_code(result.target_language) or translation.target_language
  end
  if type(result.tone) == "string" and page.maps.tone then
    translation.tone = page.maps.tone[result.tone] or translation.tone
  end

  translation.batch_size = tonumber(result.batch_size) or translation.batch_size
  translation.context_lines = tonumber(result.context_lines) or translation.context_lines
  if type(result.custom_instructions) == "string" then
    translation.custom_instructions = result.custom_instructions
  end
  if type(result.cache_enabled) == "boolean" then
    translation.cache_enabled = result.cache_enabled
  end
  if type(result.memory_only_approved) == "boolean" then
    translation.memory_only_approved = result.memory_only_approved
  end

  advanced.request_timeout_ms = (tonumber(result.timeout_seconds) or math.floor(advanced.request_timeout_ms / 1000)) * 1000
  ai.retry_limit = tonumber(result.retry_limit) or ai.retry_limit
  if type(result.debug_logging) == "boolean" then
    advanced.debug_logging = result.debug_logging
  end

  if type(result.ffmpeg) == "string" then
    transcription.ffmpeg = util.trim(result.ffmpeg)
  end
  if type(result.whisper) == "string" then
    transcription.whisper = util.trim(result.whisper)
  end
  if type(result.whisper_model_dir) == "string" then
    transcription.model_dir = util.trim(result.whisper_model_dir)
  end
  if type(result.whisper_model) == "string" then
    transcription.model = util.trim(result.whisper_model)
  end

  return settings
end

--- Run the settings dialog.
-- @param settings table (mutated copy is returned, never saved here)
-- @param opts table {
--   discovery = models result|nil,
--   status = string|nil, version = string|nil,
--   on_save = function(settings) -> true|nil, err,
--   refresh_models = function(settings) -> discovery|nil, err,
--   test_connection = function(settings) -> {ok=bool, detail=string, version=string}|nil, err,
-- }
-- @return table {action="saved"|"cancelled", settings=}
function M.run(settings, opts)
  opts = opts or {}
  local api = env.api()
  if api == nil or type(api.dialog) ~= "table" or type(api.dialog.display) ~= "function" then
    return nil, errors.new(errors.codes.UNSUPPORTED, "the Aegisub dialog API is not available")
  end

  settings = util.deep_copy(settings or config.defaults())
  config.normalize(settings)

  local state = {
    discovery = opts.discovery,
    status = opts.status,
    version = opts.version,
  }

  -- Settings has four pages; Aegisub has no notebook control, so the dialog
  -- is redrawn one page at a time and "< Previous" / "Next >" move between
  -- them. Edits are applied to `settings` before the page changes, which is
  -- why an untouched page cannot lose a value (see `changed_result`).
  local page_index = 1

  while true do
    local pages = layout.settings_pages(settings, state)
    if page_index > #pages then
      page_index = #pages
    elseif page_index < 1 then
      page_index = 1
    end
    local page = pages[page_index]

    local valid, validation_err = layout.validate_page(page)
    if not valid then
      return nil, validation_err
    end

    local button, result = api.dialog.display(page.controls, page.buttons or layout.SETTINGS_BUTTONS)
    if button == nil or button == "Cancel" then
      return { action = "cancelled", settings = settings }
    end
    result = result or {}
    apply_result(settings, page, changed_result(page, result))

    local _, issues = config.normalize(settings)
    if #issues > 0 then
      state.status = "Check settings: " .. table.concat(issues, "; ")
    else
      state.status = "Settings look valid."
    end

    if button == "OK" then
      if opts.on_save then
        local saved, save_err = opts.on_save(settings)
        if not saved then
          state.status = "Could not save settings: " .. tostring(save_err)
        else
          return { action = "saved", settings = settings }
        end
      else
        return { action = "saved", settings = settings }
      end
    elseif button == "< Previous" then
      if page_index > 1 then
        page_index = page_index - 1
      end
    elseif button == "Next >" then
      if page_index < #pages then
        page_index = page_index + 1
      end
    elseif button == "Refresh Models" then
      if opts.refresh_models then
        local discovery, refresh_err = opts.refresh_models(settings)
        if discovery then
          state.discovery = discovery
          state.version = discovery.version
          if discovery.error then
            state.status = "Model discovery failed: " .. tostring(discovery.error.message)
          else
            state.status = string.format("Found %d model(s).", #(discovery.models or {}))
          end
        else
          state.status = "Model discovery failed: " .. tostring(refresh_err)
        end
      else
        state.status = "Model discovery is not available in this context."
      end
    elseif button == "Test Connection" then
      if opts.test_connection then
        local status, test_err = opts.test_connection(settings)
        if status then
          state.status = (status.ok and "Connection OK. " or "Connection failed. ") .. tostring(status.detail or "")
          state.version = status.version or state.version
        else
          state.status = "Connection test failed: " .. tostring(test_err)
        end
      else
        state.status = "Connection testing is not available in this context."
      end
    end
  end
end

return M

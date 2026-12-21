-- subtitle_studio.ui.layout
--
-- Pure dialog layouts. Aegisub's Automation 4 dialog API has exactly these
-- control classes: label, edit, intedit, floatedit, textbox, dropdown,
-- checkbox, color, coloralpha, alpha. There is no grid or table control, so
-- the review screen is a paginated vertical grid built from labels (original,
-- read-only) and edit boxes (translation, editable). Layouts are built here,
-- separately from `aegisub.dialog.display`, so they can be tested headlessly
-- and so no unsupported class can sneak into a dialog.

local config = require("subtitle_studio.core.config")
local errors = require("subtitle_studio.core.errors")
local models = require("subtitle_studio.providers.models")
local registry = require("subtitle_studio.providers.registry")
local util = require("subtitle_studio.core.util")

local M = {}

M.SUPPORTED_CLASSES = {
  label = true,
  edit = true,
  intedit = true,
  floatedit = true,
  textbox = true,
  dropdown = true,
  checkbox = true,
  color = true,
  coloralpha = true,
  alpha = true,
}

--- Millisecond timestamp as ASS time (H:MM:SS.cc).
function M.timestamp(ms)
  if type(ms) ~= "number" then
    return "--:--:--.--"
  end
  if ms < 0 then
    ms = 0
  end
  local cs = math.floor((ms % 1000) / 10)
  local total_seconds = math.floor(ms / 1000)
  local seconds = total_seconds % 60
  local minutes = math.floor(total_seconds / 60) % 60
  local hours = math.floor(total_seconds / 3600)
  return string.format("%d:%02d:%02d.%02d", hours, minutes, seconds, cs)
end

--- Replace real newlines so a line fits one label row.
function M.one_line(text)
  return (tostring(text or ""):gsub("[\r\n]+", " ⏎ "))
end

--- Validate a dialog configuration against the supported control classes.
-- @return true|nil, err
function M.validate(controls)
  if type(controls) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog configuration must be an array")
  end
  for index, control in ipairs(controls) do
    if type(control) ~= "table" then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog control must be a table", { index = index })
    end
    if not M.SUPPORTED_CLASSES[control.class] then
      return nil, errors.new(errors.codes.UNSUPPORTED, "unsupported dialog control class", {
        index = index,
        got = tostring(control.class),
      })
    end
  end
  return true
end

M.REVIEW_BUTTONS = {
  "Apply Approved",
  "Approve Selected",
  "Select All",
  "Clear Selection",
  "< Previous",
  "Next >",
  "Save Draft",
  "Close",
}

--- One page of the translation review grid.
-- @param session review.session
-- @param opts table {page=number|nil}
-- @return table {controls=, rows=, page=, pages=}
function M.review_page(session, opts)
  opts = opts or {}
  local drafts = session:page_drafts(opts.page)
  local controls = {}
  local rows = {}

  controls[#controls + 1] = {
    class = "label",
    label = string.format(
      "Page %d of %d — %d line(s), %d approved",
      session.page,
      session:page_count(),
      session:count(),
      #session:approved()
    ),
  }

  for index, draft in ipairs(drafts) do
    controls[#controls + 1] = {
      class = "label",
      label = string.format(
        "#%s  %s – %s  %s",
        tostring(draft.number or "?"),
        M.timestamp(draft.start_ms),
        M.timestamp(draft.end_ms),
        tostring(draft.style or "")
      ),
    }
    controls[#controls + 1] = {
      class = "label",
      label = "Original: " .. M.one_line(draft.source),
    }
    controls[#controls + 1] = {
      class = "edit",
      name = "translation_" .. index,
      value = draft.translation or "",
      width = 60,
      height = 1,
    }
    controls[#controls + 1] = {
      class = "checkbox",
      name = "select_" .. index,
      label = "Select",
      value = session:is_selected(draft.id),
    }
    controls[#controls + 1] = {
      class = "checkbox",
      name = "approve_" .. index,
      label = "Approve",
      value = draft.approved == true,
    }

    rows[#rows + 1] = {
      index = index,
      id = draft.id,
      translation_name = "translation_" .. index,
      approved_name = "approve_" .. index,
      select_name = "select_" .. index,
    }
  end

  return {
    controls = controls,
    rows = rows,
    page = session.page,
    pages = session:page_count(),
  }
end

--- Provider dropdown items for the settings dialog.
function M.provider_items(settings)
  local items = {}
  local lookup = {}
  local selected = config.get(settings, "ai.provider", "")
  local selected_label

  for _, id in ipairs(registry.ids()) do
    local adapter = registry.get(id)
    local label = adapter.name
    items[#items + 1] = label
    lookup[label] = id
    if id == selected then
      selected_label = label
    end
  end

  return items, lookup, selected_label
end

--- Settings dialog layout.
-- @param settings table
-- @param context table {discovery=result|nil, status=string|nil}
-- @return table {controls=, maps={provider=, model=, effort=}}
function M.settings_page(settings, context)
  context = context or {}
  local controls = {}
  local maps = {}

  controls[#controls + 1] = { class = "label", label = "AI provider" }
  local provider_items, provider_lookup, provider_selected = M.provider_items(settings)
  maps.provider = provider_lookup
  controls[#controls + 1] = {
    class = "dropdown",
    name = "provider",
    items = provider_items,
    value = provider_selected,
  }

  controls[#controls + 1] = { class = "label", label = "CLI executable (blank = auto-detect)" }
  controls[#controls + 1] = {
    class = "edit",
    name = "executable",
    value = config.get(settings, "ai.executable", ""),
  }

  controls[#controls + 1] = {
    class = "label",
    label = "Status: " .. tostring(context.status or "not checked yet"),
  }
  if context.version and context.version ~= "" then
    controls[#controls + 1] = { class = "label", label = "Detected version: " .. tostring(context.version) }
  end

  controls[#controls + 1] = { class = "label", label = "Model (Provider default = let the CLI decide)" }
  local discovery = context.discovery
  -- The label must match `models.dropdown_items`, which names the first entry
  -- after the provider ("Codex CLI default"). An empty string means "let the
  -- CLI decide" and is what the engine sends when no model is configured.
  local items = { "Provider default" }
  local model_lookup = { ["Provider default"] = "" }
  local model_selected = "Provider default"
  if discovery and type(discovery.models) == "table" and #discovery.models > 0 then
    items, model_lookup = models.dropdown_items(discovery)
    -- With a list, the first entry is the provider default (its id is ""), so
    -- the selected label is simply the first item, not the literal above.
    model_selected = items[1]
    local current = config.get(settings, "ai.model", "")
    if current ~= "" then
      for label, model in pairs(model_lookup) do
        if model.id == current then
          model_selected = label
          break
        end
      end
    end
  end
  maps.model = model_lookup
  controls[#controls + 1] = {
    class = "dropdown",
    name = "model",
    items = items,
    value = model_selected,
  }

  -- Some CLIs (Claude Code) have no model listing command, and every CLI has
  -- ids that never show up in a list. The override is prefilled with the
  -- configured id when there is nothing to pick from, and only replaces the
  -- dropdown selection when the user actually edits it.
  local override_value = ""
  if #items <= 1 then
    override_value = config.get(settings, "ai.model", "")
  end
  maps.model_id_initial = override_value
  controls[#controls + 1] = { class = "label", label = "Model id override (blank = use the list above)" }
  controls[#controls + 1] = {
    class = "edit",
    name = "model_id",
    value = override_value,
  }

  controls[#controls + 1] = { class = "label", label = "Reasoning effort (Provider default = model default)" }
  local chosen_model
  if discovery and type(discovery.models) == "table" then
    local current_model = config.get(settings, "ai.model", "")
    for _, candidate in ipairs(discovery.models) do
      if candidate.id == current_model then
        chosen_model = candidate
        break
      end
    end
    chosen_model = chosen_model or discovery.models[1]
  end
  local effort_items, effort_lookup, effort_default = models.effort_items(chosen_model)
  local effort_selected = "Provider default"
  local current_effort = config.get(settings, "ai.reasoning_effort", "")
  if current_effort ~= "" then
    for label, value in pairs(effort_lookup) do
      if value == current_effort then
        effort_selected = label
        break
      end
    end
  end
  maps.effort = effort_lookup
  controls[#controls + 1] = {
    class = "dropdown",
    name = "effort",
    items = effort_items,
    value = effort_selected,
  }

  controls[#controls + 1] = { class = "label", label = "Translation" }
  controls[#controls + 1] = {
    class = "dropdown",
    name = "source_language",
    items = (function()
      local out = {}
      for _, language in ipairs(config.LANGUAGES) do
        out[#out + 1] = language.label
      end
      return out
    end)(),
    value = config.language_label(config.get(settings, "translation.source_language", "auto")),
  }
  controls[#controls + 1] = {
    class = "dropdown",
    name = "target_language",
    items = (function()
      local out = {}
      for _, language in ipairs(config.LANGUAGES) do
        if language.code ~= "auto" then
          out[#out + 1] = language.label
        end
      end
      return out
    end)(),
    value = config.language_label(config.get(settings, "translation.target_language", "en")),
  }

  controls[#controls + 1] = { class = "label", label = "Translation tone" }
  local tone_items = {}
  local tone_lookup = {}
  local tone_keys = util.sorted_keys(config.TONES)
  for _, key in ipairs(tone_keys) do
    tone_items[#tone_items + 1] = config.TONES[key]
    tone_lookup[config.TONES[key]] = key
  end
  maps.tone = tone_lookup
  controls[#controls + 1] = {
    class = "dropdown",
    name = "tone",
    items = tone_items,
    value = config.TONES[config.get(settings, "translation.tone", "natural")],
  }

  controls[#controls + 1] = { class = "label", label = "Batch size (lines per AI request)" }
  controls[#controls + 1] = {
    class = "intedit",
    name = "batch_size",
    value = config.get(settings, "translation.batch_size", 25),
    min = 1,
    max = 100,
  }
  controls[#controls + 1] = { class = "label", label = "Context lines (neighbouring dialogue sent for context)" }
  controls[#controls + 1] = {
    class = "intedit",
    name = "context_lines",
    value = config.get(settings, "translation.context_lines", 2),
    min = 0,
    max = 10,
  }

  controls[#controls + 1] = { class = "label", label = "Custom prompt / instructions" }
  controls[#controls + 1] = {
    class = "textbox",
    name = "custom_instructions",
    value = config.get(settings, "translation.custom_instructions", ""),
    height = 4,
  }

  controls[#controls + 1] = {
    class = "checkbox",
    name = "cache_enabled",
    label = "Use translation memory",
    value = config.get(settings, "translation.cache_enabled", true) == true,
  }
  controls[#controls + 1] = {
    class = "checkbox",
    name = "memory_only_approved",
    label = "Only reuse approved translations",
    value = config.get(settings, "translation.memory_only_approved", false) == true,
  }

  controls[#controls + 1] = { class = "label", label = "Advanced" }
  controls[#controls + 1] = { class = "label", label = "Request timeout (seconds)" }
  controls[#controls + 1] = {
    class = "intedit",
    name = "timeout_seconds",
    value = math.floor(config.get(settings, "advanced.request_timeout_ms", 180000) / 1000),
    min = 1,
    max = 3600,
  }
  controls[#controls + 1] = { class = "label", label = "Retry limit" }
  controls[#controls + 1] = {
    class = "intedit",
    name = "retry_limit",
    value = config.get(settings, "ai.retry_limit", 2),
    min = 0,
    max = 10,
  }
  controls[#controls + 1] = {
    class = "checkbox",
    name = "debug_logging",
    label = "Debug logging",
    value = config.get(settings, "advanced.debug_logging", false) == true,
  }

  controls[#controls + 1] = { class = "label", label = "Transcription" }
  controls[#controls + 1] = { class = "label", label = "FFmpeg executable (blank = auto-detect)" }
  controls[#controls + 1] = {
    class = "edit",
    name = "ffmpeg",
    value = config.get(settings, "transcription.ffmpeg", ""),
  }
  controls[#controls + 1] = { class = "label", label = "Whisper executable (blank = auto-detect)" }
  controls[#controls + 1] = {
    class = "edit",
    name = "whisper",
    value = config.get(settings, "transcription.whisper", ""),
  }
  controls[#controls + 1] = { class = "label", label = "Whisper model directory" }
  controls[#controls + 1] = {
    class = "edit",
    name = "whisper_model_dir",
    value = config.get(settings, "transcription.model_dir", ""),
  }
  controls[#controls + 1] = { class = "label", label = "Whisper model file (blank = auto-detect)" }
  controls[#controls + 1] = {
    class = "edit",
    name = "whisper_model",
    value = config.get(settings, "transcription.model", ""),
  }

  return {
    controls = controls,
    maps = maps,
    languages = config.LANGUAGES,
    tones = config.TONES,
  }
end

M.SETTINGS_BUTTONS = {
  "OK",
  "Cancel",
  "Refresh Models",
  "Test Connection",
}

--- Find a language code from its label.
function M.language_code(label)
  for _, language in ipairs(config.LANGUAGES) do
    if language.label == label then
      return language.code
    end
  end
  return nil
end

return M

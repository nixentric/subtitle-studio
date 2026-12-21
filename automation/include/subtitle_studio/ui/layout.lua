-- subtitle_studio.ui.layout
--
-- Pure dialog layouts. Aegisub's Automation 4 dialog API has exactly these
-- control classes: label, edit, intedit, floatedit, textbox, dropdown,
-- checkbox, color, coloralpha, alpha. There is no grid or table control, so
-- every dialog is a grid of cells filled with those controls:
--
--   * `layout.review_page` is a paginated table: one header row plus one row
--     per draft (select, approve, number, timings, style, original, edit).
--   * `layout.settings_pages` is a paged two-column form: labels in column 0,
--     the matching control in column 1, section/status lines across both.
--
-- How Aegisub actually places a control (verified against
-- `src/auto4_lua_dialog.cpp` in Aegisub master, `LuaDialog::CreateWindow`):
--
--   auto s = new wxGridBagSizer(4, 4);
--   s->Add(control, wxGBPosition(c->y, c->x), wxGBSpan(c->height, c->width), flags);
--
-- so each control table accepts:
--   x      0-based grid column (default 0)
--   y      0-based grid row (default 0)
--   width  columns the control spans, i.e. the colspan (default 1)
--   height rows the control spans, i.e. the rowspan (default 1)
--
-- There is no `span` key: `width` and `height` are the spans. A control with
-- no x/y lands on cell (0, 0), so a layout that omits coordinates stacks
-- every control on the same cell — which is exactly the bug this module had.
-- `validate` therefore refuses a control without numeric x and y, and
-- `check_grid` refuses overlapping or out-of-bounds cells.
--
-- Layouts are built here, separately from `aegisub.dialog.display`, so they
-- can be tested headlessly and so no unsupported class or missing coordinate
-- can sneak into a dialog.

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

--- Columns in the two-column settings form (label, control).
M.FORM_COLUMNS = 2

--- How many characters of a subtitle line a review label may show.
-- Aegisub labels never wrap and their minimum width drives the whole dialog,
-- so an unclipped 300-character line would stretch the window off screen.
M.LABEL_LIMIT = 60

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_whole(value)
  return is_finite_number(value) and value == math.floor(value)
end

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

--- Shorten text to `limit` UTF-8 characters, marking the cut with an ellipsis.
-- Aegisub converts labels with a UTF-8 decoder, so the cut must fall on a
-- character boundary rather than on a byte.
function M.clip(text, limit)
  local value = tostring(text or "")
  limit = tonumber(limit) or M.LABEL_LIMIT
  local count, out = 0, {}
  for character in value:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    count = count + 1
    if count > limit then
      return table.concat(out) .. "…"
    end
    out[#out + 1] = character
  end
  return value
end

-- ---------------------------------------------------------------------------
-- Grid checks
-- ---------------------------------------------------------------------------

--- Validate a dialog configuration against the supported control classes.
-- Coordinates are required: Aegisub puts every control without x/y on cell
-- (0, 0), which draws the whole dialog on top of itself.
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
    if not is_whole(control.x) or not is_whole(control.y) or control.x < 0 or control.y < 0 then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog control needs a numeric 0-based x and y", {
        index = index,
        name = control.name,
        x = tostring(control.x),
        y = tostring(control.y),
      })
    end
    for _, key in ipairs({ "width", "height" }) do
      if control[key] ~= nil and (not is_whole(control[key]) or control[key] < 1) then
        return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog control span must be a whole number of cells", {
          index = index,
          name = control.name,
          field = key,
          got = tostring(control[key]),
        })
      end
    end
  end
  return true
end

--- Check a layout for overlapping controls and cells outside its grid.
-- @param controls array of control tables
-- @param opts table {columns=number|nil, rows=number|nil} declared grid size
-- @return true|nil, err
function M.check_grid(controls, opts)
  opts = opts or {}
  local columns = tonumber(opts.columns)
  local rows = tonumber(opts.rows)
  local occupied = {}

  for index, control in ipairs(controls or {}) do
    local x = tonumber(control.x) or 0
    local y = tonumber(control.y) or 0
    local width = math.max(1, math.floor(tonumber(control.width) or 1))
    local height = math.max(1, math.floor(tonumber(control.height) or 1))

    if columns and (x < 0 or x + width > columns) then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog control is outside the declared columns", {
        index = index,
        x = x,
        width = width,
        columns = columns,
      })
    end
    if rows and (y < 0 or y + height > rows) then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog control is outside the declared rows", {
        index = index,
        y = y,
        height = height,
        rows = rows,
      })
    end

    for cell_y = y, y + height - 1 do
      for cell_x = x, x + width - 1 do
        local key = cell_y * 4096 + cell_x
        local other = occupied[key]
        if other then
          return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog controls overlap", {
            index = index,
            other = other,
            x = cell_x,
            y = cell_y,
          })
        end
        occupied[key] = index
      end
    end
  end
  return true
end

--- Validate one page: supported classes, coordinates, then the grid.
function M.validate_page(page)
  if type(page) ~= "table" or type(page.controls) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "dialog page must be a table with controls")
  end
  local ok, err = M.validate(page.controls)
  if not ok then
    return nil, err
  end
  local grid = page.grid or {}
  return M.check_grid(page.controls, {
    columns = grid.columns or page.columns,
    rows = grid.rows,
  })
end

-- ---------------------------------------------------------------------------
-- Form builder
-- ---------------------------------------------------------------------------

-- A form is a two-column grid. Rows are handed out in order, so a control can
-- never land on a cell another control already owns, even when a textbox
-- spans several rows.
local function new_form()
  return { controls = {}, columns = M.FORM_COLUMNS, row = 0 }
end

local function push(form, control, x, width)
  control.x = x
  control.y = form.row
  control.width = width
  control.height = tonumber(control.height) or 1
  form.controls[#form.controls + 1] = control
  form.row = form.row + control.height
  return control
end

--- A label on its own row, across every column (page title, status, section).
local function form_label(form, text)
  return push(form, { class = "label", label = text }, 0, form.columns)
end

--- A label in column 0 with its control in the remaining columns.
local function form_field(form, text, control)
  form.controls[#form.controls + 1] = {
    class = "label",
    label = text,
    x = 0,
    y = form.row,
    width = 1,
    height = 1,
  }
  return push(form, control, 1, form.columns - 1)
end

--- A control that spans every column (a textbox, a checkbox with no label).
local function form_full(form, control)
  return push(form, control, 0, form.columns)
end

--- A label in column 0 and a control that needs no column-0 label of its own.
local function form_control(form, control)
  return push(form, control, 1, form.columns - 1)
end

-- ---------------------------------------------------------------------------
-- Review dialog
-- ---------------------------------------------------------------------------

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

-- Column order of the review grid, one control per column.
M.REVIEW_COLUMNS = { "Sel", "Approve", "#", "Start", "End", "Style", "Original", "Translation" }

M.SETTINGS_BUTTONS = {
  "< Previous",
  "Next >",
  "Refresh Models",
  "Test Connection",
  "OK",
  "Cancel",
}

--- One page of the translation review grid.
-- @param session review.session
-- @param opts table {page=number|nil}
-- @return table {controls=, rows=, page=, pages=, grid=, buttons=}
function M.review_page(session, opts)
  opts = opts or {}
  local drafts = session:page_drafts(opts.page)
  local controls = {}
  local rows = {}
  local columns = #M.REVIEW_COLUMNS

  local function cell(control, x, y, width)
    control.x = x
    control.y = y
    control.width = width or 1
    control.height = 1
    controls[#controls + 1] = control
    return control
  end

  -- Row 0: which page this is. Row 1: column headers. Then one row per line.
  cell({
    class = "label",
    label = string.format(
      "Page %d of %d — %d line(s), %d approved",
      session.page,
      session:page_count(),
      session:count(),
      #session:approved()
    ),
  }, 0, 0, columns)

  for index, heading in ipairs(M.REVIEW_COLUMNS) do
    cell({ class = "label", label = heading }, index - 1, 1, 1)
  end

  for index, draft in ipairs(drafts) do
    local y = 1 + index

    cell({
      class = "checkbox",
      name = "select_" .. index,
      label = "",
      value = session:is_selected(draft.id),
    }, 0, y, 1)
    cell({
      class = "checkbox",
      name = "approve_" .. index,
      label = "",
      value = draft.approved == true,
    }, 1, y, 1)
    cell({ class = "label", label = "#" .. tostring(draft.number or "?") }, 2, y, 1)
    cell({ class = "label", label = M.timestamp(draft.start_ms) }, 3, y, 1)
    cell({ class = "label", label = M.timestamp(draft.end_ms) }, 4, y, 1)
    cell({ class = "label", label = M.clip(M.one_line(draft.style), 16) }, 5, y, 1)
    cell({ class = "label", label = M.clip(M.one_line(draft.source)) }, 6, y, 1)
    cell({
      class = "edit",
      name = "translation_" .. index,
      value = draft.translation or "",
    }, 7, y, 1)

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
    columns = columns,
    grid = { columns = columns, rows = #drafts + 2 },
    buttons = M.REVIEW_BUTTONS,
  }
end

-- ---------------------------------------------------------------------------
-- Settings dialog
-- ---------------------------------------------------------------------------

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

--- The pages of the settings dialog, in navigation order.
M.SETTINGS_PAGES = {
  { id = "ai", title = "AI provider" },
  { id = "translation", title = "Translation" },
  { id = "transcription", title = "Transcription" },
  { id = "advanced", title = "Advanced" },
}

local function page_title(index, count, title)
  return string.format("Subtitle Studio settings — page %d of %d: %s", index, count, title)
end

-- Status messages can carry a whole path or parser error, and a label never
-- wraps, so the line is clipped to keep the dialog at a sane width.
local STATUS_LIMIT = 90

local function status_line(context)
  return "Status: " .. M.clip(context.status or "not checked yet", STATUS_LIMIT)
end

local function finish_page(form, spec, index, count, maps)
  return {
    id = spec.id,
    title = spec.title,
    index = index,
    count = count,
    controls = form.controls,
    maps = maps or {},
    columns = form.columns,
    grid = { columns = form.columns, rows = form.row },
    buttons = M.SETTINGS_BUTTONS,
  }
end

local function ai_page(settings, context, spec, index, count)
  local form = new_form()
  local maps = {}

  form_label(form, page_title(index, count, spec.title))
  form_label(form, status_line(context))
  if context.version and context.version ~= "" then
    form_label(form, "Detected version: " .. tostring(context.version))
  end

  local provider_items, provider_lookup, provider_selected = M.provider_items(settings)
  maps.provider = provider_lookup
  form_field(form, "AI provider", {
    class = "dropdown",
    name = "provider",
    items = provider_items,
    value = provider_selected,
  })

  form_field(form, "CLI executable (blank = auto-detect)", {
    class = "edit",
    name = "executable",
    value = config.get(settings, "ai.executable", ""),
  })

  -- The label must match `models.dropdown_items`, which names the first entry
  -- after the provider ("Codex CLI default"). An empty string means "let the
  -- CLI decide" and is what the engine sends when no model is configured.
  local discovery = context.discovery
  local items = { "Provider default" }
  local model_lookup = { ["Provider default"] = { id = "" } }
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
  maps.model_selected_initial = model_selected
  form_field(form, "Model (Provider default = let the CLI decide)", {
    class = "dropdown",
    name = "model",
    items = items,
    value = model_selected,
  })

  -- Some CLIs (Claude Code) have no model listing command, and every CLI has
  -- ids that never show up in a list. The override is prefilled with the
  -- configured id when there is nothing to pick from, and only replaces the
  -- dropdown selection when the user actually edits it.
  local override_value = ""
  if #items <= 1 then
    override_value = config.get(settings, "ai.model", "")
  end
  maps.model_id_initial = override_value
  form_field(form, "Model id override (blank = use the list above)", {
    class = "edit",
    name = "model_id",
    value = override_value,
  })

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
  local effort_items, effort_lookup = models.effort_items(chosen_model)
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
  form_field(form, "Reasoning effort (Provider default = model default)", {
    class = "dropdown",
    name = "effort",
    items = effort_items,
    value = effort_selected,
  })

  return finish_page(form, spec, index, count, maps)
end

local function language_items(include_auto)
  local out = {}
  for _, language in ipairs(config.LANGUAGES) do
    if include_auto or language.code ~= "auto" then
      out[#out + 1] = language.label
    end
  end
  return out
end

local function translation_page(settings, context, spec, index, count)
  local form = new_form()
  local maps = {}

  form_label(form, page_title(index, count, spec.title))
  form_label(form, status_line(context))

  form_field(form, "Source language", {
    class = "dropdown",
    name = "source_language",
    items = language_items(true),
    value = config.language_label(config.get(settings, "translation.source_language", "auto")),
  })
  form_field(form, "Target language", {
    class = "dropdown",
    name = "target_language",
    items = language_items(false),
    value = config.language_label(config.get(settings, "translation.target_language", "en")),
  })

  local tone_items = {}
  local tone_lookup = {}
  for _, key in ipairs(util.sorted_keys(config.TONES)) do
    tone_items[#tone_items + 1] = config.TONES[key]
    tone_lookup[config.TONES[key]] = key
  end
  maps.tone = tone_lookup
  form_field(form, "Translation tone", {
    class = "dropdown",
    name = "tone",
    items = tone_items,
    value = config.TONES[config.get(settings, "translation.tone", "natural")],
  })

  form_field(form, "Batch size (lines per AI request)", {
    class = "intedit",
    name = "batch_size",
    value = config.get(settings, "translation.batch_size", 25),
    min = 1,
    max = 100,
  })
  form_field(form, "Context lines (neighbouring dialogue sent for context)", {
    class = "intedit",
    name = "context_lines",
    value = config.get(settings, "translation.context_lines", 2),
    min = 0,
    max = 10,
  })

  form_label(form, "Custom prompt / instructions")
  form_full(form, {
    class = "textbox",
    name = "custom_instructions",
    value = config.get(settings, "translation.custom_instructions", ""),
    height = 4,
  })

  form_control(form, {
    class = "checkbox",
    name = "cache_enabled",
    label = "Use translation memory",
    value = config.get(settings, "translation.cache_enabled", true) == true,
  })
  form_control(form, {
    class = "checkbox",
    name = "memory_only_approved",
    label = "Only reuse approved translations",
    value = config.get(settings, "translation.memory_only_approved", false) == true,
  })

  return finish_page(form, spec, index, count, maps)
end

local function transcription_page(settings, context, spec, index, count)
  local form = new_form()

  form_label(form, page_title(index, count, spec.title))
  form_label(form, status_line(context))

  form_field(form, "FFmpeg executable (blank = auto-detect)", {
    class = "edit",
    name = "ffmpeg",
    value = config.get(settings, "transcription.ffmpeg", ""),
  })
  form_field(form, "Whisper executable (blank = auto-detect)", {
    class = "edit",
    name = "whisper",
    value = config.get(settings, "transcription.whisper", ""),
  })
  form_field(form, "Whisper model directory", {
    class = "edit",
    name = "whisper_model_dir",
    value = config.get(settings, "transcription.model_dir", ""),
  })
  form_field(form, "Whisper model file (blank = auto-detect)", {
    class = "edit",
    name = "whisper_model",
    value = config.get(settings, "transcription.model", ""),
  })

  return finish_page(form, spec, index, count, {})
end

local function advanced_page(settings, context, spec, index, count)
  local form = new_form()

  form_label(form, page_title(index, count, spec.title))
  form_label(form, status_line(context))

  form_field(form, "Request timeout (seconds)", {
    class = "intedit",
    name = "timeout_seconds",
    value = math.floor(config.get(settings, "advanced.request_timeout_ms", 180000) / 1000),
    min = 1,
    max = 3600,
  })
  form_field(form, "Retry limit", {
    class = "intedit",
    name = "retry_limit",
    value = config.get(settings, "ai.retry_limit", 2),
    min = 0,
    max = 10,
  })
  form_control(form, {
    class = "checkbox",
    name = "debug_logging",
    label = "Debug logging",
    value = config.get(settings, "advanced.debug_logging", false) == true,
  })

  return finish_page(form, spec, index, count, {})
end

local PAGE_BUILDERS = {
  ai = ai_page,
  translation = translation_page,
  transcription = transcription_page,
  advanced = advanced_page,
}

--- Every page of the settings dialog, in navigation order.
-- @param settings table
-- @param context table {discovery=result|nil, status=string|nil, version=string|nil}
-- @return array of {id=, title=, index=, count=, controls=, maps=, grid=, buttons=}
function M.settings_pages(settings, context)
  context = context or {}
  local pages = {}
  local count = #M.SETTINGS_PAGES
  for index, spec in ipairs(M.SETTINGS_PAGES) do
    local builder = PAGE_BUILDERS[spec.id]
    pages[index] = builder(settings, context, spec, index, count)
  end
  return pages
end

--- One settings page by number, clamped to the available pages.
function M.settings_page(settings, context, index)
  local pages = M.settings_pages(settings, context)
  index = math.floor(tonumber(index) or 1)
  if index < 1 then
    index = 1
  end
  if index > #pages then
    index = #pages
  end
  return pages[index]
end

--- Every settings control at once, for validation and whole-configuration
-- consumers. Each control keeps the coordinates it has on its own page and
-- learns which page it belongs to, but no two pages share a grid.
function M.settings_all(settings, context)
  local pages = M.settings_pages(settings, context)
  local controls = {}
  local maps = {}
  for _, page in ipairs(pages) do
    for _, control in ipairs(page.controls) do
      control.page = page.id
      controls[#controls + 1] = control
    end
    for key, value in pairs(page.maps) do
      maps[key] = value
    end
  end
  return {
    controls = controls,
    maps = maps,
    pages = pages,
    languages = config.LANGUAGES,
    tones = config.TONES,
  }
end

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

-- Tests that catch the "whole dialog piled onto one grid cell" regression.
--
-- Aegisub places a control at (x, y) in a wxGridBagSizer where width and
-- height are the colspan and rowspan; a control without coordinates lands on
-- (0, 0) and overlaps every other control. These tests insist on explicit,
-- non-overlapping, in-bounds cells for every page, and on the navigation
-- buttons that make the paged settings form usable without notebooks.

local config = require("subtitle_studio.core.config")
local env = require("subtitle_studio.core.env")
local errors = require("subtitle_studio.core.errors")
local layout = require("subtitle_studio.ui.layout")
local session = require("subtitle_studio.review.session")
local settings_dialog = require("subtitle_studio.ui.settings_dialog")

local function settings()
  local cfg = config.defaults()
  cfg.ai.provider = "codex"
  return cfg
end

local function draft(id, overrides)
  local value = {
    id = id,
    number = tonumber(id) or 1,
    start_ms = 1000,
    end_ms = 2000,
    style = "Default",
    source = "Hello " .. id,
    translation = "Halo " .. id,
  }
  for key, item in pairs(overrides or {}) do
    value[key] = item
  end
  return value
end

local function drafts(count)
  local list = {}
  for index = 1, count do
    list[index] = draft(index)
  end
  return list
end

--- Assert one page's grid is explicit, unique and inside its declared size.
local function assert_page_grid(page, label)
  assert_not_nil(page.grid, label .. ": the page declares no grid size")
  local columns = page.grid.columns
  local rows = page.grid.rows
  assert_true(type(columns) == "number" and columns >= 1, label .. ": bad column count")
  assert_true(type(rows) == "number" and rows >= 1, label .. ": bad row count")

  local occupied = {}
  for index, control in ipairs(page.controls) do
    local where = string.format("%s: control %d (%s %s)", label, index, tostring(control.class), tostring(control.name))
    assert_true(type(control.x) == "number", where .. " has no numeric x")
    assert_true(type(control.y) == "number", where .. " has no numeric y")
    assert_equal(control.x, math.floor(control.x), where .. " x is not a whole cell")
    assert_equal(control.y, math.floor(control.y), where .. " y is not a whole cell")

    local width = control.width or 1
    local height = control.height or 1
    assert_true(control.x >= 0 and control.x + width <= columns, where .. " is outside the declared columns")
    assert_true(control.y >= 0 and control.y + height <= rows, where .. " is outside the declared rows")

    for cell_y = control.y, control.y + height - 1 do
      for cell_x = control.x, control.x + width - 1 do
        local key = cell_y * 4096 + cell_x
        assert_nil(
          occupied[key],
          string.format("%s overlaps the control at cell (%d, %d)", where, cell_x, cell_y)
        )
        occupied[key] = index
      end
    end
  end

  local ok, err = layout.check_grid(page.controls, { columns = columns, rows = rows })
  assert_true(ok, label .. ": check_grid rejected the page: " .. tostring(err and err.message))
  local valid, page_err = layout.validate_page(page)
  assert_true(valid, label .. ": validate_page rejected the page: " .. tostring(page_err and page_err.message))
end

local function labels(page)
  local out = {}
  for _, control in ipairs(page.controls) do
    if control.class == "label" then
      out[#out + 1] = tostring(control.label)
    end
  end
  return table.concat(out, "\n")
end

local function has_button(page, wanted)
  for _, button in ipairs(page.buttons or {}) do
    if button == wanted then
      return true
    end
  end
  return false
end

describe("ui.layout settings grid", function()
  it("gives every control on every page an explicit, unique cell", function()
    local pages = layout.settings_pages(settings(), {})
    assert_equal(#pages, 4, "AI, Translation, Transcription and Advanced")
    for index, page in ipairs(pages) do
      assert_page_grid(page, "settings page " .. index .. " (" .. tostring(page.id) .. ")")
    end
  end)

  it("keeps each page small enough to read and to fit a window", function()
    for _, page in ipairs(layout.settings_pages(settings(), {})) do
      assert_true(#page.controls <= 16, page.id .. " has too many controls for one page")
      assert_true(page.grid.rows <= 16, page.id .. " is too tall for one page")
    end
  end)

  it("puts labels in column 0 and their controls in column 1", function()
    for _, page in ipairs(layout.settings_pages(settings(), {})) do
      for _, control in ipairs(page.controls) do
        if control.class == "label" then
          assert_equal(control.x, 0, "labels sit in column 0")
        elseif (control.width or 1) == 1 then
          assert_equal(control.x, 1, "control " .. tostring(control.name) .. " must sit in column 1")
        end
      end
    end
  end)

  it("carries the navigation and action buttons on every page", function()
    for _, page in ipairs(layout.settings_pages(settings(), {})) do
      for _, required in ipairs({ "< Previous", "Next >", "Refresh Models", "Test Connection", "OK", "Cancel" }) do
        assert_true(
          has_button(page, required),
          string.format("%s is missing the %q button", tostring(page.id), required)
        )
      end
    end
  end)

  it("shows the status line on every page", function()
    for _, page in ipairs(layout.settings_pages(settings(), { status = "Codex CLI found" })) do
      assert_contains(labels(page), "Codex CLI found", page.id .. " hides the status")
    end
  end)

  it("clips a long status so the label cannot widen the dialog", function()
    -- A save error carries two absolute paths; Aegisub labels never wrap, so
    -- an unclipped line stretched the whole dialog to the screen width.
    local long = "Could not save settings: cannot create directory "
      .. string.rep("/Users/nixentric/Library/Application Support/Aegisub/automation", 4)
    for _, page in ipairs(layout.settings_pages(settings(), { status = long })) do
      local status
      for _, control in ipairs(page.controls) do
        if control.class == "label" and tostring(control.label):match("^Status: ") then
          status = tostring(control.label)
        end
      end
      assert_not_nil(status, page.id .. ": no status line")
      local characters = 0
      for _ in status:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        characters = characters + 1
      end
      assert_true(characters <= 99, page.id .. ": status line is " .. characters .. " characters")
      assert_contains(status, "cannot create directory", page.id .. ": the cause was cut away")
      assert_equal("…", status:sub(-3), page.id .. ": a clipped status should end with an ellipsis")
    end
  end)

  it("places every documented settings field on exactly one page", function()
    local wanted = {
      "provider", "executable", "model", "model_id", "effort", "source_language",
      "target_language", "tone", "batch_size", "context_lines",
      "custom_instructions", "cache_enabled", "memory_only_approved",
      "timeout_seconds", "retry_limit", "debug_logging", "ffmpeg", "whisper",
      "whisper_model_dir", "whisper_model",
    }
    local seen = {}
    for _, page in ipairs(layout.settings_pages(settings(), {})) do
      for _, control in ipairs(page.controls) do
        local name = control.name
        if name then
          assert_nil(seen[name], "field " .. name .. " appears on more than one page")
          seen[name] = page.id
        end
      end
    end
    for _, name in ipairs(wanted) do
      assert_not_nil(seen[name], "missing settings field: " .. name)
    end
  end)

  it("does not use a notebook or grid control for paging", function()
    assert_nil(layout.SUPPORTED_CLASSES.notebook, "Aegisub has no notebook control")
    assert_nil(layout.SUPPORTED_CLASSES.grid, "Aegisub has no grid control")
  end)
end)

describe("ui.layout review grid", function()
  it("lays a full page out as a header row plus one row per line", function()
    local s = session.new(drafts(8), { page_size = 8 })
    local page = layout.review_page(s)

    assert_page_grid(page, "review page 1")
    assert_equal(#page.rows, 8)
    assert_equal(page.grid.rows, 10, "summary row, header row, then eight line rows")
    assert_equal(page.columns, #layout.REVIEW_COLUMNS)
    assert_equal(page.grid.columns, #layout.REVIEW_COLUMNS)
  end)

  it("gives every line a translation edit in its own row", function()
    local page = layout.review_page(session.new(drafts(8), { page_size = 8 }))
    local edit_rows = {}
    for _, control in ipairs(page.controls) do
      if type(control.name) == "string" and control.name:match("^translation_%d+$") then
        assert_equal(control.class, "edit")
        assert_equal(control.x, page.columns - 1, "translations live in the last column")
        edit_rows[#edit_rows + 1] = control.y
      end
    end
    assert_equal(#edit_rows, 8, "one translation edit per line")
    for index = 2, #edit_rows do
      assert_true(edit_rows[index] > edit_rows[index - 1], "each line must get its own row")
    end
  end)

  it("keeps a page inside its page size and clips long originals", function()
    local long = string.rep("x", 400)
    local s = session.new({ draft(1, { source = long }) }, { page_size = 3 })
    local page = layout.review_page(s)
    assert_equal(page.grid.rows, 3, "summary, header, one line")
    assert_true(#page.rows <= 3)
    for _, control in ipairs(page.controls) do
      if control.class == "label" then
        assert_true(#control.label <= 200, "a review label must not carry a whole paragraph")
      end
    end
  end)

  it("declares its buttons so the dialog can page batches", function()
    local page = layout.review_page(session.new(drafts(2), { page_size = 1 }))
    for _, required in ipairs({ "< Previous", "Next >", "Apply Approved", "Close" }) do
      assert_true(has_button(page, required), "review page is missing " .. required)
    end
  end)
end)

describe("ui.layout grid guards", function()
  it("rejects a control without coordinates", function()
    local err = assert_returns_error(function()
      return layout.validate({ { class = "label", label = "no cell" } })
    end, errors.codes.INVALID_ARGUMENT)
    assert_equal(err.detail.name, nil)
  end)

  it("rejects fractional or negative coordinates", function()
    assert_returns_error(function()
      return layout.validate({ { class = "label", x = 0.5, y = 0 } })
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return layout.validate({ { class = "label", x = 0, y = -1 } })
    end, errors.codes.INVALID_ARGUMENT)
  end)

  it("rejects two controls in the same cell", function()
    assert_returns_error(function()
      return layout.check_grid({
        { class = "label", x = 0, y = 0 },
        { class = "label", x = 0, y = 0 },
      }, { columns = 2, rows = 2 })
    end, errors.codes.INVALID_ARGUMENT)
  end)

  it("rejects a control that spills past the declared grid", function()
    assert_returns_error(function()
      return layout.check_grid({ { class = "label", x = 1, y = 0, width = 2 } }, { columns = 2, rows = 1 })
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return layout.check_grid({ { class = "textbox", x = 0, y = 0, height = 5 } }, { columns = 2, rows = 4 })
    end, errors.codes.INVALID_ARGUMENT)
  end)

  it("catches a textbox overlapping the rows it spans", function()
    assert_returns_error(function()
      return layout.check_grid({
        { class = "textbox", x = 0, y = 0, width = 2, height = 4 },
        { class = "checkbox", x = 1, y = 2 },
      }, { columns = 2, rows = 5 })
    end, errors.codes.INVALID_ARGUMENT)
  end)
end)

describe("ui.settings_dialog paging", function()
  local function scripted(responses)
    local seen = {}
    local api = {
      dialog = {
        display = function(controls)
          seen[#seen + 1] = controls[1].label
          local response = table.remove(responses, 1) or { "Cancel", {} }
          return response[1], response[2] or {}
        end,
      },
    }
    return api, seen
  end

  it("clamps < Previous and Next > at the first and last page", function()
    local api, seen = scripted({
      { "< Previous", {} },
      { "Next >", {} },
      { "Next >", {} },
      { "Next >", {} },
      { "Next >", {} },
      { "OK", {} },
    })
    env.set(api)
    local ok, outcome = pcall(settings_dialog.run, settings(), {})
    env.reset()

    assert_true(ok, tostring(outcome))
    assert_equal(outcome.action, "saved")
    assert_equal(#seen, 6)
    assert_contains(seen[1], "page 1 of 4")
    assert_contains(seen[2], "page 1 of 4", "Previous on the first page stays put")
    assert_contains(seen[3], "page 2 of 4")
    assert_contains(seen[4], "page 3 of 4")
    assert_contains(seen[5], "page 4 of 4")
    assert_contains(seen[6], "page 4 of 4", "Next on the last page stays put")
  end)

  it("keeps an edited value when paging to another page", function()
    local api = scripted({
      { "Next >", { executable = "/opt/codex/bin/codex" } },
      { "OK", {} },
    })
    env.set(api)
    local ok, outcome = pcall(settings_dialog.run, settings(), {})
    env.reset()

    assert_true(ok, tostring(outcome))
    assert_equal(outcome.action, "saved")
    assert_equal(outcome.settings.ai.executable, "/opt/codex/bin/codex")
  end)

  it("does not rewrite an untouched model when the page is redrawn", function()
    local cfg = settings()
    cfg.ai.provider = "claude"
    cfg.ai.model = "claude-opus-5"

    local calls = 0
    local api = {
      dialog = {
        display = function(controls)
          calls = calls + 1
          if calls == 1 then
            -- Mimic Aegisub: every control of the page comes back, untouched.
            local result = {}
            for _, control in ipairs(controls) do
              if control.name then
                result[control.name] = control.value
              end
            end
            return "< Previous", result
          end
          return "OK", {}
        end,
      },
    }
    env.set(api)
    local ok, outcome = pcall(settings_dialog.run, cfg, { discovery = { models = {} } })
    env.reset()

    assert_true(ok, tostring(outcome))
    assert_equal(outcome.action, "saved")
    assert_equal(outcome.settings.ai.model, "claude-opus-5", "paging must not drop a typed model id")
  end)
end)

-- Tests for the pure dialog layouts.
--
-- Aegisub only accepts a fixed set of control classes; building dialogs in a
-- testable module is what keeps an unsupported class (e.g. a nonexistent grid)
-- out of the review screen.

local config = require("subtitle_studio.core.config")
local errors = require("subtitle_studio.core.errors")
local layout = require("subtitle_studio.ui.layout")
local registry = require("subtitle_studio.providers.registry")
local session = require("subtitle_studio.review.session")

local function draft(id, overrides)
  local value = {
    id = id,
    number = tonumber(id) or 1,
    start_ms = 1000,
    end_ms = 2000,
    style = "Default",
    source = "Hello",
    translation = "Halo",
  }
  for key, item in pairs(overrides or {}) do
    value[key] = item
  end
  return value
end

describe("ui.layout timestamp formatting", function()
  it("formats milliseconds as ASS time", function()
    assert_equal(layout.timestamp(0), "0:00:00.00")
    assert_equal(layout.timestamp(61500), "0:01:01.50")
    assert_equal(layout.timestamp(3661001), "1:01:01.00")
  end)

  it("handles negatives and non-numbers", function()
    assert_equal(layout.timestamp(-500), "0:00:00.00")
    assert_equal(layout.timestamp(nil), "--:--:--.--")
  end)

  it("collapses newlines for a one-row label", function()
    assert_equal(layout.one_line("a\nb\r\nc"), "a ⏎ b ⏎ c")
  end)
end)

describe("ui.layout control validation", function()
  it("accepts every supported class", function()
    for class in pairs(layout.SUPPORTED_CLASSES) do
      local ok, err = layout.validate({ { class = class, x = 0, y = 0 } })
      assert_true(ok, "class should be supported: " .. class)
      assert_nil(err)
    end
  end)

  it("rejects unsupported classes such as a grid", function()
    local ok, err = layout.validate({ { class = "label", x = 0, y = 0 }, { class = "grid", x = 0, y = 1 } })
    assert_nil(ok)
    assert_equal(err.code, errors.codes.UNSUPPORTED)
    assert_equal(err.detail.index, 2)
    assert_equal(err.detail.got, "grid")
  end)

  it("rejects a malformed configuration", function()
    assert_returns_error(function()
      return layout.validate("nope")
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return layout.validate({ "label" })
    end, errors.codes.INVALID_ARGUMENT)
  end)
end)

describe("ui.layout review page", function()
  it("builds one row per draft with supported controls", function()
    local s = session.new({
      draft("L1", { number = 1, source = "Hello", translation = "Halo" }),
      draft("L2", { number = 2, source = "Bye", translation = "Dadah" }),
    }, { page_size = 8 })
    s:approve("L1")

    local page = layout.review_page(s)
    assert_equal(#page.rows, 2)
    assert_equal(page.page, 1)
    assert_equal(page.pages, 1)

    local ok = layout.validate(page.controls)
    assert_true(ok)

    local translation_controls, checkbox_controls = 0, 0
    for _, control in ipairs(page.controls) do
      if control.class == "edit" then
        translation_controls = translation_controls + 1
      elseif control.class == "checkbox" then
        checkbox_controls = checkbox_controls + 1
      end
    end
    assert_equal(translation_controls, 2)
    assert_equal(checkbox_controls, 4, "one select and one approve checkbox per row")

    local header = page.controls[1]
    assert_equal(header.class, "label")
    assert_contains(header.label, "Page 1 of 1")
    assert_contains(header.label, "2 line(s), 1 approved")
  end)

  it("shows the current values and page", function()
    local s = session.new({
      draft("L1"), draft("L2"), draft("L3"),
    }, { page_size = 2 })
    s:toggle("L1", true)
    s:set_page(2)

    local page = layout.review_page(s)
    assert_equal(page.page, 2)
    assert_equal(page.pages, 2)
    assert_equal(#page.rows, 1)
    assert_equal(page.rows[1].id, "L3")

    local selects = {}
    for _, control in ipairs(page.controls) do
      if control.class == "checkbox" and control.name:match("^select_") then
        selects[#selects + 1] = control
      end
    end
    assert_equal(#selects, 1)
    assert_false(selects[1].value, "selection is remembered per draft")
  end)

  it("escapes newlines in source labels", function()
    local s = session.new({ draft("L1", { source = "line one\nline two" }) }, {})
    local page = layout.review_page(s)
    local labels = {}
    for _, control in ipairs(page.controls) do
      if control.class == "label" then
        labels[#labels + 1] = control.label
      end
    end
    local joined = table.concat(labels, "\n")
    assert_contains(joined, "line one ⏎ line two")
  end)
end)

describe("ui.layout settings page", function()
  local function settings()
    local cfg = config.defaults()
    cfg.ai.provider = "codex"
    cfg.translation.target_language = "id"
    cfg.translation.tone = "formal"
    return cfg
  end

  it("builds a valid page with every supported class", function()
    local page = layout.settings_all(settings(), {})
    local ok, err = layout.validate(page.controls)
    assert_true(ok, tostring(err and err.message))
  end)

  it("offers exactly the registered providers", function()
    local page = layout.settings_all(settings(), {})
    local items, lookup, selected = layout.provider_items(settings())

    assert_equal(#items, #registry.ids())
    assert_equal(selected, "OpenAI Codex CLI")
    for index, id in ipairs(registry.ids()) do
      assert_equal(lookup[items[index]], id)
    end

    local provider_control
    for _, control in ipairs(page.controls) do
      if control.class == "dropdown" and control.name == "provider" then
        provider_control = control
      end
    end
    assert_not_nil(provider_control)
    assert_equal(provider_control.value, "OpenAI Codex CLI")
  end)

  it("maps the target language and tone labels back to codes", function()
    local page = layout.settings_all(settings(), {})
    assert_equal(layout.language_code("Indonesian"), "id")
    assert_equal(layout.language_code("not a language"), nil)
    assert_equal(page.maps.tone["Formal"], "formal")

    local target
    for _, control in ipairs(page.controls) do
      if control.name == "target_language" then
        target = control
      end
    end
    assert_equal(target.value, "Indonesian")
  end)

  it("shows the detected version and discovery status", function()
    local page = layout.settings_all(settings(), {
      status = "Codex CLI found",
      version = "0.179.0",
    })
    local text = {}
    for _, control in ipairs(page.controls) do
      if control.class == "label" then
        text[#text + 1] = control.label
      end
    end
    local joined = table.concat(text, "\n")
    assert_contains(joined, "Codex CLI found")
    assert_contains(joined, "0.179.0")
  end)

  it("offers a documented set of settings fields", function()
    local page = layout.settings_all(settings(), {})
    local names = {}
    for _, control in ipairs(page.controls) do
      if control.name then
        names[control.name] = control
      end
    end
    for _, name in ipairs({
      "provider", "executable", "model", "model_id", "effort", "source_language",
      "target_language", "tone", "batch_size", "context_lines",
      "custom_instructions", "cache_enabled", "memory_only_approved",
      "timeout_seconds", "retry_limit", "debug_logging", "ffmpeg", "whisper",
      "whisper_model_dir", "whisper_model",
    }) do
      assert_not_nil(names[name], "missing settings control: " .. name)
    end

    assert_equal(names.batch_size.min, 1)
    assert_equal(names.context_lines.min, 0)
    assert_equal(names.cache_enabled.value, true)
  end)
end)

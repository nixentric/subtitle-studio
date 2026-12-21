-- Tests for the settings dialog driver.
--
-- The layout is pure; this file covers the round trip from an Aegisub dialog
-- result back into the settings table, including the model id override that
-- exists because some CLIs (Claude Code) expose no model list at all.

local config = require("subtitle_studio.core.config")
local env = require("subtitle_studio.core.env")
local layout = require("subtitle_studio.ui.layout")
local settings_dialog = require("subtitle_studio.ui.settings_dialog")

local function settings()
  local cfg = config.defaults()
  cfg.ai.provider = "codex"
  return cfg
end

local function run_dialog(settings_table, results, opts)
  local api = {
    dialog = {
      display = function()
        local next_result = table.remove(results, 1)
        return next_result[1], next_result[2]
      end,
    },
  }
  env.set(api)
  local ok, outcome = pcall(settings_dialog.run, settings_table, opts or {})
  env.reset()
  assert_true(ok, tostring(outcome))
  return outcome
end

describe("ui.settings_dialog", function()
  it("reports a missing dialog API instead of crashing", function()
    env.reset()
    local result, err = settings_dialog.run(settings(), {})
    assert_nil(result)
    assert_not_nil(err)
  end)

  it("keeps the dropdown choice when the override field is untouched", function()
    local cfg = settings()
    cfg.ai.model = "gpt-6.3-astra"
    local discovery = {
      models = {
        { id = "gpt-6.3-astra", display_name = "GPT-6.3-Astra" },
        { id = "gpt-6.3-mini", display_name = "GPT-6.3-Mini" },
      },
    }
    -- Pick the second model, leave the (empty) override field alone.
    local outcome = run_dialog(cfg, {
      { "OK", { model = "GPT-6.3-Mini — gpt-6.3-mini", model_id = "" } },
    }, { discovery = discovery })

    assert_equal(outcome.action, "saved")
    assert_equal(outcome.settings.ai.model, "gpt-6.3-mini")
  end)

  it("accepts a typed model id even when discovery found nothing", function()
    local cfg = settings()
    cfg.ai.provider = "claude"
    local outcome = run_dialog(cfg, {
      { "OK", { model = "Provider default", model_id = "  claude-sonnet-5  " } },
    }, { discovery = { models = {}, error = { code = "unsupported", message = "no listing" } } })

    assert_equal(outcome.action, "saved")
    assert_equal(outcome.settings.ai.model, "claude-sonnet-5")
  end)

  it("clears a stale override back to the dropdown selection", function()
    local cfg = settings()
    cfg.ai.model = "manually-typed-id"
    local discovery = {
      models = { { id = "gpt-6.3-astra", display_name = "GPT-6.3-Astra" } },
    }
    local outcome = run_dialog(cfg, {
      { "OK", { model = "GPT-6.3-Astra — gpt-6.3-astra", model_id = "" } },
    }, { discovery = discovery })

    assert_equal(outcome.settings.ai.model, "gpt-6.3-astra")
  end)

  it("prefills the override with the configured id when there is no list", function()
    local cfg = settings()
    cfg.ai.provider = "claude"
    cfg.ai.model = "claude-opus-5"
    local page = layout.settings_page(cfg, { discovery = { models = {} } })

    local field
    for _, control in ipairs(page.controls) do
      if control.name == "model_id" then
        field = control
      end
    end
    assert_not_nil(field)
    assert_equal(field.value, "claude-opus-5")
    assert_equal(page.maps.model_id_initial, "claude-opus-5")
  end)
end)

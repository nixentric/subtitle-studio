-- Tests for providers.discovery, providers.base, providers.registry.

local base = require("subtitle_studio.providers.base")
local discovery = require("subtitle_studio.providers.discovery")
local fs = require("subtitle_studio.core.fs")
local registry = require("subtitle_studio.providers.registry")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."
local BIN = ROOT .. "/tests/fixtures/bin"

local function mock(name)
  return fs.join(BIN, name)
end

describe("providers.discovery executable lookup", function()
  it("finds system executables on PATH", function()
    local path, err = discovery.find({ "sh" })
    assert_nil(err)
    assert_not_nil(path)
    assert_true(discovery.is_executable(path))
  end)

  it("honours a configured absolute path", function()
    local path, err = discovery.find({ "codex" }, { custom = "/bin/sh" })
    assert_nil(err)
    assert_equal(path, "/bin/sh")
  end)

  it("rejects a configured path that is not executable", function()
    local path, err = discovery.find({ "codex" }, { custom = "/definitely/not/here" })
    assert_nil(path)
    assert_equal(err.code, "invalid_argument")
    assert_contains(err.message, "not runnable")
  end)

  it("reports a clear error when nothing is found", function()
    local path, err = discovery.find({ "definitely-not-a-real-cli-xyz" })
    assert_nil(path)
    assert_equal(err.code, "not_found")
    assert_contains(err.message, "was not found")
    assert_not_nil(err.detail.searched)
  end)

  it("treats directories as non-executable", function()
    assert_false(discovery.is_executable("/tmp"))
    assert_false(discovery.is_executable(""))
    assert_false(discovery.is_executable(nil))
  end)

  it("includes macOS GUI-safe fallback directories", function()
    local dirs = discovery.common_dirs()
    local found = {}
    for _, dir in ipairs(dirs) do
      found[dir] = true
    end
    assert_true(found["/opt/homebrew/bin"] or found["/usr/local/bin"])
    local home = os.getenv("HOME")
    if home then
      assert_true(found[fs.join(home, ".local", "bin")])
    end
  end)
end)

describe("providers.base helpers", function()
  it("parses versions from every CLI format", function()
    assert_equal(base.parse_version("codex-cli 0.179.0"), "0.179.0")
    assert_equal(base.parse_version("opencode v2.6.6"), "2.6.6")
    assert_equal(base.parse_version("1.6.1"), "1.6.1")
    assert_nil(base.parse_version("no version here"))
    assert_nil(base.parse_version(nil))
  end)

  it("normalises model metadata from app-server field names", function()
    local model = base.model({
      id = "gpt-6.3-astra",
      displayName = "GPT-6.3-Astra",
      supportedReasoningEfforts = { { reasoningEffort = "low" }, { reasoningEffort = "high" } },
      defaultReasoningEffort = "low",
      inputModalities = { "text", "image" },
      isDefault = true,
      description = "capable",
    })
    assert_equal(model.id, "gpt-6.3-astra")
    assert_equal(model.display_name, "GPT-6.3-Astra")
    assert_equal(model.reasoning_efforts, { "low", "high" })
    assert_equal(model.default_effort, "low")
    assert_true(model.is_default)
    assert_true(model.supports_text)
    assert_equal(model.description, "capable")
  end)

  it("defaults supports_text when the provider exposes no modalities", function()
    local model = base.model({ id = "x" })
    assert_true(model.supports_text)
    assert_equal(model.display_name, "x")
    assert_equal(model.reasoning_efforts, {})
  end)

  it("extracts JSON from fenced and embedded responses", function()
    local fenced = "```json\n{\"lines\":[{\"id\":\"L1\"}]}\n```"
    assert_equal(base.extract_json(fenced).lines[1].id, "L1")

    local embedded = "Sure! Here you go: {\"lines\":[]} hope it helps"
    assert_equal(base.extract_json(embedded).lines, {})

    local inline = "```{\"a\":1}```"
    assert_equal(base.extract_json(inline).a, 1)
  end)

  it("reports unparseable responses", function()
    local value, err = base.extract_json("I cannot help with that.")
    assert_nil(value)
    assert_not_nil(err)
  end)
end)

describe("providers.registry", function()
  it("lists adapters in display order", function()
    assert_equal(registry.ids(), { "codex", "claude", "antigravity", "opencode" })
    local all = registry.all()
    assert_equal(#all, 4)
    assert_equal(all[1].id, "codex")
  end)

  it("rejects an unset provider with a config error", function()
    local adapter, path, err = registry.resolve({ ai = { provider = "" } })
    assert_nil(adapter)
    assert_nil(path)
    assert_equal(err.code, "config_error")
    assert_contains(err.message, "No AI provider")
  end)

  it("rejects an unknown provider", function()
    local adapter, _, err = registry.resolve({ ai = { provider = "nope" } })
    assert_nil(adapter)
    assert_equal(err.code, "config_error")
    assert_contains(err.message, "Unknown AI provider")
  end)

  it("resolves a provider from an explicit executable", function()
    local adapter, path, err = registry.resolve({ ai = { provider = "codex", executable = mock("mock-codex") } })
    assert_nil(err)
    assert_equal(adapter.id, "codex")
    assert_equal(path, mock("mock-codex"))
  end)

  it("reports a missing installation with a hint", function()
    local adapter, _, err = registry.resolve({ ai = { provider = "codex", executable = "/definitely/missing" } })
    assert_nil(adapter)
    assert_equal(err.code, "not_found")
    assert_not_nil(err.detail.hint)
  end)

  it("detects installed providers and their auth state", function()
    local entries = registry.detect_all({ ai = { provider = "", executable = "" } })
    assert_equal(#entries, 4)
    local by_id = {}
    for _, entry in ipairs(entries) do
      by_id[entry.id] = entry
    end
    -- The real CLIs are installed on this machine; the test only asserts the
    -- report structure, not availability.
    for _, id in ipairs({ "codex", "claude", "antigravity", "opencode" }) do
      assert_not_nil(by_id[id])
      assert_equal(by_id[id].name ~= nil, true)
      assert_true(by_id[id].found == true or by_id[id].error ~= nil)
    end
  end)
end)

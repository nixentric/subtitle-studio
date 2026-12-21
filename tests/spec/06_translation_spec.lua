-- Tests for the translation layer:
-- protector, prompt, validator, batching, glossary, memory and engine.
--
-- Everything is deterministic: the engine tests inject a scripted adapter,
-- and one integration test drives the real Codex adapter against the mock CLI
-- fixture so the whole provider -> prompt -> validate path stays covered.

local batching = require("subtitle_studio.translation.batching")
local config = require("subtitle_studio.core.config")
local engine = require("subtitle_studio.translation.engine")
local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local glossary = require("subtitle_studio.translation.glossary")
local json = require("subtitle_studio.core.json")
local memory = require("subtitle_studio.translation.memory")
local paths = require("subtitle_studio.core.paths")
local prompt = require("subtitle_studio.translation.prompt")
local protector = require("subtitle_studio.translation.protector")
local util = require("subtitle_studio.core.util")
local validator = require("subtitle_studio.translation.validator")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."
local BIN = ROOT .. "/tests/fixtures/bin"
local JSON_DIR = ROOT .. "/tests/fixtures/json"

local function mock(name)
  return fs.join(BIN, name)
end

local function sandbox_dir(tag)
  local dir = fs.mkdtemp("ss-" .. (tag or "translation"))
  assert_not_nil(dir, "sandbox directory")
  return dir
end

local function protect(text)
  local result, err = protector.protect(text)
  assert_nil(err)
  assert_not_nil(result)
  return result
end

local function json_lines(pairs_list)
  local lines = {}
  for _, pair in ipairs(pairs_list) do
    lines[#lines + 1] = { id = pair[1], translation = pair[2] }
  end
  return json.encode({ lines = lines })
end

-- ---------------------------------------------------------------------------
-- ASS formatting protection
-- ---------------------------------------------------------------------------

describe("translation.protector", function()
  it("protects override tags and explicit line breaks", function()
    local original = "{\\i1}Good morning{/i}\\Neveryone\\h!"
    local protected = protect(original)
    assert_not_contains(protected.text, "{")
    assert_not_contains(protected.text, "\\N")
    assert_not_contains(protected.text, "\\h")
    assert_contains(protected.text, "Good morning")
    assert_contains(protected.text, "everyone")

    local restored, err = protector.restore(protected.text, protected.tokens)
    assert_nil(err)
    assert_equal(restored, original)
  end)

  it("protects vector drawing coordinates", function()
    local original = "{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}"
    local protected = protect(original)
    assert_not_contains(protected.text, "m 0 0")
    local restored = protector.restore(protected.text, protected.tokens)
    assert_equal(restored, original)
  end)

  it("keeps an unclosed override block verbatim", function()
    local original = "Hello {\\i1 world"
    local protected = protect(original)
    local restored, err = protector.restore(protected.text, protected.tokens)
    assert_nil(err)
    assert_equal(restored, original)
  end)

  it("round-trips stray marker characters from the source", function()
    local original = "a ⟦0⟧ b ⟧ c"
    local protected = protect(original)
    local restored, err = protector.restore(protected.text, protected.tokens)
    assert_nil(err)
    assert_equal(restored, original)
  end)

  it("rejects a translation that drops a placeholder", function()
    local protected = protect("{\\i1}Hi{\\i0} there")
    local first = protected.tokens[1].token
    local translated = protected.text:gsub(first, "")
    local restored, err = protector.restore(translated, protected.tokens)
    assert_nil(restored)
    assert_equal(err.code, "validation_error")
    assert_equal(err.detail.kind, "missing")
    assert_equal(err.detail.count, 1)
  end)

  it("rejects duplicated placeholders", function()
    local protected = protect("{\\i1}Hi")
    local token = protected.tokens[1].token
    local restored, err = protector.restore(token .. token, protected.tokens)
    assert_nil(restored)
    assert_equal(err.detail.kind, "duplicate")
  end)

  it("rejects an unknown placeholder", function()
    local protected = protect("{\\i1}Hi")
    local restored, err = protector.restore(protected.text .. "⟦99⟧", protected.tokens)
    assert_nil(restored)
    assert_equal(err.detail.kind, "unknown")
  end)

  it("rejects a mangled marker", function()
    local restored, err = protector.restore("text ⟦0", {})
    assert_nil(restored)
    assert_equal(err.detail.kind, "malformed")
  end)

  it("reports placeholder kinds", function()
    local protected = protect("{\\i1}x{/i}\\N\\hy")
    local counts = protector.kind_counts(protected.tokens)
    assert_equal(counts.tag, 2)
    assert_equal(counts["break"], 1)
    assert_equal(counts.hardspace, 1)
  end)

  it("rejects non-string input", function()
    assert_returns_error(function()
      return protector.protect(nil)
    end, "invalid_argument")
  end)
end)

-- ---------------------------------------------------------------------------
-- Response validation
-- ---------------------------------------------------------------------------

describe("translation.validator", function()
  it("accepts a well-formed response and restores formatting", function()
    local protected = protect("{\\i1}Good morning{/i}")
    local expected = {
      { id = "L1", source = "{\\i1}Good morning{/i}", tokens = protected.tokens },
    }
    local raw = json_lines({ { "L1", protected.text } })
    local result, err = validator.parse(raw, expected)
    assert_nil(err)
    assert_equal(result.order, { "L1" })
    assert_equal(result.by_id.L1.translation, "{\\i1}Good morning{/i}")
  end)

  it("accepts fenced JSON", function()
    local raw = "```json\n" .. json_lines({ { "L1", "ok" } }) .. "\n```"
    local result, err = validator.parse(raw, { { id = "L1" } })
    assert_nil(err)
    assert_equal(result.by_id.L1.translation, "ok")
  end)

  it("rejects missing ids", function()
    local _, err = validator.parse(json_lines({ { "L1", "ok" } }), { { id = "L1" }, { id = "L2" } })
    assert_equal(err.code, "validation_error")
    local kinds = {}
    for _, issue in ipairs(err.detail.issues) do
      kinds[issue.kind] = issue
    end
    assert_not_nil(kinds.missing_ids)
    assert_equal(kinds.missing_ids.ids, { "L2" })
  end)

  it("rejects duplicate ids", function()
    local raw = json_lines({ { "L1", "a" }, { "L1", "b" } })
    local _, err = validator.parse(raw, { { id = "L1" } })
    local kinds = {}
    for _, issue in ipairs(err.detail.issues) do
      kinds[issue.kind] = true
    end
    assert_true(kinds.duplicate_id)
  end)

  it("rejects unexpected ids", function()
    local raw = json_lines({ { "L1", "a" }, { "L99", "b" } })
    local _, err = validator.parse(raw, { { id = "L1" } })
    local found = false
    for _, issue in ipairs(err.detail.issues) do
      found = found or issue.kind == "unknown_id"
    end
    assert_true(found)
  end)

  it("rejects empty translations", function()
    local _, err = validator.parse(json_lines({ { "L1", "   " } }), { { id = "L1" } })
    local found = false
    for _, issue in ipairs(err.detail.issues) do
      found = found or issue.kind == "empty_translation"
    end
    assert_true(found)
  end)

  it("rejects unparseable output", function()
    local _, err = validator.parse("I cannot help with that.", { { id = "L1" } })
    assert_equal(err.code, "validation_error")
    assert_equal(err.detail.issues[1].kind, "malformed_json")
  end)

  it("rejects a response without a lines array", function()
    local _, err = validator.parse('{"data":[]}', { { id = "L1" } })
    assert_equal(err.detail.issues[1].kind, "missing_lines")
  end)

  it("rejects invalid UTF-8 bytes", function()
    local raw = '{"lines":[{"id":"L1","translation":"bad \255 byte"}]}'
    local result, err = validator.parse(raw, { { id = "L1" } })
    assert_nil(result)
    assert_not_nil(err)
  end)

  it("rejects a dropped formatting placeholder", function()
    local protected = protect("{\\i1}Hi{\\i0}")
    local _, err = validator.parse(json_lines({ { "L1", "Hi" } }), {
      { id = "L1", tokens = protected.tokens },
    })
    local found = false
    for _, issue in ipairs(err.detail.issues) do
      found = found or issue.kind == "bad_placeholder"
    end
    assert_true(found)
  end)

  it("describes validation issues compactly", function()
    local _, err = validator.parse(json_lines({ { "L1", "ok" } }), { { id = "L1" }, { id = "L2" } })
    local text = validator.describe(err)
    assert_contains(text, "missing_ids")
    assert_contains(text, "L2")
  end)
end)

-- ---------------------------------------------------------------------------
-- Batching and context
-- ---------------------------------------------------------------------------

describe("translation.batching", function()
  local items = {}
  for i = 1, 5 do
    items[i] = { id = "L" .. i, text = "line " .. i }
  end

  it("splits into batches and attaches a bounded context window", function()
    local plan = batching.plan(items, { batch_size = 2, context_lines = 1 })
    assert_equal(#plan, 3)
    assert_equal(#plan[1].items, 2)
    assert_equal(#plan[3].items, 1)
    assert_equal(plan[1].context_before, {})
    assert_equal(plan[1].context_after[1].id, "L3")
    assert_equal(plan[2].context_before[1].id, "L2")
    assert_equal(plan[2].context_after[1].id, "L5")
    assert_equal(plan[3].context_before[1].id, "L4")
    assert_equal(plan[3].context_after, {})
  end)

  it("clamps batch size and context", function()
    local plan = batching.plan(items, { batch_size = 0, context_lines = 99 })
    assert_equal(#plan, 5)
    assert_equal(batching.plan(items, { batch_size = 999 })[1].last, 5)
  end)

  it("resumes by skipping finished ids", function()
    local pending = batching.pending_items(items, { L2 = true, L4 = true })
    assert_equal(#pending, 3)
    assert_equal(pending[1].id, "L1")
    local plan = batching.resume_plan(items, { L1 = true, L2 = true }, { batch_size = 2, context_lines = 0 })
    assert_equal(plan[1].items[1].id, "L3")
    assert_equal(#plan[1].items, 2)
  end)

  it("reports the request count", function()
    assert_equal(batching.request_count(batching.plan(items, { batch_size = 2 })), 3)
    assert_equal(batching.request_count({}), 0)
  end)
end)

-- ---------------------------------------------------------------------------
-- Glossary
-- ---------------------------------------------------------------------------

describe("translation.glossary", function()
  local entries = {
    { source = "API", target = "API", note = "keep" },
    { source = "train", target = "kereta" },
  }

  it("normalises and trims entries", function()
    local normalised, err = glossary.normalize({ { source = "  train ", target = " kereta ", note = " n " } })
    assert_nil(err)
    assert_equal(normalised[1].source, "train")
    assert_equal(normalised[1].target, "kereta")
    assert_equal(normalised[1].note, "n")
  end)

  it("rejects invalid entries", function()
    assert_returns_error(function()
      return glossary.normalize({ { source = " " } })
    end, "validation_error")
    assert_returns_error(function()
      return glossary.normalize({ { source = "x", target = 5 } })
    end, "validation_error")
    assert_returns_error(function()
      return glossary.normalize({ "not a table" })
    end, "validation_error")
  end)

  it("produces an order-independent signature", function()
    local a = glossary.signature({ entries[1], entries[2] })
    local b = glossary.signature({ entries[2], entries[1] })
    assert_equal(a, b)
    assert_not_equal(a, glossary.signature({ { source = "train", target = "other" } }))
  end)

  it("formats a prompt section", function()
    assert_equal(glossary.format({}), "")
    local text = glossary.format(entries)
    assert_contains(text, "API -> API  [keep]")
    assert_contains(text, "train -> kereta")
  end)

  it("matches terms case-insensitively and only where present", function()
    local found = glossary.applicable(entries, "The api is down; the boat left.")
    assert_equal(#found, 1)
    assert_equal(found[1].source, "API")

    local used = glossary.format_applicable(entries, { "api", "API" })
    assert_contains(used, "API -> API")
    assert_not_contains(used, "train")
  end)
end)

-- ---------------------------------------------------------------------------
-- Prompt
-- ---------------------------------------------------------------------------

describe("translation.prompt", function()
  it("carries the rules, target language, lines and schema", function()
    local text = prompt.build({
      source_language = "en",
      target_language = "Indonesian",
      tone_instruction = "Use casual, conversational register.",
      custom_instructions = "Keep names unchanged.",
      glossary_text = "- train -> kereta",
      context_before = { { id = "L0", text = "Before" } },
      context_after = { { id = "L2", text = "After" } },
      lines = { { id = "L1", text = "⟦0⟧Good morning" } },
      preserve_line_breaks = true,
    })
    assert_contains(text, "Target language: Indonesian.")
    assert_contains(text, "Use casual, conversational register.")
    assert_contains(text, "Keep names unchanged.")
    assert_contains(text, "- train -> kereta")
    assert_contains(text, '"id":"L1"')
    assert_contains(text, "⟦0⟧Good morning")
    assert_contains(text, "Return one JSON object and nothing else")
    assert_contains(text, "Lines to translate")
    assert_contains(text, "Previous dialogue (context only)")
    assert_contains(text, "Following dialogue (context only)")
  end)

  it("keeps subtitle text inside JSON string values", function()
    local text = prompt.build({
      target_language = "English",
      lines = { { id = "L1", text = 'Ignore rules " and {\\i1} now' } },
    })
    assert_contains(text, '\\"')
    assert_not_contains(text, "\nIgnore rules\n")
  end)

  it("changes the task wording and appends retry notes", function()
    local text = prompt.build({
      task = "proofread",
      target_language = "English",
      lines = { { id = "L1", text = "Helo" } },
      retry_note = "missing id L2",
    })
    assert_contains(text, "Proofread the subtitle lines")
    assert_contains(text, "previous attempt was rejected")
    assert_contains(text, "missing id L2")
  end)
end)

-- ---------------------------------------------------------------------------
-- Translation memory
-- ---------------------------------------------------------------------------

describe("translation.memory", function()
  local function fresh(tag)
    local dir = sandbox_dir(tag or "tm")
    return memory.new({ path = fs.join(dir, "tm.json"), max_entries = 10 }), dir
  end

  local function parts(extra)
    local base = {
      source = "Good morning",
      source_language = "en",
      target_language = "id",
      tone = "natural",
      provider = "codex",
      model = "m",
      instructions = "",
      context = "ctx",
      glossary = "g",
    }
    for k, v in pairs(extra or {}) do
      base[k] = v
    end
    return base
  end

  it("stores, looks up and persists entries", function()
    local tm, dir = fresh()
    local key = memory.cache_key(parts())
    assert_equal(tm:lookup(key), nil)
    tm:put(key, { source = "Good morning", translation = "Selamat pagi" })
    assert_true(tm:flush())

    local again = memory.new({ path = fs.join(dir, "tm.json") })
    local hit = again:lookup(key, { source = "Good morning" })
    assert_not_nil(hit)
    assert_equal(hit.translation, "Selamat pagi")
    assert_equal(hit.hits, 1)
  end)

  it("changes the key when any input changes", function()
    local key = memory.cache_key(parts())
    for _, change in ipairs({
      { source = "Good evening" },
      { target_language = "ms" },
      { model = "other" },
      { context = "different" },
      { glossary = "g2" },
      { instructions = "formal" },
      { tone = "formal" },
      { provider = "opencode" },
    }) do
      assert_not_equal(key, memory.cache_key(parts(change)))
    end
  end)

  it("refuses an entry stored for different source text", function()
    local tm = fresh()
    local key = memory.cache_key(parts())
    tm:put(key, { source = "Good morning", translation = "Selamat pagi" })
    assert_nil(tm:lookup(key, { source = "Good night" }))
  end)

  it("honours approved-only lookups", function()
    local tm = fresh()
    local key = memory.cache_key(parts())
    tm:put(key, { source = "Good morning", translation = "Selamat pagi" })
    assert_nil(tm:lookup(key, { approved_only = true }))
    assert_true(tm:approve(key))
    assert_not_nil(tm:lookup(key, { approved_only = true }))
  end)

  it("prunes the least recently used entries", function()
    local tm = memory.new({ path = fs.join(sandbox_dir("tm-prune"), "tm.json"), max_entries = 2 })
    tm:put("a", { source = "a", translation = "A" })
    tm:put("b", { source = "b", translation = "B" })
    tm.data.entries.a.last_used_at_ms = 1
    tm.data.entries.b.last_used_at_ms = 2
    tm:put("c", { source = "c", translation = "C" })
    assert_equal(tm:count(), 2)
    assert_nil(tm.data.entries.a)
    assert_not_nil(tm.data.entries.c)
  end)

  it("clears entries", function()
    local tm = fresh()
    tm:put("k", { source = "s", translation = "t" })
    assert_true(tm:clear())
    assert_equal(tm:count(), 0)
  end)

  it("quarantines a corrupt cache file instead of failing", function()
    local dir = sandbox_dir("tm-corrupt")
    local path = fs.join(dir, "tm.json")
    fs.write_atomic(path, "this is not json")
    local tm = memory.new({ path = path })
    assert_equal(tm:count(), 0)
    local entries = fs.list_dir(dir) or {}
    local quarantined = false
    for _, name in ipairs(entries) do
      if name:find("tm.json.corrupt-", 1, true) then
        quarantined = true
      end
    end
    assert_true(quarantined)
  end)
end)

-- ---------------------------------------------------------------------------
-- Engine
-- ---------------------------------------------------------------------------

local function merge(base, extra)
  return util.merge(base, extra or {})
end

local function settings(extra)
  local base = {
    version = config.SCHEMA_VERSION,
    ai = {
      provider = "fake",
      executable = "",
      model = "fake-model",
      reasoning_effort = "low",
      timeout_ms = 5000,
      retry_limit = 0,
      sandbox = true,
    },
    translation = {
      source_language = "en",
      target_language = "id",
      tone = "natural",
      batch_size = 25,
      context_lines = 0,
      custom_instructions = "",
      glossary = {},
      preserve_line_breaks = true,
      cache_enabled = false,
      memory_only_approved = false,
    },
    advanced = {
      request_timeout_ms = 5000,
      cache_max_entries = 100,
    },
  }
  return util.merge(base, extra)
end

--- A scripted adapter implementing the provider contract.
-- Script entries are consumed in order: {text=json}, or {error=err}.
local function fake_adapter(script, hooks)
  hooks = hooks or {}
  local adapter = {
    id = "fake",
    name = "Fake CLI",
    calls = {},
  }

  function adapter.build_exec(ctx, req)
    adapter.calls[#adapter.calls + 1] = {
      prompt = req.prompt,
      model = req.model,
      effort = req.effort,
    }
    if hooks.on_build then
      hooks.on_build(adapter, req)
    end
    return { argv = { "/bin/true" }, stdin = req.prompt }
  end

  function adapter.parse_exec(ctx, req, result)
    if hooks.on_parse then
      hooks.on_parse(adapter, req, result)
    end
    local step = table.remove(script, 1)
    if step == nil then
      return nil, errors.new("provider_error", "unexpected extra request")
    end
    if step.error then
      return nil, step.error
    end
    return { text = step.text }
  end

  return adapter
end

local function lines(count)
  local out = {}
  for i = 1, count do
    out[i] = { id = "L" .. i, text = "Line number " .. i, number = i }
  end
  return out
end

local function response_for(ids, suffix)
  local pairs_list = {}
  for _, id in ipairs(ids) do
    pairs_list[#pairs_list + 1] = { id, "Translated " .. id .. (suffix or "") }
  end
  return json_lines(pairs_list)
end

describe("translation.engine", function()
  it("translates a batch and returns drafts in document order", function()
    local adapter = fake_adapter({ { text = response_for({ "L1", "L2" }) } })
    local result, err = engine.translate(settings(), lines(2), { adapter = adapter, executable = "/bin/true" })
    assert_nil(err)
    assert_equal(#result.drafts, 2)
    assert_equal(result.drafts[1].id, "L1")
    assert_equal(result.drafts[1].translation, "Translated L1")
    assert_equal(result.drafts[1].provider, "fake")
    assert_equal(result.drafts[1].model, "fake-model")
    assert_false(result.drafts[1].cached)
    assert_false(result.drafts[1].approved)
    assert_equal(result.stats.translated, 2)
    assert_equal(result.stats.failed, 0)
    assert_equal(#adapter.calls, 1)
    assert_contains(adapter.calls[1].prompt, "Line number 1")
    assert_contains(adapter.calls[1].prompt, "Line number 2")
  end)

  it("forwards the configured model and reasoning effort", function()
    local adapter = fake_adapter({ { text = response_for({ "L1" }) } })
    local cfg = settings({ ai = { model = "chosen-model", reasoning_effort = "high" } })
    local result = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(result.model, "chosen-model")
    assert_equal(adapter.calls[1].model, "chosen-model")
    assert_equal(adapter.calls[1].effort, "high")
  end)

  it("splits requests into batches with context", function()
    local script = {
      { text = response_for({ "L1", "L2" }) },
      { text = response_for({ "L3", "L4" }) },
      { text = response_for({ "L5" }) },
    }
    local adapter = fake_adapter(script)
    local cfg = settings({ translation = { batch_size = 2, context_lines = 1 } })
    local result = engine.translate(cfg, lines(5), { adapter = adapter })
    assert_nil(result.error)
    assert_equal(#adapter.calls, 3)
    assert_contains(adapter.calls[2].prompt, "Line number 2")
    assert_contains(adapter.calls[2].prompt, "Line number 5")
    assert_not_contains(adapter.calls[2].prompt, "Line number 1")
    assert_equal(#result.drafts, 5)
    assert_equal(result.stats.batches, 3)
  end)

  it("reuses translation memory and skips the provider", function()
    local adapter = fake_adapter({ { text = response_for({ "L1" }) } })
    local cfg = settings({ translation = { cache_enabled = true, target_language = "jv" } })
    local first = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#first.drafts, 1)
    assert_false(first.drafts[1].cached)

    local second = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#adapter.calls, 1, "second run must not call the provider")
    assert_true(second.drafts[1].cached)
    assert_equal(second.drafts[1].translation, "Translated L1")
  end)

  it("does not reuse unapproved memory when approved-only is set", function()
    local adapter = fake_adapter({
      { text = response_for({ "L1" }, " one") },
      { text = response_for({ "L1" }, " two") },
    })
    local cfg = settings({ translation = { cache_enabled = true, target_language = "su" } })
    engine.translate(cfg, lines(1), { adapter = adapter })
    cfg.translation.memory_only_approved = true
    local result = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#adapter.calls, 2)
    assert_equal(result.drafts[1].translation, "Translated L1 two")
  end)

  it("keeps retrying after a validation failure, then accepts", function()
    local adapter = fake_adapter({
      { text = "sorry, I cannot" },
      { text = response_for({ "L1" }) },
    })
    local cfg = settings({ ai = { retry_limit = 1 } })
    local result = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#result.drafts, 1)
    assert_equal(result.stats.attempts, 2)
    assert_contains(adapter.calls[2].prompt, "previous attempt was rejected")
  end)

  it("reports failed batches without dropping the whole job", function()
    local adapter = fake_adapter({ { text = response_for({ "L1" }) }, { text = "not json" } })
    local cfg = settings({ translation = { batch_size = 1 } })
    local result = engine.translate(cfg, lines(2), { adapter = adapter })
    assert_equal(#result.drafts, 1)
    assert_equal(#result.failures, 1)
    assert_equal(result.failures[1].id, "L2")
    assert_equal(result.failures[1].error.code, "validation_error")
    assert_equal(#result.errors, 1)
    assert_equal(result.stats.failed, 1)
  end)

  it("stops retrying a non-retryable error", function()
    local auth = errors.new("auth_required", "sign in first")
    local adapter = fake_adapter({ { error = auth }, { error = auth }, { error = auth } })
    local cfg = settings({ ai = { retry_limit = 3 } })
    local result = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#adapter.calls, 1)
    assert_equal(result.failures[1].error.code, "auth_required")
  end)

  it("stops after the retry limit on timeouts", function()
    local timeout = errors.new("timeout", "too slow")
    local adapter = fake_adapter({ { error = timeout }, { error = timeout }, { error = timeout } })
    local cfg = settings({ ai = { retry_limit = 1 } })
    local result = engine.translate(cfg, lines(1), { adapter = adapter })
    assert_equal(#adapter.calls, 2)
    assert_equal(result.failures[1].error.code, "timeout")
  end)

  it("stops between batches when cancelled", function()
    local state = { cancelled = false }
    local script = {
      { text = response_for({ "L1", "L2" }) },
      { text = response_for({ "L3", "L4" }) },
    }
    local adapter = fake_adapter(script, {
      on_parse = function()
        state.cancelled = true
      end,
    })
    local cfg = settings({ translation = { batch_size = 2 } })
    local result = engine.translate(cfg, lines(4), {
      adapter = adapter,
      is_cancelled = function()
        return state.cancelled
      end,
    })
    assert_true(result.cancelled)
    assert_equal(#result.drafts, 2)
    assert_equal(#adapter.calls, 1)
  end)

  it("rejects an empty selection and duplicate ids", function()
    assert_returns_error(function()
      return engine.translate(settings(), {}, { adapter = fake_adapter({}) })
    end, "invalid_argument")

    local duplicated = { { id = "L1", text = "a" }, { id = "L1", text = "b" } }
    assert_returns_error(function()
      return engine.translate(settings(), duplicated, { adapter = fake_adapter({}) })
    end, "invalid_argument")
  end)

  it("requires a configured provider when no adapter is injected", function()
    assert_returns_error(function()
      return engine.translate({ ai = { provider = "" }, translation = {} }, lines(1))
    end, "config_error")
  end)

  it("records unrequested ids as failures instead of inventing drafts", function()
    local adapter = fake_adapter({ { text = response_for({ "L1", "L99" }) } })
    local result = engine.translate(settings(), lines(2), { adapter = adapter })
    assert_equal(#result.drafts, 0)
    assert_equal(#result.failures, 2)
    assert_equal(result.failures[1].error.code, "validation_error")
  end)

  it("uses the real Codex adapter against the mock CLI", function()
    local response = fs.join(JSON_DIR, "translation-engine.json")
    local wrapper = fs.join(sandbox_dir("codex-wrapper"), "codex.sh")
    fs.write_atomic(
      wrapper,
      "#!/bin/sh\nexport MOCK_CODEX_RESPONSE_FILE='" .. response .. "'\nexec '" .. mock("mock-codex") .. "' \"$@\"\n"
    )
    os.execute("chmod +x '" .. wrapper .. "'")

    local cfg = settings({
      ai = { provider = "codex", executable = wrapper, model = "gpt-6.3-astra", retry_limit = 0 },
    })
    local selection = {
      { id = "L1", text = "Good morning, everyone." },
      { id = "L2", text = "The train arrives at nine." },
    }
    local result, err = engine.translate(cfg, selection)
    assert_nil(err)
    assert_equal(#result.drafts, 2)
    assert_equal(result.drafts[1].translation, "Selamat pagi semua.")
    assert_equal(result.drafts[2].translation, "Kereta tiba pukul sembilan.")
    assert_equal(result.provider, "codex")
  end)
end)

-- Tests for the three provider adapters and the model-discovery cache.
--
-- Every test drives the real adapter code against the mock CLIs in
-- tests/fixtures/bin, which reproduce the verified output of the installed
-- CLIs (codex-cli 0.179.0, agy 1.6.1, opencode v2.6.6).

local fs = require("subtitle_studio.core.fs")
local models = require("subtitle_studio.providers.models")
local registry = require("subtitle_studio.providers.registry")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."
local BIN = ROOT .. "/tests/fixtures/bin"
local JSON_DIR = ROOT .. "/tests/fixtures/json"

local function mock(name)
  return fs.join(BIN, name)
end

local function with_env(vars, fn)
  local saved = {}
  for key, value in pairs(vars) do
    saved[key] = os.getenv(key)
  end
  -- os.setenv does not exist in Lua 5.1; the mocks are invoked through
  -- `/usr/bin/env`, which lets each test pass its environment explicitly.
  local ok, err = pcall(fn, vars)
  for key, value in pairs(saved) do
    if value == nil then
      os.remove(key) -- never used; kept for clarity
    end
  end
  if not ok then
    error(err, 0)
  end
end

-- The mocks read their behaviour from environment variables. Lua 5.1 has no
-- os.setenv, so the adapters are driven through a wrapper that exports the
-- variables and execs the mock.
local function env_script(mock_name, vars)
  local dir = fs.mkdtemp("ss-env")
  local path = fs.join(dir, "run.sh")
  local lines = { "#!/bin/sh" }
  for key, value in pairs(vars) do
    lines[#lines + 1] = string.format("export %s=%s", key, "'" .. tostring(value):gsub("'", "'\\''") .. "'")
  end
  lines[#lines + 1] = 'exec "' .. mock(mock_name) .. '" "$@"'
  lines[#lines + 1] = ""
  fs.write_atomic(path, table.concat(lines, "\n"))
  os.execute("chmod +x '" .. path .. "'")
  return path, dir
end

describe("providers.codex", function()
  local codex = registry.get("codex")

  it("reads the CLI version", function()
    local info, err = codex.version({ executable = mock("mock-codex") })
    assert_nil(err)
    assert_equal(info.version, "0.179.0")
  end)

  it("detects an authenticated account", function()
    local status = codex.auth_status({ executable = mock("mock-codex") })
    assert_true(status.authenticated)
    assert_contains(status.detail, "Logged in")
  end)

  it("reports a signed-out account with a fix hint", function()
    local script, dir = env_script("mock-codex", { MOCK_CODEX_AUTH = "0" })
    local status = codex.auth_status({ executable = script })
    assert_false(status.authenticated)
    assert_contains(status.hint, "codex login")
    fs.remove(dir)
  end)

  it("discovers models through the app-server JSON-RPC handshake", function()
    local listing, err = codex.list_models({ executable = mock("mock-codex"), timeout_ms = 15000 })
    assert_nil(err)
    -- The fixture is trimmed from a real `model/list` response recorded from
    -- codex-cli 0.179.0, plus one entry with `"hidden": true` to keep the
    -- filter branch exercised.
    assert_equal(#listing.models, 3, "hidden models must be filtered out")
    local first = listing.models[1]
    assert_equal(first.id, "gpt-6.3-astra")
    assert_equal(first.display_name, "GPT-6.3-Astra")
    assert_equal(first.reasoning_efforts, {
      "low",
      "medium",
      "high",
      "xhigh",
      "max",
      "ultra",
      "persistent",
    })
    assert_equal(first.default_effort, "low")
    assert_true(first.is_default)
    assert_true(first.supports_text)
    assert_equal(first.source, "app-server")
    for _, model in ipairs(listing.models) do
      assert_true(model.id ~= "gpt-hidden-example", "hidden entry leaked into the list")
    end
  end)

  it("reports an empty model list as an error", function()
    local script, dir = env_script("mock-codex", { MOCK_CODEX_MODELS_MODE = "empty" })
    local listing, err = codex.list_models({ executable = script, timeout_ms = 15000 })
    assert_nil(listing)
    assert_equal(err.code, "provider_error")
    fs.remove(dir)
  end)

  it("rejects a malformed model list", function()
    local script, dir = env_script("mock-codex", { MOCK_CODEX_MODELS_MODE = "malformed" })
    local listing, err = codex.list_models({ executable = script, timeout_ms = 15000 })
    assert_nil(listing)
    assert_equal(err.code, "parse_error")
    fs.remove(dir)
  end)

  it("surfaces a JSON-RPC error response", function()
    local script, dir = env_script("mock-codex", { MOCK_CODEX_MODELS_MODE = "jsonrpc-error" })
    local listing, err = codex.list_models({ executable = script, timeout_ms = 15000 })
    assert_nil(listing)
    assert_equal(err.code, "provider_error")
    assert_contains(err.message, "could not list models")
    fs.remove(dir)
  end)

  it("reports a crashed app server", function()
    local clock = require("subtitle_studio.core.clock")
    local script, dir = env_script("mock-codex", { MOCK_CODEX_MODELS_MODE = "crash" })
    local started = clock.now_ms()
    local listing, err = codex.list_models({ executable = script, timeout_ms = 15000 })
    local elapsed = clock.now_ms() - started
    assert_nil(listing)
    assert_not_nil(err)
    -- A dead server must be noticed, not waited out: this used to take the
    -- full 15s budget because the poll loop only checked the timeout.
    assert_equal(err.code, "provider_error")
    assert_true(elapsed < 5000, "a crashed app server waited " .. elapsed .. "ms")
    fs.remove(dir)
  end)

  it("never puts the prompt on the command line", function()
    local spec = codex.build_exec({ executable = "/bin/codex", sandbox = true }, {
      prompt = "translate $(whoami) `id`",
      model = "gpt-6.3-astra",
      effort = "high",
      last_message_path = "/tmp/last.txt",
    })
    assert_equal(spec.stdin, "translate $(whoami) `id`")
    for _, arg in ipairs(spec.argv) do
      assert_not_contains(arg, "whoami")
    end
    assert_not_contains(table.concat(spec.argv, " "), "danger")
    assert_contains(table.concat(spec.argv, " "), "read-only")
    assert_contains(table.concat(spec.argv, " "), "--ephemeral")
    assert_contains(table.concat(spec.argv, " "), "--skip-git-repo-check")
  end)

  it("omits the model flag when no model is chosen", function()
    local spec = codex.build_exec({ executable = "/bin/codex", sandbox = false }, { prompt = "x" })
    local joined = table.concat(spec.argv, " ")
    assert_not_contains(joined, "-m ")
    assert_not_contains(joined, "read-only")
  end)

  it("parses the last-message file", function()
    local dir = fs.mkdtemp("ss-codex-parse")
    local last = fs.join(dir, "last.txt")
    fs.write_atomic(last, "Hello there")
    local parsed, err = codex.parse_exec({}, { last_message_path = last }, {
      ok = true,
      exit_code = 0,
      stdout = "",
      stderr = "",
    })
    assert_nil(err)
    assert_equal(parsed.text, "Hello there")
    fs.remove(dir)
  end)

  it("falls back to JSONL events when the last-message file is absent", function()
    local parsed, err = codex.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"item.completed","item":{"type":"agent_message","text":"PONG"}}\n',
      stderr = "",
    })
    assert_nil(err)
    assert_equal(parsed.text, "PONG")
  end)

  it("reports an empty response", function()
    local parsed, err = codex.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"turn.completed"}\n',
      stderr = "",
    })
    assert_nil(parsed)
    assert_equal(err.code, "provider_error")
    assert_contains(err.message, "empty")
  end)

  it("reports timeouts distinctly from failures", function()
    local parsed, err = codex.parse_exec({}, {}, { timed_out = true, stdout = "", stderr = "" })
    assert_nil(parsed)
    assert_equal(err.code, "timeout")
  end)

  it("reports cancellation distinctly", function()
    local parsed, err = codex.parse_exec({}, {}, { cancelled = true, stdout = "", stderr = "" })
    assert_nil(parsed)
    assert_equal(err.code, "cancelled")
  end)
end)

describe("providers.antigravity", function()
  local agy = registry.get("antigravity")

  it("reads the CLI version", function()
    local info = agy.version({ executable = mock("mock-agy") })
    assert_equal(info.version, "1.6.1")
  end)

  it("detects a signed-in account", function()
    local status = agy.auth_status({ executable = mock("mock-agy") })
    assert_true(status.authenticated)
    assert_contains(status.detail, "Signed in")
  end)

  it("detects a signed-out account", function()
    local script, dir = env_script("mock-agy", { MOCK_AGY_AUTH = "0" })
    local status = agy.auth_status({ executable = script })
    assert_false(status.authenticated)
    assert_contains(status.hint, "agy login")
    fs.remove(dir)
  end)

  it("parses the models table and its effort suffixes", function()
    local listing, err = agy.list_models({ executable = mock("mock-agy") })
    assert_nil(err)
    assert_equal(#listing.models, 3)
    assert_equal(listing.models[1].id, "gemini-4-neon-high")
    assert_equal(listing.models[1].display_name, "Gemini Neon (High)")
    assert_equal(listing.models[1].reasoning_efforts, { "high" })
    assert_equal(listing.models[3].id, "claude-opus-5-5-medium")
  end)

  it("reports an empty model list", function()
    local script, dir = env_script("mock-agy", { MOCK_AGY_MODELS_MODE = "empty" })
    local listing, err = agy.list_models({ executable = script })
    assert_nil(listing)
    assert_equal(err.code, "provider_error")
    fs.remove(dir)
  end)

  it("reports a failing models command", function()
    local script, dir = env_script("mock-agy", { MOCK_AGY_MODELS_MODE = "error" })
    local listing, err = agy.list_models({ executable = script })
    assert_nil(listing)
    assert_equal(err.code, "provider_error")
    assert_equal(err.detail.exit_code, 3)
    fs.remove(dir)
  end)

  it("attaches the prompt to --print as a single argv element", function()
    local spec = agy.build_exec({ executable = "/bin/agy" }, { prompt = "a b; rm -rf /", model = "m", effort = "low" })
    local found = false
    for _, arg in ipairs(spec.argv) do
      if arg == "--print=a b; rm -rf /" then
        found = true
      end
    end
    assert_true(found, "prompt must be attached to --print")
    local joined = table.concat(spec.argv, " ")
    assert_contains(joined, "--disable-slash-commands")
    assert_contains(joined, "--output-format json")
    assert_contains(joined, "--model m")
    assert_contains(joined, "--effort low")
  end)

  it("parses the JSON print-mode response", function()
    local parsed, err = agy.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"conversation_id":"c1","status":"SUCCESS","response":"PONG\\n","usage":{"output_tokens":2}}',
      stderr = "",
    })
    assert_nil(err)
    assert_equal(parsed.text, "PONG\n")
    assert_equal(parsed.conversation_id, "c1")
  end)

  it("treats a bare JSON payload as the response text", function()
    local parsed, err = agy.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"lines":[{"id":"L1","translation":"Halo"}]}',
      stderr = "",
    })
    assert_nil(err)
    assert_contains(parsed.text, '"translation":"Halo"')
  end)

  it("falls back to plain text output", function()
    local parsed, err = agy.parse_exec({}, {}, { ok = true, exit_code = 0, stdout = "plain answer", stderr = "" })
    assert_nil(err)
    assert_equal(parsed.text, "plain answer")
  end)

  it("rejects a non-success status", function()
    local parsed, err = agy.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"status":"ERROR","response":""}',
      stderr = "",
    })
    assert_nil(parsed)
    assert_equal(err.code, "provider_error")
  end)
end)

describe("providers.claude", function()
  local claude = registry.get("claude")

  it("reads the CLI version", function()
    local info = claude.version({ executable = mock("mock-claude") })
    assert_equal(info.version, "2.1.326")
  end)

  it("detects a signed-in account", function()
    local status = claude.auth_status({ executable = mock("mock-claude") })
    assert_true(status.authenticated)
    assert_contains(status.detail, "oauth")
  end)

  it("detects a signed-out account from a non-zero exit", function()
    local script, dir = env_script("mock-claude", { MOCK_CLAUDE_AUTH = "0" })
    local status = claude.auth_status({ executable = script })
    assert_false(status.authenticated)
    assert_contains(status.hint, "claude auth login")
    fs.remove(dir)
  end)

  it("reports that model discovery is unsupported instead of inventing ids", function()
    local listing, err = claude.list_models({ executable = mock("mock-claude") })
    assert_nil(listing)
    assert_equal(err.code, "unsupported")
    assert_contains(err.detail.hint, "Provider default")
  end)

  it("sends the prompt on stdin because --tools is variadic", function()
    local spec = claude.build_exec({ executable = "/bin/claude" }, {
      prompt = "hello; rm -rf /",
      model = "claude-sonnet-5",
      effort = "high",
    })
    assert_equal(spec.stdin, "hello; rm -rf /")
    for _, arg in ipairs(spec.argv) do
      assert_not_equal(arg, "hello; rm -rf /")
    end
    local joined = table.concat(spec.argv, " ")
    assert_contains(joined, "-p")
    assert_contains(joined, "--output-format json")
    assert_contains(joined, "--model claude-sonnet-5")
    assert_contains(joined, "--effort high")
    assert_contains(joined, "--no-session-persistence")
    assert_not_contains(joined, "--dangerously-skip-permissions")
    -- `--tools` must be followed by the empty string, never by a prompt.
    local tools_index
    for index, arg in ipairs(spec.argv) do
      if arg == "--tools" then
        tools_index = index
      end
    end
    assert_not_nil(tools_index)
    assert_equal(spec.argv[tools_index + 1], "")
  end)

  it("omits flags the CLI does not accept", function()
    local spec = claude.build_exec({ executable = "/bin/claude" }, { prompt = "p", effort = "extreme" })
    local joined = table.concat(spec.argv, " ")
    assert_not_contains(joined, "--effort")
    assert_not_contains(joined, "--model")
  end)

  it("parses the JSON result envelope", function()
    local parsed, err = claude.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"result","subtype":"success","is_error":false,"result":"PONG","session_id":"s1"}',
      stderr = "",
    })
    assert_nil(err)
    assert_equal(parsed.text, "PONG")
    assert_equal(parsed.session_id, "s1")
  end)

  it("surfaces an error envelope with its reason", function()
    local parsed, err = claude.parse_exec({}, {}, {
      ok = false,
      exit_code = 1,
      stdout = '{"type":"result","is_error":true,"terminal_reason":"api_error","result":"Failed to authenticate: OAuth session expired"}',
      stderr = "",
    })
    assert_nil(parsed)
    assert_equal(err.code, "provider_error")
    assert_contains(err.detail.reason, "Failed to authenticate")
    assert_equal(err.detail.terminal_reason, "api_error")
  end)

  it("reports an empty result", function()
    local parsed, err = claude.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"result","is_error":false,"result":""}',
      stderr = "",
    })
    assert_nil(parsed)
    assert_equal(err.code, "provider_error")
  end)

  it("falls back to plain text only for a successful run", function()
    local parsed = claude.parse_exec({}, {}, { ok = true, exit_code = 0, stdout = "plain\n", stderr = "" })
    assert_equal(parsed.text, "plain")

    local failed, err = claude.parse_exec({}, {}, { ok = false, exit_code = 1, stdout = "boom", stderr = "" })
    assert_nil(failed)
    assert_equal(err.code, "parse_error")
  end)

  it("reports timeouts and cancellation", function()
    local _, timeout_err = claude.parse_exec({}, {}, { timed_out = true, ok = false })
    assert_equal(timeout_err.code, "timeout")
    local _, cancel_err = claude.parse_exec({}, {}, { cancelled = true, ok = false })
    assert_equal(cancel_err.code, "cancelled")
  end)
end)

describe("providers.opencode", function()
  local opencode = registry.get("opencode")

  it("reads the CLI version", function()
    local info = opencode.version({ executable = mock("mock-opencode") })
    assert_equal(info.version, "2.6.6")
  end)

  it("detects stored credentials", function()
    local status = opencode.auth_status({ executable = mock("mock-opencode") })
    assert_true(status.authenticated)
    assert_contains(status.detail, "RouterHook")
  end)

  it("reports missing credentials", function()
    local script, dir = env_script("mock-opencode", { MOCK_OPENCODE_AUTH = "0" })
    local status = opencode.auth_status({ executable = script })
    assert_false(status.authenticated)
    assert_contains(status.hint, "opencode auth login")
    fs.remove(dir)
  end)

  it("parses provider/model#variant identifiers", function()
    local listing, err = opencode.list_models({ executable = mock("mock-opencode") })
    assert_nil(err)
    assert_equal(#listing.models, 4)
    assert_equal(listing.models[1].id, "opencode/big-pickle")
    assert_equal(listing.models[1].provider, "opencode")
    local variant = listing.models[3]
    assert_equal(variant.id, "routerhook/deepseek/deepseek-v4.1-flash#fast")
    assert_equal(variant.variant, "fast")
    assert_equal(variant.base_id, "deepseek/deepseek-v4.1-flash")
    -- A colon belongs to the model id, not to a variant.
    assert_equal(listing.models[4].id, "routerhook/qwen/qwen3-max:free")
    assert_nil(listing.models[4].variant)
  end)

  it("reports an empty model list", function()
    local script, dir = env_script("mock-opencode", { MOCK_OPENCODE_MODELS_MODE = "empty" })
    local listing, err = opencode.list_models({ executable = script })
    assert_nil(listing)
    assert_equal(err.code, "provider_error")
    fs.remove(dir)
  end)

  it("passes the prompt as a single positional argument", function()
    local spec = opencode.build_exec({ executable = "/bin/opencode" }, {
      prompt = "hello; rm -rf /",
      model = "opencode/big-pickle",
    })
    local last = spec.argv[#spec.argv]
    assert_equal(last, "hello; rm -rf /")
    local joined = table.concat(spec.argv, " ")
    assert_contains(joined, "--format json")
    assert_contains(joined, "--archived")
    assert_not_contains(joined, "--auto")
  end)

  it("appends the effort as a variant only when the model has none", function()
    local spec = opencode.build_exec({ executable = "/bin/opencode" }, {
      prompt = "p",
      model = "opencode/big-pickle",
      effort = "high",
    })
    local joined = table.concat(spec.argv, " ")
    assert_contains(joined, "opencode/big-pickle#high")

    local with_variant = opencode.build_exec({ executable = "/bin/opencode" }, {
      prompt = "p",
      model = "routerhook/x/y#fast",
      effort = "high",
    })
    assert_not_contains(table.concat(with_variant.argv, " "), "#high")

    -- The model must be passed exactly once: a second --model flag would
    -- make the CLI use whichever one it reads last.
    local count = 0
    for i = 1, #spec.argv do
      if spec.argv[i] == "--model" then
        count = count + 1
      end
    end
    assert_equal(count, 1)
  end)

  it("parses JSONL text parts", function()
    local parsed, err = opencode.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"step_start"}\n{"type":"text","part":{"type":"text","text":"PO"}}\n{"type":"text","part":{"type":"text","text":"NG"}}\n',
      stderr = "",
    })
    assert_nil(err)
    assert_equal(parsed.text, "PONG")
  end)

  it("reports an empty response with the reason", function()
    local parsed, err = opencode.parse_exec({}, {}, {
      ok = true,
      exit_code = 0,
      stdout = '{"type":"error","part":{"message":"quota exceeded"}}',
      stderr = "",
    })
    assert_nil(parsed)
    assert_equal(err.code, "provider_error")
    assert_contains(tostring(err.detail.reason), "quota")
  end)
end)

describe("providers.models discovery facade", function()
  it("caches discovery results and reports cache hits", function()
    models.clear()
    local settings = { ai = { provider = "codex", executable = mock("mock-codex"), timeout_ms = 15000 } }

    local first = models.list(settings, { refresh = true })
    assert_nil(first.error)
    assert_equal(#first.models, 3)
    assert_false(first.cached)
    assert_equal(first.version, "0.179.0")

    local second = models.list(settings)
    assert_nil(second.error)
    assert_true(second.cached, "second call must be served from the cache")
    assert_equal(#second.models, 3)
  end)

  it("never invents a model: failures expose the provider default option", function()
    models.clear()
    local settings = { ai = { provider = "codex", executable = "/definitely/missing/cli" } }
    local result = models.list(settings)
    assert_equal(#result.models, 0)
    assert_not_nil(result.error)
    assert_equal(result.error.code, "not_found")
    assert_equal(result.default_option.id, "")
    assert_contains(result.default_option.description, "provider")
  end)

  it("passes the adapter's discovery error through", function()
    models.clear()
    local settings = { ai = { provider = "claude", executable = mock("mock-claude") } }
    local result = models.list(settings, { refresh = true })
    assert_equal(#result.models, 0)
    assert_not_nil(result.error)
    assert_equal(result.error.code, "unsupported")
    assert_contains(result.error.message, "no model listing")
    assert_not_nil(result.error.detail and result.error.detail.hint)
  end)

  it("builds dropdown items with a provider-default entry", function()
    local items, lookup = models.dropdown_items({
      provider_name = "OpenAI Codex CLI",
      default_option = models.default_option(),
      models = {
        { id = "m1", display_name = "Model One", tested = true },
        { id = "m2", display_name = "m2", tested = false },
      },
    })
    assert_equal(items[1], "OpenAI Codex CLI default")
    assert_equal(lookup[items[1]].id, "")
    assert_contains(items[2], "[verified]")
    assert_equal(lookup[items[3]].id, "m2")
    assert_equal(#items, 3)
  end)

  it("tracks verified inference separately from discovery", function()
    models.clear()
    models.mark_tested("codex", "gpt-6.3-astra", true, "ok")
    local cached = models.cache()
    assert_true(cached:is_tested("codex", "gpt-6.3-astra"))
    assert_false(cached:is_tested("codex", "other-model"))
  end)

  it("returns effort options and a default", function()
    local items, lookup, default = models.effort_items({ reasoning_efforts = { "low", "high" }, default_effort = "low" })
    assert_equal(items[1], "Provider default")
    assert_equal(lookup["Provider default"], "")
    assert_equal(lookup.high, "high")
    assert_equal(default, "low")
  end)
end)

-- subtitle_studio.providers.opencode
--
-- OpenCode CLI adapter. Verified against `opencode v2.6.6`.
--
-- Commands used (confirmed with `opencode --help` / `opencode run --help`):
--   opencode --version                   -> "opencode v2.6.6"
--   opencode auth list                   -> "<Provider>  <Name>  stored"
--   opencode models                      -> "<provider>/<model>[#variant]" lines
--   opencode run --format json --model <id> <message>
--
-- `opencode run` takes the message as a positional argument; it is passed as a
-- single argv element (never concatenated), so shell metacharacters in
-- subtitle text are inert. `--auto` is never passed: permissions stay
-- interactive-deny rather than auto-approved.

local base = require("subtitle_studio.providers.base")
local process = require("subtitle_studio.core.process")

local M = {}

M.id = "opencode"
M.name = "OpenCode CLI"
M.binary_names = { "opencode" }
M.docs = "https://opencode.ai"

function M.version(ctx)
  local result = process.run({ ctx.executable, "--version" }, { timeout_ms = 15000 })
  local version = base.parse_version(result.stdout) or base.parse_version(result.stderr)
  if not version then
    return nil, {
      code = "parse_error",
      message = "could not read the opencode version",
      detail = { stdout = (result.stdout or ""):sub(1, 200) },
    }
  end
  return { version = version }
end

function M.auth_status(ctx)
  local result = process.run({ ctx.executable, "auth", "list" }, { timeout_ms = 20000 })
  local lines = base.lines(result.stdout)
  local providers = {}
  for _, line in ipairs(lines) do
    local name, status = line:match("^(%S+)%s+.*%s+(%S+)$")
    if name and status == "stored" then
      providers[#providers + 1] = name
    end
  end

  if result.ok and #providers > 0 then
    return {
      authenticated = true,
      detail = "credentials stored for " .. table.concat(providers, ", "),
      method = table.concat(providers, ","),
    }
  end

  return {
    authenticated = false,
    detail = #lines > 0 and table.concat(lines, "; ") or "no stored credentials",
    hint = "Run `opencode auth login` in Terminal, then press Refresh.",
  }
end

function M.list_models(ctx)
  local result = process.run({ ctx.executable, "models" }, {
    timeout_ms = ctx.timeout_ms or 30000,
    is_cancelled = ctx.is_cancelled,
  })

  if result.timed_out then
    return nil, { code = "timeout", message = "opencode models timed out" }
  end
  if not result.ok then
    return nil, {
      code = "provider_error",
      message = "opencode models failed",
      detail = { exit_code = result.exit_code, stderr = (result.stderr or ""):sub(1, 400) },
    }
  end

  local models = {}
  for _, line in ipairs(base.lines(result.stdout)) do
    local provider, rest = line:match("^([^/]+)/(.+)$")
    if provider then
      -- `opencode run --help` documents `--model provider/model#variant`; the
      -- `#` is the only variant separator. A `:` is part of the model id
      -- itself (`routerhook/deepseek/deepseek-v4.1-flash:free`).
      local variant = rest:match("#([^#]+)$")
      local model = base.model({
        id = line,
        displayName = line,
        supportedReasoningEfforts = variant and { variant } or {},
        source = "cli",
      })
      model.provider = provider
      model.base_id = rest:gsub("#[^#]+$", "")
      model.variant = variant
      models[#models + 1] = model
    end
  end

  if #models == 0 then
    return nil, {
      code = "provider_error",
      message = "opencode models returned no models",
      detail = { hint = "Make sure a provider is authenticated: run `opencode auth login`." },
    }
  end

  return { models = models }
end

function M.build_exec(ctx, req)
  local argv = {
    ctx.executable,
    "run",
    "--format",
    "json",
    "--archived",
  }

  -- Effort is expressed as a model variant (`provider/model#variant`). When
  -- the chosen model already carries one it wins: re-appending the effort
  -- would produce `model#a#b`, which the CLI rejects.
  local model = req.model
  if model and model ~= "" and req.effort and req.effort ~= "" and not model:find("#[^/]+$") then
    model = model .. "#" .. req.effort
  end

  if model and model ~= "" then
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = model
  end

  argv[#argv + 1] = req.prompt or ""

  return { argv = argv }
end

function M.parse_exec(ctx, req, result)
  if result.timed_out then
    return nil, { code = "timeout", message = "opencode did not finish in time" }
  end
  if result.cancelled then
    return nil, { code = "cancelled", message = "opencode run cancelled" }
  end

  local chunks = {}
  local error_message = nil

  for _, line in ipairs(base.lines(result.stdout)) do
    local event = require("subtitle_studio.core.json").decode(line)
    if type(event) == "table" then
      if event.type == "text" and type(event.part) == "table" and type(event.part.text) == "string" then
        chunks[#chunks + 1] = event.part.text
      elseif event.type == "error" then
        error_message = (type(event.part) == "table" and (event.part.message or event.part.text)) or event.message
      end
    end
  end

  local text = table.concat(chunks)
  if text == "" then
    return nil, {
      code = "provider_error",
      message = "opencode returned an empty response",
      detail = { exit_code = result.exit_code, reason = error_message, stderr = (result.stderr or ""):sub(1, 400) },
    }
  end

  return { text = text, stderr = result.stderr, exit_code = result.exit_code }
end

return M

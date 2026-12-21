-- subtitle_studio.providers.antigravity
--
-- Google Antigravity (`agy`) CLI adapter. Verified against `agy 1.6.1`.
--
-- Commands used (confirmed with `agy --help` / `agy models` / `agy login --help`):
--   agy --version                        -> "1.6.1"
--   agy login --status                   -> "Signed in as …" (exit 0 when signed in)
--   agy models                           -> "id<TAB>Display Name" lines
--   agy --print=<prompt> --output-format json --model <id> --effort <level>
--
-- The prompt MUST be attached to `--print` (`--print=PROMPT`) as a single
-- argv element: `agy` rejects a separate `--output-format` argument otherwise
-- ("--print took \"--output-format\" as its prompt"). This is also why the
-- prompt can never be interpreted as a flag.
--
-- `--disable-slash-commands` is always passed: subtitle text is untrusted
-- input and must not be able to expand slash commands or skills.

local base = require("subtitle_studio.providers.base")
local process = require("subtitle_studio.core.process")

local M = {}

M.id = "antigravity"
M.name = "Google Antigravity CLI"
M.binary_names = { "agy" }
M.docs = "https://antigravity.google"

M.EFFORTS = { "none", "low", "medium", "high", "xhigh", "max" }

function M.version(ctx)
  local result = process.run({ ctx.executable, "--version" }, { timeout_ms = 15000 })
  local version = base.parse_version(result.stdout) or base.parse_version(result.stderr)
  if not version then
    return nil, {
      code = "parse_error",
      message = "could not read the agy version",
      detail = { stdout = (result.stdout or ""):sub(1, 200) },
    }
  end
  return { version = version }
end

function M.auth_status(ctx)
  local result = process.run({ ctx.executable, "login", "--status" }, { timeout_ms = 20000 })
  local detail = ((result.stdout or "") .. " " .. (result.stderr or "")):gsub("%s+$", "")
  if result.ok then
    return {
      authenticated = true,
      detail = detail ~= "" and detail or "signed in",
      method = detail:match("as%s+(.+)$") or "google-oauth",
    }
  end
  return {
    authenticated = false,
    detail = detail ~= "" and detail or "not signed in",
    hint = "Run `agy login` in Terminal, then press Refresh.",
  }
end

--- Model discovery through `agy models`.
function M.list_models(ctx)
  local result = process.run({ ctx.executable, "models" }, {
    timeout_ms = ctx.timeout_ms or 30000,
    is_cancelled = ctx.is_cancelled,
  })

  if result.timed_out then
    return nil, { code = "timeout", message = "agy models timed out" }
  end
  if not result.ok then
    return nil, {
      code = "provider_error",
      message = "agy models failed",
      detail = { exit_code = result.exit_code, stderr = (result.stderr or ""):sub(1, 400) },
    }
  end

  local models = {}
  for _, line in ipairs(base.lines(result.stdout)) do
    -- Skip the "Fetching available models..." progress line.
    if not line:match("^Fetching") then
      local id, display = line:match("^([^%s]+)%s+(.+)$")
      if id == nil then
        id = line
        display = line
      end
      -- Effort is encoded in the identifier suffix (e.g. "-high", "-low").
      local effort = id:match("%-(%a+)$")
      local efforts = {}
      if effort and (effort == "low" or effort == "medium" or effort == "high" or effort == "xhigh" or effort == "max" or effort == "none") then
        efforts = { effort }
      end
      local model = base.model({
        id = id,
        displayName = display,
        supportedReasoningEfforts = efforts,
        source = "cli",
      })
      model.provider = M.name
      models[#models + 1] = model
    end
  end

  if #models == 0 then
    return nil, {
      code = "provider_error",
      message = "agy models returned no models",
      detail = { hint = "Make sure you are signed in: run `agy login`." },
    }
  end

  return { models = models }
end

function M.build_exec(ctx, req)
  local argv = {
    ctx.executable,
    "--output-format",
    "json",
    "--disable-slash-commands",
  }

  if ctx.sandbox ~= false then
    argv[#argv + 1] = "--sandbox"
  end

  if req.model and req.model ~= "" then
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = req.model
  end

  if req.effort and req.effort ~= "" then
    argv[#argv + 1] = "--effort"
    argv[#argv + 1] = req.effort
  end

  if req.timeout_ms and req.timeout_ms > 0 then
    argv[#argv + 1] = string.format("--print-timeout=%ds", math.max(1, math.floor(req.timeout_ms / 1000)))
  end

  -- Prompt attached to the flag: one argv element, never a positional.
  argv[#argv + 1] = "--print=" .. (req.prompt or "")

  return { argv = argv }
end

function M.parse_exec(ctx, req, result)
  if result.timed_out then
    return nil, { code = "timeout", message = "Antigravity did not finish in time" }
  end
  if result.cancelled then
    return nil, { code = "cancelled", message = "Antigravity run cancelled" }
  end

  local payload, parse_err = base.extract_json(result.stdout)
  if type(payload) ~= "table" then
    -- Some versions print the answer as plain text in print mode.
    local text = (result.stdout or ""):gsub("%s+$", "")
    if result.ok and text ~= "" then
      return { text = text, stderr = result.stderr, exit_code = result.exit_code }
    end
    return nil, {
      code = "parse_error",
      message = "could not parse the Antigravity response",
      detail = { reason = tostring(parse_err), stderr = (result.stderr or ""):sub(1, 400) },
    }
  end

  if payload.status and payload.status ~= "SUCCESS" then
    return nil, {
      code = "provider_error",
      message = "Antigravity reported " .. tostring(payload.status),
      detail = { reason = tostring(payload.error or payload.response or "") },
    }
  end

  local text = payload.response
  if type(text) ~= "string" or text == "" then
    -- Some `agy` builds print the answer as a bare JSON document, with no
    -- `status`/`response` wrapper; the payload itself is then the response.
    if payload.status == nil and payload.response == nil then
      local raw = (result.stdout or ""):gsub("^%s+", ""):gsub("%s+$", "")
      if raw ~= "" then
        return { text = raw, stderr = result.stderr, exit_code = result.exit_code }
      end
    end
    return nil, {
      code = "provider_error",
      message = "Antigravity returned an empty response",
      detail = { exit_code = result.exit_code },
    }
  end

  return {
    text = text,
    usage = payload.usage,
    conversation_id = payload.conversation_id,
    stderr = result.stderr,
    exit_code = result.exit_code,
  }
end

return M

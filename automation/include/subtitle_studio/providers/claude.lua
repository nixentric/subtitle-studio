-- subtitle_studio.providers.claude
--
-- Claude Code CLI (`claude`) adapter. Verified against `claude 2.1.326`.
--
-- Commands used (confirmed with `claude --help` / `claude auth --help`):
--   claude --version                              -> "2.1.326 (Claude Code)"
--   claude auth status                            -> JSON {"loggedIn":…, "authMethod":…}
--   claude -p --output-format json --tools ""     -> JSON result envelope on stdout
--
-- Claude Code has **no model listing command** (`claude --help` exposes only
-- `--model <alias|full name>`, no `models`). Subtitle Studio therefore never
-- invents model ids for this provider: `list_models` reports that discovery is
-- unsupported, the Settings dialog falls back to "Provider default" (the CLI
-- decides), and an exact id can be typed into the model override field.
--
-- The prompt is written to **stdin**: `--tools` is a variadic option and would
-- swallow a trailing positional prompt (`"…” was read as a value of --tools`).
--
-- `--tools ""` disables every built-in tool (no file access, no shell),
-- `--no-session-persistence` keeps subtitle text out of the CLI transcript
-- store, and `--dangerously-skip-permissions` is never passed.

local base = require("subtitle_studio.providers.base")
local process = require("subtitle_studio.core.process")

local M = {}

M.id = "claude"
M.name = "Claude Code CLI"
M.binary_names = { "claude" }
M.docs = "https://code.claude.com/docs"

-- Levels accepted by `claude --effort <level>` (from `claude --help`).
M.EFFORTS = { "low", "medium", "high", "xhigh", "max" }

local function effort_supported(level)
  for _, allowed in ipairs(M.EFFORTS) do
    if allowed == level then
      return true
    end
  end
  return false
end

function M.version(ctx)
  local result = process.run({ ctx.executable, "--version" }, { timeout_ms = 15000 })
  -- Output is "2.1.326 (Claude Code)".
  local version = base.parse_version(result.stdout) or base.parse_version(result.stderr)
  if not version then
    return nil, {
      code = "parse_error",
      message = "could not read the claude version",
      detail = { stdout = (result.stdout or ""):sub(1, 200) },
    }
  end
  return { version = version }
end

function M.auth_status(ctx)
  local result = process.run({ ctx.executable, "auth", "status" }, { timeout_ms = 20000 })
  -- `claude auth status` exits 1 when signed out, so the JSON body is parsed
  -- regardless of the exit status.
  local payload = base.extract_json(result.stdout)
  if type(payload) ~= "table" then
    payload = base.extract_json(result.stderr)
  end

  if type(payload) == "table" and payload.loggedIn == true then
    return {
      authenticated = true,
      detail = "signed in (" .. tostring(payload.authMethod or "oauth") .. ")",
      method = payload.authMethod,
    }
  end

  local detail = "not signed in"
  if type(payload) == "table" then
    detail = "signed out (authMethod=" .. tostring(payload.authMethod or "none") .. ")"
  elseif result.stdout ~= "" then
    detail = (result.stdout or ""):gsub("%s+$", ""):sub(1, 200)
  end

  return {
    authenticated = false,
    detail = detail,
    hint = "Run `claude auth login` in Terminal, then press Refresh.",
  }
end

--- Model discovery.
--
-- Claude Code has no command that lists models. Returning an invented list
-- would violate the "never hardcode or guess a model id" rule, so this
-- reports the limitation and the caller keeps the provider default.
function M.list_models(ctx)
  return nil, {
    code = "unsupported",
    message = "Claude Code has no model listing command",
    detail = {
      hint = "Leave the model as Provider default (the CLI picks its default), or enter an exact model name in the model override field.",
    },
  }
end

function M.build_exec(ctx, req)
  local argv = {
    ctx.executable,
    "-p",
    "--output-format",
    "json",
  }

  if req.model and req.model ~= "" then
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = req.model
  end

  if req.effort and effort_supported(req.effort) then
    argv[#argv + 1] = "--effort"
    argv[#argv + 1] = req.effort
  end

  -- `--tools ""` takes no tools; it must come after the single-value flags
  -- because the option is variadic (it would consume a following bare word).
  argv[#argv + 1] = "--tools"
  argv[#argv + 1] = ""
  argv[#argv + 1] = "--no-session-persistence"

  return { argv = argv, stdin = req.prompt or "" }
end

function M.parse_exec(ctx, req, result)
  if result.timed_out then
    return nil, { code = "timeout", message = "Claude Code did not finish in time" }
  end
  if result.cancelled then
    return nil, { code = "cancelled", message = "Claude Code run cancelled" }
  end

  local payload = base.extract_json(result.stdout)

  if type(payload) == "table" then
    -- `is_error` is set for authentication, quota and API failures; the exit
    -- status is 1 as well, but the JSON is the reliable signal.
    if payload.is_error == true then
      local reason = type(payload.result) == "string" and payload.result or ""
      if reason == "" then
        reason = tostring(payload.terminal_reason or "unknown error")
      end
      return nil, {
        code = "provider_error",
        message = "Claude Code reported an error",
        detail = {
          reason = reason,
          terminal_reason = payload.terminal_reason,
          exit_code = result.exit_code,
        },
      }
    end

    local text = payload.result
    if type(text) == "string" and text ~= "" then
      return {
        text = text,
        usage = payload.usage,
        session_id = payload.session_id,
        stderr = result.stderr,
        exit_code = result.exit_code,
      }
    end

    return nil, {
      code = "provider_error",
      message = "Claude Code returned an empty response",
      detail = {
        subtype = payload.subtype,
        terminal_reason = payload.terminal_reason,
        exit_code = result.exit_code,
        stderr = (result.stderr or ""):sub(1, 400),
      },
    }
  end

  -- No JSON envelope: accept plain text only for a successful exit.
  local text = (result.stdout or ""):gsub("%s+$", "")
  if result.ok and text ~= "" then
    return { text = text, stderr = result.stderr, exit_code = result.exit_code }
  end

  return nil, {
    code = "parse_error",
    message = "could not parse the Claude Code response",
    detail = {
      exit_code = result.exit_code,
      stderr = (result.stderr or ""):sub(1, 400),
    },
  }
end

return M

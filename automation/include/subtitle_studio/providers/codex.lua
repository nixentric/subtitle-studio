-- subtitle_studio.providers.codex
--
-- OpenAI Codex CLI adapter. Verified against `codex-cli 0.179.0`.
--
-- Commands used (all confirmed with `codex --help` / `codex exec --help`):
--   codex --version                      -> "codex-cli 0.179.0"
--   codex login status                   -> "Logged in using ChatGPT" (exit 0)
--   codex app-server                     -> JSON-RPC on stdio (model/list)
--   codex exec [OPTS]                    -> non-interactive run, prompt on stdin
--
-- Sandboxing: `codex exec` is always run with `-s read-only` unless the user
-- disables it, so a prompt-injected agent cannot modify the user's files.
-- `--ephemeral` keeps plugin runs out of the user's session history.
-- Permission-bypass flags (`--dangerously-bypass-*`, `-s danger-full-access`)
-- are never emitted.

local base = require("subtitle_studio.providers.base")
local fs = require("subtitle_studio.core.fs")
local jsonrpc = require("subtitle_studio.providers.jsonrpc")
local process = require("subtitle_studio.core.process")

local M = {}

M.id = "codex"
M.name = "OpenAI Codex CLI"
M.binary_names = { "codex" }
M.docs = "https://developers.openai.com/codex"

function M.version(ctx)
  local result = process.run({ ctx.executable, "--version" }, { timeout_ms = 15000 })
  if not result.ok then
    return nil, { code = "provider_error", message = "codex --version failed", detail = { stderr = result.stderr:sub(1, 300) } }
  end
  local version = base.parse_version(result.stdout .. " " .. result.stderr) or base.parse_version(result.stdout)
  if not version then
    return nil, { code = "parse_error", message = "could not read the codex version", detail = { stdout = result.stdout:sub(1, 200) } }
  end
  return { version = version }
end

function M.auth_status(ctx)
  local result = process.run({ ctx.executable, "login", "status" }, { timeout_ms = 20000 })
  local detail = (result.stdout .. " " .. result.stderr):gsub("%s+$", "")
  if result.ok then
    return {
      authenticated = true,
      detail = detail ~= "" and detail or "signed in",
      method = detail:match("using%s+(.+)$") or "unknown",
    }
  end
  return {
    authenticated = false,
    detail = detail ~= "" and detail or "not signed in",
    hint = "Run `codex login` in Terminal, then press Refresh.",
  }
end

--- Model discovery through the App Server JSON-RPC handshake.
function M.list_models(ctx)
  -- model/list params are an object with optional fields (cursor,
  -- includeHidden, limit, modelProvider, per `codex app-server
  -- generate-json-schema`). An empty Lua table would encode as `[]`, which
  -- the server rejects with "invalid length 0, expected struct
  -- ModelListParams with 4 elements", so tag it as an object explicitly.
  local params = require("subtitle_studio.core.json").object({})

  local responses, diagnostics, err = jsonrpc.converse({ ctx.executable, "app-server" }, {
    {
      jsonrpc = "2.0",
      id = 1,
      method = "initialize",
      params = {
        clientInfo = { name = "subtitle-studio", version = "0.1.0" },
      },
    },
    { jsonrpc = "2.0", id = 2, method = "model/list", params = params },
  }, {
    timeout_ms = ctx.timeout_ms or 30000,
    poll_ms = ctx.poll_ms or 50,
    is_cancelled = ctx.is_cancelled,
    tag = "subtitle-studio-codex-models",
  })

  if not responses then
    return nil, err or {
      code = "provider_error",
      message = "codex app-server did not answer",
      detail = diagnostics,
    }
  end

  local init = responses[1]
  if init and init.error then
    return nil, {
      code = "provider_error",
      message = "codex app-server rejected the initialize handshake",
      detail = { reason = init.error.message or "unknown" },
    }
  end

  local listing = responses[2]
  if not listing then
    return nil, { code = "provider_error", message = "codex app-server returned no model list" }
  end
  if listing.error then
    return nil, {
      code = "provider_error",
      message = "codex app-server could not list models",
      detail = { reason = listing.error.message or "unknown" },
    }
  end

  local data = listing.result and listing.result.data
  if type(data) ~= "table" then
    return nil, {
      code = "parse_error",
      message = "codex app-server model list has an unexpected shape",
      detail = { got = type(data) },
    }
  end

  local models = {}
  for _, entry in ipairs(data) do
    if type(entry) == "table" and type(entry.id) == "string" and entry.hidden ~= true then
      local model = base.model({
        id = entry.id,
        displayName = entry.displayName,
        description = entry.description,
        defaultReasoningEffort = entry.defaultReasoningEffort,
        supportedReasoningEfforts = entry.supportedReasoningEfforts,
        inputModalities = entry.inputModalities,
        isDefault = entry.isDefault,
        hidden = entry.hidden,
        source = "app-server",
      })
      model.provider = M.name
      models[#models + 1] = model
    end
  end

  if #models == 0 then
    return nil, {
      code = "provider_error",
      message = "codex app-server returned an empty model list",
      detail = { hint = "Check your Codex account and plan in Terminal." },
    }
  end

  return { models = models }
end

--- Build the non-interactive argv. The prompt travels over stdin.
function M.build_exec(ctx, req)
  local last_message = req.last_message_path or fs.join(os.getenv("TMPDIR") or "/tmp", "ss-codex-last.txt")

  local argv = {
    ctx.executable,
    "exec",
    "--skip-git-repo-check",
    "--ephemeral",
    "--json",
    "-o",
    last_message,
  }

  if ctx.sandbox ~= false then
    argv[#argv + 1] = "-s"
    argv[#argv + 1] = "read-only"
  end

  if req.model and req.model ~= "" then
    argv[#argv + 1] = "-m"
    argv[#argv + 1] = req.model
  end

  if req.effort and req.effort ~= "" then
    argv[#argv + 1] = "-c"
    argv[#argv + 1] = string.format('model_reasoning_effort="%s"', req.effort)
  end

  if req.schema_path then
    argv[#argv + 1] = "--output-schema"
    argv[#argv + 1] = req.schema_path
  end

  return {
    argv = argv,
    stdin = req.prompt,
    last_message_path = last_message,
  }
end

--- Parse `codex exec --json` output: prefer the last-message file.
function M.parse_exec(ctx, req, result)
  if result.timed_out then
    return nil, { code = "timeout", message = "Codex did not finish in time" }
  end
  if result.cancelled then
    return nil, { code = "cancelled", message = "Codex run cancelled" }
  end

  local helper = nil
  if req.last_message_path and result.ok then
    -- Only trust the file for a successful run: a failed run may leave a
    -- stale message from an earlier attempt behind.
    local text = fs.read(req.last_message_path)
    if text and text ~= "" then
      helper = text
    end
  end

  if helper == nil then
    local chunks = {}
    for _, line in ipairs(base.lines(result.stdout)) do
      local event = require("subtitle_studio.core.json").decode(line)
      if type(event) == "table" then
        if event.type == "item.completed" and type(event.item) == "table" and event.item.type == "agent_message" then
          chunks[#chunks + 1] = event.item.text or ""
        elseif event.type == "error" and event.message then
          return nil, { code = "provider_error", message = "Codex reported an error", detail = { reason = event.message } }
        end
      end
    end
    if #chunks > 0 then
      helper = table.concat(chunks)
    end
  end

  if helper == nil or helper == "" then
    return nil, {
      code = "provider_error",
      message = "Codex returned an empty response",
      detail = { exit_code = result.exit_code, stderr = result.stderr:sub(1, 500) },
    }
  end

  if result.exit_code ~= 0 and helper == "" then
    return nil, {
      code = "exec_failed",
      message = "Codex exited with an error",
      detail = { exit_code = result.exit_code, stderr = result.stderr:sub(1, 500) },
    }
  end

  return { text = helper, stderr = result.stderr, exit_code = result.exit_code }
end

return M

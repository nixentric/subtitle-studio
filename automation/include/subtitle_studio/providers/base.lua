-- subtitle_studio.providers.base
--
-- Helpers shared by every provider adapter.
--
-- Adapter contract (all functions optional except id/name):
--
--   version(ctx)                -> {version=string}|nil, err
--   auth_status(ctx)            -> {authenticated=bool, detail=string}
--   list_models(ctx)            -> {models={model,…}}|nil, err
--   build_exec(ctx, req)        -> {argv=table, stdin=string|nil, last_message_path=string|nil}
--   parse_exec(ctx, req, result)-> {text=string}|nil, err
--
-- `ctx` carries {executable, timeout_ms, sandbox, poll_ms, is_cancelled}.
-- Adding a CLI never requires touching the translation engine: the engine
-- only sees models and text.

local json = require("subtitle_studio.core.json")
local util = require("subtitle_studio.core.util")

local M = {}

--- Normalise a discovered model into the shape the UI and engine expect.
-- Field names mirror the Codex app-server response so metadata is never lost.
function M.model(entry)
  assert(type(entry) == "table" and type(entry.id) == "string" and entry.id ~= "", "model.id required")

  local efforts = {}
  local raw_efforts = entry.reasoning_efforts or entry.supportedReasoningEfforts or {}
  for _, effort in ipairs(raw_efforts) do
    if type(effort) == "string" then
      efforts[#efforts + 1] = effort
    elseif type(effort) == "table" and type(effort.reasoningEffort) == "string" then
      efforts[#efforts + 1] = effort.reasoningEffort
    end
  end

  local modalities = {}
  local raw_modalities = entry.input_modalities or entry.inputModalities or {}
  for _, modality in ipairs(raw_modalities) do
    if type(modality) == "string" then
      modalities[#modalities + 1] = modality
    end
  end

  return {
    id = entry.id,
    display_name = entry.display_name or entry.displayName or entry.id,
    description = entry.description or "",
    provider = entry.provider or "",
    reasoning_efforts = efforts,
    default_effort = entry.default_effort or entry.defaultReasoningEffort or nil,
    is_default = (entry.is_default or entry.isDefault) == true,
    input_modalities = modalities,
    supports_text = #modalities == 0 or M.contains_value(modalities, "text"),
    hidden = entry.hidden == true,
    source = entry.source or "cli",
  }
end

--- Array membership test.
function M.contains_value(list, needle)
  for _, value in ipairs(list or {}) do
    if value == needle then
      return true
    end
  end
  return false
end

--- Extract the first semantic version from CLI output.
-- Handles `codex-cli 0.179.0`, `opencode v2.6.6`, `1.6.1`.
function M.parse_version(text)
  if type(text) ~= "string" then
    return nil
  end
  return text:match("(%d+%.%d+%.%d+)")
end

--- Non-empty, trimmed lines of CLI output.
function M.lines(text)
  local out = {}
  if type(text) ~= "string" then
    return out
  end
  for line in text:gmatch("[^\r\n]+") do
    local trimmed = util.trim(line)
    if trimmed ~= "" then
      out[#out + 1] = trimmed
    end
  end
  return out
end

--- Parse the first JSON object/array in a string, tolerating code fences.
-- Models routinely wrap JSON in ```json fences despite instructions.
function M.extract_json(text)
  if type(text) ~= "string" or text == "" then
    return nil, "empty response"
  end

  local candidates = { text }

  local fenced = text:match("```[%w]*%s*\n(.-)\n```")
  if fenced then
    candidates[#candidates + 1] = fenced
  end
  local fence_inline = text:match("```[%w]*%s*(.-)```")
  if fence_inline then
    candidates[#candidates + 1] = fence_inline
  end

  -- Last resort: the outermost brace/bracket span.
  local first_brace = text:find("[{[]")
  local last_brace = text:match(".*()[]}]")
  if first_brace and last_brace and last_brace > first_brace then
    candidates[#candidates + 1] = text:sub(first_brace, last_brace)
  end

  local last_err
  for _, candidate in ipairs(candidates) do
    local value, err = json.decode(util.trim(candidate))
    if value ~= nil then
      return value
    end
    last_err = err
  end

  return nil, json.error_message(last_err)
end

--- Estimated token cost, used only for logging/batching heuristics.
function M.approx_tokens(text)
  if type(text) ~= "string" then
    return 0
  end
  return math.ceil(#text / 4)
end

--- Build the shared `{ok, text}` failure object.
function M.exec_error(code, message, detail)
  return nil, { code = code, message = message, detail = detail }
end

return M

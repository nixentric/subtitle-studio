-- subtitle_studio.core.errors
--
-- Structured error objects. Lua has no exceptions worth catching across
-- module boundaries in this codebase, so every fallible function returns
-- `nil, err` where err is one of these tables. Codes are stable strings so
-- the UI can decide how to present a failure without string matching.

local M = {}

M.codes = {
  INVALID_ARGUMENT = "invalid_argument",
  NOT_FOUND = "not_found",
  EXEC_FAILED = "exec_failed",
  TIMEOUT = "timeout",
  CANCELLED = "cancelled",
  PARSE_ERROR = "parse_error",
  VALIDATION_ERROR = "validation_error",
  AUTH_REQUIRED = "auth_required",
  UNSUPPORTED = "unsupported",
  IO_ERROR = "io_error",
  CONFIG_ERROR = "config_error",
  PROVIDER_ERROR = "provider_error",
}

--- Create an error object.
-- @param code one of M.codes
-- @param message human readable, no trailing period
-- @param detail table|nil extra context (safe to log; never contains secrets)
function M.new(code, message, detail)
  return {
    code = code or M.codes.PROVIDER_ERROR,
    message = message or "unknown error",
    detail = detail,
  }
end

function M.is(err, code)
  if type(err) ~= "table" then
    return false
  end
  return err.code == code
end

--- Normalise anything throwable into an error object.
function M.coerce(err, fallback_code)
  if type(err) == "table" and err.code ~= nil and err.message ~= nil then
    return err
  end
  return M.new(fallback_code or M.codes.PROVIDER_ERROR, tostring(err))
end

--- Human readable one-liner, including the detail table when present.
function M.to_string(err)
  if err == nil then
    return "unknown error"
  end
  if type(err) ~= "table" then
    return tostring(err)
  end
  local text = string.format("[%s] %s", tostring(err.code), tostring(err.message))
  local detail = err.detail
  if type(detail) == "table" then
    local parts = {}
    for _, key in ipairs({ "exit_code", "stderr", "path", "model", "provider", "reason", "position" }) do
      local value = detail[key]
      if value ~= nil and tostring(value) ~= "" then
        parts[#parts + 1] = string.format("%s=%s", key, tostring(value))
      end
    end
    if #parts > 0 then
      text = text .. " (" .. table.concat(parts, ", ") .. ")"
    end
  elseif detail ~= nil then
    text = text .. " (" .. tostring(detail) .. ")"
  end
  return text
end

return M

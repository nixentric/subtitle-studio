-- subtitle_studio.core.log
--
-- Debug logging with credential redaction. The log is off unless the user
-- enables it in Settings > Advanced, and it never receives authentication
-- material (provider CLIs are treated as untrusted output).

local env = require("subtitle_studio.core.env")
local fs = require("subtitle_studio.core.fs")
local shell = require("subtitle_studio.core.shell")

local M = {}

local LEVELS = {
  trace = 5,
  debug = 4,
  info = 3,
  warn = 2,
  error = 1,
  none = 0,
}

local state = {
  level = "none",
  file_path = nil,
  sink = nil,
  max_bytes = 512 * 1024,
}

function M.levels()
  return { "none", "error", "warn", "info", "debug", "trace" }
end

function M.set_level(name)
  if name == nil or LEVELS[name] == nil then
    name = "none"
  end
  state.level = name
end

function M.get_level()
  return state.level
end

function M.set_file(path)
  state.file_path = path
end

function M.set_sink(fn)
  state.sink = fn
end

function M.reset()
  state.level = "none"
  state.file_path = nil
  state.sink = nil
end

local function enabled(level)
  return (LEVELS[level] or 0) > 0 and (LEVELS[level] or 0) <= (LEVELS[state.level] or 0)
end

local function rotate_if_needed(path)
  local size = fs.size(path)
  if size and size > state.max_bytes then
    os.remove(path .. ".1")
    os.rename(path, path .. ".1")
  end
end

local function write_line(level, message)
  local stamp = os.date("!%Y-%m-%dT%H:%M:%SZ")
  local line = string.format("%s %-5s %s\n", stamp, level:upper(), shell.redact(message))

  local api = env.api()
  if api and type(api.debug) == "table" and type(api.debug.out) == "function" then
    pcall(api.debug.out, 4, "%s", ("[subtitle-studio] " .. message))
  elseif api and type(api.log) == "function" then
    pcall(api.log, 4, "%s", ("[subtitle-studio] " .. message))
  end

  if state.sink then
    pcall(state.sink, level, line)
  end

  if state.file_path then
    rotate_if_needed(state.file_path)
    local file = io.open(state.file_path, "ab")
    if file then
      file:write(line)
      file:close()
    end
  end
end

--- Format a message, tolerating a plain string or a format plus arguments.
local function format(message, ...)
  if message == nil then
    return ""
  end
  if type(message) ~= "string" then
    local ok, encoded = pcall(function()
      return require("subtitle_studio.core.json").encode(message)
    end)
    if ok and encoded then
      return encoded
    end
    return tostring(message)
  end
  local count = select("#", ...)
  if count == 0 then
    return message
  end
  local ok, formatted = pcall(string.format, message, ...)
  if ok then
    return formatted
  end
  return message
end

local function emit(level)
  return function(message, ...)
    if not enabled(level) then
      return
    end
    write_line(level, format(message, ...))
  end
end

M.trace = emit("trace")
M.debug = emit("debug")
M.info = emit("info")
M.warn = emit("warn")
M.error = emit("error")

--- Always log, regardless of level (used for user-facing failures).
function M.always(level, message, ...)
  write_line(level or "error", format(message, ...))
end

return M

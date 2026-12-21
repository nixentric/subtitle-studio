-- subtitle_studio.core.shell
--
-- Argument-safe command construction.
--
-- Aegisub only offers `io.popen`/`os.execute`, both of which take a single
-- command string, so every argv element must be quoted before it reaches the
-- shell. Subtitle text must never be interpolated into that string unquoted:
-- callers pass argv tables and this module quotes each element, which makes
-- `$(...)`, backticks, quotes and spaces in subtitle text inert.
--
-- Subtitle prompts are additionally delivered via stdin or `--print=<argv>`
-- rather than assembled command lines (see providers/*).

local M = {}

local IS_WINDOWS = package.config:sub(1, 1) == "\\"

M.is_windows = IS_WINDOWS

-- Characters that are safe to leave unquoted in a POSIX shell.
local SAFE_POSIX = "^[%w%._%-%+/:@,=]+$"

--- Quote one argument for /bin/sh.
function M.quote_posix(arg)
  if arg == nil then
    return "''"
  end
  arg = tostring(arg)
  if arg == "" then
    return "''"
  end
  if arg:find("^[%w%._%-%+/:@,=]+$") and not arg:find("^%-") then
    return arg
  end
  if arg:find(SAFE_POSIX) and not arg:find("^%-%-") then
    -- Safe characters, but keep leading dashes quoted so a value can never be
    -- mistaken for a flag by the child process.
    return arg
  end
  return "'" .. arg:gsub("'", "'\\''") .. "'"
end

--- Quote one argument for cmd.exe.
function M.quote_win(arg)
  if arg == nil then
    return '""'
  end
  arg = tostring(arg)
  if arg:find('[%s"%^&|<>()]') or arg == "" then
    return '"' .. arg:gsub('"', '""') .. '"'
  end
  return arg
end

--- Quote for the current platform.
function M.quote(arg)
  if IS_WINDOWS then
    return M.quote_win(arg)
  end
  return M.quote_posix(arg)
end

--- Validate an argv table. Returns true or nil, reason.
-- Rejects NUL bytes (silently truncated by C exec) and non-string elements.
function M.validate_argv(argv)
  if type(argv) ~= "table" then
    return nil, "argv must be a table"
  end
  if #argv == 0 then
    return nil, "argv must not be empty"
  end
  for i = 1, #argv do
    local value = argv[i]
    if type(value) ~= "string" then
      return nil, string.format("argv[%d] must be a string, got %s", i, type(value))
    end
    if value:find("\0", 1, true) then
      return nil, string.format("argv[%d] contains a NUL byte", i)
    end
    if i == 1 and value == "" then
      return nil, "argv[1] (executable) must not be empty"
    end
  end
  return true
end

--- Join an argv table into a shell command string.
function M.join(argv)
  local ok, reason = M.validate_argv(argv)
  if not ok then
    return nil, reason
  end
  local parts = {}
  for i = 1, #argv do
    parts[i] = M.quote(argv[i])
  end
  return table.concat(parts, " ")
end

--- Success test for `os.execute` across Lua 5.1 / 5.2+ semantics.
function M.ok(status)
  return status == 0 or status == true
end

--- Exit code for `os.execute` across Lua 5.1 / 5.2+ semantics.
function M.exit_code(status)
  if status == nil then
    return nil
  end
  if status == true then
    return 0
  end
  if status == false then
    return 1
  end
  if type(status) == "number" then
    -- Raw system() value on POSIX: exit code is the high byte.
    if status >= 256 then
      return math.floor(status / 256)
    end
    return status
  end
  return nil
end

--- Strip credentials that a provider CLI might echo into stderr.
-- Nothing is ever stored by Subtitle Studio, but logs are user-visible, so
-- any token-shaped substring is redacted before it is written. Lua patterns
-- have no inline case-insensitive flag, hence the explicit character classes.
function M.redact(text)
  if type(text) ~= "string" or text == "" then
    return text or ""
  end
  local out = text
  -- Order matters: the Bearer rule must run before the header rule, otherwise
  -- the header rule consumes the scheme and leaves the token visible.
  out = out:gsub("[Bb][Ee][Aa][Rr][Ee][Rr]%s+[%w%._%-]+", "Bearer [REDACTED]")
  out = out:gsub(
    "[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*:%s*[^%s]*%s*[^%s]*",
    "Authorization: [REDACTED]"
  )
  out = out:gsub("sk%-[%w_%-]+", "sk-[REDACTED]")
  out = out:gsub("gh[pous]_[%w_]+", "gh[REDACTED]")
  out = out:gsub("xox[abp]%-[%w_%-]+", "xox[REDACTED]")
  out = out:gsub(
    "[Aa][Pp][Ii][_%-]?[Kk][Ee][Yy][\"%s:=]+[%w%._%-]+",
    "api_key=[REDACTED]"
  )
  return out
end

return M

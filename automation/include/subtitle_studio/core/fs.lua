-- subtitle_studio.core.fs
--
-- Filesystem helpers with atomic writes. Aegisub exposes `aegisub.lfs`
-- (a LuaFileSystem binding) but not the plain `lfs` module, and tests run
-- under plain LuaJIT, so this module resolves whichever is available and
-- degrades to shell probes when neither is.

local M = {}

local lfs = nil

do
  local candidates = { "aegisub.lfs", "lfs" }
  for _, name in ipairs(candidates) do
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then
      lfs = mod
      break
    end
  end
end

M.has_lfs = lfs ~= nil
M.path_sep = package.config:sub(1, 1)
M.is_windows = M.path_sep == "\\"

-- How the binding answered `attributes(path, "mode")`:
--   nil  = not tried yet
--   true = it supports the field argument
--   false = it does not, use the one-argument table form instead
local attributes_field = nil

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

--- Exit code from `os.execute`, across Lua 5.1 and Lua 5.2+ semantics.
-- Lua 5.1 / most LuaJIT builds return the raw wait status (a number), while
-- PUC 5.2+ and LuaJIT built with LUA52COMPAT return `true` / `nil, "exit",
-- code`; GitHub's runner luajit (2.1.1761786044) is one of the latter. A bare
-- `status == 0` was therefore false on success there, and every shell-probed
-- path looked missing.
local function exit_code(status, reason, code)
  if status == true then
    return 0
  end
  if status == false or status == nil then
    if reason == "exit" then
      return code or 1
    end
    return 1
  end
  if type(status) == "number" then
    if status >= 256 then
      return math.floor(status / 256)
    end
    return status
  end
  return 1
end

--- Join path segments with the platform separator.
function M.join(...)
  local parts = { ... }
  local out = ""
  for i, part in ipairs(parts) do
    part = tostring(part)
    if part ~= "" then
      if out == "" then
        out = part
      elseif out:sub(-1) == M.path_sep then
        out = out .. part
      else
        out = out .. M.path_sep .. part
      end
    end
  end
  return out
end

function M.basename(path)
  path = tostring(path or "")
  local trimmed = path:gsub("[/\\]+$", "")
  if trimmed == "" then
    return path
  end
  return trimmed:match("[^/\\]*$") or trimmed
end

function M.dirname(path)
  path = tostring(path or "")
  local trimmed = path:gsub("[/\\]+$", "")
  local dir = trimmed:match("^(.*)[/\\][^/\\]*$")
  if dir == nil or dir == "" then
    if trimmed:sub(1, 1) == "/" then
      return "/"
    end
    return "."
  end
  return dir
end

function M.extension(path)
  local base = M.basename(path)
  local ext = base:match("%.([^.]+)$")
  return ext and ext:lower() or nil
end

--- Ask the LuaFileSystem binding what a path is.
-- Returns `mode, answered`: `answered` is true when the binding produced a
-- definitive answer (including "nothing there"), so callers know whether a
-- shell probe is worth running.
--
-- Aegisub 3.4.2's `aegisub.lfs.attributes(path)` builds a table from
-- `get_mode`, `get_mtime` and `get_size`. Its `get_size` refuses directories
-- ("Path is not a file (and should be): …"), so the no-field call returns
-- `nil, err` for every directory and makes it look missing. The field form
-- `attributes(path, "mode")` skips that step and answers correctly, so it is
-- tried first on every lfs flavour (real LuaFileSystem supports it too).
local function lfs_mode(path)
  if lfs == nil then
    return nil, false
  end

  if type(lfs.attributes) == "function" and attributes_field ~= false then
    local ok, mode = pcall(lfs.attributes, path, "mode")
    if ok and type(mode) ~= "table" then
      attributes_field = true
      if type(mode) == "string" and mode ~= "" then
        return mode, true
      end
      return nil, true
    end
    -- Not every lfs clone accepts the field argument: it may raise, or it may
    -- ignore the field and hand back the whole table.
    attributes_field = false
  end

  if type(lfs.attributes) == "function" and attributes_field == false then
    local ok, attributes = pcall(lfs.attributes, path)
    if ok then
      if type(attributes) == "table" then
        local mode = attributes.mode
        if type(mode) == "string" and mode ~= "" then
          return mode, true
        end
      end
      -- A table-less answer from an lfs whose field form failed: it cannot
      -- describe this path.
      return nil, true
    end
  end

  if type(lfs.get_mode) == "function" then
    local ok, mode = pcall(lfs.get_mode, path)
    if ok then
      if type(mode) == "string" and mode ~= "" then
        return mode, true
      end
      return nil, true
    end
  end

  return nil, false
end

--- 'file' | 'directory' | 'link' | 'other' | nil
function M.type_of(path)
  path = tostring(path or "")
  if path == "" then
    return nil
  end

  local mode, answered = lfs_mode(path)
  if answered then
    if mode == "file" or mode == "directory" or mode == "link" then
      return mode
    end
    if mode == nil then
      return nil
    end
    -- block device, fifo, socket, reparse point, …
    return "other"
  end

  if M.is_windows then
    local quoted = '"' .. path:gsub('"', '""') .. '"'
    local status = os.execute('if exist ' .. quoted .. "\\* (exit 2) else (if exist " .. quoted .. " (exit 1) else (exit 0))")
    local code = exit_code(status)
    if code == 2 then
      return "directory"
    elseif code == 1 then
      return "file"
    end
    return nil
  end
  if exit_code(os.execute("test -d " .. shell_quote(path))) == 0 then
    return "directory"
  end
  if exit_code(os.execute("test -e " .. shell_quote(path))) == 0 then
    return "file"
  end
  return nil
end

function M.exists(path)
  return M.type_of(path) ~= nil
end

function M.is_dir(path)
  return M.type_of(path) == "directory"
end

function M.is_file(path)
  local kind = M.type_of(path)
  return kind == "file" or kind == "link"
end

--- Read a whole file. Returns contents or nil, err.
function M.read(path)
  local file, err = io.open(path, "rb")
  if not file then
    return nil, err or ("cannot open " .. tostring(path))
  end
  local data = file:read("*a")
  file:close()
  if data == nil then
    return nil, "cannot read " .. tostring(path)
  end
  return data
end

--- Write a file atomically (temp file in the same directory + rename).
-- Prevents a half-written settings/cache/draft file from corrupting startup.
function M.write_atomic(path, data)
  local dir = M.dirname(path)
  local tmp = string.format("%s%s.tmp-%d-%d", dir, M.path_sep, os.time(), math.random(100000, 999999))
  local file, err = io.open(tmp, "wb")
  if not file then
    return nil, err or ("cannot create " .. tmp)
  end
  local ok, write_err = file:write(data)
  file:close()
  if not ok then
    os.remove(tmp)
    return nil, write_err or ("cannot write " .. tmp)
  end
  local renamed, rename_err = os.rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return nil, rename_err or ("cannot rename " .. tmp .. " to " .. path)
  end
  return true
end

--- Create a directory and all missing parents (idempotent, like `mkdir -p`).
function M.mkdir_p(path)
  if path == nil then
    return true
  end
  path = tostring(path)
  if path == "" or path == "." then
    return true
  end
  -- Ignore trailing separators except for the filesystem root.
  local trimmed = path:gsub("[/\\]+$", "")
  if trimmed ~= "" then
    path = trimmed
  end
  if M.is_dir(path) then
    return true
  end

  local lfs_error = nil
  if lfs ~= nil and type(lfs.mkdir) == "function" then
    -- Aegisub 3.4.2's aegisub.lfs.mkdir returns `nil, nil` on success: its
    -- MoonScript wrapper applies tonumber() to the C bool. Real LuaFileSystem
    -- returns `true`. Never trust the first return value alone; confirm that
    -- the directory exists afterwards.
    local call_ok, result, err = pcall(lfs.mkdir, path)
    if not call_ok then
      lfs_error = tostring(result)
    elseif result == true then
      return true
    elseif err ~= nil then
      lfs_error = tostring(err)
    end
    if M.is_dir(path) then
      return true
    end

    -- Real LuaFileSystem only creates one level. Walk up and retry, but treat
    -- the parent step as best effort: the shell fallback below creates the
    -- whole chain in one idempotent call, so a parent probe that lies can
    -- never turn an existing directory into a failure.
    local parent = M.dirname(path)
    if parent ~= path and parent ~= "." and parent ~= "" then
      M.mkdir_p(parent)
      local retry_ok, retry_result, retry_err = pcall(lfs.mkdir, path)
      if retry_ok and retry_result == true then
        return true
      end
      if retry_ok and retry_err ~= nil then
        lfs_error = tostring(retry_err)
      end
      if M.is_dir(path) then
        return true
      end
    end
  end

  -- `mkdir -p` is idempotent: it succeeds when the directory already exists,
  -- so this path needs no parent-existence check at all.
  if M.is_windows then
    local quoted = '"' .. path:gsub('"', '""') .. '"'
    if exit_code(os.execute("if not exist " .. quoted .. " mkdir " .. quoted)) == 0 and M.is_dir(path) then
      return true
    end
  else
    if exit_code(os.execute("mkdir -p " .. shell_quote(path))) == 0 then
      return true
    end
  end
  if M.is_dir(path) then
    return true
  end
  return nil, lfs_error or ("cannot create directory " .. path)
end

--- List directory entries. Returns array of names (no . / ..) or nil, err.
function M.list_dir(path)
  path = tostring(path or "")
  local out = {}

  -- Prefer the binding's iterator: it does not need an existence probe and is
  -- the only listing API available inside Aegisub (whose `attributes(path)`
  -- cannot describe directories).
  if lfs ~= nil and type(lfs.dir) == "function" then
    local ok, iter, state = pcall(lfs.dir, path)
    if ok then
      local iter_ok = pcall(function()
        for entry in iter, state do
          if type(entry) == "string" and entry ~= "." and entry ~= ".." then
            out[#out + 1] = entry
          end
        end
      end)
      if iter_ok then
        if #out == 0 and not M.is_dir(path) then
          return nil, "not a directory: " .. path
        end
        table.sort(out)
        return out
      end
      -- Iterator failed mid-way; fall through to the shell probe.
      out = {}
    end
  end

  if not M.is_dir(path) then
    return nil, "not a directory: " .. path
  end

  -- Last resort: capture `ls` output through a pipe.
  local pipe = io.popen("ls -1A " .. shell_quote(path) .. " 2>/dev/null")
  if not pipe then
    return nil, "cannot list directory " .. path
  end
  local data = pipe:read("*a")
  pipe:close()
  for line in (data or ""):gmatch("[^\n]+") do
    if line ~= "." and line ~= ".." then
      out[#out + 1] = line
    end
  end
  table.sort(out)
  return out
end

function M.remove(path)
  if not M.exists(path) then
    return true
  end
  local ok = os.remove(path)
  if ok then
    return true
  end
  if exit_code(os.execute("rm -rf " .. shell_quote(path))) == 0 then
    return true
  end
  return nil, "cannot remove " .. path
end

function M.size(path)
  if lfs and lfs.get_size then
    local ok, value = pcall(lfs.get_size, path)
    if ok and type(value) == "number" then
      return value
    end
  end
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local current = file:seek()
  local size = file:seek("end")
  file:seek("set", current or 0)
  file:close()
  return size
end

--- Create a unique temporary directory.
function M.mkdtemp(prefix)
  -- CI images sometimes export an empty TMPDIR; an empty base would resolve
  -- to the filesystem root ("/subtitle-studio-tests-…"), which is not
  -- writable and used to make the whole suite abort before the first test.
  local base = os.getenv("TMPDIR")
  if base == nil or base == "" then
    base = "/tmp"
  end
  base = base:gsub("/+$", "")
  if base == "" then
    base = "/"
  end
  math.randomseed(math.floor(os.time() % 100000) + (os.clock() * 1000) % 1000)
  for _ = 1, 50 do
    local candidate = string.format("%s/%s-%d-%06d", base, prefix or "subtitle-studio", os.time(), math.random(0, 999999))
    if not M.exists(candidate) then
      local ok = M.mkdir_p(candidate)
      if ok then
        return candidate
      end
    end
  end
  return nil, "cannot create temporary directory in " .. base
end

return M

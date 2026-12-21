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

--- 'file' | 'directory' | 'link' | nil
function M.type_of(path)
  if lfs then
    -- Aegisub exposes its own `aegisub.lfs` (get_mode), while a system
    -- LuaFileSystem (what some CI images ship for other Lua packages) only
    -- offers `attributes`. Treating plain lfs as aegisub.lfs made every
    -- directory look missing, which broke the test runner on those images.
    if lfs.get_mode then
      local mode = lfs.get_mode(path)
      if mode == nil then
        return nil
      end
      if mode == "file" or mode == "directory" or mode == "link" then
        return mode
      end
      return "other"
    end
    if lfs.attributes then
      local ok, attributes = pcall(lfs.attributes, path)
      if not ok or attributes == nil then
        return nil
      end
      local mode = attributes.mode
      if mode == "file" or mode == "directory" or mode == "link" then
        return mode
      end
      return "other"
    end
    -- An lfs binding with neither accessor: fall through to the shell probe.
    lfs = nil
  end
  if M.is_windows then
    local status = os.execute('if exist ' .. shell_quote(path) .. "\\* (exit 2) else (if exist " .. shell_quote(path) .. " (exit 1) else (exit 0))")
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

--- Create a directory and all missing parents.
function M.mkdir_p(path)
  if path == nil or path == "" or path == "." then
    return true
  end
  if M.is_dir(path) then
    return true
  end
  local parent = M.dirname(path)
  if parent ~= path and parent ~= "." and parent ~= "" then
    local ok = M.mkdir_p(parent)
    if not ok then
      return nil, "cannot create parent directory " .. parent
    end
  end
  if lfs and lfs.mkdir then
    local ok = lfs.mkdir(path)
    if ok or M.is_dir(path) then
      return true
    end
    return nil, "cannot create directory " .. path
  end
  if exit_code(os.execute("mkdir -p " .. shell_quote(path))) == 0 then
    return true
  end
  return nil, "cannot create directory " .. path
end

--- List directory entries. Returns array of names (no . / ..) or nil, err.
function M.list_dir(path)
  if not M.is_dir(path) then
    return nil, "not a directory: " .. tostring(path)
  end
  local out = {}
  if lfs and lfs.dir then
    local ok, iter, state = pcall(lfs.dir, path)
    if not ok then
      return nil, tostring(iter)
    end
    for entry in iter, state do
      if entry ~= "." and entry ~= ".." then
        out[#out + 1] = entry
      end
    end
    table.sort(out)
    return out
  end
  if lfs and lfs.dir_new then
    -- aegisub.lfs style iterator
    local iter = lfs.dir_new(path)
    if iter == nil then
      return nil, "cannot open directory " .. path
    end
    while true do
      local name = lfs.dir_next(iter)
      if name == nil then
        break
      end
      if name ~= "." and name ~= ".." then
        out[#out + 1] = name
      end
    end
    lfs.dir_free(iter)
    table.sort(out)
    return out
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

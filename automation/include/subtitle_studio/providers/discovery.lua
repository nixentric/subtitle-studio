-- subtitle_studio.providers.discovery
--
-- Executable discovery.
--
-- Aegisub is usually launched from Finder/Dock on macOS, where `PATH` is the
-- minimal `/usr/bin:/bin:/usr/sbin:/sbin` and none of the AI CLIs installed
-- through Homebrew or a version manager are visible. Discovery therefore
-- probes `PATH` first, then a fixed list of well-known install locations, and
-- finally honours a user-configured absolute path.

local fs = require("subtitle_studio.core.fs")
local shell = require("subtitle_studio.core.shell")
local log = require("subtitle_studio.core.log")

local M = {}

--- Well-known directories for CLI installs, most specific first.
function M.common_dirs()
  local home = os.getenv("HOME") or ""
  local dirs = {}

  if fs.is_windows then
    local appdata = os.getenv("APPDATA")
    local localappdata = os.getenv("LOCALAPPDATA")
    if appdata then
      dirs[#dirs + 1] = fs.join(appdata, "npm")
    end
    if localappdata then
      dirs[#dirs + 1] = fs.join(localappdata, "Programs")
      dirs[#dirs + 1] = fs.join(localappdata, "Microsoft", "WindowsApps")
    end
    return dirs
  end

  local candidates = {
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/opt/local/bin",
    "/usr/bin",
    "/bin",
  }
  if home ~= "" then
    candidates[#candidates + 1] = fs.join(home, ".local", "bin")
    candidates[#candidates + 1] = fs.join(home, "bin")
    candidates[#candidates + 1] = fs.join(home, ".bun", "bin")
    candidates[#candidates + 1] = fs.join(home, "Library", "pnpm")
    candidates[#candidates + 1] = fs.join(home, ".npm-global", "bin")
    candidates[#candidates + 1] = fs.join(home, ".opencode", "bin")
    candidates[#candidates + 1] = fs.join(home, ".codex", "bin")
    candidates[#candidates + 1] = fs.join(home, ".claude", "local", "bin")
  end
  return candidates
end

--- Split `$PATH` into directories.
function M.path_dirs()
  local raw = os.getenv("PATH") or ""
  local sep = fs.is_windows and ";" or ":"
  local out = {}
  for dir in (raw .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do
    if dir ~= "" then
      out[#out + 1] = dir
    end
  end
  return out
end

--- True when `path` exists and is executable by the current user.
function M.is_executable(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if not fs.exists(path) then
    return false
  end
  if fs.is_dir(path) then
    return false
  end
  if fs.is_windows then
    return true
  end
  local quoted = "'" .. path:gsub("'", "'\\''") .. "'"
  -- `shell.ok` handles both Lua 5.1 wait statuses and Lua 5.2+ booleans.
  return shell.ok(os.execute("test -x " .. quoted))
end

--- Find an executable by name.
-- @param names array of candidate binary names
-- @param opts table {custom=absolute path, extra_dirs=array}
-- @return path|nil, error table|nil
function M.find(names, opts)
  opts = opts or {}

  if opts.custom and opts.custom ~= "" then
    if M.is_executable(opts.custom) then
      return opts.custom
    end
    return nil, {
      code = "invalid_argument",
      message = string.format("configured executable is not runnable: %s", opts.custom),
      detail = { path = opts.custom },
    }
  end

  local search_dirs = {}
  local seen = {}
  local function add(dir)
    if dir ~= "" and not seen[dir] then
      seen[dir] = true
      search_dirs[#search_dirs + 1] = dir
    end
  end

  for _, dir in ipairs(M.path_dirs()) do
    add(dir)
  end
  for _, dir in ipairs(opts.extra_dirs or {}) do
    add(dir)
  end
  for _, dir in ipairs(M.common_dirs()) do
    add(dir)
  end

  local tried = {}
  for _, name in ipairs(names) do
    if name:find("/", 1, true) then
      if M.is_executable(name) then
        return name
      end
      tried[#tried + 1] = name
    else
      for _, dir in ipairs(search_dirs) do
        local candidate = fs.join(dir, name)
        if M.is_executable(candidate) then
          log.debug("discovered %s at %s", name, candidate)
          return candidate
        end
        tried[#tried + 1] = candidate
      end
    end
  end

  log.debug("could not find any of %s (searched %d dirs)", table.concat(names, ", "), #search_dirs)
  return nil, {
    code = "not_found",
    message = string.format("'%s' was not found on this system", names[1] or "executable"),
    detail = { searched = table.concat(tried, "\n") },
  }
end

return M

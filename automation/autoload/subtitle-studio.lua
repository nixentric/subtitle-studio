-- Subtitle Studio - Aegisub Automation 4 entry point.
--
-- Aegisub loads every file in `?user/automation/autoload/` at startup, before
-- any subtitle is open. Loading this file only registers the macros; no
-- provider process, dialog, network access or file write happens until the
-- user actually runs a macro.
--
-- Module layout lives in `automation/include/subtitle_studio/`. Aegisub adds
-- `automation/include` to `package.path` by itself, but this file also derives
-- its own directory so the plugin keeps working when it is loaded from the
-- `?data` (shared install) location or from a symlinked checkout.

local function script_directory()
  local info = debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  local dir = source:match("^(.*)[/\\][^/\\]+$")
  return dir
end

--- Add `<autoload>/../include` to `package.path` when it is not there yet.
local function bootstrap_path()
  local dir = script_directory()
  if not dir then
    return
  end
  local include = dir .. "/../include"
  if package.path:find(include .. "/?.lua", 1, true) then
    return
  end
  package.path = table.concat({
    include .. "/?.lua",
    include .. "/?/init.lua",
    package.path,
  }, ";")
  -- Keep the resolved root so diagnostics can report where the plugin lives.
  _G.SUBTITLE_STUDIO_INCLUDE = include
end

bootstrap_path()

local ok, app = pcall(require, "subtitle_studio.app")
if not ok then
  -- Never raise from autoload: an error there can abort Aegisub's startup for
  -- every other script too. Report once, loudly, through whatever channel the
  -- host offers.
  local message = "Subtitle Studio failed to load: " .. tostring(app)
  local aegisub = rawget(_G, "aegisub")
  if type(aegisub) == "table" and type(aegisub.log) == "function" then
    pcall(aegisub.log, 0, message .. "\n")
  end
  io.stderr:write(message .. "\n")
  return
end

local registered = app.register()
if not registered then
  -- Only possible outside Aegisub (for example a syntax check). Nothing to do.
  return
end

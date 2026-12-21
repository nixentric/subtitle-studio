-- Packaging checks: the files a user actually installs must keep the shape the
-- installer and Aegisub expect, and the source must stay free of hardcoded
-- model identifiers.

local fs = require("subtitle_studio.core.fs")
local shell = require("subtitle_studio.core.shell")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."

local function read(path)
  local data, err = fs.read(path)
  assert_not_nil(data, path .. ": " .. tostring(err))
  return data
end

local function collect(dir, out)
  local names = fs.list_dir(dir)
  if not names then
    return
  end
  for _, name in ipairs(names) do
    local path = fs.join(dir, name)
    if fs.is_dir(path) then
      collect(path, out)
    elseif name:match("%.lua$") then
      out[#out + 1] = path
    end
  end
end

local function is_executable(path)
  if fs.is_windows then
    return fs.exists(path)
  end
  local quoted = "'" .. path:gsub("'", "'\\''") .. "'"
  return shell.ok(os.execute("test -x " .. quoted))
end

describe("packaging", function()
  it("ships the autoload entry point that registers the macros", function()
    local source = read(ROOT .. "/automation/autoload/subtitle-studio.lua")
    assert_contains(source, 'require, "subtitle_studio.app"')
    assert_contains(source, "app.register()")
    assert_contains(source, "package.path")
  end)

  it("ships executable installer scripts", function()
    for _, name in ipairs({ "install-macos.sh", "uninstall-macos.sh" }) do
      local path = ROOT .. "/installers/" .. name
      assert_true(fs.is_file(path), "missing installer: " .. name)
      assert_true(is_executable(path), "installer is not executable: " .. name)
      local source = read(path)
      assert_contains(source, "SUBTITLE_STUDIO_AEGISUB_HOME")
      assert_contains(source, "*.app")
    end
  end)

  it("ships executable mock CLIs used by the tests", function()
    for _, name in ipairs({ "mock-codex", "mock-claude", "mock-agy", "mock-opencode", "mock-whisper", "mock-ffmpeg" }) do
      local path = ROOT .. "/tests/fixtures/bin/" .. name
      assert_true(fs.is_file(path), "missing mock CLI: " .. name)
      assert_true(is_executable(path), "mock CLI is not executable: " .. name)
    end
  end)

  it("never hardcodes a model identifier in the plugin source", function()
    local files = {}
    collect(ROOT .. "/automation/include", files)
    local offenders = {}
    for _, path in ipairs(files) do
      local source = read(path):lower()
      for model in source:gmatch("[%w%-%./]-") do
        if model:match("^gpt%-%d") or model:match("^claude%-%d") or model:match("^gemini%-%d") then
          offenders[#offenders + 1] = path .. ": " .. model
        end
      end
    end
    assert_equal(offenders, {}, "hardcoded model ids: " .. table.concat(offenders, ", "))
  end)
end)

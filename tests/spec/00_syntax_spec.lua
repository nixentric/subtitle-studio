-- Repository sanity: every Lua file must at least compile.
--
-- This is deliberately first alphabetically and cheap. A latent syntax error
-- in a module that no other spec requires would otherwise only surface when a
-- user runs that feature inside Aegisub.

local fs = require("subtitle_studio.core.fs")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."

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

local function module_name(path)
  local relative = path:match("automation/include/(.+)$")
  if not relative then
    return nil
  end
  return relative:gsub("%.lua$", ""):gsub("/", ".")
end

describe("repository syntax", function()
  it("compiles every Lua module", function()
    local files = {}
    collect(ROOT .. "/automation/include", files)
    assert_true(#files >= 20, "expected to find the plugin modules")
    for _, path in ipairs(files) do
      local chunk, err = loadfile(path)
      assert_not_nil(chunk, path .. ": " .. tostring(err))
    end
  end)

  it("compiles the autoload entry point", function()
    local chunk, err = loadfile(ROOT .. "/automation/autoload/subtitle-studio.lua")
    assert_not_nil(chunk, "autoload entry point: " .. tostring(err))
  end)

  it("requires every plugin module cleanly", function()
    local files = {}
    collect(ROOT .. "/automation/include", files)
    for _, path in ipairs(files) do
      local name = module_name(path)
      if name then
        local ok, err = pcall(require, name)
        assert_true(ok, name .. ": " .. tostring(err))
      end
    end
  end)
end)

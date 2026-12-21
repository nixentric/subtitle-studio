-- subtitle_studio tests.run
--
-- Test runner. Usage:
--   luajit tests/run.lua                run every spec
--   luajit tests/run.lua json           run specs whose name contains "json"
--   lua5.1 tests/run.lua                same, under PUC Lua 5.1
--
-- The suite is version tolerant (Lua 5.1 / LuaJIT / 5.2+) because Aegisub
-- ships LuaJIT 2.1 while CI also exercises PUC Lua 5.1 for portability.

local function script_dir()
  local source = (arg and arg[0]) or "tests/run.lua"
  local dir = source:match("^(.*)[/\\]run%.lua$")
  return dir or "."
end

local tests_dir = script_dir()
local root = tests_dir:gsub("[/\\]tests$", "")
if root == tests_dir then
  root = "."
end

package.path = table.concat({
  root .. "/automation/include/?.lua",
  root .. "/automation/include/?/init.lua",
  root .. "/tests/?.lua",
  package.path,
}, ";")

_G.SUBTITLE_STUDIO_ROOT = root
_G.SUBTITLE_STUDIO_TESTS = tests_dir
_G.SUBTITLE_STUDIO_TEST_ENV = true

local framework = require("tests.framework")
_G.describe = framework.describe
_G.it = framework.it

-- Expose assertions as globals for terser specs. The built-in `assert` is
-- deliberately left alone: modules rely on it.
_G.assert_true = framework.assert_true
_G.assert_false = framework.assert_false
_G.assert_nil = framework.assert_nil
_G.assert_not_nil = framework.assert_not_nil
_G.assert_equal = framework.assert_equal
_G.assert_not_equal = framework.assert_not_equal
_G.assert_contains = framework.assert_contains
_G.assert_not_contains = framework.assert_not_contains
_G.assert_matches = framework.assert_matches
_G.assert_error = framework.assert_error
_G.assert_returns_error = framework.assert_returns_error

local fs = require("subtitle_studio.core.fs")
local paths = require("subtitle_studio.core.paths")

-- Every persistent file the plugin writes (settings, caches, drafts) is
-- isolated inside a throwaway directory, so the suite can never touch a real
-- Aegisub install and tests stay order-independent.
local sandbox_root, sandbox_err = fs.mkdtemp("subtitle-studio-tests")
if not sandbox_root then
  io.stderr:write("fatal: cannot create a sandbox directory: " .. tostring(sandbox_err) ..
    " (TMPDIR=" .. tostring(os.getenv("TMPDIR")) .. ")\n")
  os.exit(2)
end
paths.set_override({ data_dir = sandbox_root })
_G.SUBTITLE_STUDIO_SANDBOX = sandbox_root

local spec_dir = tests_dir .. "/spec"
local entries, list_err = fs.list_dir(spec_dir)
if not entries then
  io.stderr:write(string.format(
    "fatal: cannot read %s: %s (tests_dir=%s root=%s host=%s has_lfs=%s cwd=%s)\n",
    spec_dir, tostring(list_err), tests_dir, root,
    tostring(_VERSION), tostring(fs.has_lfs), tostring(os.getenv("PWD"))
  ))
  os.exit(2)
end

local filter = (arg and arg[1]) or nil
local loaded = 0

for _, entry in ipairs(entries) do
  local name = entry:match("^(.+)%.lua$")
  if name then
    local module_name = "tests.spec." .. name
    framework.set_file(entry)
    local ok, err = pcall(require, module_name)
    if not ok then
      io.stderr:write(string.format("fatal: cannot load %s: %s\n", module_name, tostring(err)))
      os.exit(2)
    end
    loaded = loaded + 1
  end
end

if loaded == 0 then
  io.stderr:write("fatal: no spec files found in " .. spec_dir .. "\n")
  os.exit(2)
end

io.write(
  string.format(
    "Lua %s (%s)\nroot: %s\nspecs: %d files, %d tests\n\n",
    _VERSION,
    type(jit) == "table" and jit.version or "PUC",
    root,
    loaded,
    #framework.tests
  )
)

local _, failed = framework.run({ filter = filter })
os.exit(failed == 0 and 0 or 1)

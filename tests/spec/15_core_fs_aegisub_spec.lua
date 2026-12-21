-- Regression tests for the LuaFileSystem binding Aegisub 3.4.2 actually ships.
--
-- Aegisub does not expose real LuaFileSystem under `aegisub.lfs`. Its 3.4.2
-- MoonScript wrapper (automation/include/aegisub/lfs.moon) exposes only
-- `attributes`, `chdir`, `currentdir`, `dir`, `mkdir`, `rmdir` and `touch`,
-- and two of those behave in ways that broke `core.fs`:
--
--   * `attributes(path)` asks for mode, mtime *and* size. `get_size` throws
--     "Path is not a file (and should be): …" for directories, so the no-field
--     form returns `nil, err` for every existing directory. Only
--     `attributes(path, "mode")` answers correctly.
--   * `mkdir` is wrapped with `tonumber()` over the C bool, so it returns
--     `nil, nil` on success (and is already recursive/idempotent).
--
-- The fake below reproduces those exact return shapes against the real
-- filesystem, the same way spec 03 reproduces CI's Lua 5.2 `os.execute` and
-- missing-lfs conditions, so the suite fails on the old code and passes on
-- the fixed one.

local fs = require("subtitle_studio.core.fs")

local function quote(path)
  return "'" .. tostring(path):gsub("'", "'\\''") .. "'"
end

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

--- A stand-in for `require "aegisub.lfs"` with 3.4.2's exact surface.
local function aegisub_342_lfs(real_execute)
  local function is_dir(path)
    return exit_code(real_execute("test -d " .. quote(path))) == 0
  end

  local function is_file(path)
    return exit_code(real_execute("test -f " .. quote(path))) == 0
  end

  local function file_size(path)
    local file = io.open(path, "rb")
    if not file then
      return nil
    end
    local size = file:seek("end")
    file:close()
    return size
  end

  local lfs = {}

  -- automation/include/aegisub/lfs.moon
  lfs.attributes = function(path, field)
    if field == "mode" then
      if is_file(path) then
        return "file"
      end
      if is_dir(path) then
        return "directory"
      end
      return nil, nil
    end
    if field == "modification" then
      if is_file(path) or is_dir(path) then
        return os.time(), nil
      end
      return nil, "File not found: " .. path
    end
    if field == "size" then
      if is_dir(path) then
        return nil, "Path is not a file (and should be): " .. path
      end
      local size = file_size(path)
      if size == nil then
        return nil, "File not found: " .. path
      end
      return size, nil
    end

    -- The no-field branch calls get_mode, get_mtime and get_size in sequence,
    -- so any directory aborts on get_size before the table is returned.
    local mode = lfs.attributes(path, "mode")
    if mode == nil then
      return nil, nil
    end
    if mode == "directory" then
      return nil, "Path is not a file (and should be): " .. path
    end
    return {
      mode = mode,
      modification = os.time(),
      size = file_size(path) or 0,
    }
  end

  -- agi::fs::CreateDirectory is recursive and idempotent; the 3.4.2 wrapper
  -- then turns the `true` bool into nil via tonumber().
  lfs.mkdir = function(path)
    if exit_code(real_execute("mkdir -p " .. quote(path))) == 0 then
      return nil, nil
    end
    return nil, "Cannot create directory: " .. path
  end

  lfs.rmdir = function(path)
    if exit_code(real_execute("rmdir " .. quote(path))) == 0 then
      return nil, nil
    end
    return nil, "Directory not empty"
  end

  -- `dir` returns (iterator, state) and never requires a prior existence
  -- check; a missing directory simply yields no entries.
  lfs.dir = function(path)
    local entries = {}
    local pipe = io.popen("ls -1A " .. quote(path) .. " 2>/dev/null")
    if pipe then
      local data = pipe:read("*a")
      pipe:close()
      for entry in (data or ""):gmatch("[^\n]+") do
        entries[#entries + 1] = entry
      end
    end
    local index = 0
    local function next_entry()
      index = index + 1
      return entries[index]
    end
    return next_entry, entries
  end

  lfs.currentdir = function()
    return os.getenv("PWD") or "/", nil
  end
  lfs.chdir = function()
    return nil, nil
  end
  lfs.touch = function()
    return nil, nil
  end

  return lfs
end

local BINDING_MODULES = {
  "subtitle_studio.core.fs",
  "subtitle_studio.core.paths",
  "subtitle_studio.core.log",
  "subtitle_studio.core.config",
  "subtitle_studio.core.json",
  "subtitle_studio.core.util",
  "subtitle_studio.core.hash",
  "subtitle_studio.core.clock",
  "subtitle_studio.core.errors",
  "subtitle_studio.storage.json_store",
  "subtitle_studio.storage.settings",
  "subtitle_studio.review.drafts",
}

--- Run `body` with Aegisub 3.4.2's binding and os.execute semantics.
local function with_aegisub_binding(body)
  local real_execute = os.execute
  local saved_modules = {}
  for _, name in ipairs(BINDING_MODULES) do
    saved_modules[name] = package.loaded[name]
    package.loaded[name] = nil
  end
  local saved_lfs = package.preload["lfs"]
  local saved_aegisub_lfs = package.preload["aegisub.lfs"]
  local saved_loaded_lfs = package.loaded["lfs"]
  local saved_loaded_aegisub_lfs = package.loaded["aegisub.lfs"]
  package.loaded["lfs"] = nil
  package.loaded["aegisub.lfs"] = nil

  package.preload["lfs"] = function()
    error("real LuaFileSystem is not installed under Aegisub")
  end
  package.preload["aegisub.lfs"] = function()
    return aegisub_342_lfs(real_execute)
  end

  -- Aegisub embeds LuaJIT 2.1, whose os.execute uses Lua 5.2 semantics.
  os.execute = function(command)
    if command == nil then
      return real_execute()
    end
    local status, reason, code = real_execute(command)
    if type(status) == "number" then
      local exit = status >= 256 and math.floor(status / 256) or status
      if exit == 0 then
        return true, "exit", 0
      end
      return nil, "exit", exit
    end
    return status, reason, code
  end

  local ok, result = pcall(body)

  os.execute = real_execute
  for _, name in ipairs(BINDING_MODULES) do
    package.loaded[name] = saved_modules[name]
  end
  package.preload["lfs"] = saved_lfs
  package.preload["aegisub.lfs"] = saved_aegisub_lfs
  package.loaded["lfs"] = saved_loaded_lfs
  package.loaded["aegisub.lfs"] = saved_loaded_aegisub_lfs
  -- The sandbox override lives in the reloaded paths module; put it back so
  -- later specs keep writing inside the throwaway directory.
  require("subtitle_studio.core.paths").set_override({ data_dir = _G.SUBTITLE_STUDIO_SANDBOX })
  return ok, result
end

describe("core.fs under the real Aegisub 3.4.2 lfs binding", function()
  it("detects, creates and lists directories that aegisub.lfs can see", function()
    local root = fs.mkdtemp("ss-aegisub-binding")
    assert_not_nil(root)
    assert_true(fs.mkdir_p(fs.join(root, "automation")))

    local ok, result = with_aegisub_binding(function()
      local bound = require("subtitle_studio.core.fs")
      assert_true(bound.has_lfs, "the fake binding should be resolved")

      local automation = bound.join(root, "automation")
      -- Before the fix, `attributes(path)` aborted on get_size and every
      -- existing directory looked missing.
      assert_equal(bound.type_of(automation), "directory")
      assert_true(bound.is_dir(automation))
      assert_false(bound.is_file(automation))
      assert_nil(bound.type_of(bound.join(automation, "definitely-not-here")))

      local nested = bound.join(automation, "subtitle-studio", "drafts")
      -- aegisub.lfs.mkdir returns nil, nil on success; old code read that as
      -- failure.
      assert_true(bound.mkdir_p(nested))
      assert_true(bound.is_dir(nested))
      -- mkdir -p semantics: a second call is a no-op success.
      assert_true(bound.mkdir_p(nested))
      assert_true(bound.mkdir_p(automation))

      assert_true(bound.write_atomic(bound.join(nested, "note.json"), "{}"))
      assert_equal(bound.list_dir(automation), { "subtitle-studio" })
      local entries = bound.list_dir(nested)
      assert_not_nil(entries)
      assert_equal(#entries, 1)
      assert_equal(entries[1], "note.json")

      assert_true(bound.remove(nested))
      assert_nil(bound.type_of(nested))
    end)

    fs.remove(root)
    assert_true(ok, tostring(result))
  end)

  it("keeps settings and drafts working end to end", function()
    local root = fs.mkdtemp("ss-aegisub-storage")
    assert_not_nil(root)
    -- The parent exists on disk, exactly like ~/Library/Application Support/
    -- Aegisub/automation did in the reported failure.
    assert_true(fs.mkdir_p(fs.join(root, "automation")))

    local ok, result = with_aegisub_binding(function()
      local paths = require("subtitle_studio.core.paths")
      paths.set_override({ data_dir = fs.join(root, "automation", "subtitle-studio") })

      local settings = require("subtitle_studio.storage.settings")
      local saved, document = settings.save({})
      assert_true(saved, "settings.save should create the data directory")
      assert_equal(document.ai.provider, "")

      local loaded = settings.load({ force = true })
      assert_not_nil(loaded)
      assert_true(fs.is_file(settings.path()))

      local drafts = require("subtitle_studio.review.drafts")
      local store = drafts.new()
      local id = store:save({
        title = "Binding draft",
        target_language = "id",
        lines = { { id = "L1", source = "hello", translation = "halo" } },
      })
      assert_not_nil(id)
      assert_equal(#store:list(), 1)
      assert_equal(store:list()[1].id, id)
      assert_equal(store:load(id).lines[1].translation, "halo")

      assert_equal(store:update(id, {
        title = "Binding draft v2",
        lines = { { id = "L1", source = "hello", translation = "halo!" } },
      }), id)
      assert_equal(store:load(id).title, "Binding draft v2")

      assert_true(store:remove(id))
      assert_equal(#store:list(), 0)
    end)

    fs.remove(root)
    assert_true(ok, tostring(result))
  end)
end)

-- subtitle_studio tests.framework
--
-- Tiny zero-dependency test framework. Deliberately boring: no globals beyond
-- `describe`/`it`, deterministic output, and a non-zero exit code on failure
-- so CI can gate on it.

local M = {}

local tests = {}
local stack = {}
local failures = {}

M.tests = tests
M.failures = failures

local current_file = "?"

function M.set_file(name)
  current_file = name
end

function M.describe(name, fn)
  stack[#stack + 1] = name
  local ok, err = pcall(fn)
  stack[#stack] = nil
  if not ok then
    error(string.format("error while defining suite '%s': %s", name, tostring(err)), 0)
  end
end

function M.it(name, fn)
  local parts = {}
  for i, part in ipairs(stack) do
    parts[i] = part
  end
  parts[#parts + 1] = name
  tests[#tests + 1] = {
    name = table.concat(parts, " > "),
    file = current_file,
    fn = fn,
  }
end

-- ---------------------------------------------------------------------------
-- Assertions
-- ---------------------------------------------------------------------------

local function deep_equal(a, b, seen)
  if a == b then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  seen = seen or {}
  if seen[a] and seen[a] == b then
    return true
  end
  seen[a] = b
  for k, v in pairs(a) do
    if not deep_equal(v, b[k], seen) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

M.deep_equal = deep_equal

local function render(value)
  local kind = type(value)
  if kind == "string" then
    return string.format("%q", value)
  end
  if kind == "table" then
    local ok, encoded = pcall(function()
      return require("subtitle_studio.core.json").encode(value)
    end)
    if ok and encoded then
      return encoded
    end
    return tostring(value)
  end
  return tostring(value)
end

M.render = render

local function fail(message, level)
  error(message, (level or 1) + 1)
end

function M.assert_true(value, message)
  if not value then
    fail(message or ("expected truthy, got " .. render(value)))
  end
end

function M.assert_false(value, message)
  if value then
    fail(message or ("expected falsy, got " .. render(value)))
  end
end

function M.assert_nil(value, message)
  if value ~= nil then
    fail(message or ("expected nil, got " .. render(value)))
  end
end

function M.assert_not_nil(value, message)
  if value == nil then
    fail(message or "expected a value, got nil")
  end
  return value
end

function M.assert_equal(actual, expected, message)
  if not deep_equal(actual, expected) then
    fail(
      (message and (message .. ": ") or "")
        .. "expected "
        .. render(expected)
        .. " but got "
        .. render(actual)
    )
  end
end

function M.assert_not_equal(actual, unexpected, message)
  if deep_equal(actual, unexpected) then
    fail((message and (message .. ": ") or "") .. "did not expect " .. render(unexpected))
  end
end

function M.assert_contains(haystack, needle, message)
  if type(haystack) ~= "string" then
    fail(message or "assert_contains expects a string haystack")
  end
  if not haystack:find(needle, 1, true) then
    fail((message and (message .. ": ") or "") .. "expected to find " .. render(needle) .. " in " .. render(haystack))
  end
end

function M.assert_not_contains(haystack, needle, message)
  if type(haystack) ~= "string" then
    fail(message or "assert_not_contains expects a string haystack")
  end
  if haystack:find(needle, 1, true) then
    fail((message and (message .. ": ") or "") .. "did not expect to find " .. render(needle) .. " in " .. render(haystack))
  end
end

function M.assert_matches(str, pattern, message)
  if type(str) ~= "string" or not str:find(pattern) then
    fail((message and (message .. ": ") or "") .. "expected " .. render(str) .. " to match " .. render(pattern))
  end
end

function M.assert_error(fn, message)
  local ok, err = pcall(fn)
  if ok then
    fail(message or "expected an error, but the call succeeded")
  end
  return err
end

function M.assert_returns_error(fn, expected_code, message)
  local result, err = fn()
  if result ~= nil then
    fail((message and (message .. ": ") or "") .. "expected a nil result, got " .. render(result))
  end
  if err == nil then
    fail((message and (message .. ": ") or "") .. "expected an error, got nil")
  end
  if expected_code and type(err) == "table" and err.code ~= expected_code then
    fail(
      (message and (message .. ": ") or "")
        .. "expected error code "
        .. tostring(expected_code)
        .. " but got "
        .. tostring(err.code)
        .. " ("
        .. tostring(err.message)
        .. ")"
    )
  end
  return err
end

-- ---------------------------------------------------------------------------
-- Runner
-- ---------------------------------------------------------------------------

--- Run every registered test. Returns (passed, failed_count).
function M.run(opts)
  opts = opts or {}
  local filter = opts.filter
  local passed = 0
  local failed = 0
  local slow = {}
  -- Wall clock, not os.clock(): os.clock() is CPU time, so a test that
  -- blocks in a subprocess for 15s used to report "0.07s" and hide it.
  local clock = require("subtitle_studio.core.clock")
  local started = clock.now_ms()

  for _, test in ipairs(tests) do
    local include = true
    if filter and not test.name:find(filter, 1, true) then
      include = false
    end
    if include then
      -- Flush before every test: when a test hangs (a real subprocess, a
      -- blocking read) the last printed name is the one to look at.
      io.write("  ")
      io.stdout:flush()
      local test_started = clock.now_ms()
      local ok, err = xpcall(test.fn, function(e)
        return tostring(e) .. "\n" .. debug.traceback("", 2)
      end)
      local test_elapsed = clock.now_ms() - test_started
      if test_elapsed >= 1000 then
        slow[#slow + 1] = { name = test.name, ms = test_elapsed }
      end
      if ok then
        passed = passed + 1
        io.write("ok   " .. test.name .. "\n")
        io.stdout:flush()
      else
        failed = failed + 1
        io.write("FAIL " .. test.name .. "\n")
        io.stdout:flush()
        failures[#failures + 1] = {
          name = test.name,
          error = err,
          file = test.file,
        }
        io.write("       " .. tostring(err):gsub("\n", "\n       ") .. "\n")
      end
    end
  end

  local elapsed = (clock.now_ms() - started) / 1000
  io.write("\n")
  if #slow > 0 then
    io.write("Slow tests (>= 1000ms wall):\n")
    for _, entry in ipairs(slow) do
      io.write(string.format("  %6dms  %s\n", entry.ms, entry.name))
    end
    io.write("\n")
  end
  if #failures > 0 then
    io.write(string.format("%d passed, %d failed (%.2fs)\n", passed, failed, elapsed))
    io.write("\nFailures:\n")
    for _, failure in ipairs(failures) do
      io.write(string.format("  - %s\n    %s\n", failure.name, tostring(failure.error):gsub("\n.*", "")))
    end
  else
    io.write(string.format("%d passed, 0 failed (%.2fs)\n", passed, elapsed))
  end
  return passed, failed
end

return M

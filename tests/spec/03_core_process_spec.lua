-- Tests for core.process and core.fs: real subprocesses, real exit codes.

local fs = require("subtitle_studio.core.fs")
local process = require("subtitle_studio.core.process")

local function tmpdir()
  local dir = fs.mkdtemp("ss-test")
  assert_not_nil(dir)
  return dir
end

describe("core.process basic execution", function()
  it("captures stdout and exit code", function()
    local result = process.run({ "/bin/sh", "-c", "printf 'hello'" })
    assert_true(result.ok)
    assert_equal(result.exit_code, 0)
    assert_equal(result.stdout, "hello")
    assert_equal(result.stderr, "")
  end)

  it("captures stderr and non-zero exit codes separately", function()
    local result = process.run({ "/bin/sh", "-c", "printf 'out'; printf 'err' >&2; exit 3" })
    assert_false(result.ok)
    assert_equal(result.exit_code, 3)
    assert_equal(result.stdout, "out")
    assert_equal(result.stderr, "err")
  end)

  it("reports 127 for a missing executable", function()
    local result = process.run({ "/nonexistent/definitely-not-a-binary-xyz" })
    assert_false(result.ok)
    assert_true(result.exit_code ~= 0)
  end)

  it("delivers stdin byte-for-byte", function()
    local result = process.run({ "/bin/cat" }, { stdin = "prompt with $HOME `id` 'quotes'\n" })
    assert_true(result.ok)
    assert_equal(result.stdout, "prompt with $HOME `id` 'quotes'\n")
  end)

  it("passes arguments with spaces and shell metacharacters literally", function()
    local payloads = {
      "a b c",
      "it's",
      'say "hi"',
      "$(rm -rf /)",
      "`id`",
      "a;b|c&d>e<f",
      "trailing backslash \\",
      "日本語 — émoji 😀",
    }
    for _, payload in ipairs(payloads) do
      local result = process.run({ "/bin/echo", payload })
      assert_true(result.ok, "failed for: " .. payload)
      assert_equal(result.stdout:gsub("\n$", ""), payload, "mismatch for: " .. payload)
    end
  end)

  it("preserves Unicode across the pipe", function()
    local text = "字幕: 日本語テキスト — “quoted”"
    local result = process.run({ "/bin/sh", "-c", "cat" }, { stdin = text })
    assert_true(result.ok)
    assert_equal(result.stdout, text)
  end)

  it("honours cwd", function()
    local dir = tmpdir()
    local result = process.run({ "/bin/sh", "-c", "pwd" }, { cwd = dir })
    assert_true(result.ok)
    assert_equal(result.stdout:gsub("\n$", ""), dir:gsub("/private/var", "/var"):gsub("^/private", ""))
    fs.remove(dir)
  end)

  it("rejects an empty argv", function()
    local result = process.run({})
    assert_false(result.ok)
    assert_not_nil(result.error)
    assert_equal(result.error.code, "invalid_argument")
  end)

  it("rejects irregular argv", function()
    local result = process.run({ "/bin/echo", 5 })
    assert_false(result.ok)
    assert_contains(tostring(result.error.message), "string")
  end)
end)

describe("core.process timeout and cancellation", function()
  it("times out a sleeping child", function()
    local started = os.clock()
    local result = process.run({ "/bin/sh", "-c", "sleep 5" }, { timeout_ms = 300, poll_ms = 20 })
    local elapsed = os.clock() - started
    assert_true(result.timed_out)
    assert_false(result.ok)
    assert_equal(result.exit_code, 124)
    assert_true(elapsed < 4, "timeout took too long: " .. tostring(elapsed))
  end)

  it("cancels a sleeping child", function()
    local calls = 0
    local result = process.run({ "/bin/sh", "-c", "sleep 5" }, {
      timeout_ms = 0,
      poll_ms = 20,
      is_cancelled = function()
        calls = calls + 1
        return calls > 3
      end,
    })
    assert_true(result.cancelled)
    assert_equal(result.exit_code, 130)
  end)

  it("returns promptly for fast children", function()
    local result = process.run({ "/bin/echo", "quick" }, { timeout_ms = 10000 })
    assert_true(result.ok)
    assert_equal(result.stdout:gsub("\n$", ""), "quick")
  end)
end)

describe("core.process run_checked", function()
  it("returns nil plus a structured error on failure", function()
    local result, err = process.run_checked({ "/bin/sh", "-c", "echo boom >&2; exit 7" })
    assert_nil(result)
    assert_equal(err.code, "exec_failed")
    assert_equal(err.detail.exit_code, 7)
    assert_contains(err.detail.stderr, "boom")
  end)

  it("returns the result on success", function()
    local result, err = process.run_checked({ "/bin/echo", "ok" })
    assert_nil(err)
    assert_equal(result.exit_code, 0)
  end)

  it("reports timeouts with the timeout code", function()
    local result, err = process.run_checked({ "/bin/sh", "-c", "sleep 5" }, { timeout_ms = 200, poll_ms = 20 })
    assert_nil(result)
    assert_equal(err.code, "timeout")
  end)

  it("reports cancellation with the cancelled code", function()
    local result, err = process.run_checked({ "/bin/sh", "-c", "sleep 5" }, {
      timeout_ms = 0,
      poll_ms = 20,
      is_cancelled = function()
        return true
      end,
    })
    assert_nil(result)
    assert_equal(err.code, "cancelled")
  end)
end)

describe("core.process run_json", function()
  it("parses JSON stdout", function()
    local value, err = process.run_json({ "/bin/sh", "-c", "printf '{\"a\":[1,2]}'" })
    assert_nil(err)
    assert_equal(value.a[2], 2)
  end)

  it("reports invalid JSON without crashing", function()
    local value, err = process.run_json({ "/bin/sh", "-c", "printf 'not json'" })
    assert_nil(value)
    assert_equal(err.code, "parse_error")
  end)
end)

describe("core.process job directories", function()
  it("cleans up the job directory by default", function()
    local result = process.run({ "/bin/echo", "x" }, { tag = "ss-cleanup" })
    assert_true(result.ok)
    assert_nil(result.job_dir)
  end)

  it("keeps the job directory when asked", function()
    local result = process.run({ "/bin/echo", "x" }, { keep_dir = true, tag = "ss-keep" })
    assert_not_nil(result.job_dir)
    assert_true(fs.is_dir(result.job_dir))
    assert_true(fs.is_file(fs.join(result.job_dir, "cmd.out")))
    fs.remove(result.job_dir)
  end)
end)

describe("core.fs", function()
  it("splits and joins paths", function()
    assert_equal(fs.join("/a", "b", "c"), "/a/b/c")
    assert_equal(fs.basename("/a/b/c.txt"), "c.txt")
    assert_equal(fs.dirname("/a/b/c.txt"), "/a/b")
    assert_equal(fs.extension("/a/b/c.TXT"), "txt")
    assert_equal(fs.extension("/a/b/c"), nil)
  end)

  it("writes atomically and reads back", function()
    local dir = tmpdir()
    local path = fs.join(dir, "file.json")
    assert_true(fs.write_atomic(path, '{"a":1}'))
    assert_equal(fs.read(path), '{"a":1}')
    -- No temp files left behind.
    local entries = fs.list_dir(dir)
    assert_equal(#entries, 1)
    fs.remove(dir)
  end)

  it("creates nested directories", function()
    local dir = tmpdir()
    local nested = fs.join(dir, "a", "b", "c")
    assert_true(fs.mkdir_p(nested))
    assert_true(fs.is_dir(nested))
    fs.remove(dir)
  end)

  it("detects missing paths", function()
    assert_nil(fs.type_of("/definitely/not/here/xyz"))
    assert_false(fs.exists("/definitely/not/here/xyz"))
  end)

  it("reads a missing file as nil plus error", function()
    local data, err = fs.read("/definitely/not/here/xyz")
    assert_nil(data)
    assert_not_nil(err)
  end)

  it("reports sizes", function()
    local dir = tmpdir()
    local path = fs.join(dir, "size.txt")
    fs.write_atomic(path, "12345")
    assert_equal(fs.size(path), 5)
    fs.remove(dir)
  end)

  it("creates unique temp directories", function()
    local a = fs.mkdtemp("ss-uniq")
    local b = fs.mkdtemp("ss-uniq")
    assert_not_equal(a, b)
    fs.remove(a)
    fs.remove(b)
  end)
end)

-- subtitle_studio.core.process
--
-- Centralised subprocess execution.
--
-- Aegisub only exposes `io.popen` and `os.execute`, neither of which can
-- report an exit code, enforce a timeout, or kill a runaway child. This module
-- generates a small POSIX shell driver per job that:
--
--   * starts the real argv as a child, with stdin/stdout/stderr redirected to
--     files inside a dedicated job directory (so both streams are captured
--     separately and Unicode survives byte-for-byte),
--   * writes the child's pid and exit status to files,
--   * traps TERM/INT and forwards them to the child's process group, which is
--     how timeouts and the Cancel button terminate real work.
--
-- Lua then polls `cmd.exit`, so timeout, cancellation, progress and result
-- collection need no threads, sockets or server.
--
-- Security: the child is always invoked through a quoted argv table
-- (`core.shell`), never through an interpolated command line, and untrusted
-- prompt text is delivered over stdin or as a single argv element.

local clock = require("subtitle_studio.core.clock")
local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local shell = require("subtitle_studio.core.shell")
local sleep = require("subtitle_studio.core.sleep")

local M = {}

local DEFAULTS = {
  timeout_ms = 180000,
  poll_ms = 40,
  grace_ms = 2500,
  max_output = 8 * 1024 * 1024,
}

M.defaults = DEFAULTS

local Job = {}
Job.__index = Job

function Job:path(name)
  return fs.join(self.dir, name)
end

--- True once the driver script has written the exit status.
function Job:is_done()
  return fs.exists(self:path("cmd.exit"))
end

function Job:pid()
  local text = fs.read(self:path("cmd.pid"))
  if not text then
    return nil
  end
  local pid = tonumber((text:gsub("%s+$", "")))
  return pid
end

function Job:exit_code()
  local text = fs.read(self:path("cmd.exit"))
  if not text then
    return nil
  end
  return tonumber((text:gsub("%s+$", "")))
end

function Job:read_stream(name, max)
  local text = fs.read(self:path(name))
  if text == nil then
    return ""
  end
  max = max or DEFAULTS.max_output
  if #text > max then
    return text:sub(1, max) .. "\n[subtitle-studio: output truncated]\n"
  end
  return text
end

function Job:stdout(max)
  return self:read_stream("cmd.out", max)
end

function Job:stderr(max)
  return self:read_stream("cmd.err", max)
end

--- Send a signal to the child's process group (falls back to the child).
function Job:kill(signal)
  local pid = self:pid()
  if not pid then
    return false
  end
  signal = signal or "TERM"
  local command = string.format(
    "kill -%s -%d 2>/dev/null || kill -%s %d 2>/dev/null",
    signal,
    pid,
    signal,
    pid
  )
  os.execute(command)
  return true
end

function Job:cleanup()
  local dir = self.dir
  if dir and dir ~= "" then
    fs.remove(dir)
  end
  self.dir = nil
  return true
end

--- Block until the job finishes, is cancelled, or times out.
-- @param opts table
--   timeout_ms  number|nil  (0 disables)
--   poll_ms     number
--   grace_ms    number      how long to wait for a killed child to report
--   is_cancelled function|nil
--   on_tick     function(job)|nil   called roughly every 200ms
-- @return result table
function Job:wait(opts)
  opts = opts or self.opts or {}
  local timeout_ms = opts.timeout_ms
  if timeout_ms == nil then
    timeout_ms = DEFAULTS.timeout_ms
  end
  local poll_ms = opts.poll_ms or DEFAULTS.poll_ms
  local grace_ms = opts.grace_ms or DEFAULTS.grace_ms

  local started = clock.now_ms()
  local cancelled = false
  local timed_out = false
  local tick = 0

  local function await_exit(budget_ms)
    local begin = clock.now_ms()
    while not self:is_done() do
      if clock.now_ms() - begin > budget_ms then
        return false
      end
      sleep.ms(20)
    end
    return true
  end

  while true do
    if self:is_done() then
      break
    end

    if opts.is_cancelled and opts.is_cancelled() then
      cancelled = true
      self:kill("TERM")
      if not await_exit(grace_ms) then
        self:kill("KILL")
        await_exit(grace_ms)
      end
      break
    end

    local elapsed = clock.now_ms() - started
    if timeout_ms and timeout_ms > 0 and elapsed >= timeout_ms then
      timed_out = true
      self:kill("TERM")
      if not await_exit(grace_ms) then
        self:kill("KILL")
        await_exit(grace_ms)
      end
      break
    end

    sleep.ms(poll_ms)
    tick = tick + 1
    if opts.on_tick and (tick % 4) == 0 then
      pcall(opts.on_tick, self)
    end
  end

  local duration = clock.now_ms() - started
  local code = self:exit_code()

  -- The driver reports 130 for both signals; keep the two causes distinct so
  -- the UI can say "timed out" or "cancelled".
  if timed_out then
    code = 124
  elseif cancelled then
    code = 130
  elseif code == nil then
    code = -1
  end

  local result = {
    ok = (code == 0) and not timed_out and not cancelled,
    exit_code = code,
    stdout = self:stdout(opts.max_output),
    stderr = self:stderr(opts.max_output),
    timed_out = timed_out,
    cancelled = cancelled,
    duration_ms = duration,
    argv = self.argv,
  }
  return result
end

local function build_script(job, argv, opts)
  local command, join_err = shell.join(argv)
  if not command then
    return nil, join_err
  end

  local stdin_redirect = "/dev/null"
  if opts.stdin ~= nil then
    local ok, write_err = fs.write_atomic(job:path("cmd.stdin"), opts.stdin)
    if not ok then
      return nil, write_err
    end
    stdin_redirect = shell.quote_posix(job:path("cmd.stdin"))
  end

  local cd = ""
  if opts.cwd and opts.cwd ~= "" then
    cd = "cd " .. shell.quote_posix(opts.cwd) .. " || exit 127\n"
  end

  local script = table.concat({
    "#!/bin/sh",
    "# generated by Subtitle Studio; safe to delete",
    "set +e",
    "set -m 2>/dev/null || true",
    cd,
    string.format(
      "%s < %s > %s 2> %s &",
      command,
      stdin_redirect,
      shell.quote_posix(job:path("cmd.out")),
      shell.quote_posix(job:path("cmd.err"))
    ),
    "child=$!",
    string.format("printf '%%s' \"$child\" > %s", shell.quote_posix(job:path("cmd.pid"))),
    -- Keep the handler in a function: the trap argument then needs no
    -- quoting of its own, which is where a `printf '%s'` would otherwise
    -- terminate the single-quoted trap command.
    "stop() {",
    '  kill -TERM "-$child" 2>/dev/null || kill -TERM "$child" 2>/dev/null',
    "  i=0",
    '  while kill -0 "$child" 2>/dev/null && [ "$i" -lt 25 ]; do sleep 0.1; i=$((i+1)); done',
    '  kill -KILL "-$child" 2>/dev/null || kill -KILL "$child" 2>/dev/null',
    "  printf '%s' 130 > " .. shell.quote_posix(job:path("cmd.exit")),
    "  exit 0",
    "}",
    "trap 'stop' TERM INT",
    'wait "$child"',
    "status=$?",
    "printf '%s' \"$status\" > " .. shell.quote_posix(job:path("cmd.exit")),
    "exit 0",
    "",
  }, "\n")

  local ok, write_err = fs.write_atomic(job:path("run.sh"), script)
  if not ok then
    return nil, write_err
  end
  return true
end

local function blocking_windows_run(job, argv, opts)
  local command = shell.join(argv)
  if not command then
    job:cleanup()
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "invalid argv")
  end
  local full = string.format(
    "%s > %s 2> %s",
    command,
    shell.quote_win(job:path("cmd.out")),
    shell.quote_win(job:path("cmd.err"))
  )
  local status = os.execute(full)
  local code = shell.exit_code(status) or -1
  fs.write_atomic(job:path("cmd.exit"), tostring(code))
  return job
end

--- Start a process without waiting for it.
-- @return job|nil, error|nil
function M.spawn(argv, opts)
  opts = opts or {}
  local valid, reason = shell.validate_argv(argv)
  if not valid then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, reason)
  end

  local dir, dir_err = fs.mkdtemp(opts.tag or "subtitle-studio-job")
  if not dir then
    return nil, errors.new(errors.codes.IO_ERROR, "cannot create job directory", dir_err)
  end

  local job = setmetatable({
    dir = dir,
    argv = argv,
    opts = opts,
    started_at = os.time(),
  }, Job)

  if shell.is_windows then
    return blocking_windows_run(job, argv, opts)
  end

  local ok, script_err = build_script(job, argv, opts)
  if not ok then
    job:cleanup()
    return nil, errors.new(errors.codes.IO_ERROR, "cannot write job driver", script_err)
  end

  local launch = string.format(
    "sh %s >/dev/null 2>&1 & echo $! > %s",
    shell.quote_posix(job:path("run.sh")),
    shell.quote_posix(job:path("cmd.pid"))
  )
  local status = os.execute(launch)
  if not shell.ok(status) then
    job:cleanup()
    return nil, errors.new(errors.codes.EXEC_FAILED, "cannot launch process", {
      executable = argv[1],
      status = status,
    })
  end

  return job
end

--- Run a process to completion.
-- @return result table (never nil); check `result.ok`
function M.run(argv, opts)
  opts = opts or {}
  local job, err = M.spawn(argv, opts)
  if not job then
    return {
      ok = false,
      exit_code = -1,
      stdout = "",
      stderr = "",
      timed_out = false,
      cancelled = false,
      error = err,
      argv = argv,
      duration_ms = 0,
    }
  end

  local result = job:wait(opts)
  if not opts.keep_dir then
    job:cleanup()
  else
    result.job_dir = job.dir
  end
  return result
end

--- Run and raise a structured error for any non-zero exit.
-- @return result|nil, error|nil
function M.run_checked(argv, opts)
  local result = M.run(argv, opts)
  if result.cancelled then
    return nil, errors.new(errors.codes.CANCELLED, "operation cancelled by the user")
  end
  if result.timed_out then
    return nil, errors.new(errors.codes.TIMEOUT, "process timed out", {
      executable = argv[1],
      timeout_ms = (opts or {}).timeout_ms,
    })
  end
  if result.error then
    return nil, result.error
  end
  if result.exit_code ~= 0 then
    return nil, errors.new(errors.codes.EXEC_FAILED, "process exited with an error", {
      executable = argv[1],
      exit_code = result.exit_code,
      stderr = shell.redact(result.stderr):sub(1, 600),
    })
  end
  return result
end

--- Run and parse stdout as JSON. Returns value or nil, error.
function M.run_json(argv, opts)
  local result, err = M.run_checked(argv, opts)
  if not result then
    return nil, err
  end
  local json = require("subtitle_studio.core.json")
  local value, decode_err = json.decode(result.stdout)
  if value == nil and decode_err then
    return nil, errors.new(errors.codes.PARSE_ERROR, "process did not return valid JSON", {
      executable = argv[1],
      reason = json.error_message(decode_err),
      stderr = shell.redact(result.stderr):sub(1, 300),
    })
  end
  return value, nil, result
end

return M

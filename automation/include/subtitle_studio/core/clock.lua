-- subtitle_studio.core.clock
--
-- Monotonic-ish millisecond clock. `os.time()` only has one-second resolution
-- and `os.clock()` measures CPU time, so neither can drive a sub-second
-- timeout. Under LuaJIT (Aegisub's runtime, and the test runtime) we call
-- `clock_gettime(CLOCK_REALTIME)` through ffi.C; without FFI we fall back to
-- `os.time()` and `M.precise` reports which clock is in use.

local M = {}

local ffi_ok = false
local ffi = nil
local timespec = nil

do
  local ok, mod = pcall(require, "ffi")
  if ok and type(mod) == "table" and mod.cdef and mod.C then
    local cdef_ok = pcall(mod.cdef, [[
      typedef long ss_time_t;
      struct ss_timespec { ss_time_t tv_sec; long tv_nsec; };
      int clock_gettime(int clk_id, struct ss_timespec *tp);
    ]])
    if cdef_ok then
      -- LuaJIT does not expose `ffi.clock_gettime`; the symbol is reached
      -- through ffi.C. Checking the call, not the module shape, is what
      -- makes the precise path actually run (it silently fell back to
      -- one-second os.time() before).
      local ts = mod.new("struct ss_timespec")
      local called, rc = pcall(mod.C.clock_gettime, 0, ts)
      if called and rc == 0 and tonumber(ts.tv_sec) and tonumber(ts.tv_sec) > 0 then
        ffi = mod
        ffi_ok = true
        timespec = ts
      end
    end
  end
end

M.precise = ffi_ok

local CLOCK_REALTIME = 0

--- Milliseconds since the epoch. Precise (sub-millisecond) when FFI exists.
function M.now_ms()
  if ffi_ok then
    local rc = ffi.C.clock_gettime(CLOCK_REALTIME, timespec)
    if rc == 0 then
      return tonumber(timespec.tv_sec) * 1000 + tonumber(timespec.tv_nsec) / 1000000
    end
  end
  return os.time() * 1000
end

return M

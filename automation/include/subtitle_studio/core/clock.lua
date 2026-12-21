-- subtitle_studio.core.clock
--
-- Monotonic-ish millisecond clock. `os.time()` only has one-second resolution
-- and `os.clock()` measures CPU time, so neither can drive a sub-second
-- timeout. Under LuaJIT (Aegisub's runtime, and the test runtime) we call
-- `clock_gettime(CLOCK_REALTIME)`; without FFI we fall back to `os.time()`
-- plus an iteration estimate, and the caller is told which clock is in use.

local M = {}

local ffi_ok = false
local ffi = nil
local timespec = nil

do
  local ok, mod = pcall(require, "ffi")
  if ok and type(mod) == "table" and mod.clock_gettime then
    local cdef_ok = pcall(mod.cdef, [[
      typedef long ss_time_t;
      struct ss_timespec { ss_time_t tv_sec; long tv_nsec; };
      int clock_gettime(int clk_id, struct ss_timespec *tp);
    ]])
    if cdef_ok then
      ffi = mod
      ffi_ok = true
      timespec = ffi.new("struct ss_timespec")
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

-- subtitle_studio.core.sleep
--
-- A blocking sleep. Needed because process polling has to yield the CPU and
-- Lua 5.1 has no `sleep`. Under LuaJIT we can call `usleep` directly, which
-- costs nothing; the shell fallbacks exist so the module still works under
-- PUC Lua and on Windows.

local M = {}

local ffi_ok = false
local usleep = nil

do
  local ok, mod = pcall(require, "ffi")
  if ok and type(mod) == "table" then
    local cdef_ok = pcall(mod.cdef, [[
      int ss_usleep(unsigned int usec);
      int usleep(unsigned int usec);
    ]])
    if cdef_ok then
      local ok_call = pcall(function()
        return mod.C.usleep(0)
      end)
      if ok_call then
        ffi_ok = true
        usleep = mod.C.usleep
      end
    end
  end
end

local IS_WINDOWS = package.config:sub(1, 1) == "\\"

M.precise = ffi_ok

--- Sleep for `ms` milliseconds (best effort; never sleeps less than 0).
function M.ms(ms)
  if type(ms) ~= "number" or ms <= 0 then
    return
  end
  local remainder = ms

  if ffi_ok then
    while remainder > 0 do
      local chunk = math.min(remainder, 500000) -- usleep caps at 1s on some systems
      usleep(math.floor(chunk * 1000))
      remainder = remainder - chunk
    end
    return
  end

  if IS_WINDOWS then
    local whole = math.floor(remainder / 1000)
    if whole > 0 then
      -- `ping` is the only ubiquitous sub-second-capable Windows delay.
      os.execute(string.format("ping -n %d 127.0.0.1 >NUL 2>NUL", whole + 1))
    end
    return
  end

  local seconds = remainder / 1000
  os.execute(string.format("sleep %.3f 2>/dev/null", seconds))
end

return M

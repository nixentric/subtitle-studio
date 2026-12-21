-- subtitle_studio.core.hash
--
-- Deterministic content hashing for translation-memory keys.
--
-- Lua 5.1 has no bitwise operators, and `h * 16777619` overflows the exact
-- integer range of a double, so a naive FNV-1a is silently wrong. This
-- implementation uses two SDBM-style accumulators kept below 2^31, where
-- `h * 131 + b` is exactly representable, and concatenates both digests.
-- Collision risk is irrelevant for a local cache keyed on the full text.

local M = {}

local P1 = 2147483647 -- 2^31 - 1 (prime)
local P2 = 2147483629 -- prime

local function digest(text, mul, mod)
  local h = 0
  local len = #text
  for i = 1, len do
    h = (h * mul + string.byte(text, i)) % mod
  end
  return h
end

--- 16 hex characters, stable across platforms and Lua versions.
function M.short(text)
  text = text or ""
  local a = digest(text, 131, P1)
  local b = digest(text, 1000003, P2)
  return string.format("%08x%08x", a, b)
end

--- Build an unambiguous key string from a list of parts.
-- Length prefixes make `{"ab","c"}` and `{"a","bc"}` different keys.
function M.key(parts)
  local out = {}
  for i = 1, #parts do
    local part = parts[i]
    if part == nil then
      part = "\0"
    elseif type(part) ~= "string" then
      part = tostring(part)
    end
    out[#out + 1] = #part
    out[#out + 1] = ":"
    out[#out + 1] = part
    out[#out + 1] = "|"
  end
  return table.concat(out)
end

return M

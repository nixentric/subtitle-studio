-- subtitle_studio.core.util
--
-- Small, dependency-free helpers shared by every module. Kept free of side
-- effects so it is trivially testable.

local M = {}

local byte = string.byte
local sub = string.sub

--- Strip leading and trailing ASCII whitespace.
function M.trim(s)
  if type(s) ~= "string" then
    return s
  end
  return (s:gsub("^[ \t\r\n\f\v]+", ""):gsub("[ \t\r\n\f\v]+$", ""))
end

function M.trim_left(s)
  return (s:gsub("^[ \t\r\n\f\v]+", ""))
end

function M.trim_right(s)
  return (s:gsub("[ \t\r\n\f\v]+$", ""))
end

--- Split a string on a plain (non-pattern) separator.
-- Always returns at least one element; consecutive separators produce empty
-- fields (a deliberate difference from `string.gmatch`).
function M.split(s, sep)
  local out = {}
  if s == nil then
    return out
  end
  if sep == nil or sep == "" then
    out[1] = s
    return out
  end
  local start = 1
  while true do
    local first, last = s:find(sep, start, true)
    if not first then
      out[#out + 1] = sub(s, start)
      break
    end
    out[#out + 1] = sub(s, start, first - 1)
    start = last + 1
  end
  return out
end

--- Split on newlines, tolerating CRLF, and drop a single trailing empty line.
function M.split_lines(s)
  local out = {}
  if s == nil then
    return out
  end
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = (line:gsub("\r$", ""))
  end
  return out
end

function M.starts_with(s, prefix)
  return sub(s, 1, #prefix) == prefix
end

function M.ends_with(s, suffix)
  if #suffix > #s then
    return false
  end
  return sub(s, #s - #suffix + 1) == suffix
end

--- Count occurrences of a plain substring.
function M.count(s, needle)
  local n = 0
  local start = 1
  while true do
    local a = s:find(needle, start, true)
    if not a then
      return n
    end
    n = n + 1
    start = a + #needle
  end
end

function M.shallow_copy(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

function M.deep_copy(value, seen)
  if type(value) ~= "table" then
    return value
  end
  seen = seen or {}
  if seen[value] then
    return seen[value]
  end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do
    out[M.deep_copy(k, seen)] = M.deep_copy(v, seen)
  end
  return out
end

--- Deep merge: values from `overrides` win. Tables merge recursively.
function M.merge(base, overrides)
  local out = M.shallow_copy(base or {})
  if type(overrides) ~= "table" then
    return out
  end
  for k, v in pairs(overrides) do
    if type(v) == "table" and type(out[k]) == "table" then
      out[k] = M.merge(out[k], v)
    elseif v ~= nil then
      out[k] = v
    end
  end
  return out
end

--- Fill in missing keys of `dst` from `defaults` (recursive, no overwrite).
function M.defaults(dst, def)
  dst = dst or {}
  if type(def) ~= "table" then
    return dst
  end
  for k, v in pairs(def) do
    if dst[k] == nil then
      dst[k] = M.deep_copy(v)
    elseif type(dst[k]) == "table" and type(v) == "table" then
      M.defaults(dst[k], v)
    end
  end
  return dst
end

--- Sorted key list, for deterministic output.
function M.sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return keys
end

--- Number of array elements (stops at the first hole).
function M.array_len(t)
  local n = 0
  while t[n + 1] ~= nil do
    n = n + 1
  end
  return n
end

--- Dense 1..n array check.
function M.is_array(t)
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
      return false
    end
    n = n + 1
  end
  for i = 1, n do
    if t[i] == nil then
      return false
    end
  end
  return true, n
end

function M.clamp(v, lo, hi)
  if v < lo then
    return lo
  end
  if hi ~= nil and v > hi then
    return hi
  end
  return v
end

function M.round(v)
  if v >= 0 then
    return math.floor(v + 0.5)
  end
  return math.ceil(v - 0.5)
end

function M.repeat_str(s, n)
  local out = {}
  for i = 1, n do
    out[i] = s
  end
  return table.concat(out)
end

--- Format a byte count for display.
function M.format_bytes(n)
  if type(n) ~= "number" then
    return "?"
  end
  local units = { "B", "KB", "MB", "GB", "TB" }
  local i = 1
  while n >= 1024 and i < #units do
    n = n / 1024
    i = i + 1
  end
  if i == 1 then
    return string.format("%d %s", n, units[i])
  end
  return string.format("%.1f %s", n, units[i])
end

-- ---------------------------------------------------------------------------
-- UTF-8 helpers. Aegisub passes UTF-8 around; `#s` is bytes, which is wrong
-- for every user-visible limit (max line length, CPS). These helpers are safe
-- on malformed input (each stray byte counts as one character).
-- ---------------------------------------------------------------------------

local CONT = 0x80
local CONT_MAX = 0xBF

local function seq_len(b)
  if b < 0x80 then
    return 1
  elseif b >= 0xC2 and b <= 0xDF then
    return 2
  elseif b >= 0xE0 and b <= 0xEF then
    return 3
  elseif b >= 0xF0 and b <= 0xF4 then
    return 4
  end
  return 1
end

--- Number of UTF-8 characters in `s`.
function M.u8_len(s)
  if s == nil then
    return 0
  end
  local n = 0
  local i = 1
  local len = #s
  while i <= len do
    local b = byte(s, i)
    local size = seq_len(b)
    -- Do not run past the end on a truncated sequence.
    local j = i + size - 1
    if j > len then
      j = len
    else
      for k = i + 1, j do
        local c = byte(s, k)
        if c < CONT or c > CONT_MAX then
          j = k - 1
          break
        end
      end
    end
    n = n + 1
    i = j + 1
  end
  return n
end

--- Character-indexed substring (1-based, inclusive, like string.sub).
-- Negative indexes count from the end, matching string.sub semantics.
function M.u8_sub(s, from, to)
  if s == nil then
    return ""
  end
  local len = #s
  if len == 0 then
    return ""
  end
  if from == nil then
    from = 1
  end
  if from < 0 then
    from = math.max(M.u8_len(s) + from + 1, 1)
  end
  if from < 1 then
    from = 1
  end

  local start_byte
  local cp = 0
  local i = 1
  while i <= len do
    cp = cp + 1
    if cp == from then
      start_byte = i
      break
    end
    local j = i + seq_len(byte(s, i)) - 1
    if j > len then
      j = len
    end
    i = j + 1
  end
  if start_byte == nil then
    return ""
  end
  if to == nil then
    return sub(s, start_byte)
  end
  if to < 0 then
    to = M.u8_len(s) + to + 1
  end
  if to < from then
    return ""
  end

  local end_byte = len
  cp = from - 1
  i = start_byte
  while i <= len do
    cp = cp + 1
    local j = i + seq_len(byte(s, i)) - 1
    if j > len then
      j = len
    end
    if cp >= to then
      end_byte = j
      break
    end
    i = j + 1
  end
  if end_byte < start_byte then
    return ""
  end
  return sub(s, start_byte, end_byte)
end

--- True when `s` is valid UTF-8.
function M.u8_valid(s)
  local i = 1
  local len = #s
  while i <= len do
    local b = byte(s, i)
    if b < 0x80 then
      i = i + 1
    else
      local size = seq_len(b)
      if size == 1 then
        return false
      end
      if i + size - 1 > len then
        return false
      end
      for k = i + 1, i + size - 1 do
        local c = byte(s, k)
        if c < CONT or c > CONT_MAX then
          return false
        end
      end
      i = i + size
    end
  end
  return true
end

--- Replace invalid UTF-8 byte sequences with U+FFFD.
function M.u8_sanitize(s)
  if s == nil or s == "" then
    return s or ""
  end
  local out = {}
  local i = 1
  local len = #s
  while i <= len do
    local b = byte(s, i)
    if b < 0x80 then
      out[#out + 1] = sub(s, i, i)
      i = i + 1
    else
      local size = seq_len(b)
      local valid = size > 1 and (i + size - 1) <= len
      if valid then
        for k = i + 1, i + size - 1 do
          local c = byte(s, k)
          if c < CONT or c > CONT_MAX then
            valid = false
            break
          end
        end
      end
      if valid then
        out[#out + 1] = sub(s, i, i + size - 1)
        i = i + size
      else
        out[#out + 1] = "\239\191\189"
        i = i + 1
      end
    end
  end
  return table.concat(out)
end

--- Truncate to at most `n` characters, appending an ellipsis when cut.
function M.u8_ellipsize(s, n)
  if M.u8_len(s) <= n then
    return s
  end
  if n <= 3 then
    return M.u8_sub(s, 1, n)
  end
  return M.u8_sub(s, 1, n - 3) .. "..."
end

return M

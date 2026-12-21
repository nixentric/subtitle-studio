-- subtitle_studio.core.json
--
-- A strict, dependency-free JSON codec.
--
-- Aegisub does not ship a JSON module, so Subtitle Studio carries its own.
-- The decoder is a recursive-descent parser that rejects anything the spec
-- rejects (trailing commas, unquoted keys, leading zeros, control characters
-- in strings, lone surrogates, trailing garbage) and reports byte positions
-- in errors so a malformed provider response produces an actionable message
-- instead of a mysterious nil.
--
-- Usage:
--   local value, err = json.decode(text)   -- err = {message, position, line, column}
--   local text, err  = json.encode(value)  -- errors on cycles / unsupported types
--
-- `json.null` is the null sentinel. `json.array(t)` / `json.object(t)` force
-- the container type for empty tables (`{}` alone is ambiguous).

local util = require("subtitle_studio.core.util")

local M = {}

-- Sentinel for JSON null. Deliberately a table so it survives nested
-- assignment (nil would silently delete the key).
M.null = setmetatable({}, {
  __jsontype = "null",
  __tostring = function()
    return "null"
  end,
})

local array_mt = { __jsontype = "array" }
local object_mt = { __jsontype = "object" }

--- Mark a table as a JSON array (matters for the empty table case).
function M.array(t)
  return setmetatable(t or {}, array_mt)
end

--- Mark a table as a JSON object (matters for the empty table case).
function M.object(t)
  return setmetatable(t or {}, object_mt)
end

function M.is_null(v)
  return v == M.null or v == nil
end

-- ---------------------------------------------------------------------------
-- Encoding
-- ---------------------------------------------------------------------------

local ESCAPES = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function escape_char(c)
  local esc = ESCAPES[c]
  if esc then
    return esc
  end
  return string.format("\\u%04x", string.byte(c))
end

local function encode_string(s)
  return '"' .. s:gsub('[%z\1-\31\\"]', escape_char) .. '"'
end

local function encode_number(n)
  if n ~= n then
    return "null" -- NaN is not representable
  end
  if n == math.huge then
    return "1e999"
  end
  if n == -math.huge then
    return "-1e999"
  end
  if n == math.floor(n) and math.abs(n) < 1e15 then
    return string.format("%d", n)
  end
  return string.format("%.14g", n)
end

local function encode_value(value, out, state, depth)
  local kind = type(value)

  if value == nil or value == M.null then
    out[#out + 1] = "null"
    return
  end

  if kind == "boolean" then
    out[#out + 1] = value and "true" or "false"
    return
  end

  if kind == "number" then
    out[#out + 1] = encode_number(value)
    return
  end

  if kind == "string" then
    out[#out + 1] = encode_string(value)
    return
  end

  if kind ~= "table" then
    error(string.format("json: cannot encode value of type '%s'", kind), 0)
  end

  if depth > state.max_depth then
    error("json: maximum depth exceeded while encoding", 0)
  end
  if state.seen[value] then
    error("json: circular reference while encoding", 0)
  end

  local mt = getmetatable(value)
  local container
  if mt == array_mt then
    container = "array"
  elseif mt == object_mt then
    container = "object"
  else
    container = util.is_array(value) and "array" or "object"
  end

  state.seen[value] = true

  if container == "array" then
    out[#out + 1] = "["
    local n = #value
    for i = 1, n do
      if i > 1 then
        out[#out + 1] = ","
      end
      encode_value(value[i], out, state, depth + 1)
    end
    out[#out + 1] = "]"
  else
    out[#out + 1] = "{"
    local keys = {}
    for k in pairs(value) do
      keys[#keys + 1] = k
    end
    if state.sort_keys then
      table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
      end)
    end
    local first = true
    for _, k in ipairs(keys) do
      local kt = type(k)
      if kt ~= "string" and kt ~= "number" then
        error("json: object keys must be strings or numbers", 0)
      end
      if not first then
        out[#out + 1] = ","
      end
      first = false
      out[#out + 1] = encode_string(tostring(k))
      out[#out + 1] = ":"
      encode_value(value[k], out, state, depth + 1)
    end
    out[#out + 1] = "}"
  end

  state.seen[value] = nil
end

--- Encode a Lua value as JSON.
-- @param value any value
-- @param opts table {sort_keys=boolean, indent=number|nil, max_depth=number}
-- @return string|nil, string|nil error message
function M.encode(value, opts)
  opts = opts or {}
  local state = {
    seen = {},
    max_depth = opts.max_depth or 200,
    sort_keys = opts.sort_keys ~= false,
  }
  local ok, result = pcall(function()
    local out = {}
    encode_value(value, out, state, 1)
    local text = table.concat(out)
    if opts.indent and opts.indent > 0 then
      return M.pretty(text, opts.indent)
    end
    return text
  end)
  if not ok then
    return nil, tostring(result)
  end
  return result
end

--- Re-indent a compact JSON document. Only used for human-edited files
-- (settings, drafts, cache); it re-parses so it can never corrupt output.
function M.pretty(text, indent)
  indent = indent or 2
  local value, err = M.decode(text)
  if value == nil then
    return text, err
  end
  local out = {}
  local state = { seen = {}, max_depth = 200, sort_keys = true }

  local function emit(v, depth)
    local kind = type(v)
    if v == nil or v == M.null then
      out[#out + 1] = "null"
      return
    end
    if kind ~= "table" then
      encode_value(v, out, state, depth)
      return
    end
    local mt = getmetatable(v)
    local container
    if mt == array_mt then
      container = "array"
    elseif mt == object_mt then
      container = "object"
    else
      container = util.is_array(v) and "array" or "object"
    end
    local pad = string.rep(" ", indent * depth)
    local pad_inner = string.rep(" ", indent * (depth + 1))
    if container == "array" then
      local n = #v
      if n == 0 then
        out[#out + 1] = "[]"
        return
      end
      out[#out + 1] = "[\n"
      for i = 1, n do
        out[#out + 1] = pad_inner
        emit(v[i], depth + 1)
        if i < n then
          out[#out + 1] = ",\n"
        else
          out[#out + 1] = "\n"
        end
      end
      out[#out + 1] = pad .. "]"
    else
      local keys = util.sorted_keys(v)
      if #keys == 0 then
        out[#out + 1] = "{}"
        return
      end
      out[#out + 1] = "{\n"
      for i, k in ipairs(keys) do
        out[#out + 1] = pad_inner
        out[#out + 1] = encode_string(tostring(k))
        out[#out + 1] = ": "
        emit(v[k], depth + 1)
        if i < #keys then
          out[#out + 1] = ",\n"
        else
          out[#out + 1] = "\n"
        end
      end
      out[#out + 1] = pad .. "}"
    end
  end

  emit(value, 0)
  return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- Decoding
-- ---------------------------------------------------------------------------

local function utf8_char(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  elseif cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40
    )
  end
  return string.char(
    0xF0 + math.floor(cp / 0x40000),
    0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40,
    0x80 + cp % 0x40
  )
end

--- Decode a JSON document.
-- @return value|nil, err|nil where err = {message, position, line, column}
function M.decode(text, opts)
  if type(text) ~= "string" then
    return nil, { message = "json: input must be a string", position = 0, line = 1, column = 1 }
  end
  opts = opts or {}
  local max_depth = opts.max_depth or 200

  local pos = 1
  local len = #text

  local function fail(message, at)
    at = at or pos
    local line = 1
    local column = 1
    for i = 1, math.min(at - 1, len) do
      if string.byte(text, i) == 10 then
        line = line + 1
        column = 1
      else
        column = column + 1
      end
    end
    return nil, { message = "json: " .. message, position = at, line = line, column = column }
  end

  local function skip_ws()
    while pos <= len do
      local b = string.byte(text, pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then
        pos = pos + 1
      else
        return
      end
    end
  end

  local parse_value

  local function parse_string()
    -- assumes text:byte(pos) == '"'
    pos = pos + 1
    local parts = {}
    local chunk_start = pos
    while true do
      if pos > len then
        return fail("unterminated string")
      end
      local b = string.byte(text, pos)
      if b == 34 then -- closing quote
        parts[#parts + 1] = string.sub(text, chunk_start, pos - 1)
        pos = pos + 1
        return table.concat(parts)
      elseif b == 92 then -- backslash
        parts[#parts + 1] = string.sub(text, chunk_start, pos - 1)
        pos = pos + 1
        if pos > len then
          return fail("unterminated escape sequence")
        end
        local esc = string.sub(text, pos, pos)
        if esc == '"' then
          parts[#parts + 1] = '"'
        elseif esc == "\\" then
          parts[#parts + 1] = "\\"
        elseif esc == "/" then
          parts[#parts + 1] = "/"
        elseif esc == "b" then
          parts[#parts + 1] = "\b"
        elseif esc == "f" then
          parts[#parts + 1] = "\f"
        elseif esc == "n" then
          parts[#parts + 1] = "\n"
        elseif esc == "r" then
          parts[#parts + 1] = "\r"
        elseif esc == "t" then
          parts[#parts + 1] = "\t"
        elseif esc == "u" then
          local hex = string.sub(text, pos + 1, pos + 4)
          if not hex:match("^%x%x%x%x$") then
            return fail("invalid \\u escape sequence")
          end
          local cp = tonumber(hex, 16)
          pos = pos + 4
          if cp >= 0xD800 and cp <= 0xDBFF then
            -- High surrogate: must be followed by a low surrogate.
            local next_esc = string.sub(text, pos + 1, pos + 2)
            if next_esc == "\\u" then
              local low_hex = string.sub(text, pos + 3, pos + 6)
              if low_hex:match("^%x%x%x%x$") then
                local low = tonumber(low_hex, 16)
                if low >= 0xDC00 and low <= 0xDFFF then
                  cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                  pos = pos + 6
                else
                  return fail("invalid surrogate pair")
                end
              else
                return fail("invalid surrogate pair")
              end
            else
              return fail("lone high surrogate in string")
            end
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            return fail("lone low surrogate in string")
          end
          parts[#parts + 1] = utf8_char(cp)
        else
          return fail("invalid escape character '" .. esc .. "'")
        end
        pos = pos + 1
        chunk_start = pos
      elseif b < 0x20 then
        return fail("unescaped control character in string")
      else
        pos = pos + 1
      end
    end
  end

  local function parse_number()
    local start = pos
    local b = string.byte(text, pos)
    if b == 45 then -- '-'
      pos = pos + 1
      b = string.byte(text, pos)
    end
    if not b then
      return fail("unexpected end of input in number")
    end
    if b == 48 then
      pos = pos + 1
      local nxt = string.byte(text, pos)
      if nxt and nxt >= 48 and nxt <= 57 then
        return fail("leading zeros are not allowed")
      end
    elseif b >= 49 and b <= 57 then
      repeat
        pos = pos + 1
        b = string.byte(text, pos)
      until not (b and b >= 48 and b <= 57)
    else
      return fail("invalid number")
    end

    if string.byte(text, pos) == 46 then -- '.'
      pos = pos + 1
      b = string.byte(text, pos)
      if not (b and b >= 48 and b <= 57) then
        return fail("expected digit after decimal point")
      end
      repeat
        pos = pos + 1
        b = string.byte(text, pos)
      until not (b and b >= 48 and b <= 57)
    end

    local e = string.byte(text, pos)
    if e == 101 or e == 69 then -- e / E
      pos = pos + 1
      b = string.byte(text, pos)
      if b == 43 or b == 45 then
        pos = pos + 1
        b = string.byte(text, pos)
      end
      if not (b and b >= 48 and b <= 57) then
        return fail("expected digit in exponent")
      end
      repeat
        pos = pos + 1
        b = string.byte(text, pos)
      until not (b and b >= 48 and b <= 57)
    end

    return tonumber(string.sub(text, start, pos - 1))
  end

  local function parse_literal(word, value)
    if string.sub(text, pos, pos + #word - 1) ~= word then
      return fail("unexpected token (expected '" .. word .. "')")
    end
    pos = pos + #word
    return value
  end

  parse_value = function(depth)
    if depth > max_depth then
      return fail("maximum nesting depth exceeded")
    end
    skip_ws()
    if pos > len then
      return fail("unexpected end of input")
    end
    local b = string.byte(text, pos)

    if b == 123 then -- '{'
      pos = pos + 1
      local obj = {}
      skip_ws()
      if string.byte(text, pos) == 125 then
        pos = pos + 1
        return obj
      end
      while true do
        skip_ws()
        if string.byte(text, pos) ~= 34 then
          return fail("expected object key string")
        end
        local key, kerr = parse_string()
        if key == nil and kerr then
          return nil, kerr
        end
        skip_ws()
        if string.byte(text, pos) ~= 58 then
          return fail("expected ':' after object key")
        end
        pos = pos + 1
        local value, verr = parse_value(depth + 1)
        if value == nil and verr then
          return nil, verr
        end
        obj[key] = value
        skip_ws()
        local delim = string.byte(text, pos)
        if delim == 44 then
          pos = pos + 1
        elseif delim == 125 then
          pos = pos + 1
          return obj
        else
          return fail("expected ',' or '}' in object")
        end
      end
    elseif b == 91 then -- '['
      pos = pos + 1
      local arr = {}
      local n = 0
      skip_ws()
      if string.byte(text, pos) == 93 then
        pos = pos + 1
        return arr
      end
      while true do
        local value, verr = parse_value(depth + 1)
        if value == nil and verr then
          return nil, verr
        end
        n = n + 1
        arr[n] = value
        skip_ws()
        local delim = string.byte(text, pos)
        if delim == 44 then
          pos = pos + 1
        elseif delim == 93 then
          pos = pos + 1
          return arr
        else
          return fail("expected ',' or ']' in array")
        end
      end
    elseif b == 34 then
      return parse_string()
    elseif b == 116 then
      return parse_literal("true", true)
    elseif b == 102 then
      return parse_literal("false", false)
    elseif b == 110 then
      return parse_literal("null", M.null)
    elseif b == 45 or (b >= 48 and b <= 57) then
      return parse_number()
    end

    return fail(string.format("unexpected character '%s'", string.sub(text, pos, pos)))
  end

  local value, err = parse_value(1)
  if value == nil and err then
    return nil, err
  end
  skip_ws()
  if pos <= len then
    return fail("trailing characters after JSON document")
  end
  return value
end

--- pcall-style decode: returns ok, value_or_error.
function M.try_decode(text, opts)
  local value, err = M.decode(text, opts)
  if value == nil and err then
    return false, err
  end
  return true, value
end

--- Encode a human-readable error message.
function M.error_message(err)
  if err == nil then
    return "unknown JSON error"
  end
  if type(err) == "string" then
    return err
  end
  return string.format("%s (line %d, column %d)", err.message, err.line or 0, err.column or 0)
end

return M

-- subtitle_studio.translation.protector
--
-- ASS formatting protection.
--
-- Subtitle text mixes translatable dialogue with markup that must survive a
-- round trip through an AI provider byte for byte:
--
--   * override blocks       {\i1}, {\an8}, {\pos(640,40)}, {\k23}
--   * explicit line breaks  \N, \n
--   * hard spaces           \h
--   * vector drawings       {\p1} m 0 0 l 100 0 ... {\p0}
--
-- Each protected span is replaced by a unique placeholder (e.g. `⟦3⟧`) before
-- translation and restored afterwards. Restoration is strict: every
-- placeholder must appear exactly once, unknown placeholders are rejected, and
-- no marker may be left over. That turns "the model reordered a karaoke tag"
-- into a validation failure instead of silently corrupt text.
--
-- Placeholders never contain backslashes or braces, so a model rewriting ASS
-- markup cannot fake one; and because they are plain Unicode text the model
-- can place them meaningfully inside the translated sentence.

local errors = require("subtitle_studio.core.errors")

local M = {}

M.OPEN = "⟦"
M.CLOSE = "⟧"

local BREAK_ESCAPES = {
  N = "break",
  n = "break",
  h = "hardspace",
}

local function marker(state)
  local token = M.OPEN .. state.next .. M.CLOSE
  state.next = state.next + 1
  return token
end

--- Protect every non-translatable span in an ASS text field.
-- @param text string (UTF-8 as stored in the subtitle line)
-- @return table {text=string, tokens={{token=,raw=,kind=}}}|nil, err
function M.protect(text)
  if type(text) ~= "string" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "protect needs a string")
  end

  local state = { next = 0, tokens = {} }
  local out = {}
  local i = 1
  local len = #text
  local drawing = false
  local open_len = #M.OPEN
  local close_len = #M.CLOSE

  local function emit(raw, kind)
    local token = marker(state)
    state.tokens[#state.tokens + 1] = { token = token, raw = raw, kind = kind }
    out[#out + 1] = token
  end

  while i <= len do
    local c = text:sub(i, i)

    if c == "{" then
      local close = text:find("}", i + 1, true)
      if close then
        local block = text:sub(i, close)
        emit(block, "tag")
        local mode = block:match("\\p(%d+)")
        if mode == "0" then
          drawing = false
        elseif mode then
          drawing = true
        end
        i = close + 1
      else
        -- An unclosed override block would swallow the rest of the line; keep
        -- it verbatim so the translator cannot "repair" it into live markup.
        emit(text:sub(i), "tag")
        i = len + 1
      end
    elseif drawing then
      -- Drawing coordinates are not language; protect the whole run.
      local next_block = text:find("{", i, true)
      local stop = next_block and (next_block - 1) or len
      if stop >= i then
        emit(text:sub(i, stop), "drawing")
      end
      i = stop + 1
    elseif c == "\\" and i < len then
      local nxt = text:sub(i + 1, i + 1)
      local kind = BREAK_ESCAPES[nxt]
      if kind then
        emit(c .. nxt, kind)
        i = i + 2
      else
        -- ASS only defines \N, \n and \h; every other backslash is literal.
        out[#out + 1] = c
        i = i + 1
      end
    elseif text:sub(i, i + open_len - 1) == M.OPEN or text:sub(i, i + close_len - 1) == M.CLOSE then
      -- A stray marker character in the source must not be mistaken for a
      -- generated placeholder; protect it as literal text.
      local raw = text:sub(i, i + open_len - 1) == M.OPEN and M.OPEN or M.CLOSE
      emit(raw, "marker")
      i = i + #raw
    else
      out[#out + 1] = c
      i = i + 1
    end
  end

  return {
    text = table.concat(out),
    tokens = state.tokens,
  }
end

--- Restore protected spans, rejecting any change to the placeholder set.
-- @param text translated text containing placeholders
-- @param tokens array returned by `protect`
-- @return restored string|nil, err
--   err.detail.kind is "unknown", "duplicate", "missing" or "malformed"
function M.restore(text, tokens)
  if type(text) ~= "string" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "restore needs a string")
  end
  tokens = tokens or {}

  local by_token = {}
  local order = {}
  for _, entry in ipairs(tokens) do
    if type(entry) ~= "table" or type(entry.token) ~= "string" or type(entry.raw) ~= "string" then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "malformed placeholder table")
    end
    by_token[entry.token] = entry
    order[#order + 1] = entry
  end

  local out = {}
  local i = 1
  local len = #text
  local missing = {}
  local seen = {}
  local open_len = #M.OPEN
  local close_len = #M.CLOSE

  while i <= len do
    local open = text:sub(i, i + open_len - 1)
    if open == M.OPEN then
      local close_pos = text:find(M.CLOSE, i + open_len, true)
      if not close_pos then
        return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation has an unterminated formatting placeholder", {
          kind = "malformed",
          position = i,
        })
      end
      local token = text:sub(i, close_pos + close_len - 1)
      local entry = by_token[token]
      if entry == nil then
        return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation contains an unknown formatting placeholder", {
          kind = "unknown",
          token = token,
        })
      end
      if seen[token] then
        return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation duplicated a formatting placeholder", {
          kind = "duplicate",
          token = token,
        })
      end
      seen[token] = true
      out[#out + 1] = entry.raw
      i = close_pos + close_len
    elseif text:sub(i, i + close_len - 1) == M.CLOSE then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation has a stray closing placeholder", {
        kind = "malformed",
        position = i,
      })
    else
      out[#out + 1] = text:sub(i, i)
      i = i + 1
    end
  end

  for _, entry in ipairs(order) do
    if not seen[entry.token] then
      missing[#missing + 1] = entry.token
    end
  end
  if #missing > 0 then
    return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation dropped formatting placeholders", {
      kind = "missing",
      missing = missing,
      count = #missing,
    })
  end

  return table.concat(out)
end

--- Count protected spans by kind (for the review UI and tests).
function M.kind_counts(tokens)
  local counts = { tag = 0, ["break"] = 0, hardspace = 0, drawing = 0, marker = 0 }
  for _, entry in ipairs(tokens or {}) do
    local kind = entry.kind or "tag"
    counts[kind] = (counts[kind] or 0) + 1
  end
  return counts
end

--- True when `text` contains at least one generated-looking placeholder.
function M.has_placeholder(text)
  if type(text) ~= "string" then
    return false
  end
  return text:find(M.OPEN .. "%d+" .. M.CLOSE) ~= nil
end

return M

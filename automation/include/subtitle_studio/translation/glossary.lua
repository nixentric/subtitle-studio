-- subtitle_studio.translation.glossary
--
-- User glossary handling: validation, deterministic prompt formatting, term
-- matching and a cache signature.
--
-- A glossary entry fixes how a term must be rendered. Because the settings
-- file is user-editable, entries are validated here rather than trusted.
-- Formatting is deterministic (sorted by source term) so the glossary
-- signature, and therefore translation-memory keys, stay stable.

local errors = require("subtitle_studio.core.errors")
local hash = require("subtitle_studio.core.hash")
local util = require("subtitle_studio.core.util")

local M = {}

--- Validate and normalise glossary entries.
-- @param entries array of {source=, target=, note=}
-- @return array|nil, err (err.detail.index points at the first bad entry)
function M.normalize(entries)
  if entries == nil then
    return {}
  end
  if type(entries) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "glossary must be an array")
  end

  local out = {}
  for index, entry in ipairs(entries) do
    if type(entry) ~= "table" then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "glossary entry is not an object", { index = index })
    end
    local source = util.trim(entry.source)
    if source == "" then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "glossary entry has an empty source term", { index = index })
    end
    local target = entry.target
    if target == nil then
      target = ""
    end
    if type(target) ~= "string" then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "glossary target must be a string", { index = index })
    end
    local note = entry.note
    if note ~= nil and type(note) ~= "string" then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "glossary note must be a string", { index = index })
    end
    out[#out + 1] = {
      source = source,
      target = util.trim(target),
      note = util.trim(note or ""),
    }
  end

  return out
end

--- Sort entries by source term without mutating the input.
function M.sorted(entries)
  local copy = {}
  for _, entry in ipairs(entries or {}) do
    copy[#copy + 1] = entry
  end
  table.sort(copy, function(a, b)
    if a.source == b.source then
      return (a.target or "") < (b.target or "")
    end
    return a.source < b.source
  end)
  return copy
end

--- Stable signature of the glossary, used in translation-memory keys.
function M.signature(entries)
  local parts = { "glossary-v1" }
  for _, entry in ipairs(M.sorted(entries)) do
    parts[#parts + 1] = util.trim(entry.source) .. "\1" .. util.trim(entry.target or "") .. "\1" .. util.trim(entry.note or "")
  end
  return hash.short(hash.key(parts))
end

--- Format entries for the prompt. Empty glossary yields "".
function M.format(entries)
  local sorted = M.sorted(entries)
  if #sorted == 0 then
    return ""
  end
  local lines = {}
  for _, entry in ipairs(sorted) do
    local line = "- " .. entry.source
    if entry.target ~= "" then
      line = line .. " -> " .. entry.target
    else
      line = line .. " (keep as-is)"
    end
    local note = entry.note or ""
    if note ~= "" then
      line = line .. "  [" .. note .. "]"
    end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

--- Case-insensitive ASCII term presence test (Unicode passes through).
local function find_term(text, term)
  if term == "" then
    return false
  end
  return text:lower():find(term:lower(), 1, true) ~= nil
end

--- Entries whose source term occurs in `text`.
function M.applicable(entries, text)
  local out = {}
  if type(text) ~= "string" then
    return out
  end
  for _, entry in ipairs(entries or {}) do
    if find_term(text, entry.source) then
      out[#out + 1] = entry
    end
  end
  return out
end

--- Prompt section for only the terms used by the lines in one request.
function M.format_applicable(entries, texts)
  local seen = {}
  local used = {}
  for _, text in ipairs(texts or {}) do
    for _, entry in ipairs(M.applicable(entries, text)) do
      if not seen[entry.source] then
        seen[entry.source] = true
        used[#used + 1] = entry
      end
    end
  end
  return M.format(used)
end

return M

-- subtitle_studio.translation.validator
--
-- Strict validation of a provider's translation response.
--
-- A response is accepted only when it is JSON with a `lines` array containing
-- exactly one well-formed entry per requested id, no duplicates, no unknown
-- ids, a non-empty translation, valid UTF-8, and the exact placeholder set
-- produced by `translation.protector`. Anything else is rejected before a
-- draft reaches the review workflow.
--
-- The validator reports every problem it finds in one pass (`detail.issues`)
-- so the review UI can explain what went wrong instead of showing a single
-- opaque failure.

local base = require("subtitle_studio.providers.base")
local errors = require("subtitle_studio.core.errors")
local protector = require("subtitle_studio.translation.protector")
local util = require("subtitle_studio.core.util")

local M = {}

local function as_id(value)
  if type(value) == "string" then
    value = util.trim(value)
    return value ~= "" and value or nil
  end
  if type(value) == "number" then
    return tostring(value)
  end
  return nil
end

local function fail(message, issues)
  return nil, errors.new(errors.codes.VALIDATION_ERROR, message, {
    kind = "response",
    issues = issues,
  })
end

--- Validate a provider response against the requested lines.
-- @param raw string response text (JSON, possibly fenced)
-- @param expected array of {id=, source=, tokens=array} in request order
-- @return table|nil {
--   by_id = {id -> {translation=restored, raw=translated}},
--   order = array of ids,
-- } err with detail.issues when invalid
function M.parse(raw, expected)
  expected = expected or {}
  local ids = {}
  local by_id = {}
  local order = {}
  for _, item in ipairs(expected) do
    local id = as_id(item.id)
    if id == nil then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "expected lines need a non-empty id")
    end
    ids[#ids + 1] = id
    by_id[id] = item
    order[#order + 1] = id
  end

  local payload, extract_err = base.extract_json(raw)
  if type(payload) ~= "table" then
    return fail("provider response is not a JSON object", {
      {
        kind = "malformed_json",
        reason = tostring(extract_err),
      },
    })
  end

  local entries = payload.lines
  if type(entries) ~= "table" then
    return fail("provider response is missing a `lines` array", {
      { kind = "missing_lines", got = type(entries) },
    })
  end
  local dense = util.is_array(entries)
  if not dense then
    return fail("provider response `lines` is not an array", {
      { kind = "malformed_lines" },
    })
  end

  local issues = {}
  local results = {}
  local seen = {}
  local seen_count = 0

  for index, entry in ipairs(entries) do
    if type(entry) ~= "table" then
      issues[#issues + 1] = { kind = "invalid_entry", index = index, reason = "entry is not an object" }
    else
      local id = as_id(entry.id)
      local translation = entry.translation
      if id == nil then
        issues[#issues + 1] = { kind = "missing_id", index = index }
      elseif seen[id] then
        issues[#issues + 1] = { kind = "duplicate_id", id = id }
      elseif by_id[id] == nil then
        issues[#issues + 1] = { kind = "unknown_id", id = id }
      elseif type(translation) ~= "string" or util.trim(translation) == "" then
        issues[#issues + 1] = { kind = "empty_translation", id = id }
      elseif not util.u8_valid(translation) then
        issues[#issues + 1] = { kind = "invalid_utf8", id = id }
      else
        local restored, restore_err = protector.restore(translation, by_id[id].tokens)
        if not restored then
          issues[#issues + 1] = {
            kind = "bad_placeholder",
            id = id,
            reason = restore_err.message,
            detail = restore_err.detail,
          }
        else
          seen[id] = true
          seen_count = seen_count + 1
          results[id] = {
            translation = restored,
            raw = translation,
          }
        end
      end
    end
  end

  local missing = {}
  for _, id in ipairs(order) do
    if not seen[id] then
      missing[#missing + 1] = id
    end
  end
  if #missing > 0 then
    issues[#issues + 1] = { kind = "missing_ids", ids = missing, count = #missing }
  end

  if #issues > 0 then
    local summary = {}
    for _, issue in ipairs(issues) do
      summary[#summary + 1] = issue.kind .. (issue.id and ("=" .. issue.id) or "")
    end
    return fail("provider response failed validation: " .. table.concat(summary, ", "), issues)
  end

  return {
    by_id = results,
    order = order,
    count = seen_count,
  }
end

--- Compact one-line description of a validation error for logs/UI.
function M.describe(err)
  if type(err) ~= "table" then
    return tostring(err)
  end
  local issues = err.detail and err.detail.issues
  if type(issues) ~= "table" or #issues == 0 then
    return errors.to_string(err)
  end
  local parts = {}
  for _, issue in ipairs(issues) do
    local text = issue.kind
    if issue.id then
      text = text .. "(" .. tostring(issue.id) .. ")"
    elseif issue.ids then
      text = text .. "(" .. table.concat(issue.ids, ",") .. ")"
    end
    parts[#parts + 1] = text
  end
  return string.format("%s: %s", tostring(err.message), table.concat(parts, ", "))
end

return M

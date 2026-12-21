-- subtitle_studio.translation.checks
--
-- Deterministic subtitle quality checks. Nothing here calls an AI provider:
-- these are the rules that can be proven locally, used by the review screen
-- to flag a line before the user approves it, and by the proofreading pass to
-- decide what to ask the model about.
--
-- Checks are line-local except for the document context optionally supplied
-- (`context_before` is not needed for any current rule).

local glossary = require("subtitle_studio.translation.glossary")
local protector = require("subtitle_studio.translation.protector")
local util = require("subtitle_studio.core.util")

local M = {}

local function issue(code, severity, message, detail)
  return {
    code = code,
    severity = severity or "warning",
    message = message,
    detail = detail,
  }
end

--- Compare the ASS markup of the source and the translation.
-- Only the structure is compared: text may change, tags and line breaks may
-- not.
local function markup_issues(source, translation)
  local issues = {}
  local before = protector.protect(source)
  local after = protector.protect(translation)
  if not before or not after then
    return issues
  end

  local before_raw = {}
  local before_kind = protector.kind_counts(before.tokens)
  for _, token in ipairs(before.tokens) do
    before_raw[#before_raw + 1] = token.raw
  end
  local after_raw = {}
  for _, token in ipairs(after.tokens) do
    after_raw[#after_raw + 1] = token.raw
  end

  if table.concat(before_raw, "\0") ~= table.concat(after_raw, "\0") then
    issues[#issues + 1] = issue(
      "markup_changed",
      "error",
      "ASS tags or line breaks differ from the source",
      { source_tokens = #before.tokens, translation_tokens = #after.tokens }
    )
  end

  local after_kind = protector.kind_counts(after.tokens)
  if before_kind["break"] ~= after_kind["break"] then
    issues[#issues + 1] = issue("line_breaks_changed", "error", "explicit line breaks were added or removed", {
      source = before_kind["break"],
      translation = after_kind["break"],
    })
  end
  return issues
end

--- Check one line.
-- @param source original text
-- @param translation proposed text
-- @param opts table {max_line_chars, max_cps, start_ms, end_ms, glossary,
--                    require_change=bool}
-- @return array of issues
function M.check_text(source, translation, opts)
  opts = opts or {}
  local issues = {}

  if type(translation) ~= "string" or util.trim(translation) == "" then
    issues[#issues + 1] = issue("empty", "error", "translation is empty")
    return issues
  end
  if not util.u8_valid(translation) then
    issues[#issues + 1] = issue("invalid_utf8", "error", "translation is not valid UTF-8")
    return issues
  end

  if protector.has_placeholder(translation) then
    issues[#issues + 1] = issue("placeholder_left", "error", "a formatting placeholder was left in the text")
  end

  if source ~= nil then
    for _, found in ipairs(markup_issues(source, translation)) do
      issues[#issues + 1] = found
    end

    if util.trim(source) == util.trim(translation) and opts.require_change ~= false then
      issues[#issues + 1] = issue("unchanged", "info", "translation is identical to the source")
    end

    if source:sub(1, 1) == " " and translation:sub(1, 1) ~= " " then
      issues[#issues + 1] = issue("leading_space_lost", "info", "the source started with a space")
    end
  end

  local length = util.u8_len(translation)
  local max_chars = tonumber(opts.max_line_chars)
  if max_chars and max_chars > 0 and length > max_chars then
    issues[#issues + 1] = issue("too_long", "warning", string.format("line is %d characters (limit %d)", length, max_chars), {
      length = length,
      limit = max_chars,
    })
  end

  local start_ms, end_ms = tonumber(opts.start_ms), tonumber(opts.end_ms)
  if start_ms and end_ms and end_ms > start_ms then
    local cps = length * 1000 / (end_ms - start_ms)
    local max_cps = tonumber(opts.max_cps)
    if max_cps and max_cps > 0 and cps > max_cps then
      issues[#issues + 1] = issue(
        "too_fast",
        "warning",
        string.format("reading speed %.1f chars/s (limit %d)", cps, max_cps),
        { cps = cps, limit = max_cps }
      )
    end
  end

  local doubled = translation:match("(%a[%a'%-]*)%s+%1")
  if doubled then
    issues[#issues + 1] = issue("repeated_word", "warning", "repeated word: " .. doubled)
  end

  for _, entry in ipairs(glossary.applicable(opts.glossary or {}, source or "")) do
    if entry.target ~= "" and not translation:lower():find(entry.target:lower(), 1, true) then
      issues[#issues + 1] = issue("glossary_missing", "warning", string.format("expected glossary term %q", entry.target), {
        source_term = entry.source,
        target_term = entry.target,
      })
    end
  end

  return issues
end

--- Check a list of lines.
-- @param lines array of {id=, source=, translation=, start_ms=, end_ms=}
-- @param opts table passed through to `check_text`
-- @return array of {id=, issues={…}}, only entries that have issues
function M.check_lines(lines, opts)
  local out = {}
  for _, line in ipairs(lines or {}) do
    local issues = M.check_text(line.source, line.translation, {
      max_line_chars = opts and opts.max_line_chars,
      max_cps = opts and opts.max_cps,
      start_ms = line.start_ms or (opts and opts.start_ms),
      end_ms = line.end_ms or (opts and opts.end_ms),
      glossary = opts and opts.glossary,
      require_change = opts and opts.require_change,
    })
    if #issues > 0 then
      out[#out + 1] = { id = line.id, issues = issues }
    end
  end
  return out
end

--- Count issues by severity.
function M.count_by_severity(reports)
  local counts = { error = 0, warning = 0, info = 0 }
  for _, report in ipairs(reports or {}) do
    for _, found in ipairs(report.issues or {}) do
      counts[found.severity] = (counts[found.severity] or 0) + 1
    end
  end
  return counts
end

return M

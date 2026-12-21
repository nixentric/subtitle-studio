-- subtitle_studio.review.apply
--
-- The only code path that writes translated text into the subtitle document.
--
-- `plan` is pure: it decides which approved drafts are safe to apply and
-- reports conflicts instead of guessing. `apply` performs the writes on a
-- document-like table after the caller has created an Aegisub undo point.
--
-- Guarantees:
--   * only approved drafts are considered,
--   * only `text` is changed — timestamps, styles, actors, layers and margins
--     are never touched because they are never read or written here,
--   * a draft whose source no longer matches the document line is a conflict,
--     not a silent overwrite,
--   * leftover formatting placeholders or empty/invalid text block the change.

local errors = require("subtitle_studio.core.errors")
local protector = require("subtitle_studio.translation.protector")
local util = require("subtitle_studio.core.util")

local M = {}

--- Build an application plan.
-- @param drafts array of drafts (a session's `all()` works)
-- @param lines array of {id=, text=} in document order, or {id=, source=}
-- @param opts table {include_unapproved=bool, allow_changed_source=bool}
-- @return table {
--   changes = {{id=, index=, text=, source=}, …},
--   conflicts = {{id=, reason=, expected=, actual=}, …},
--   invalid = {{id=, error=}, …},
--   approved_count = number,
-- }
function M.plan(drafts, lines, opts)
  opts = opts or {}
  local plan = {
    changes = {},
    conflicts = {},
    invalid = {},
    approved_count = 0,
  }

  local index_by_id = {}
  local source_by_id = {}
  for index, line in ipairs(lines or {}) do
    local id = tostring(line.id or index)
    -- `line.index` is the 1-based position in the document (the caller may
    -- pass a filtered list, e.g. dialogue lines only); fall back to position.
    index_by_id[id] = line.index or index
    source_by_id[id] = line.text or line.source or ""
  end

  for _, draft in ipairs(drafts or {}) do
    if draft.approved or opts.include_unapproved then
      plan.approved_count = plan.approved_count + 1
      local id = tostring(draft.id)
      local index = index_by_id[id]
      local translation = draft.translation

      if index == nil then
        plan.invalid[#plan.invalid + 1] = {
          id = id,
          error = errors.new(errors.codes.NOT_FOUND, "the subtitle line no longer exists", { id = id }),
        }
      elseif type(translation) ~= "string" or util.trim(translation) == "" then
        plan.invalid[#plan.invalid + 1] = {
          id = id,
          error = errors.new(errors.codes.VALIDATION_ERROR, "translation is empty", { id = id }),
        }
      elseif not util.u8_valid(translation) then
        plan.invalid[#plan.invalid + 1] = {
          id = id,
          error = errors.new(errors.codes.VALIDATION_ERROR, "translation is not valid UTF-8", { id = id }),
        }
      elseif protector.has_placeholder(translation) then
        plan.invalid[#plan.invalid + 1] = {
          id = id,
          error = errors.new(errors.codes.VALIDATION_ERROR, "translation still contains formatting placeholders", { id = id }),
        }
      elseif not opts.allow_changed_source and source_by_id[id] ~= draft.source then
        plan.conflicts[#plan.conflicts + 1] = {
          id = id,
          reason = "the source line changed after this draft was created",
          expected = draft.source,
          actual = source_by_id[id],
        }
      else
        plan.changes[#plan.changes + 1] = {
          id = id,
          index = index,
          text = translation,
          source = source_by_id[id],
        }
      end
    end
  end

  return plan
end

--- Apply a plan to a document-like array (1-based, each entry has `.text`).
-- The caller must create the undo point before calling this.
-- @return number of lines changed|nil, err
function M.apply(plan, document)
  if type(plan) ~= "table" or type(plan.changes) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "apply needs a plan")
  end
  if type(document) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "apply needs a subtitle document")
  end

  local applied = 0
  for _, change in ipairs(plan.changes) do
    local line = document[change.index]
    if type(line) == "table" then
      line.text = change.text
      applied = applied + 1
    end
  end
  return applied
end

--- Human summary for dialogs and logs.
function M.summary(plan)
  return string.format(
    "%d ready, %d conflict(s), %d invalid",
    #(plan and plan.changes or {}),
    #(plan and plan.conflicts or {}),
    #(plan and plan.invalid or {})
  )
end

return M

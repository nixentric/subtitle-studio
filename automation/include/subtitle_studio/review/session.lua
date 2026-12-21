-- subtitle_studio.review.session
--
-- Pure review-session state: pagination, selection, editing and approval.
--
-- The dialog is only a view over this table, so every rule the review
-- workflow depends on (only approved lines are applied, originals are
-- read-only, edits are validated) can be tested without Aegisub.

local errors = require("subtitle_studio.core.errors")
local util = require("subtitle_studio.core.util")

local M = {}

local Session = {}
Session.__index = Session

--- Create a session over drafts returned by `translation.engine`.
-- @param drafts array of {id=, source=, translation=, …}
-- @param opts table {page_size=number, title=string, target_language=string}
function M.new(drafts, opts)
  opts = opts or {}
  local page_size = tonumber(opts.page_size) or 8
  if page_size < 1 then
    page_size = 1
  end

  local session = setmetatable({
    drafts = {},
    by_id = {},
    page = 1,
    page_size = page_size,
    selected = {},
    title = opts.title or "Subtitle Studio translation",
    target_language = opts.target_language or "",
    created_at_ms = os.time() * 1000,
    dirty = false,
  }, Session)

  for _, draft in ipairs(drafts or {}) do
    session:add(draft)
  end
  return session
end

--- Add one draft, rejecting duplicate ids.
function Session:add(draft)
  assert(type(draft) == "table" and draft.id ~= nil, "draft needs an id")
  local id = tostring(draft.id)
  if self.by_id[id] then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "duplicate draft id", { id = id })
  end
  local copy = util.deep_copy(draft)
  copy.id = id
  copy.approved = copy.approved == true
  copy.cached = copy.cached == true
  self.drafts[#self.drafts + 1] = copy
  self.by_id[id] = copy
  self.dirty = true
  return copy
end

function Session:get(id)
  return self.by_id[tostring(id or "")]
end

function Session:count()
  return #self.drafts
end

function Session:page_count()
  if #self.drafts == 0 then
    return 1
  end
  return math.ceil(#self.drafts / self.page_size)
end

--- Drafts on a page (defaults to the current page).
function Session:page_drafts(number)
  if number ~= nil then
    self:set_page(number)
  end
  local first = (self.page - 1) * self.page_size + 1
  local last = math.min(first + self.page_size - 1, #self.drafts)
  local out = {}
  for i = first, last do
    out[#out + 1] = self.drafts[i]
  end
  return out
end

function Session:set_page(number)
  number = math.floor(tonumber(number) or 1)
  if number < 1 then
    number = 1
  end
  local last = self:page_count()
  if number > last then
    number = last
  end
  self.page = number
  return self.page
end

function Session:next_page()
  return self:set_page(self.page + 1)
end

function Session:previous_page()
  return self:set_page(self.page - 1)
end

--- Every draft, in document order.
function Session:all()
  return self.drafts
end

--- Toggle selection for one draft.
function Session:toggle(id, value)
  id = tostring(id or "")
  if not self.by_id[id] then
    return nil, errors.new(errors.codes.NOT_FOUND, "no draft with that id", { id = id })
  end
  if value == nil then
    value = not self.selected[id]
  end
  self.selected[id] = value == true or nil
  return self.selected[id] == true
end

function Session:is_selected(id)
  return self.selected[tostring(id or "")] == true
end

--- Select or deselect every draft (optionally only the current page).
function Session:select_all(value, current_page_only)
  local list = current_page_only and self:page_drafts() or self.drafts
  for _, draft in ipairs(list) do
    self.selected[draft.id] = value and true or nil
  end
  self.dirty = true
  return true
end

function Session:selection()
  local ids = {}
  for _, draft in ipairs(self.drafts) do
    if self.selected[draft.id] then
      ids[#ids + 1] = draft.id
    end
  end
  return ids
end

--- Edit a translation. Rejects empty or invalid UTF-8 text.
function Session:edit(id, text)
  local draft = self:get(id)
  if not draft then
    return nil, errors.new(errors.codes.NOT_FOUND, "no draft with that id", { id = tostring(id) })
  end
  if type(text) ~= "string" or util.trim(text) == "" then
    return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation cannot be empty", { id = draft.id })
  end
  if not util.u8_valid(text) then
    return nil, errors.new(errors.codes.VALIDATION_ERROR, "translation is not valid UTF-8", { id = draft.id })
  end
  draft.translation = text
  draft.edited = true
  draft.approved = false
  draft.updated_at_ms = os.time() * 1000
  self.dirty = true
  return draft
end

--- Approve or unapprove one draft.
function Session:approve(id, value)
  local draft = self:get(id)
  if not draft then
    return nil, errors.new(errors.codes.NOT_FOUND, "no draft with that id", { id = tostring(id) })
  end
  if value == nil then
    value = true
  end
  if value then
    if type(draft.translation) ~= "string" or util.trim(draft.translation) == "" then
      return nil, errors.new(errors.codes.VALIDATION_ERROR, "cannot approve an empty translation", { id = draft.id })
    end
    draft.approved = true
  else
    draft.approved = false
  end
  self.dirty = true
  return draft
end

--- Approve every selected draft.
function Session:approve_selected()
  local approved, rejected = 0, 0
  for _, id in ipairs(self:selection()) do
    local draft, err = self:approve(id, true)
    if draft then
      approved = approved + 1
    else
      rejected = rejected + 1
    end
  end
  return approved, rejected
end

function Session:approve_all()
  local approved = 0
  for _, draft in ipairs(self.drafts) do
    if type(draft.translation) == "string" and util.trim(draft.translation) ~= "" then
      draft.approved = true
      approved = approved + 1
    end
  end
  self.dirty = true
  return approved
end

--- Remove one draft (rejection).
function Session:remove(id)
  id = tostring(id or "")
  local draft = self.by_id[id]
  if not draft then
    return nil, errors.new(errors.codes.NOT_FOUND, "no draft with that id", { id = id })
  end
  for index, candidate in ipairs(self.drafts) do
    if candidate.id == id then
      table.remove(self.drafts, index)
      break
    end
  end
  self.by_id[id] = nil
  self.selected[id] = nil
  self.dirty = true
  self:set_page(self.page)
  return true
end

--- Drafts eligible to be applied to the document.
function Session:approved()
  local out = {}
  for _, draft in ipairs(self.drafts) do
    if draft.approved then
      out[#out + 1] = draft
    end
  end
  return out
end

--- Selected drafts that are eligible for a retranslation request.
function Session:retranslation_candidates()
  local out = {}
  for _, draft in ipairs(self.drafts) do
    if self.selected[draft.id] and not draft.approved then
      out[#out + 1] = draft
    end
  end
  return out
end

--- Serialisable snapshot for draft persistence.
function Session:export()
  local lines = {}
  for _, draft in ipairs(self.drafts) do
    lines[#lines + 1] = {
      id = draft.id,
      number = draft.number,
      start_ms = draft.start_ms,
      end_ms = draft.end_ms,
      style = draft.style,
      source = draft.source,
      translation = draft.translation,
      approved = draft.approved == true,
      edited = draft.edited == true,
      provider = draft.provider,
      model = draft.model,
    }
  end
  return {
    version = 1,
    title = self.title,
    target_language = self.target_language,
    page_size = self.page_size,
    created_at_ms = self.created_at_ms,
    updated_at_ms = os.time() * 1000,
    lines = lines,
  }
end

--- Rebuild a session from a persisted document.
function M.from_export(document, opts)
  opts = opts or {}
  local drafts = {}
  for _, line in ipairs((document and document.lines) or {}) do
    drafts[#drafts + 1] = line
  end
  local session = M.new(drafts, {
    page_size = opts.page_size or (document and document.page_size) or 8,
    title = opts.title or (document and document.title) or "Subtitle Studio translation",
    target_language = opts.target_language or (document and document.target_language) or "",
  })
  for index, line in ipairs(((document and document.lines) or {})) do
    local draft = session.drafts[index]
    if draft then
      draft.approved = line.approved == true
    end
  end
  return session
end

return M

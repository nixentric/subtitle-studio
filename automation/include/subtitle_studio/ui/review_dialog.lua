-- subtitle_studio.ui.review_dialog
--
-- Translation Review workflow on top of the Aegisub dialog API.
--
-- The dialog never edits the subtitle document directly. It edits a session
-- of drafts; only "Apply Approved" hands a validated plan to
-- `review.apply`, which is the single write path and runs after an undo point
-- has been created.

local apply = require("subtitle_studio.review.apply")
local env = require("subtitle_studio.core.env")
local errors = require("subtitle_studio.core.errors")
local layout = require("subtitle_studio.ui.layout")
local log = require("subtitle_studio.core.log")

local M = {}

--- Display the review dialog until the user applies, saves or closes.
-- @param session review.session
-- @param opts table {
--   lines = array of document lines {id=, text=} for conflict detection,
--   document = the live `subs` table (apply target) or nil,
--   set_undo_point = function(description),
--   on_save = function(document) -> id|nil, err,
--   on_notice = function(message),
--   on_applied = function(plan, applied),
-- }
-- @return table {action="applied"|"saved"|"closed", …}|nil, err
function M.run(session, opts)
  opts = opts or {}

  local api = env.api()
  if api == nil or type(api.dialog) ~= "table" or type(api.dialog.display) ~= "function" then
    return nil, errors.new(errors.codes.UNSUPPORTED, "the Aegisub dialog API is not available")
  end

  local function notice(message)
    if opts.on_notice then
      pcall(opts.on_notice, message)
    end
  end

  while true do
    local page = layout.review_page(session)
    local valid, validation_err = layout.validate_page(page)
    if not valid then
      return nil, validation_err
    end

    local button, result = api.dialog.display(page.controls, page.buttons or layout.REVIEW_BUTTONS)
    if button == nil then
      return { action = "closed" }
    end
    result = result or {}

    -- Write edited values back into the session, in page order.
    for _, row in ipairs(page.rows) do
      local translation = result[row.translation_name]
      local draft = session:get(row.id)
      if draft and type(translation) == "string" and translation ~= draft.translation then
        local edited, edit_err = session:edit(row.id, translation)
        if not edited then
          notice(edit_err.message)
        end
      end
      if type(result[row.select_name]) == "boolean" then
        session:toggle(row.id, result[row.select_name])
      end
      if type(result[row.approved_name]) == "boolean" then
        local _, approve_err = session:approve(row.id, result[row.approved_name])
        if approve_err then
          notice(approve_err.message)
        end
      end
    end

    if button == "Close" then
      if opts.on_save then
        local saved, save_err = opts.on_save(session:export())
        if not saved then
          log.warn("could not save the review draft: %s", tostring(save_err))
        end
      end
      return { action = "closed" }
    elseif button == "Save Draft" then
      if opts.on_save then
        local saved, save_err = opts.on_save(session:export())
        if saved then
          notice("Draft saved.")
        else
          notice("Could not save the draft: " .. tostring(save_err))
        end
      end
    elseif button == "Select All" then
      session:select_all(true)
    elseif button == "Clear Selection" then
      session:select_all(false)
    elseif button == "< Previous" then
      session:previous_page()
    elseif button == "Next >" then
      session:next_page()
    elseif button == "Approve Selected" then
      local approved = session:approve_selected()
      session:select_all(false)
      notice(string.format("%d line(s) approved.", approved))
    elseif button == "Apply Approved" then
      local plan = apply.plan(session:approved(), opts.lines or {}, opts.apply_opts)
      if #plan.changes == 0 then
        notice("No approved lines can be applied. " .. apply.summary(plan))
      else
        if opts.set_undo_point then
          opts.set_undo_point("Subtitle Studio: apply approved translations")
        end
        local applied = apply.apply(plan, opts.document)
        if applied == nil then
          notice("Could not apply the translations.")
        else
          if opts.on_applied then
            pcall(opts.on_applied, plan, applied)
          end
          notice(string.format("Applied %d line(s). %s", applied, apply.summary(plan)))
          return { action = "applied", plan = plan, applied = applied }
        end
      end
    end
  end
end

return M

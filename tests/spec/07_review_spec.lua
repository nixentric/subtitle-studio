-- Tests for the review layer:
--   review.session  - pure review state (pagination, selection, approval)
--   review.apply    - the only subtitle write path
--   review.drafts   - draft persistence
--   ui.review_dialog - the dialog wiring, driven by a scripted fake host API

local apply = require("subtitle_studio.review.apply")
local drafts = require("subtitle_studio.review.drafts")
local env = require("subtitle_studio.core.env")
local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local layout = require("subtitle_studio.ui.layout")
local review_dialog = require("subtitle_studio.ui.review_dialog")
local session = require("subtitle_studio.review.session")

local function sandbox(tag)
  local dir = fs.mkdtemp("ss-" .. (tag or "review"))
  assert_not_nil(dir)
  return dir
end

local function make_draft(id, overrides)
  local value = {
    id = id,
    number = tonumber(id) or 1,
    start_ms = 1000,
    end_ms = 2000,
    style = "Default",
    source = "source " .. id,
    translation = "translation " .. id,
  }
  for key, item in pairs(overrides or {}) do
    value[key] = item
  end
  return value
end

local function make_drafts(count)
  local list = {}
  for index = 1, count do
    list[index] = make_draft(index)
  end
  return list
end

-- ---------------------------------------------------------------------------
-- review.session
-- ---------------------------------------------------------------------------

describe("review.session pagination", function()
  it("pages drafts and clamps page numbers", function()
    local s = session.new(make_drafts(10), { page_size = 4 })
    assert_equal(s:count(), 10)
    assert_equal(s:page_count(), 3)
    assert_equal(#s:page_drafts(), 4)

    assert_equal(s:set_page(2), 2)
    assert_equal(#s:page_drafts(), 4)
    assert_equal(s:set_page(3), 3)
    assert_equal(#s:page_drafts(), 2)
    assert_equal(s:next_page(), 3)
    assert_equal(s:previous_page(), 2)
  end)

  it("clamps out-of-range page requests", function()
    local s = session.new(make_drafts(3), { page_size = 2 })
    assert_equal(s:set_page(0), 1)
    assert_equal(s:set_page(99), 2)
    assert_equal(s:set_page("bad"), 1)
  end)

  it("handles an empty session", function()
    local s = session.new({}, { page_size = 8 })
    assert_equal(s:count(), 0)
    assert_equal(s:page_count(), 1)
    assert_equal(#s:page_drafts(), 0)
  end)
end)

describe("review.session selection", function()
  it("toggles, selects and clears selection", function()
    local s = session.new(make_drafts(3), { page_size = 4 })
    assert_true(s:toggle(1, true))
    assert_true(s:is_selected("1"))
    assert_false(s:toggle(1))
    assert_false(s:is_selected("1"))

    s:select_all(true)
    assert_equal(s:selection(), { "1", "2", "3" })
    s:select_all(false)
    assert_equal(#s:selection(), 0)
  end)

  it("restricts select-all to the current page on request", function()
    local s = session.new(make_drafts(5), { page_size = 2 })
    s:set_page(2)
    s:select_all(true, true)
    assert_equal(s:selection(), { "3", "4" })
  end)

  it("reports an unknown draft instead of creating one", function()
    local s = session.new(make_drafts(1), {})
    local _, err = s:toggle("missing", true)
    assert_equal(err.code, errors.codes.NOT_FOUND)
    assert_equal(#s:selection(), 0)
  end)
end)

describe("review.session editing and approval", function()
  it("edits a translation, marks it edited and unapproves it", function()
    local s = session.new({ make_draft(1, { approved = true }) }, {})
    local edited, err = s:edit("1", "better translation")
    assert_nil(err)
    assert_equal(edited.translation, "better translation")
    assert_true(edited.edited)
    assert_false(edited.approved)
  end)

  it("rejects empty and invalid UTF-8 edits", function()
    local s = session.new({ make_draft(1) }, {})
    local _, empty_err = s:edit("1", "   ")
    assert_equal(empty_err.code, errors.codes.VALIDATION_ERROR)

    local _, utf8_err = s:edit("1", "\255\254")
    assert_equal(utf8_err.code, errors.codes.VALIDATION_ERROR)

    assert_equal(s:get(1).translation, "translation 1")
  end)

  it("refuses to approve an empty translation", function()
    local s = session.new({ make_draft(1, { translation = "" }) }, {})
    local _, err = s:approve("1", true)
    assert_equal(err.code, errors.codes.VALIDATION_ERROR)
    assert_false(s:get("1").approved)
  end)

  it("approves and unapproves individual drafts", function()
    local s = session.new({ make_draft(1) }, {})
    assert_true(s:approve("1").approved)
    assert_false(s:approve("1", false).approved)
  end)

  it("approves the selection and counts failures", function()
    local s = session.new({
      make_draft(1),
      make_draft(2, { translation = "" }),
      make_draft(3),
    }, {})
    s:select_all(true)
    local approved, rejected = s:approve_selected()
    assert_equal(approved, 2)
    assert_equal(rejected, 1)
    assert_equal(#s:approved(), 2)
  end)

  it("approves every non-empty draft", function()
    local s = session.new({
      make_draft(1),
      make_draft(2, { translation = "" }),
      make_draft(3),
    }, {})
    assert_equal(s:approve_all(), 2)
    assert_equal(#s:approved(), 2)
  end)

  it("lists only unapproved selected drafts as retranslation candidates", function()
    local s = session.new(make_drafts(3), {})
    s:toggle(1, true)
    s:toggle(2, true)
    s:approve(1, true)
    local candidates = s:retranslation_candidates()
    assert_equal(#candidates, 1)
    assert_equal(candidates[1].id, "2")
  end)

  it("removes a draft and keeps the page valid", function()
    local s = session.new(make_drafts(3), { page_size = 1 })
    s:set_page(3)
    assert_true(s:remove("3"))
    assert_equal(s:get("3"), nil)
    assert_equal(s.page, 2)
    local _, err = s:remove("3")
    assert_equal(err.code, errors.codes.NOT_FOUND)
  end)
end)

describe("review.session export", function()
  it("round-trips through export/from_export, keeping approval", function()
    local s = session.new(make_drafts(2), { page_size = 5, target_language = "id" })
    s:edit("1", "edited")
    s:approve("1", true)
    local document = s:export()

    assert_equal(#document.lines, 2)
    assert_equal(document.target_language, "id")
    assert_equal(document.page_size, 5)

    local restored = session.from_export(document)
    assert_equal(restored:count(), 2)
    assert_equal(restored.target_language, "id")
    assert_true(restored:get("1").approved)
    assert_false(restored:get("2").approved)
    assert_equal(restored:get("1").translation, "edited")
  end)
end)

-- ---------------------------------------------------------------------------
-- review.apply
-- ---------------------------------------------------------------------------

describe("review.apply planning", function()
  local lines = {
    { id = "L1", text = "hello" },
    { id = "L2", text = "world" },
  }

  it("includes only approved drafts", function()
    local plan = apply.plan({
      make_draft("L1", { source = "hello", approved = true }),
      make_draft("L2", { source = "world", approved = false }),
    }, lines)
    assert_equal(#plan.changes, 1)
    assert_equal(plan.changes[1].id, "L1")
    assert_equal(plan.approved_count, 1)
    assert_equal(#plan.conflicts, 0)
    assert_equal(#plan.invalid, 0)
  end)

  it("can include unapproved drafts when asked", function()
    local plan = apply.plan({
      make_draft("L1", { source = "hello" }),
    }, lines, { include_unapproved = true })
    assert_equal(#plan.changes, 1)
  end)

  it("reports a changed source as a conflict instead of overwriting", function()
    local plan = apply.plan({
      make_draft("L1", { source = "old text", approved = true }),
    }, lines)
    assert_equal(#plan.changes, 0)
    assert_equal(#plan.conflicts, 1)
    assert_equal(plan.conflicts[1].id, "L1")
    assert_equal(plan.conflicts[1].expected, "old text")
    assert_equal(plan.conflicts[1].actual, "hello")
  end)

  it("allows an explicit overwrite of a changed source", function()
    local plan = apply.plan({
      make_draft("L1", { source = "old text", approved = true }),
    }, lines, { allow_changed_source = true })
    assert_equal(#plan.changes, 1)
    assert_equal(#plan.conflicts, 0)
  end)

  it("invalidates drafts whose line no longer exists", function()
    local plan = apply.plan({
      make_draft("L99", { source = "gone", approved = true }),
    }, lines)
    assert_equal(#plan.invalid, 1)
    assert_equal(plan.invalid[1].error.code, errors.codes.NOT_FOUND)
  end)

  it("invalidates empty, invalid UTF-8, and still-protected translations", function()
    local plan = apply.plan({
      make_draft("L1", { source = "hello", approved = true, translation = "  " }),
      make_draft("L2", { source = "world", approved = true, translation = "⟦0⟧" }),
    }, lines)
    assert_equal(#plan.invalid, 2)
    for _, entry in ipairs(plan.invalid) do
      assert_equal(entry.error.code, errors.codes.VALIDATION_ERROR)
    end
  end)

  it("respects an explicit document index, not the filtered position", function()
    local document_lines = {
      { id = "L5", index = 5, text = "hello" },
      { id = "L9", index = 9, text = "world" },
    }
    local plan = apply.plan({
      make_draft("L9", { source = "world", approved = true }),
    }, document_lines)
    assert_equal(plan.changes[1].index, 9)
  end)

  it("summarises a plan", function()
    local plan = apply.plan({}, {})
    assert_equal(apply.summary(plan), "0 ready, 0 conflict(s), 0 invalid")
  end)
end)

describe("review.apply writing", function()
  it("changes only text, never timing or styling", function()
    local document = {
      {
        text = "hello",
        start_time = 1000,
        end_time = 2500,
        style = "Sign",
        actor = "Narrator",
        layer = 3,
        margin_l = 7,
      },
    }
    local plan = apply.plan({
      make_draft("L1", { source = "hello", approved = true, translation = "halo" }),
    }, { { id = "L1", text = "hello" } })

    assert_equal(apply.apply(plan, document), 1)
    assert_equal(document[1].text, "halo")
    assert_equal(document[1].start_time, 1000)
    assert_equal(document[1].end_time, 2500)
    assert_equal(document[1].style, "Sign")
    assert_equal(document[1].actor, "Narrator")
    assert_equal(document[1].layer, 3)
    assert_equal(document[1].margin_l, 7)
  end)

  it("rejects a malformed plan or document", function()
    assert_returns_error(function()
      return apply.apply(nil, {})
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return apply.apply({ changes = {} }, nil)
    end, errors.codes.INVALID_ARGUMENT)
  end)
end)

-- ---------------------------------------------------------------------------
-- review.drafts
-- ---------------------------------------------------------------------------

describe("review.drafts persistence", function()
  it("saves, lists, loads, updates and removes a draft", function()
    local store = drafts.new({ dir = sandbox("drafts") })
    local id = store:save({
      title = "First pass",
      target_language = "id",
      lines = { { id = "L1", source = "hello", translation = "halo" } },
    })
    assert_not_nil(id)

    local list = store:list()
    assert_equal(#list, 1)
    assert_equal(list[1].id, id)
    assert_equal(list[1].title, "First pass")
    assert_equal(list[1].line_count, 1)

    local loaded = store:load(id)
    assert_equal(loaded.target_language, "id")
    assert_equal(loaded.lines[1].translation, "halo")

    local updated = store:update(id, {
      title = "Second pass",
      lines = { { id = "L1", source = "hello", translation = "halo!" } },
    })
    assert_equal(updated, id)
    assert_equal(store:load(id).title, "Second pass")
    assert_equal(store:load(id).lines[1].translation, "halo!")

    assert_true(store:remove(id))
    assert_equal(#store:list(), 0)
  end)

  it("refuses a document without lines", function()
    local store = drafts.new({ dir = sandbox("drafts-invalid") })
    local id, err = store:save({ title = "broken" })
    assert_nil(id)
    assert_not_nil(err)
  end)

  it("ignores corrupt draft files and quarantines them", function()
    local dir = sandbox("drafts-corrupt")
    local store = drafts.new({ dir = dir })
    store:save({ title = "good", lines = { { id = "L1", translation = "ok" } } })
    fs.write_atomic(fs.join(dir, "draft-corrupt.json"), "{not json")

    local list = store:list()
    assert_equal(#list, 1)
    assert_equal(list[1].title, "good")
  end)

  it("clears every draft", function()
    local store = drafts.new({ dir = sandbox("drafts-clear") })
    store:save({ title = "one", lines = { { id = "L1", translation = "a" } } })
    store:save({ title = "two", lines = { { id = "L1", translation = "b" } } })
    assert_equal(#store:list(), 2)
    assert_true(store:clear())
    assert_equal(#store:list(), 0)
  end)
end)

-- ---------------------------------------------------------------------------
-- ui.review_dialog
-- ---------------------------------------------------------------------------

local function scripted_api(responses)
  local calls = {}
  local index = 0
  return {
    dialog = {
      display = function(controls, buttons)
        index = index + 1
        calls[index] = { controls = controls, buttons = buttons }
        local response = responses[index]
        if not response then
          return nil, {}
        end
        return response[1], response[2] or {}
      end,
    },
  }, calls
end

describe("ui.review_dialog", function()
  it("edits the session from the dialog result", function()
    local api = scripted_api({
      { "Close", { translation_1 = "edited in dialog" } },
    })
    env.set(api)
    local s = session.new({ make_draft(1) }, { page_size = 8 })
    local saved
    local outcome = review_dialog.run(s, {
      lines = { { id = "1", text = "source 1" } },
      on_save = function(document)
        saved = document
        return "draft-id"
      end,
    })
    env.reset()

    assert_equal(outcome.action, "closed")
    assert_equal(s:get("1").translation, "edited in dialog")
    assert_not_nil(saved)
    assert_equal(saved.lines[1].translation, "edited in dialog")
  end)

  it("applies only approved lines after the undo point", function()
    local document = {
      { text = "source 1", start_time = 0 },
      { text = "source 2", start_time = 1000 },
    }
    local api = scripted_api({
      { "Select All", {} },
      { "Approve Selected", {} },
      { "Apply Approved", {} },
    })
    env.set(api)

    local s = session.new(make_drafts(2), { page_size = 8 })
    local undo = {}
    local outcome, err = review_dialog.run(s, {
      lines = {
        { id = "1", text = "source 1" },
        { id = "2", text = "source 2" },
      },
      document = document,
      set_undo_point = function(description)
        undo[#undo + 1] = description
      end,
    })
    env.reset()

    assert_nil(err)
    assert_equal(outcome.action, "applied")
    assert_equal(outcome.applied, 2)
    assert_equal(undo, { "Subtitle Studio: apply approved translations" })
    assert_equal(document[1].text, "translation 1")
    assert_equal(document[2].text, "translation 2")
  end)

  it("refuses to apply when nothing is approved", function()
    local document = { { text = "source 1" } }
    local api = scripted_api({
      { "Apply Approved", {} },
      { "Close", {} },
    })
    env.set(api)
    local notices = {}
    local outcome = review_dialog.run(session.new(make_drafts(1), {}), {
      lines = { { id = "1", text = "source 1" } },
      document = document,
      on_notice = function(text)
        notices[#notices + 1] = text
      end,
    })
    env.reset()

    assert_equal(outcome.action, "closed")
    assert_equal(document[1].text, "source 1")
    assert_matches(table.concat(notices, " "), "No approved lines can be applied")
  end)

  it("paginates", function()
    local api = scripted_api({
      { "Next >", {} },
      { "Close", {} },
    })
    env.set(api)
    local s = session.new(make_drafts(3), { page_size = 2 })
    review_dialog.run(s, { lines = {} })
    env.reset()
    assert_equal(s.page, 2)
  end)

  it("errors cleanly without the dialog API", function()
    env.reset()
    assert_returns_error(function()
      return review_dialog.run(session.new(make_drafts(1), {}), { lines = {} })
    end, errors.codes.UNSUPPORTED)
  end)

  it("builds only supported control classes", function()
    local api, calls = scripted_api({ { "Close", {} } })
    env.set(api)
    review_dialog.run(session.new(make_drafts(2), { page_size = 8 }), { lines = {} })
    env.reset()

    assert_not_nil(calls[1])
    for _, control in ipairs(calls[1].controls) do
      assert_true(layout.SUPPORTED_CLASSES[control.class], "unsupported class: " .. tostring(control.class))
    end
  end)
end)

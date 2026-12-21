-- subtitle_studio.app
--
-- Macro orchestration: everything the Aegisub menu can invoke lives here.
--
-- This is the only module that reads from or writes to the live subtitle
-- document. Translations are generated into drafts, reviewed in a dialog, and
-- only approved drafts reach `review.apply`. AI providers never see the
-- document, only the batch of text the engine builds.

local checks = require("subtitle_studio.translation.checks")
local config = require("subtitle_studio.core.config")
local drafts = require("subtitle_studio.review.drafts")
local engine = require("subtitle_studio.translation.engine")
local env = require("subtitle_studio.core.env")
local errors = require("subtitle_studio.core.errors")
local json = require("subtitle_studio.core.json")
local log = require("subtitle_studio.core.log")
local session = require("subtitle_studio.review.session")
local settings_store = require("subtitle_studio.storage.settings")
local review_dialog = require("subtitle_studio.ui.review_dialog")
local settings_dialog = require("subtitle_studio.ui.settings_dialog")

local M = {}

M.MACROS = {
  translate = {
    name = "Subtitle Studio/AI Translate…",
    description = "Translate selected dialogue (or all dialogue) with the configured AI CLI, then review it.",
  },
  review = {
    name = "Subtitle Studio/Review Translation Drafts…",
    description = "Review, edit and approve saved translation drafts before applying them.",
  },
  proofread = {
    name = "Subtitle Studio/Proofread Selected Lines…",
    description = "Ask the configured AI CLI to improve selected dialogue, then review the suggestions.",
  },
  settings = {
    name = "Subtitle Studio/Settings…",
    description = "Configure the AI provider, translation and review settings.",
  },
}

-- ---------------------------------------------------------------------------
-- Aegisub helpers
-- ---------------------------------------------------------------------------

local function api()
  return env.api()
end

local function message(text, title)
  local host = api()
  if host and type(host.dialog) == "table" and type(host.dialog.display) == "function" then
    pcall(host.dialog.display, {
      { class = "label", label = tostring(title or "Subtitle Studio"), x = 0, y = 0, width = 1 },
      { class = "label", label = tostring(text), x = 0, y = 1, width = 1 },
    }, { "OK" })
  else
    log.info("%s: %s", tostring(title or "Subtitle Studio"), tostring(text))
  end
end

local function progress_title(text)
  env.call("progress.title", text)
end

local function progress_task(text)
  env.call("progress.task", text)
end

local function progress_set(fraction)
  env.call("progress.set", fraction)
end

local function cancelled()
  local value = env.call("progress.is_cancelled")
  return value == true
end

--- Build the reviewable lines of the document, with stable ids.
local function document_lines(subs)
  local out = {}
  for index = 1, #subs do
    local line = subs[index]
    if type(line) == "table" and line.class == "dialogue" and line.comment ~= true then
      out[#out + 1] = {
        id = "L" .. index,
        index = index,
        number = index,
        text = line.text or "",
        start_ms = line.start_time,
        end_ms = line.end_time,
        style = line.style,
        actor = line.actor,
      }
    end
  end
  return out
end

--- Restrict document lines to the user's selection (all when nothing is selected).
local function selected_lines(lines, selected)
  local chosen = {}
  if type(selected) == "table" and #selected > 0 then
    local wanted = {}
    for _, index in ipairs(selected) do
      wanted[tostring(index)] = true
    end
    for _, line in ipairs(lines) do
      if wanted[tostring(line.index)] then
        chosen[#chosen + 1] = line
      end
    end
  else
    for _, line in ipairs(lines) do
      chosen[#chosen + 1] = line
    end
  end
  return chosen
end

local function confirm_external_send(cfg, count)
  local host = api()
  if not host or type(host.dialog) ~= "table" or type(host.dialog.display) ~= "function" then
    return true
  end
  local provider = cfg.ai and cfg.ai.provider or ""
  if provider == "" then
    return true
  end
  local button = host.dialog.display({
    { class = "label", label = "Send subtitle text to an external AI provider?", x = 0, y = 0 },
    { class = "label", label = string.format("Provider: %s", tostring(provider)), x = 0, y = 1 },
    {
      class = "label",
      label = string.format("%d subtitle line(s) will be sent to the CLI you configured.", count),
      x = 0,
      y = 2,
    },
    { class = "label", label = "Provider terms, usage limits and billing apply.", x = 0, y = 3 },
  }, { "Continue", "Cancel" })
  return button == "Continue"
end

local function show_draft_error(err)
  message(errors.to_string(err), "Subtitle Studio")
end

--- Ask which saved draft to review.
local function choose_draft(list)
  local host = api()
  if not host or type(host.dialog) ~= "table" or type(host.dialog.display) ~= "function" then
    return nil
  end
  if #list == 0 then
    return nil
  end
  if #list == 1 then
    return list[1]
  end

  local items = {}
  local lookup = {}
  for _, entry in ipairs(list) do
    local label = string.format(
      "%s — %s (%d lines)",
      tostring(entry.title or "Draft"),
      tostring(entry.updated_at_ms and os.date("%Y-%m-%d %H:%M", math.floor(entry.updated_at_ms / 1000)) or ""),
      entry.line_count or 0
    )
    items[#items + 1] = label
    lookup[label] = entry
  end

  local button, result = host.dialog.display({
    { class = "label", label = "Choose a saved translation draft:", x = 0, y = 0 },
    { class = "dropdown", name = "draft", items = items, value = items[1], x = 0, y = 1 },
  }, { "Open", "Cancel" })

  if button ~= "Open" then
    return nil
  end
  return lookup[result and result.draft] or list[1]
end

-- ---------------------------------------------------------------------------
-- Macro handlers
-- ---------------------------------------------------------------------------

--- Translate the selected dialogue (or every dialogue line).
function M.translate(subs, selected)
  local cfg = settings_store.load()
  local all = document_lines(subs)
  local lines = selected_lines(all, selected)
  if #lines == 0 then
    message("There are no dialogue lines to translate.")
    return
  end
  if not confirm_external_send(cfg, #lines) then
    return
  end

  progress_title("Subtitle Studio: translating")
  progress_task(string.format("Preparing %d line(s)…", #lines))

  local result, err = engine.translate(cfg, lines, {
    is_cancelled = cancelled,
    on_progress = function(state)
      progress_task(string.format("Batch %d of %d", state.batch, state.batches))
      progress_set(state.batches > 0 and (state.batch - 1) / state.batches or 0)
    end,
  })
  if not result then
    show_draft_error(err)
    return
  end

  if #result.drafts == 0 then
    local reason = result.errors[1] and errors.to_string(result.errors[1].error) or "no translation was produced"
    message(reason, "Subtitle Studio: translation failed")
    return
  end

  local store = drafts.new()
  local draft_id = store:save({
    title = string.format("Translation %s", os.date("%Y-%m-%d %H:%M")),
    target_language = result.target_language,
    page_size = config.get(cfg, "review.page_size", 8),
    lines = (session.new(result.drafts, {
      page_size = config.get(cfg, "review.page_size", 8),
      target_language = result.target_language,
    })):export().lines,
  })

  local review_session = session.new(result.drafts, {
    page_size = config.get(cfg, "review.page_size", 8),
    target_language = result.target_language,
  })

  if #result.failures > 0 then
    message(string.format(
      "%d line(s) translated, %d failed. Open the review to see what succeeded.",
      #result.drafts,
      #result.failures
    ), "Subtitle Studio: partial translation")
  end

  local outcome, dialog_err = review_dialog.run(review_session, {
    lines = all,
    document = subs,
    set_undo_point = function(description)
      env.call("set_undo_point", description)
    end,
    on_notice = function(text)
      progress_task(text)
    end,
    on_save = function(document)
      if draft_id then
        return store:update(draft_id, document)
      end
      return store:save(document)
    end,
    on_applied = function()
      if draft_id then
        store:remove(draft_id)
      end
    end,
  })

  if not outcome then
    show_draft_error(dialog_err)
  end
end

--- Open saved drafts in the review dialog.
function M.review(subs, selected)
  local cfg = settings_store.load()
  local store = drafts.new()
  local list = store:list()
  if #list == 0 then
    message("There are no saved translation drafts.")
    return
  end

  local chosen = choose_draft(list)
  if not chosen then
    return
  end

  local document = store:load(chosen.id)
  if not document then
    message("That draft could not be read.")
    return
  end

  local review_session = session.from_export(document, {
    page_size = config.get(cfg, "review.page_size", 8),
  })
  local all = document_lines(subs)

  progress_title("Subtitle Studio: review translation")
  local outcome, dialog_err = review_dialog.run(review_session, {
    lines = all,
    document = subs,
    set_undo_point = function(description)
      env.call("set_undo_point", description)
    end,
    on_notice = progress_task,
    on_save = function(updated)
      return store:update(chosen.id, updated)
    end,
    on_applied = function()
      store:remove(chosen.id)
    end,
  })

  if not outcome then
    show_draft_error(dialog_err)
  end
end

--- Proofread selected lines through the same draft/review workflow.
function M.proofread(subs, selected)
  local cfg = settings_store.load()
  local all = document_lines(subs)
  local lines = selected_lines(all, selected)
  if #lines == 0 then
    message("There are no dialogue lines to proofread.")
    return
  end
  if not confirm_external_send(cfg, #lines) then
    return
  end

  progress_title("Subtitle Studio: proofreading")
  local language = config.get(cfg, "translation.target_language", "en")
  local result, err = engine.translate(cfg, lines, {
    task = "proofread",
    source_language = language,
    target_language = language,
    tone = config.get(cfg, "translation.tone", "natural"),
    is_cancelled = cancelled,
    on_progress = function(state)
      progress_task(string.format("Batch %d of %d", state.batch, state.batches))
    end,
  })
  if not result or #result.drafts == 0 then
    show_draft_error(err or errors.new("provider_error", "no proofreading suggestions were produced"))
    return
  end

  local review_session = session.new(result.drafts, {
    page_size = config.get(cfg, "review.page_size", 8),
    target_language = language,
    title = "Subtitle Studio proofreading",
  })
  local outcome, dialog_err = review_dialog.run(review_session, {
    lines = all,
    document = subs,
    set_undo_point = function(description)
      env.call("set_undo_point", description)
    end,
    on_notice = progress_task,
  })
  if not outcome then
    show_draft_error(dialog_err)
  end
end

--- Settings dialog.
function M.open_settings(subs, selected)
  local cfg = settings_store.load()
  local provider = cfg.ai and cfg.ai.provider or ""
  local status, version
  if provider ~= "" then
    local registry = require("subtitle_studio.providers.registry")
    local adapter, executable = registry.resolve(cfg)
    if adapter then
      local ok, info = pcall(adapter.version, { executable = executable })
      if ok and info then
        version = info.version
        status = string.format("%s found (%s)", adapter.name, tostring(executable))
      else
        status = adapter.name .. " found, version unknown"
      end
    else
      status = "provider not runnable"
    end
  end

  local outcome, err = settings_dialog.run(cfg, {
    status = status,
    version = version,
    refresh_models = function(settings)
      local models = require("subtitle_studio.providers.models")
      local result = models.list(settings, { refresh = true })
      return result
    end,
    test_connection = function(settings)
      local registry = require("subtitle_studio.providers.registry")
      local adapter, executable, resolve_err = registry.resolve(settings)
      if not adapter then
        return { ok = false, detail = resolve_err and resolve_err.message or "provider not configured" }
      end
      local auth = adapter.auth_status({ executable = executable })
      local info = adapter.version({ executable = executable })
      return {
        ok = auth.authenticated == true,
        detail = auth.detail or auth.hint or "",
        version = info and info.version or nil,
      }
    end,
    on_save = function(updated)
      return settings_store.save(updated)
    end,
  })
  if not outcome then
    show_draft_error(err)
  end
end

-- ---------------------------------------------------------------------------
-- Registration
-- ---------------------------------------------------------------------------

--- Register every macro with Aegisub.
-- Safe to call in tests: it simply records nothing when no API is present.
function M.register()
  local host = api()
  if not host or type(host.register_macro) ~= "function" then
    return false
  end

  host.register_macro(M.MACROS.translate.name, M.MACROS.translate.description, M.translate)
  host.register_macro(M.MACROS.review.name, M.MACROS.review.description, M.review)
  host.register_macro(M.MACROS.proofread.name, M.MACROS.proofread.description, M.proofread)
  host.register_macro(M.MACROS.settings.name, M.MACROS.settings.description, M.open_settings)
  return true
end

return M

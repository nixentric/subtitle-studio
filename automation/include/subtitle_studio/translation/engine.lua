-- subtitle_studio.translation.engine
--
-- Translation orchestration: protect, batch, request, validate, cache.
--
-- The engine is provider-agnostic. It resolves the configured adapter, sends
-- one request per batch (never per line and never the whole document), and
-- only accepts a batch after `translation.validator` has proven:
--   * every requested id came back exactly once,
--   * no unknown or duplicate ids,
--   * every formatting placeholder survived,
--   * the text is valid UTF-8.
--
-- Results are returned as review drafts. Nothing here touches the subtitle
-- document: only `review.apply` may write to Aegisub, and only after the user
-- approves a draft.
--
-- Retries are bounded by `ai.retry_limit`. A provider is never switched
-- implicitly; fallback stays a user decision.

local batching = require("subtitle_studio.translation.batching")
local clock = require("subtitle_studio.core.clock")
local config = require("subtitle_studio.core.config")
local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local glossary = require("subtitle_studio.translation.glossary")
local log = require("subtitle_studio.core.log")
local memory = require("subtitle_studio.translation.memory")
local paths = require("subtitle_studio.core.paths")
local process = require("subtitle_studio.core.process")
local prompt = require("subtitle_studio.translation.prompt")
local protector = require("subtitle_studio.translation.protector")
local registry = require("subtitle_studio.providers.registry")
local util = require("subtitle_studio.core.util")
local validator = require("subtitle_studio.translation.validator")

local M = {}

local RETRYABLE = {
  timeout = true,
  provider_error = true,
  exec_failed = true,
  parse_error = true,
  validation_error = true,
}

M.RETRYABLE = RETRYABLE

--- Protect and normalise document lines for a translation request.
-- @param lines array of {id=, text=, number=, start_ms=, end_ms=, style=, actor=}
-- @return array|nil, err
function M.prepare(lines)
  if type(lines) ~= "table" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "translation needs a list of subtitle lines")
  end

  local items = {}
  local seen = {}
  for index, line in ipairs(lines) do
    if type(line) ~= "table" or type(line.text) ~= "string" then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "each subtitle line needs a text string", { index = index })
    end
    local id = line.id
    if id == nil or tostring(id) == "" then
      id = tostring(index)
    end
    id = tostring(id)
    if seen[id] then
      return nil, errors.new(errors.codes.INVALID_ARGUMENT, "duplicate subtitle line id", { id = id })
    end
    seen[id] = true

    local protected, protect_err = protector.protect(line.text)
    if not protected then
      return nil, protect_err
    end

    items[#items + 1] = {
      id = id,
      source = line.text,
      protected = protected.text,
      tokens = protected.tokens,
      number = line.number or index,
      start_ms = line.start_ms,
      end_ms = line.end_ms,
      style = line.style,
      actor = line.actor,
    }
  end

  return items
end

--- Signature of the neighbouring dialogue sent with a batch.
local function context_signature(batch)
  local parts = {}
  for _, item in ipairs(batch.context_before or {}) do
    parts[#parts + 1] = item.source
  end
  for _, item in ipairs(batch.context_after or {}) do
    parts[#parts + 1] = item.source
  end
  return table.concat(parts, "\n")
end

local function last_message_path()
  local dir = paths.jobs_dir()
  local ok = fs.mkdir_p(dir)
  if not ok then
    return nil
  end
  return fs.join(dir, string.format("codex-last-%d-%06d.txt", os.time(), math.random(0, 999999)))
end

--- One batch, with bounded retries. Returns validated result, err, attempts.
local function request_batch(adapter, exec_ctx, req)
  local note = nil
  local last_err = nil
  local max_attempts = req.max_attempts or 1
  local attempts = 0

  for attempt = 1, max_attempts do
    if req.is_cancelled and req.is_cancelled() then
      return nil, errors.new(errors.codes.CANCELLED, "translation cancelled"), attempts
    end
    attempts = attempt

    local spec, build_err = adapter.build_exec(exec_ctx, {
      prompt = req.build_prompt(note),
      model = req.model,
      effort = req.effort,
      timeout_ms = req.timeout_ms,
      last_message_path = req.last_message_path,
    })
    if not spec or type(spec.argv) ~= "table" then
      return nil, (build_err or errors.new(errors.codes.PROVIDER_ERROR, "provider could not build a command")), attempts
    end

    -- A stale last-message file from an earlier run must never be mistaken
    -- for this run's answer.
    if spec.last_message_path then
      fs.remove(spec.last_message_path)
    end

    local result = process.run(spec.argv, {
      stdin = spec.stdin,
      timeout_ms = req.timeout_ms,
      poll_ms = req.poll_ms or 50,
      is_cancelled = req.is_cancelled,
      tag = "subtitle-studio-translation",
    })

    local parsed, parse_err = adapter.parse_exec(exec_ctx, req.parse_req or {}, result)
    if parsed then
      local validated, validation_err = validator.parse(parsed.text, req.expected)
      if validated then
        if spec.last_message_path then
          fs.remove(spec.last_message_path)
        end
        return validated, nil, attempts
      end
      last_err = validation_err
      note = util.u8_ellipsize(validator.describe(validation_err), 400)
    else
      last_err = parse_err or errors.new(errors.codes.PROVIDER_ERROR, "provider returned no response")
      note = last_err.message
    end

    if spec.last_message_path then
      fs.remove(spec.last_message_path)
    end

    if not RETRYABLE[last_err.code] or attempt >= max_attempts then
      return nil, last_err, attempts
    end
    log.warn("translation attempt %d/%d failed: %s", attempt, max_attempts, errors.to_string(last_err))
  end

  return nil, last_err or errors.new(errors.codes.PROVIDER_ERROR, "provider returned no translation"), attempts
end

--- Translate lines into drafts.
-- @param settings normalised config table
-- @param lines array of subtitle lines (see `M.prepare`)
-- @param opts table {
--   provider=string, model=string, effort=string,
--   source_language=string, target_language=string, tone=string,
--   tone_instruction=string, custom_instructions=string, notes=string,
--   glossary=array, batch_size=number, context_lines=number,
--   timeout_ms=number, retry_limit=number, cache_enabled=bool,
--   task="translate"|"retranslate"|"proofread",
--   is_cancelled=function, on_progress=function,
-- }
-- @return table|nil result, err|nil (fatal only)
--   result = {drafts=, failures=, errors=, stats=, cancelled=,
--             provider=, provider_name=, model=, source_language=,
--             target_language=, tone=}
function M.translate(settings, lines, opts)
  opts = opts or {}
  settings = settings or {}
  local ai = settings.ai or {}
  local tl = settings.translation or {}
  local adv = settings.advanced or {}

  if type(lines) ~= "table" or #lines == 0 then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no subtitle lines were selected for translation")
  end

  local adapter, executable, resolve_err
  if opts.adapter then
    -- Dependency injection: the engine only needs the adapter contract, so a
    -- caller (or a test) may supply one directly instead of a configured CLI.
    adapter = opts.adapter
    executable = opts.executable or "subtitle-studio-adapter"
  else
    adapter, executable, resolve_err = registry.resolve(settings, { provider = opts.provider })
    if not adapter then
      return nil, resolve_err
    end
  end

  local provider_id = adapter.id
  local model = opts.model or ai.model or ""
  local effort = opts.effort or ai.reasoning_effort or ""
  local source_language = opts.source_language or tl.source_language or "auto"
  local target_language = opts.target_language or tl.target_language or "en"
  local tone = opts.tone or tl.tone or "natural"
  local instructions = opts.custom_instructions
  if instructions == nil then
    instructions = tl.custom_instructions or ""
  end
  local batch_size = opts.batch_size or tl.batch_size or 25
  local context_lines = opts.context_lines
  if context_lines == nil then
    context_lines = tl.context_lines or 2
  end
  local timeout_ms = opts.timeout_ms or adv.request_timeout_ms or ai.timeout_ms or 180000
  local retry_limit = opts.retry_limit
  if retry_limit == nil then
    retry_limit = ai.retry_limit or 2
  end
  local cache_enabled = opts.cache_enabled
  if cache_enabled == nil then
    cache_enabled = tl.cache_enabled ~= false
  end
  local approved_only = tl.memory_only_approved == true

  local entries, glossary_err = glossary.normalize(opts.glossary or tl.glossary)
  if not entries then
    return nil, glossary_err
  end
  local glossary_sig = glossary.signature(entries)

  local items, prepare_err = M.prepare(lines)
  if not items then
    return nil, prepare_err
  end

  local cache = nil
  if cache_enabled then
    local ok, created = pcall(memory.new, { max_entries = adv.cache_max_entries })
    if ok then
      cache = created
    else
      log.warn("translation memory unavailable: %s", tostring(created))
    end
  end

  local plan = batching.plan(items, { batch_size = batch_size, context_lines = context_lines })
  local exec_ctx = {
    executable = executable,
    sandbox = ai.sandbox,
    timeout_ms = timeout_ms,
    is_cancelled = opts.is_cancelled,
  }
  local parse_req = { last_message_path = nil }

  local resolved = {}
  local failure_by_id = {}
  local failures = {}
  local errors_list = {}
  local stats = {
    requested = #items,
    resolved = 0,
    translated = 0,
    reused = 0,
    failed = 0,
    batches = #plan,
    requests = 0,
    attempts = 0,
    duration_ms = 0,
  }
  local started = clock.now_ms()
  local compiled = {}
  local cancelled = false

  for _, batch in ipairs(plan) do
    if opts.is_cancelled and opts.is_cancelled() then
      cancelled = true
      break
    end

    local context_sig = context_signature(batch)
    local requests = {}
    local by_key = {}

    for _, item in ipairs(batch.items) do
      local key = memory.cache_key({
        source = item.source,
        source_language = source_language,
        target_language = target_language,
        tone = tone,
        provider = provider_id,
        model = model,
        instructions = instructions,
        context = context_sig,
        glossary = glossary_sig,
      })

      local translation = compiled[key]
      if translation then
        resolved[item.id] = { translation = translation, reused = true }
        stats.reused = stats.reused + 1
      else
        local hit = cache and cache:lookup(key, { source = item.source, approved_only = approved_only })
        if hit then
          translation = hit.translation
          compiled[key] = translation
          resolved[item.id] = { translation = translation, reused = true }
          stats.reused = stats.reused + 1
        else
          local group = by_key[key]
          if group == nil then
            group = { key = key, item = item, ids = { item.id } }
            by_key[key] = group
            requests[#requests + 1] = group
          else
            group.ids[#group.ids + 1] = item.id
          end
        end
      end
    end

    if #requests > 0 then
      local expected = {}
      local request_lines = {}
      local sources = {}
      for _, group in ipairs(requests) do
        expected[#expected + 1] = {
          id = group.item.id,
          source = group.item.source,
          tokens = group.item.tokens,
        }
        request_lines[#request_lines + 1] = {
          id = group.item.id,
          text = group.item.protected,
        }
        sources[#sources + 1] = group.item.source
      end

      local build_prompt = function(retry_note)
        local context_before = {}
        for _, item in ipairs(batch.context_before or {}) do
          context_before[#context_before + 1] = { id = item.id, text = item.source }
        end
        local context_after = {}
        for _, item in ipairs(batch.context_after or {}) do
          context_after[#context_after + 1] = { id = item.id, text = item.source }
        end
        return prompt.build({
          task = opts.task or "translate",
          source_language = source_language,
          target_language = target_language,
          tone_instruction = opts.tone_instruction or config.tone_instruction(tone),
          custom_instructions = instructions,
          notes = opts.notes,
          retry_note = retry_note,
          glossary_text = glossary.format_applicable(entries, sources),
          preserve_line_breaks = tl.preserve_line_breaks ~= false,
          context_before = context_before,
          context_after = context_after,
          lines = request_lines,
        })
      end

      local message_path = last_message_path()
      parse_req.last_message_path = message_path

      local validated, batch_err, attempts = request_batch(adapter, exec_ctx, {
        expected = expected,
        build_prompt = build_prompt,
        model = model,
        effort = effort,
        timeout_ms = timeout_ms,
        max_attempts = math.max(1, math.min(1 + retry_limit, 5)),
        is_cancelled = opts.is_cancelled,
        parse_req = parse_req,
        last_message_path = message_path,
      })
      stats.attempts = stats.attempts + (attempts or 0)

      if validated then
        stats.requests = stats.requests + 1
        for _, group in ipairs(requests) do
          local result = validated.by_id[group.item.id]
          local translation = result and result.translation
          if translation and translation ~= "" then
            compiled[group.key] = translation
            local stored = {
              source = group.item.source,
              translation = translation,
              source_language = source_language,
              target_language = target_language,
              tone = tone,
              provider = provider_id,
              model = model,
            }
            if cache then
              cache:put(group.key, stored)
            end
            for _, id in ipairs(group.ids) do
              resolved[id] = { translation = translation, reused = false }
              stats.translated = stats.translated + 1
            end
          else
            for _, id in ipairs(group.ids) do
              failure_by_id[id] = batch_err or errors.new(errors.codes.VALIDATION_ERROR, "no translation was produced")
            end
          end
        end
      else
        if batch_err and batch_err.code == errors.codes.CANCELLED then
          cancelled = true
        else
          local ids = {}
          for _, group in ipairs(requests) do
            for _, id in ipairs(group.ids) do
              ids[#ids + 1] = id
              failure_by_id[id] = batch_err
            end
          end
          errors_list[#errors_list + 1] = {
            batch = batch.index,
            ids = ids,
            error = batch_err,
          }
          log.warn("translation batch %d failed: %s", batch.index, errors.to_string(batch_err))
        end
      end
    end

    if opts.on_progress then
      pcall(opts.on_progress, {
        batch = batch.index,
        batches = #plan,
        requested = #items,
        resolved = stats.translated + stats.reused,
        cancelled = cancelled,
      })
    end

    if cancelled then
      break
    end
  end

  if cache then
    local flushed, flush_err = cache:flush()
    if not flushed then
      log.warn("could not persist translation memory: %s", tostring(flush_err))
    end
  end

  local drafts = {}
  for _, item in ipairs(items) do
    local result = resolved[item.id]
    if result then
      drafts[#drafts + 1] = {
        id = item.id,
        source = item.source,
        translation = result.translation,
        provider = provider_id,
        provider_name = adapter.name,
        model = model,
        effort = effort,
        cached = result.reused == true,
        approved = false,
        created_at_ms = os.time() * 1000,
        number = item.number,
        start_ms = item.start_ms,
        end_ms = item.end_ms,
        style = item.style,
        actor = item.actor,
      }
    end
  end

  for _, item in ipairs(items) do
    local failure = failure_by_id[item.id]
    if failure then
      failures[#failures + 1] = { id = item.id, error = failure }
    end
  end

  stats.resolved = #drafts
  stats.failed = #failures
  stats.duration_ms = clock.now_ms() - started

  return {
    drafts = drafts,
    failures = failures,
    errors = errors_list,
    stats = stats,
    cancelled = cancelled,
    provider = provider_id,
    provider_name = adapter.name,
    model = model,
    source_language = source_language,
    target_language = target_language,
    tone = tone,
  }
end

return M

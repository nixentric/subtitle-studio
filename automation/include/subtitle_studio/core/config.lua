-- subtitle_studio.core.config
--
-- Settings schema, defaults, validation and dotted-path accessors.
--
-- The configuration is a plain Lua table serialised as JSON. Every read goes
-- through `config.get` so a corrupt or hand-edited file can never crash a
-- macro: invalid values fall back to the default and are reported.

local util = require("subtitle_studio.core.util")
local errors = require("subtitle_studio.core.errors")

local M = {}

M.SCHEMA_VERSION = 2

M.TONES = {
  natural = "Natural",
  formal = "Formal",
  casual = "Casual",
  literal = "Literal",
  custom = "Custom",
}

M.LANGUAGES = {
  { code = "auto", label = "Auto-detect" },
  { code = "en", label = "English" },
  { code = "ja", label = "Japanese" },
  { code = "id", label = "Indonesian" },
  { code = "ko", label = "Korean" },
  { code = "zh", label = "Chinese (Simplified)" },
  { code = "zh-Hant", label = "Chinese (Traditional)" },
  { code = "es", label = "Spanish" },
  { code = "fr", label = "French" },
  { code = "de", label = "German" },
  { code = "pt", label = "Portuguese" },
  { code = "pt-BR", label = "Portuguese (Brazil)" },
  { code = "ru", label = "Russian" },
  { code = "ar", label = "Arabic" },
  { code = "hi", label = "Hindi" },
  { code = "th", label = "Thai" },
  { code = "vi", label = "Vietnamese" },
  { code = "tr", label = "Turkish" },
  { code = "it", label = "Italian" },
  { code = "nl", label = "Dutch" },
  { code = "pl", label = "Polish" },
  { code = "uk", label = "Ukrainian" },
]

M.DEFAULTS = {
  version = M.SCHEMA_VERSION,
  ai = {
    -- Empty provider/model/effort mean "let the provider decide". Subtitle
    -- Studio never invents a model identifier.
    provider = "",
    executable = "",
    model = "",
    reasoning_effort = "",
    timeout_ms = 180000,
    retry_limit = 2,
    allow_provider_fallback = false,
    model_cache_ttl_ms = 6 * 60 * 60 * 1000,
    sandbox = true,
  },
  transcription = {
    ffmpeg = "",
    whisper = "",
    model_dir = "",
    model = "",
    language = "auto",
    max_line_chars = 42,
    max_cps = 20,
    min_duration_ms = 700,
    max_duration_ms = 7000,
    merge_gap_ms = 200,
    threads = 0,
  },
  translation = {
    source_language = "auto",
    target_language = "en",
    tone = "natural",
    batch_size = 25,
    context_lines = 2,
    custom_instructions = "",
    glossary = {},
    preserve_line_breaks = true,
    max_line_chars = 42,
    max_cps = 20,
    cache_enabled = true,
    memory_only_approved = false,
  },
  review = {
    page_size = 8,
    auto_save_drafts = true,
  },
  advanced = {
    debug_logging = false,
    request_timeout_ms = 180000,
    cache_max_entries = 5000,
  },
}

--- Fresh, independent copy of the defaults.
function M.defaults()
  return util.deep_copy(M.DEFAULTS)
end

--- Read a dotted path. Returns nil when any segment is missing.
function M.get(cfg, path, fallback)
  if type(cfg) ~= "table" or type(path) ~= "string" then
    return fallback
  end
  local current = cfg
  for segment in path:gmatch("[^%.]+") do
    if type(current) ~= "table" then
      return fallback
    end
    current = current[segment]
    if current == nil then
      return fallback
    end
  end
  if current == nil then
    return fallback
  end
  return current
end

--- Write a dotted path, creating intermediate tables.
function M.set(cfg, path, value)
  if type(cfg) ~= "table" or type(path) ~= "string" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "config.set needs a table and a path")
  end
  local segments = {}
  for segment in path:gmatch("[^%.]+") do
    segments[#segments + 1] = segment
  end
  if #segments == 0 then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "config.set needs a non-empty path")
  end
  local current = cfg
  for i = 1, #segments - 1 do
    local segment = segments[i]
    if type(current[segment]) ~= "table" then
      current[segment] = {}
    end
    current = current[segment]
  end
  current[segments[#segments]] = value
  return cfg
end

local function as_number(value, default, min, max)
  local number = tonumber(value)
  if number == nil or number ~= number then
    return default, "expected a number"
  end
  if min ~= nil and number < min then
    return min, string.format("clamped to minimum %s", tostring(min))
  end
  if max ~= nil and number > max then
    return max, string.format("clamped to maximum %s", tostring(max))
  end
  return number, nil
end

local function as_boolean(value, default)
  if type(value) == "boolean" then
    return value, nil
  end
  return default, "expected a boolean"
end

local function as_string(value, default)
  if type(value) == "string" then
    return value, nil
  end
  return default, "expected a string"
end

local function as_enum(value, default, allowed)
  if type(value) == "string" then
    for _, candidate in ipairs(allowed) do
      if candidate == value then
        return value, nil
      end
    end
  end
  return default, "unsupported value"
end

local function tone_values()
  local out = {}
  for key in pairs(M.TONES) do
    out[#out + 1] = key
  end
  table.sort(out)
  return out
end

--- Validate and normalise a configuration table in place.
-- @return normalized table, list of issue strings (empty when clean)
function M.normalize(cfg)
  local issues = {}
  local function issue(path, reason)
    issues[#issues + 1] = string.format("%s: %s", path, reason)
  end

  if type(cfg) ~= "table" then
    return M.defaults(), { "configuration root: expected a table" }
  end

  local defaults = M.DEFAULTS

  if type(cfg.ai) ~= "table" then
    cfg.ai = util.deep_copy(defaults.ai)
  end
  local ai = cfg.ai
  ai.provider = as_string(ai.provider, defaults.ai.provider)
  ai.executable = as_string(ai.executable, defaults.ai.executable)
  ai.model = as_string(ai.model, defaults.ai.model)
  ai.reasoning_effort = as_string(ai.reasoning_effort, defaults.ai.reasoning_effort)
  local value, reason = as_number(ai.timeout_ms, defaults.ai.timeout_ms, 1000, 3600000)
  if reason then
    issue("ai.timeout_ms", reason)
  end
  ai.timeout_ms = value
  value, reason = as_number(ai.retry_limit, defaults.ai.retry_limit, 0, 10)
  if reason then
    issue("ai.retry_limit", reason)
  end
  ai.retry_limit = value
  value, reason = as_boolean(ai.allow_provider_fallback, defaults.ai.allow_provider_fallback)
  if reason then
    issue("ai.allow_provider_fallback", reason)
  end
  ai.allow_provider_fallback = value
  value, reason = as_number(ai.model_cache_ttl_ms, defaults.ai.model_cache_ttl_ms, 0, 30 * 24 * 3600 * 1000)
  if reason then
    issue("ai.model_cache_ttl_ms", reason)
  end
  ai.model_cache_ttl_ms = value
  value, reason = as_boolean(ai.sandbox, defaults.ai.sandbox)
  if reason then
    issue("ai.sandbox", reason)
  end
  ai.sandbox = value

  if type(cfg.transcription) ~= "table" then
    cfg.transcription = util.deep_copy(defaults.transcription)
  end
  local tr = cfg.transcription
  for _, key in ipairs({ "ffmpeg", "whisper", "model_dir", "model" }) do
    tr[key] = as_string(tr[key], defaults.transcription[key])
  end
  tr.language = as_string(tr.language, defaults.transcription.language)
  value, reason = as_number(tr.max_line_chars, defaults.transcription.max_line_chars, 10, 200)
  if reason then
    issue("transcription.max_line_chars", reason)
  end
  tr.max_line_chars = value
  value, reason = as_number(tr.max_cps, defaults.transcription.max_cps, 5, 60)
  if reason then
    issue("transcription.max_cps", reason)
  end
  tr.max_cps = value
  value, reason = as_number(tr.min_duration_ms, defaults.transcription.min_duration_ms, 100, 10000)
  if reason then
    issue("transcription.min_duration_ms", reason)
  end
  tr.min_duration_ms = value
  value, reason = as_number(tr.max_duration_ms, defaults.transcription.max_duration_ms, 500, 30000)
  if reason then
    issue("transcription.max_duration_ms", reason)
  end
  tr.max_duration_ms = value
  value, reason = as_number(tr.merge_gap_ms, defaults.transcription.merge_gap_ms, 0, 5000)
  if reason then
    issue("transcription.merge_gap_ms", reason)
  end
  tr.merge_gap_ms = value
  value, reason = as_number(tr.threads, defaults.transcription.threads, 0, 64)
  if reason then
    issue("transcription.threads", reason)
  end
  tr.threads = value

  if type(cfg.translation) ~= "table" then
    cfg.translation = util.deep_copy(defaults.translation)
  end
  local tl = cfg.translation
  tl.source_language = as_string(tl.source_language, defaults.translation.source_language)
  tl.target_language = as_string(tl.target_language, defaults.translation.target_language)
  value, reason = as_enum(tl.tone, defaults.translation.tone, tone_values())
  if reason then
    issue("translation.tone", reason)
  end
  tl.tone = value
  value, reason = as_number(tl.batch_size, defaults.translation.batch_size, 1, 100)
  if reason then
    issue("translation.batch_size", reason)
  end
  tl.batch_size = value
  value, reason = as_number(tl.context_lines, defaults.translation.context_lines, 0, 10)
  if reason then
    issue("translation.context_lines", reason)
  end
  tl.context_lines = value
  tl.custom_instructions = as_string(tl.custom_instructions, defaults.translation.custom_instructions)
  value, reason = as_boolean(tl.preserve_line_breaks, defaults.translation.preserve_line_breaks)
  if reason then
    issue("translation.preserve_line_breaks", reason)
  end
  tl.preserve_line_breaks = value
  value, reason = as_number(tl.max_line_chars, defaults.translation.max_line_chars, 10, 200)
  if reason then
    issue("translation.max_line_chars", reason)
  end
  tl.max_line_chars = value
  value, reason = as_number(tl.max_cps, defaults.translation.max_cps, 5, 60)
  if reason then
    issue("translation.max_cps", reason)
  end
  tl.max_cps = value
  value, reason = as_boolean(tl.cache_enabled, defaults.translation.cache_enabled)
  if reason then
    issue("translation.cache_enabled", reason)
  end
  tl.cache_enabled = value
  value, reason = as_boolean(tl.memory_only_approved, defaults.translation.memory_only_approved)
  if reason then
    issue("translation.memory_only_approved", reason)
  end
  tl.memory_only_approved = value
  if type(tl.glossary) ~= "table" then
    tl.glossary = {}
  end
  local glossary = {}
  for _, entry in ipairs(tl.glossary) do
    if type(entry) == "table" and type(entry.source) == "string" and entry.source ~= "" then
      glossary[#glossary + 1] = {
        source = entry.source,
        target = type(entry.target) == "string" and entry.target or "",
        note = type(entry.note) == "string" and entry.note or "",
      }
    else
      issue("translation.glossary", "entry is missing a source term")
    end
  end
  tl.glossary = glossary

  if type(cfg.review) ~= "table" then
    cfg.review = util.deep_copy(defaults.review)
  end
  value, reason = as_number(cfg.review.page_size, defaults.review.page_size, 1, 40)
  if reason then
    issue("review.page_size", reason)
  end
  cfg.review.page_size = value
  value, reason = as_boolean(cfg.review.auto_save_drafts, defaults.review.auto_save_drafts)
  if reason then
    issue("review.auto_save_drafts", reason)
  end
  cfg.review.auto_save_drafts = value

  if type(cfg.advanced) ~= "table" then
    cfg.advanced = util.deep_copy(defaults.advanced)
  end
  value, reason = as_boolean(cfg.advanced.debug_logging, defaults.advanced.debug_logging)
  if reason then
    issue("advanced.debug_logging", reason)
  end
  cfg.advanced.debug_logging = value
  value, reason = as_number(cfg.advanced.request_timeout_ms, defaults.advanced.request_timeout_ms, 1000, 3600000)
  if reason then
    issue("advanced.request_timeout_ms", reason)
  end
  cfg.advanced.request_timeout_ms = value
  value, reason = as_number(cfg.advanced.cache_max_entries, defaults.advanced.cache_max_entries, 10, 200000)
  if reason then
    issue("advanced.cache_max_entries", reason)
  end
  cfg.advanced.cache_max_entries = value

  cfg.version = M.SCHEMA_VERSION
  return cfg, issues
end

--- Human readable language name for a code.
function M.language_label(code)
  if code == nil or code == "" then
    return "Auto-detect"
  end
  for _, entry in ipairs(M.LANGUAGES) do
    if entry.code == code then
      return entry.label
    end
  end
  return code
end

--- Tone description used in prompts.
function M.tone_instruction(tone)
  if tone == "formal" then
    return "Use formal, polite register appropriate for broadcast subtitles."
  elseif tone == "casual" then
    return "Use casual, conversational register that sounds natural when spoken."
  elseif tone == "literal" then
    return "Stay as close to the source wording as possible while remaining grammatical."
  elseif tone == "custom" then
    return "Follow the custom instructions exactly."
  end
  return "Use natural, fluent dialogue that reads like an official subtitle track."
end

return M

-- subtitle_studio.transcription.segmenter
--
-- Deterministic subtitle segmentation for raw Whisper output.
--
-- Rules, all configurable through `transcription.*`:
--   * trim and collapse whitespace,
--   * split long or fast segments at word boundaries (never mid-word unless a
--     single word is longer than the limit),
--   * merge adjacent fragments separated by a short gap,
--   * keep timestamps monotonic and non-overlapping,
--   * enforce a minimum duration without stealing time from the next line.
--
-- Every function is pure, so the split/merge rules are unit tested without
-- audio or Whisper.

local util = require("subtitle_studio.core.util")

local M = {}

function M.defaults()
  return {
    max_line_chars = 42,
    max_cps = 20,
    min_duration_ms = 700,
    max_duration_ms = 7000,
    merge_gap_ms = 200,
  }
end

local function setting(opts, key)
  local defaults = M.defaults()
  local value = tonumber(opts and opts[key])
  if value == nil or value <= 0 then
    return defaults[key]
  end
  return value
end

--- Split a word that cannot fit on one line into chunks.
local function split_word(word, max_chars)
  if util.u8_len(word) <= max_chars then
    return { word }
  end
  local pieces = {}
  local index = 1
  local length = util.u8_len(word)
  while index <= length do
    pieces[#pieces + 1] = util.u8_sub(word, index, math.min(index + max_chars - 1, length))
    index = index + max_chars
  end
  return pieces
end

--- Words of a text, with long words pre-split.
local function words_of(text, max_chars)
  local out = {}
  for word in tostring(text or ""):gmatch("%S+") do
    for _, piece in ipairs(split_word(word, max_chars)) do
      out[#out + 1] = piece
    end
  end
  return out
end

--- Split one timed segment into lines that respect the rules.
function M.split_segment(segment, opts)
  local cfg = {
    max_line_chars = setting(opts, "max_line_chars"),
    max_cps = setting(opts, "max_cps"),
    min_duration_ms = setting(opts, "min_duration_ms"),
    max_duration_ms = setting(opts, "max_duration_ms"),
    merge_gap_ms = setting(opts, "merge_gap_ms"),
  }

  local start_ms = math.max(0, math.floor(tonumber(segment.start_ms) or 0))
  local end_ms = math.max(start_ms, math.floor(tonumber(segment.end_ms) or start_ms))
  local words = words_of(segment.text, cfg.max_line_chars)
  if #words == 0 then
    return {}
  end

  local total_chars = 0
  for _, word in ipairs(words) do
    total_chars = total_chars + util.u8_len(word)
  end
  if total_chars == 0 then
    return {}
  end

  local duration = math.max(1, end_ms - start_ms)
  local function time_at(chars)
    return start_ms + math.floor(duration * chars / total_chars)
  end

  local lines = {}
  local current = {}
  local current_chars = 0
  local chars_before = 0

  local function has_room(candidate_chars)
    local candidate_duration = duration * candidate_chars / total_chars
    if candidate_chars > cfg.max_line_chars then
      return false
    end
    if candidate_duration > cfg.max_duration_ms and #current > 0 then
      return false
    end
    if #current > 0 and candidate_duration > 0 then
      local cps = candidate_chars * 1000 / candidate_duration
      if cps > cfg.max_cps then
        return false
      end
    end
    return true
  end

  local function flush()
    if #current == 0 then
      return
    end
    local length = 0
    for _, word in ipairs(current) do
      length = length + util.u8_len(word)
    end
    local line_start = time_at(chars_before)
    local line_end = time_at(chars_before + length)
    if line_end <= line_start then
      line_end = line_start + math.max(50, cfg.min_duration_ms)
    end
    lines[#lines + 1] = {
      start_ms = line_start,
      end_ms = line_end,
      text = table.concat(current, " "),
    }
    chars_before = chars_before + length
    current = {}
    current_chars = 0
  end

  for _, word in ipairs(words) do
    local word_len = util.u8_len(word)
    local candidate = current_chars == 0 and word_len or current_chars + 1 + word_len
    if not has_room(candidate) then
      flush()
      candidate = word_len
    end
    current[#current + 1] = word
    current_chars = candidate
  end
  flush()

  return lines
end

--- Merge adjacent lines separated by a short gap when the result stays legal.
function M.merge(lines, opts)
  local cfg = {
    max_line_chars = setting(opts, "max_line_chars"),
    max_cps = setting(opts, "max_cps"),
    max_duration_ms = setting(opts, "max_duration_ms"),
    merge_gap_ms = setting(opts, "merge_gap_ms"),
  }

  local out = {}
  for _, line in ipairs(lines or {}) do
    local previous = out[#out]
    if previous then
      local gap = line.start_ms - previous.end_ms
      local merged_text = previous.text .. " " .. line.text
      local merged_chars = util.u8_len(merged_text)
      local merged_duration = line.end_ms - previous.start_ms
      local merged_cps = merged_chars * 1000 / math.max(1, merged_duration)
      if
        gap >= 0
        and gap <= cfg.merge_gap_ms
        and merged_chars <= cfg.max_line_chars
        and merged_duration <= cfg.max_duration_ms
        and merged_cps <= cfg.max_cps
      then
        previous.text = merged_text
        previous.end_ms = math.max(previous.end_ms, line.end_ms)
      else
        out[#out + 1] = line
      end
    else
      out[#out + 1] = line
    end
  end
  return out
end

--- Clamp timestamps: monotonic, non-overlapping, minimum duration.
function M.clamp(lines, opts)
  local cfg = {
    min_duration_ms = setting(opts, "min_duration_ms"),
    max_duration_ms = setting(opts, "max_duration_ms"),
  }

  local out = {}
  for _, line in ipairs(lines or {}) do
    local start_ms = math.max(0, math.floor(line.start_ms or 0))
    local end_ms = math.floor(line.end_ms or start_ms)

    if #out > 0 then
      local previous = out[#out]
      if start_ms < previous.end_ms then
        start_ms = previous.end_ms + 10
      end
    end
    if end_ms <= start_ms then
      end_ms = start_ms + math.max(50, cfg.min_duration_ms)
    end
    if end_ms - start_ms < cfg.min_duration_ms then
      end_ms = start_ms + cfg.min_duration_ms
    end

    out[#out + 1] = {
      start_ms = start_ms,
      end_ms = end_ms,
      text = (line.text or ""):gsub("^%s+", ""):gsub("%s+$", ""),
    }
  end

  return out
end

--- Drop empty lines after trimming.
function M.clean(lines)
  local out = {}
  for _, line in ipairs(lines or {}) do
    local text = (line.text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if text ~= "" then
      out[#out + 1] = {
        start_ms = line.start_ms,
        end_ms = line.end_ms,
        text = text,
      }
    end
  end
  return out
end

--- Full pipeline over already-normalised `{start_ms,end_ms,text}` segments.
function M.segment(segments, opts)
  local lines = {}
  for _, segment in ipairs(segments or {}) do
    for _, line in ipairs(M.split_segment(segment, opts)) do
      lines[#lines + 1] = line
    end
  end
  lines = M.merge(lines, opts)
  lines = M.clean(lines)
  lines = M.clamp(lines, opts)
  return lines
end

--- Normalise whisper.cpp transcript entries into timed segments.
function M.from_whisper(transcription, opts)
  local whisper = require("subtitle_studio.transcription.whisper")
  local segments = {}
  for _, entry in ipairs(transcription or {}) do
    local segment = whisper.segment_from_entry(entry)
    if segment then
      segments[#segments + 1] = {
        start_ms = segment.start_ms,
        end_ms = segment.end_ms,
        text = segment.text,
      }
    end
  end
  return M.segment(segments, opts)
end

return M

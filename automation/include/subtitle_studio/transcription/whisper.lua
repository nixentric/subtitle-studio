-- subtitle_studio.transcription.whisper
--
-- whisper.cpp CLI adapter.
--
-- NOTE: whisper.cpp is not installed on the development machine, so this
-- command shape follows the documented whisper.cpp CLI (`whisper-cli` /
-- `main`) and is covered by a mock CLI in the test suite. It has not been
-- verified against a real whisper.cpp binary; the README says so.
--
-- Verified contract this code relies on (from whisper.cpp's documented flags):
--   -m FILE      model file
--   -f FILE      input audio (16 kHz mono WAV works everywhere)
--   -l LANG      language or `auto`
--   -oj          write a JSON transcript next to `-of` (prefix + ".json")
--   -of PREFIX   output file prefix
--   -t N         threads

local discovery = require("subtitle_studio.providers.discovery")
local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local json = require("subtitle_studio.core.json")
local process = require("subtitle_studio.core.process")
local util = require("subtitle_studio.core.util")

local M = {}

M.binary_names = { "whisper-cli", "whisper-cpp", "whisper" }

--- Locate the whisper.cpp executable.
function M.find(ctx)
  ctx = ctx or {}
  return discovery.find(M.binary_names, { custom = ctx.executable })
end

--- Parse an ASS/Whisper timestamp into milliseconds.
function M.parse_timestamp(value)
  if type(value) == "number" then
    return value
  end
  if type(value) ~= "string" then
    return nil
  end
  local h, m, s, frac = value:match("^(%d+):(%d+):(%d+)[,.](%d+)")
  if not h then
    return nil
  end
  local ms = tonumber(frac)
  if #frac == 1 then
    ms = ms * 100
  elseif #frac == 2 then
    ms = ms * 10
  end
  return (tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s)) * 1000 + ms
end

--- Normalise one whisper.cpp transcript entry.
function M.segment_from_entry(entry)
  if type(entry) ~= "table" then
    return nil
  end
  local text = entry.text
  if type(text) ~= "string" then
    return nil
  end
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then
    return nil
  end

  local offsets = entry.offsets or {}
  local from = tonumber(offsets.from)
  local to = tonumber(offsets.to)
  if from == nil or to == nil then
    local timestamps = entry.timestamps or {}
    from = M.parse_timestamp(timestamps.from)
    to = M.parse_timestamp(timestamps.to)
  end
  if from == nil or to == nil or to < from then
    return nil
  end

  return {
    start_ms = from,
    end_ms = to,
    text = text,
  }
end

--- Parse the JSON file whisper.cpp writes with `-oj`.
function M.parse_transcript(raw)
  local document, decode_err = json.decode(raw)
  if type(document) ~= "table" or type(document.transcription) ~= "table" then
    return nil, errors.new(errors.codes.PARSE_ERROR, "Whisper output is not a transcription document", {
      reason = json.error_message(decode_err),
    })
  end

  local segments = {}
  for _, entry in ipairs(document.transcription) do
    local segment = M.segment_from_entry(entry)
    if segment then
      segments[#segments + 1] = segment
    end
  end

  return segments, nil, document
end

--- Build the transcribe argv (kept separate for argument tests).
-- @param opts table {model=, language=, threads=, output_prefix=}
function M.transcribe_argv(executable, wav, opts)
  opts = opts or {}
  local argv = {
    executable,
    "-m",
    opts.model,
    "-f",
    wav,
    "-l",
    opts.language or "auto",
    "-oj",
    "-of",
    opts.output_prefix,
  }
  if tonumber(opts.threads) and tonumber(opts.threads) > 0 then
    argv[#argv + 1] = "-t"
    argv[#argv + 1] = tostring(math.floor(tonumber(opts.threads)))
  end
  return argv
end

--- Transcribe a WAV file.
-- @return segments array|nil, err
function M.transcribe(ctx, wav, opts)
  ctx = ctx or {}
  opts = opts or {}

  if type(opts.model) ~= "string" or opts.model == "" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no Whisper model was selected")
  end
  if type(wav) ~= "string" or wav == "" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no audio file was given")
  end

  local executable, find_err = M.find(ctx)
  if not executable then
    return nil, find_err
  end

  local output_prefix = opts.output_prefix
  if not output_prefix then
    local dir = fs.mkdtemp("subtitle-studio-whisper")
    if not dir then
      return nil, errors.new(errors.codes.IO_ERROR, "cannot create a Whisper output directory")
    end
    output_prefix = fs.join(dir, "transcript")
  end

  local result = process.run(M.transcribe_argv(executable, wav, {
    model = opts.model,
    language = opts.language,
    threads = opts.threads,
    output_prefix = output_prefix,
  }), {
    timeout_ms = opts.timeout_ms or 3600000,
    poll_ms = opts.poll_ms or 150,
    is_cancelled = opts.is_cancelled,
    tag = "subtitle-studio-whisper",
  })

  if result.cancelled then
    return nil, errors.new(errors.codes.CANCELLED, "transcription was cancelled")
  end
  if result.timed_out then
    return nil, errors.new(errors.codes.TIMEOUT, "Whisper timed out")
  end
  if not result.ok then
    return nil, errors.new(errors.codes.EXEC_FAILED, "Whisper could not transcribe the audio", {
      exit_code = result.exit_code,
      stderr = (result.stderr or ""):sub(1, 600),
    })
  end

  local json_path = output_prefix .. ".json"
  local raw, read_err = fs.read(json_path)
  if not raw then
    return nil, errors.new(errors.codes.IO_ERROR, "Whisper did not write its JSON transcript", {
      reason = tostring(read_err),
    })
  end

  local segments, parse_err = M.parse_transcript(raw)
  if not segments then
    return nil, parse_err
  end
  return segments
end

--- Common sense display name for a model file.
function M.model_label(path)
  local base = fs.basename(path or "")
  return (base:gsub("%.bin$", ""):gsub("^ggml%-", ""))
end

--- True when text looks like a Whisper transcript (for diagnostics).
function M.looks_like_transcript(raw)
  local document = json.try_decode(raw or "")
  return type(document) == "table" and type(document.transcription) == "table"
end

--- Truncated stderr/excerpt for logs.
function M.excerpt(text, limit)
  return util.u8_ellipsize(text or "", limit or 200)
end

return M

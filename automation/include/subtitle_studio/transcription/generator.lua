-- subtitle_studio.transcription.generator
--
-- End-to-end local transcription: media -> 16 kHz WAV -> whisper.cpp JSON ->
-- segmented subtitle lines.
--
-- Everything runs locally. No audio leaves the machine. The generator returns
-- plain line tables; `app.lua` inserts them into the document, so this module
-- never touches Aegisub directly.
--
-- The job directory (WAV + transcript) lives under the OS temp directory and
-- is removed on success, failure and cancellation.

local clock = require("subtitle_studio.core.clock")
local errors = require("subtitle_studio.core.errors")
local ffmpeg = require("subtitle_studio.transcription.ffmpeg")
local fs = require("subtitle_studio.core.fs")
local log = require("subtitle_studio.core.log")
local models = require("subtitle_studio.transcription.models")
local segmenter = require("subtitle_studio.transcription.segmenter")
local whisper = require("subtitle_studio.transcription.whisper")

local M = {}

--- Resolve the model file to use, without guessing.
local function resolve_model(settings, opts)
  local configured = opts.model or (settings and settings.transcription and settings.transcription.model) or ""
  local model_dir = models.model_dir({ model_dir = opts.model_dir }, settings)

  local available, list_err = models.list(model_dir)
  if not available then
    return nil, errors.new(errors.codes.NOT_FOUND, "no Whisper model is available", {
      path = model_dir,
      reason = list_err and list_err.message or nil,
      hint = "Download a ggml Whisper model into the model directory, then select it in Settings.",
    })
  end

  if configured ~= "" then
    local chosen = models.choose(available, configured)
    if not chosen then
      return nil, errors.new(errors.codes.NOT_FOUND, "the selected Whisper model file was not found", {
        path = configured,
        available = models.describe(available),
      })
    end
    return chosen
  end

  if #available == 1 then
    return available[1]
  end

  return nil, errors.new(errors.codes.CONFIG_ERROR, "choose a Whisper model in Settings", {
    available = models.describe(available),
  })
end

local function cleanup(dir)
  if dir and dir ~= "" then
    fs.remove(dir)
  end
end

--- Generate subtitle lines from a media file.
-- @param settings table
-- @param opts table {
--   media_path=string, model=string, model_dir=string, language=string,
--   ffmpeg_executable=string, whisper_executable=string,
--   timeout_ms=number, is_cancelled=function, on_progress=function,
-- }
-- @return table|nil, err
--   {lines={{start_ms=,end_ms=,text=}}, segments=number, model=path,
--    language=string, duration_ms=number}
function M.generate(settings, opts)
  opts = opts or {}
  settings = settings or {}
  local transcription = settings.transcription or {}

  if type(opts.media_path) ~= "string" or opts.media_path == "" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no media file was selected")
  end
  if not fs.is_file(opts.media_path) then
    return nil, errors.new(errors.codes.NOT_FOUND, "the media file does not exist", { path = opts.media_path })
  end

  local ffmpeg_path, ffmpeg_err = ffmpeg.find({ executable = opts.ffmpeg_executable or transcription.ffmpeg })
  if not ffmpeg_path then
    return nil, errors.new(errors.codes.NOT_FOUND, "FFmpeg was not found", {
      hint = "Install FFmpeg (for example `brew install ffmpeg`) or set its path in Settings.",
      reason = ffmpeg_err and ffmpeg_err.message or nil,
    })
  end

  local whisper_path, whisper_err = whisper.find({ executable = opts.whisper_executable or transcription.whisper })
  if not whisper_path then
    return nil, errors.new(errors.codes.NOT_FOUND, "the Whisper CLI was not found", {
      hint = "Install whisper.cpp (for example `brew install whisper-cpp`) or set its path in Settings.",
      reason = whisper_err and whisper_err.message or nil,
    })
  end

  local model, model_err = resolve_model(settings, opts)
  if not model then
    return nil, model_err
  end

  local language = opts.language or transcription.language or "auto"
  local started = clock.now_ms()

  local dir, dir_err = fs.mkdtemp("subtitle-studio-transcribe")
  if not dir then
    return nil, errors.new(errors.codes.IO_ERROR, "cannot create a transcription job directory", {
      reason = tostring(dir_err),
    })
  end
  local wav = fs.join(dir, "audio.wav")
  local output_prefix = fs.join(dir, "transcript")

  local function progress(phase, detail)
    if opts.on_progress then
      pcall(opts.on_progress, {
        phase = phase,
        detail = detail,
        elapsed_ms = clock.now_ms() - started,
      })
    end
  end

  progress("extract", "Extracting audio")

  local extracted, extract_err = ffmpeg.extract_audio(
    { executable = ffmpeg_path },
    opts.media_path,
    wav,
    {
      timeout_ms = opts.extract_timeout_ms or 600000,
      is_cancelled = opts.is_cancelled,
    }
  )
  if not extracted then
    cleanup(dir)
    return nil, extract_err
  end

  progress("transcribe", "Transcribing with " .. model.label)

  local segments, transcribe_err = whisper.transcribe(
    { executable = whisper_path },
    wav,
    {
      model = model.path,
      language = language,
      threads = opts.threads or transcription.threads,
      timeout_ms = opts.timeout_ms or (settings.advanced and settings.advanced.request_timeout_ms) or 3600000,
      is_cancelled = opts.is_cancelled,
      output_prefix = output_prefix,
    }
  )
  if not segments then
    cleanup(dir)
    return nil, transcribe_err
  end

  progress("segment", string.format("Segmenting %d transcript segment(s)", #segments))

  local lines = segmenter.segment(segments, {
    max_line_chars = transcription.max_line_chars,
    max_cps = transcription.max_cps,
    min_duration_ms = transcription.min_duration_ms,
    max_duration_ms = transcription.max_duration_ms,
    merge_gap_ms = transcription.merge_gap_ms,
  })

  cleanup(dir)

  log.info("transcription produced %d line(s) from %d segment(s)", #lines, #segments)

  return {
    lines = lines,
    segments = #segments,
    model = model.path,
    model_label = model.label,
    language = language,
    duration_ms = clock.now_ms() - started,
  }
end

return M

-- subtitle_studio.transcription.ffmpeg
--
-- FFmpeg discovery and audio extraction.
--
-- Whisper needs a mono 16 kHz PCM WAV. Extraction is a short, local,
-- deterministic FFmpeg invocation; the media path is passed as one argv
-- element, never interpolated into a shell string.

local discovery = require("subtitle_studio.providers.discovery")
local errors = require("subtitle_studio.core.errors")
local process = require("subtitle_studio.core.process")

local M = {}

M.binary_names = { "ffmpeg" }
M.SAMPLE_RATE = 16000

--- Locate FFmpeg.
function M.find(ctx)
  ctx = ctx or {}
  return discovery.find(M.binary_names, { custom = ctx.executable })
end

function M.version(ctx)
  ctx = ctx or {}
  local path, err = M.find(ctx)
  if not path then
    return nil, err
  end
  local result = process.run({ path, "-version" }, { timeout_ms = 15000 })
  local version = result.stdout and result.stdout:match("ffmpeg version (%S+)")
  if not version then
    return nil, errors.new(errors.codes.PARSE_ERROR, "could not read the FFmpeg version")
  end
  return { version = version, executable = path }
end

--- Build the extraction argv. Kept separate for argument-level tests.
function M.extract_argv(executable, input, output)
  return {
    executable,
    "-hide_banner",
    "-loglevel",
    "error",
    "-nostdin",
    "-y",
    "-i",
    input,
    "-vn",
    "-ac",
    "1",
    "-ar",
    tostring(M.SAMPLE_RATE),
    "-c:a",
    "pcm_s16le",
    output,
  }
end

--- Extract a mono 16 kHz WAV from any media file.
-- @return output path|nil, err
function M.extract_audio(ctx, input, output, opts)
  ctx = ctx or {}
  opts = opts or {}
  if type(input) ~= "string" or input == "" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no media file was given")
  end

  local executable, find_err = M.find(ctx)
  if not executable then
    return nil, find_err
  end

  local result = process.run(M.extract_argv(executable, input, output), {
    timeout_ms = opts.timeout_ms or 600000,
    poll_ms = opts.poll_ms or 100,
    is_cancelled = opts.is_cancelled,
    tag = "subtitle-studio-ffmpeg",
  })

  if result.cancelled then
    return nil, errors.new(errors.codes.CANCELLED, "audio extraction was cancelled")
  end
  if result.timed_out then
    return nil, errors.new(errors.codes.TIMEOUT, "audio extraction timed out")
  end
  if not result.ok then
    return nil, errors.new(errors.codes.EXEC_FAILED, "FFmpeg could not extract audio", {
      exit_code = result.exit_code,
      stderr = (result.stderr or ""):sub(1, 600),
    })
  end

  return output
end

--- True when a media path has a container FFmpeg is expected to read.
function M.is_media_path(path)
  local extension = tostring(path or ""):lower():match("%.([%w]+)$")
  if not extension then
    return false
  end
  local known = {
    mkv = true,
    mp4 = true,
    m4v = true,
    mov = true,
    avi = true,
    webm = true,
    wmv = true,
    flv = true,
    ts = true,
    m2ts = true,
    mp3 = true,
    wav = true,
    flac = true,
    m4a = true,
    aac = true,
    ogg = true,
    opus = true,
  }
  return known[extension] == true
end

return M

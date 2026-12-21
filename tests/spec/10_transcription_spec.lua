-- Tests for the local transcription pipeline.
--
-- FFmpeg and whisper.cpp are driven through mock CLIs (tests/fixtures/bin),
-- because whisper.cpp is not installed on the development machine. The mocks
-- reproduce the documented whisper.cpp `-oj`/`-of` contract; the README marks
-- real-binary behaviour as unverified.

local errors = require("subtitle_studio.core.errors")
local ffmpeg = require("subtitle_studio.transcription.ffmpeg")
local fs = require("subtitle_studio.core.fs")
local generator = require("subtitle_studio.transcription.generator")
local models = require("subtitle_studio.transcription.models")
local segmenter = require("subtitle_studio.transcription.segmenter")
local util = require("subtitle_studio.core.util")
local whisper = require("subtitle_studio.transcription.whisper")

local ROOT = _G.SUBTITLE_STUDIO_ROOT or "."
local BIN = ROOT .. "/tests/fixtures/bin"
local JSON_DIR = ROOT .. "/tests/fixtures/json"

local function mock(name)
  return fs.join(BIN, name)
end

local function tmpdir(tag)
  local dir = fs.mkdtemp("ss-" .. (tag or "transcribe"))
  assert_not_nil(dir)
  return dir
end

local function read_json_fixture(name)
  local raw, err = fs.read(fs.join(JSON_DIR, name))
  assert_not_nil(raw, tostring(err))
  return raw
end

-- ---------------------------------------------------------------------------
-- whisper.cpp adapter
-- ---------------------------------------------------------------------------

describe("transcription.whisper timestamps and segments", function()
  it("parses whisper.cpp timestamps", function()
    assert_equal(whisper.parse_timestamp("00:00:01,500"), 1500)
    assert_equal(whisper.parse_timestamp("00:00:01.500"), 1500)
    assert_equal(whisper.parse_timestamp("1:02:03,004"), 3723004)
    assert_equal(whisper.parse_timestamp(4200), 4200)
    assert_nil(whisper.parse_timestamp("nonsense"))
    assert_nil(whisper.parse_timestamp(nil))
  end)

  it("normalises a segment from offsets or timestamps", function()
    local from_offsets = whisper.segment_from_entry({
      offsets = { from = 1000, to = 2500 },
      text = "  Hello there.  ",
    })
    assert_equal(from_offsets, { start_ms = 1000, end_ms = 2500, text = "Hello there." })

    local from_timestamps = whisper.segment_from_entry({
      timestamps = { from = "00:00:02,000", to = "00:00:03,000" },
      text = "Second",
    })
    assert_equal(from_timestamps.start_ms, 2000)
    assert_equal(from_timestamps.end_ms, 3000)
  end)

  it("drops malformed and empty entries", function()
    assert_nil(whisper.segment_from_entry(nil))
    assert_nil(whisper.segment_from_entry({ text = "   " }))
    assert_nil(whisper.segment_from_entry({ text = "x", offsets = { from = 5, to = 4 } }))
    assert_nil(whisper.segment_from_entry({ text = "x" }))
  end)

  it("parses the whisper.cpp JSON transcript", function()
    local segments, err, document = whisper.parse_transcript(read_json_fixture("whisper-output.json"))
    assert_nil(err)
    assert_equal(#segments, 3)
    assert_equal(segments[1].text, "Good morning, everyone.")
    assert_equal(segments[1].start_ms, 1000)
    assert_equal(segments[3].end_ms, 9200)
    assert_not_nil(document.transcription)
  end)

  it("rejects output that is not a transcript", function()
    assert_returns_error(function()
      return whisper.parse_transcript("not json")
    end, errors.codes.PARSE_ERROR)
    assert_returns_error(function()
      return whisper.parse_transcript("[]")
    end, errors.codes.PARSE_ERROR)
  end)

  it("builds the documented whisper.cpp argv", function()
    local argv = whisper.transcribe_argv("/bin/whisper-cli", "/tmp/a.wav", {
      model = "/models/ggml-tiny.bin",
      language = "id",
      threads = 4,
      output_prefix = "/tmp/out",
    })
    assert_equal(argv, {
      "/bin/whisper-cli",
      "-m", "/models/ggml-tiny.bin",
      "-f", "/tmp/a.wav",
      "-l", "id",
      "-oj",
      "-of", "/tmp/out",
      "-t", "4",
    })

    local defaults = whisper.transcribe_argv("w", "a.wav", { model = "m", output_prefix = "p" })
    assert_equal(defaults[7], "auto")
    local has_threads = false
    for _, arg in ipairs(defaults) do
      if arg == "-t" then
        has_threads = true
      end
    end
    assert_false(has_threads, "no thread flag when threads is unset")
  end)

  it("requires a model and an input file", function()
    assert_returns_error(function()
      return whisper.transcribe({}, "/tmp/a.wav", {})
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return whisper.transcribe({}, "", { model = "m" })
    end, errors.codes.INVALID_ARGUMENT)
  end)

  it("transcribes through the mock CLI and reads its JSON", function()
    local dir = tmpdir("whisper")
    local output = fs.join(dir, "transcript")
    local segments, err = whisper.transcribe({ executable = mock("mock-whisper") }, "/tmp/fake.wav", {
      model = "/tmp/fake-model.bin",
      language = "en",
      output_prefix = output,
    })
    assert_nil(err, tostring(err and err.message))
    assert_equal(#segments, 3)
    assert_equal(segments[1].text, "Good morning, everyone.")
  end)
end)

-- ---------------------------------------------------------------------------
-- Whisper model discovery
-- ---------------------------------------------------------------------------

describe("transcription.models", function()
  local function model_dir(entries)
    local dir = tmpdir("models")
    for name, size in pairs(entries or {}) do
      fs.write_atomic(fs.join(dir, name), string.rep("x", size))
    end
    return dir
  end

  it("lists .bin models, largest first, ignoring everything else", function()
    local dir = model_dir({
      ["ggml-tiny.bin"] = 10,
      ["ggml-large-v3-turbo.bin"] = 30,
      ["README.md"] = 5,
    })
    local list, err = models.list(dir)
    assert_nil(err)
    assert_equal(#list, 2)
    assert_equal(list[1].name, "ggml-large-v3-turbo.bin")
    assert_equal(list[1].label, "large-v3-turbo")
    assert_equal(list[1].size_bytes, 30)
    assert_equal(list[2].label, "tiny")
  end)

  it("reports a missing directory and an empty directory", function()
    assert_returns_error(function()
      return models.list("/definitely/not/here")
    end, errors.codes.NOT_FOUND)

    assert_returns_error(function()
      return models.list(model_dir({ ["notes.txt"] = 3 }))
    end, errors.codes.NOT_FOUND)
  end)

  it("chooses only an existing model, by path, name or label", function()
    local dir = model_dir({ ["ggml-small.bin"] = 12 })
    local list = models.list(dir)
    assert_equal(models.choose(list, list[1].path).path, list[1].path)
    assert_equal(models.choose(list, "ggml-small.bin").path, list[1].path)
    assert_equal(models.choose(list, "small").path, list[1].path)
    assert_nil(models.choose(list, "large"))
    assert_nil(models.choose(list, ""))
  end)

  it("resolves the model directory from context, settings then default", function()
    local settings = { transcription = { model_dir = "/from/settings" } }
    assert_equal(models.model_dir({ model_dir = "/from/context" }, settings), "/from/context")
    assert_equal(models.model_dir({}, settings), "/from/settings")
    assert_equal(models.model_dir({}, { transcription = {} }), models.default_dir())
  end)

  it("builds dropdown items with an explicit placeholder", function()
    local dir = model_dir({ ["ggml-tiny.bin"] = 10 })
    local items, lookup = models.dropdown_items(models.list(dir))
    assert_equal(items[1], "Select a Whisper model")
    assert_equal(lookup[items[1]], "")
    assert_contains(items[2], "tiny")
    assert_equal(lookup[items[2]], fs.join(dir, "ggml-tiny.bin"))
  end)
end)

-- ---------------------------------------------------------------------------
-- Segmenter
-- ---------------------------------------------------------------------------

describe("transcription.segmenter", function()
  local function lengths(lines)
    local out = {}
    for index, line in ipairs(lines) do
      out[index] = util.u8_len(line.text)
    end
    return out
  end

  it("splits a long, fast segment at word boundaries", function()
    local text = string.rep("word ", 20)
    local lines = segmenter.split_segment({
      start_ms = 0,
      end_ms = 2000,
      text = text,
    }, { max_line_chars = 20, max_cps = 15, max_duration_ms = 3000 })

    assert_true(#lines > 1, "a 100-character line in 2s must be split")
    for _, line in ipairs(lines) do
      assert_true(util.u8_len(line.text) <= 20, "line over the character limit: " .. line.text)
      assert_true(line.end_ms > line.start_ms, "every line needs a duration")
    end
  end)

  it("never splits inside a word that fits on a line", function()
    local lines = segmenter.split_segment({
      start_ms = 0,
      end_ms = 4000,
      text = "extraordinary collaboration",
    }, { max_line_chars = 10, max_cps = 100, max_duration_ms = 9000 })
    for _, line in ipairs(lines) do
      assert_not_contains(line.text, "ext ra")
    end
    assert_true(#lines >= 2)
  end)

  it("merges adjacent fragments separated by a short gap", function()
    local lines = segmenter.merge({
      { start_ms = 1000, end_ms = 2000, text = "Hello" },
      { start_ms = 2100, end_ms = 3000, text = "there" },
    }, { merge_gap_ms = 250, max_line_chars = 42 })
    assert_equal(#lines, 1)
    assert_equal(lines[1].text, "Hello there")
    assert_equal(lines[1].end_ms, 3000)
  end)

  it("does not merge across a long gap or past the limits", function()
    local keep = segmenter.merge({
      { start_ms = 1000, end_ms = 2000, text = "Hello" },
      { start_ms = 5000, end_ms = 6000, text = "there" },
    }, { merge_gap_ms = 250 })
    assert_equal(#keep, 2)

    local too_long = segmenter.merge({
      { start_ms = 1000, end_ms = 2000, text = string.rep("a", 10) },
      { start_ms = 2050, end_ms = 3000, text = string.rep("b", 10) },
    }, { merge_gap_ms = 250, max_line_chars = 12 })
    assert_equal(#too_long, 2)
  end)

  it("clamps overlaps, negative times and too-short lines", function()
    local lines = segmenter.clamp({
      { start_ms = -100, end_ms = 500, text = "one" },
      { start_ms = 400, end_ms = 600, text = "two" },
    }, { min_duration_ms = 700 })
    assert_equal(lines[1].start_ms, 0)
    assert_true(lines[1].end_ms >= 700)
    assert_true(lines[2].start_ms > lines[1].end_ms, "lines must not overlap")
    assert_true(lines[2].end_ms - lines[2].start_ms >= 700)
  end)

  it("drops empty lines", function()
    assert_equal(#segmenter.clean({ { start_ms = 0, end_ms = 100, text = "   " } }), 0)
    assert_equal(segmenter.clean({ { start_ms = 0, end_ms = 100, text = "  hi  " } })[1].text, "hi")
  end)

  it("runs the full pipeline over whisper segments", function()
    local segments = whisper.parse_transcript(read_json_fixture("whisper-output.json"))
    local lines = segmenter.segment(segments, {})
    assert_equal(#lines, 3)
    assert_equal(lines[1].text, "Good morning, everyone.")
    assert_equal(lines[3].text, "Yes.")
    assert_true(lines[3].end_ms - lines[3].start_ms >= 700, "minimum duration is enforced")
  end)

  it("normalises raw whisper entries", function()
    local document = require("subtitle_studio.core.json").decode(read_json_fixture("whisper-output.json"))
    local lines = segmenter.from_whisper(document.transcription, {})
    assert_equal(#lines, 3)
    assert_equal(lines[2].text, "The train arrives at nine.")
  end)
end)

-- ---------------------------------------------------------------------------
-- FFmpeg
-- ---------------------------------------------------------------------------

describe("transcription.ffmpeg", function()
  it("builds the extraction argv", function()
    local argv = ffmpeg.extract_argv("/usr/bin/ffmpeg", "in file.mkv", "/tmp/out.wav")
    assert_equal(argv[1], "/usr/bin/ffmpeg")
    assert_equal(argv[8], "in file.mkv", "the path is one argv element, never a shell string")
    assert_equal(argv[#argv], "/tmp/out.wav")
    assert_contains(table.concat(argv, " "), "-ar 16000")
    assert_contains(table.concat(argv, " "), "pcm_s16le")
  end)

  it("recognises common media extensions", function()
    assert_true(ffmpeg.is_media_path("a.MKV"))
    assert_true(ffmpeg.is_media_path("a.mp3"))
    assert_false(ffmpeg.is_media_path("a.ass"))
    assert_false(ffmpeg.is_media_path(nil))
  end)

  it("requires a media path", function()
    assert_returns_error(function()
      return ffmpeg.extract_audio({}, "", "/tmp/out.wav")
    end, errors.codes.INVALID_ARGUMENT)
  end)

  it("extracts through the mock FFmpeg", function()
    local dir = tmpdir("ffmpeg")
    local output = fs.join(dir, "audio.wav")
    local exported = ffmpeg.extract_audio({ executable = mock("mock-ffmpeg") }, "/tmp/movie.mkv", output)
    assert_not_nil(exported)
    assert_true(fs.is_file(output))
    assert_equal(fs.read(output):sub(1, 4), "RIFF")
  end)
end)

-- ---------------------------------------------------------------------------
-- Generator
-- ---------------------------------------------------------------------------

describe("transcription.generator", function()
  local function media_file()
    local dir = tmpdir("media")
    local path = fs.join(dir, "clip.mkv")
    fs.write_atomic(path, "not real media")
    return path
  end

  local function model_directory(name)
    local dir = tmpdir("whisper-models")
    fs.write_atomic(fs.join(dir, name or "ggml-tiny.bin"), string.rep("m", 16))
    return dir
  end

  local function config(model_dir, extra)
    local cfg = { transcription = {
      max_line_chars = 42,
      max_cps = 20,
      min_duration_ms = 700,
      max_duration_ms = 7000,
      merge_gap_ms = 200,
      language = "auto",
      threads = 0,
    } }
    cfg.transcription.model_dir = model_dir or ""
    for key, value in pairs(extra or {}) do
      cfg.transcription[key] = value
    end
    return cfg
  end

  it("runs media -> WAV -> whisper -> segmented lines", function()
    local result, err = generator.generate(config(model_directory()), {
      media_path = media_file(),
      ffmpeg_executable = mock("mock-ffmpeg"),
      whisper_executable = mock("mock-whisper"),
    })
    assert_nil(err, tostring(err and err.message))
    assert_not_nil(result)
    assert_equal(#result.lines, 3)
    assert_equal(result.segments, 3)
    assert_equal(result.lines[1].text, "Good morning, everyone.")
    assert_contains(result.model, "ggml-tiny.bin")
    assert_equal(result.model_label, "tiny")
  end)

  it("picks the single available model automatically", function()
    local result = generator.generate(config(model_directory("ggml-small.bin")), {
      media_path = media_file(),
      ffmpeg_executable = mock("mock-ffmpeg"),
      whisper_executable = mock("mock-whisper"),
    })
    assert_equal(result.model_label, "small")
  end)

  it("requires an explicit choice when several models exist", function()
    local dir = model_directory("ggml-tiny.bin")
    fs.write_atomic(fs.join(dir, "ggml-large.bin"), string.rep("m", 32))
    assert_returns_error(function()
      return generator.generate(config(dir), {
        media_path = media_file(),
        ffmpeg_executable = mock("mock-ffmpeg"),
        whisper_executable = mock("mock-whisper"),
      })
    end, errors.codes.CONFIG_ERROR)
  end)

  it("rejects a selected model that is not installed", function()
    assert_returns_error(function()
      return generator.generate(config(model_directory(), { model = "ggml-large.bin" }), {
        media_path = media_file(),
        ffmpeg_executable = mock("mock-ffmpeg"),
        whisper_executable = mock("mock-whisper"),
      })
    end, errors.codes.NOT_FOUND)
  end)

  it("requires a media file that exists", function()
    assert_returns_error(function()
      return generator.generate(config(model_directory()), {})
    end, errors.codes.INVALID_ARGUMENT)
    assert_returns_error(function()
      return generator.generate(config(model_directory()), { media_path = "/nope/clip.mkv" })
    end, errors.codes.NOT_FOUND)
  end)

  it("reports missing model files with a hint", function()
    local err = assert_returns_error(function()
      return generator.generate(config(tmpdir("empty-models")), {
        media_path = media_file(),
        ffmpeg_executable = mock("mock-ffmpeg"),
        whisper_executable = mock("mock-whisper"),
      })
    end, errors.codes.NOT_FOUND)
    assert_not_nil(err.detail.hint)
  end)
end)

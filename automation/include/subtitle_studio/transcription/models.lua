-- subtitle_studio.transcription.models
--
-- Local Whisper model discovery.
--
-- whisper.cpp uses a single `.bin` file per model (e.g.
-- `ggml-large-v3-turbo.bin`). The plugin never downloads or invents model
-- files: it lists what is actually present in the configured directory and
-- only returns a selection that exists.

local errors = require("subtitle_studio.core.errors")
local fs = require("subtitle_studio.core.fs")
local paths = require("subtitle_studio.core.paths")
local util = require("subtitle_studio.core.util")

local M = {}

--- Default model directory inside the plugin data directory.
function M.default_dir()
  return fs.join(paths.data_dir(), "models")
end

--- Resolve the model directory for a context/settings pair.
function M.model_dir(ctx, settings)
  ctx = ctx or {}
  if type(ctx.model_dir) == "string" and ctx.model_dir ~= "" then
    return ctx.model_dir
  end
  local configured = settings and settings.transcription and settings.transcription.model_dir or ""
  if configured ~= "" then
    return configured
  end
  return M.default_dir()
end

--- List `.bin` models in a directory.
-- @return array of {path=, name=, label=, size_bytes=}, or nil, err
function M.list(model_dir)
  if type(model_dir) ~= "string" or model_dir == "" then
    return nil, errors.new(errors.codes.INVALID_ARGUMENT, "no model directory was given")
  end

  if not fs.is_dir(model_dir) then
    return nil, errors.new(errors.codes.NOT_FOUND, "the Whisper model directory does not exist", {
      path = model_dir,
    })
  end

  local names = fs.list_dir(model_dir)
  if not names then
    return nil, errors.new(errors.codes.IO_ERROR, "cannot read the Whisper model directory", { path = model_dir })
  end

  local models = {}
  for _, name in ipairs(names) do
    if name:lower():match("%.bin$") then
      local path = fs.join(model_dir, name)
      local size = fs.size(path) or 0
      models[#models + 1] = {
        path = path,
        name = name,
        label = (name:gsub("%.bin$", ""):gsub("^ggml%-", "")),
        size_bytes = size,
      }
    end
  end

  table.sort(models, function(a, b)
    if a.size_bytes ~= b.size_bytes then
      return a.size_bytes > b.size_bytes
    end
    return a.name < b.name
  end)

  if #models == 0 then
    return nil, errors.new(errors.codes.NOT_FOUND, "no Whisper .bin models were found", { path = model_dir })
  end

  return models
end

--- Choose a model by explicit path, file name or label.
-- Returns nil when nothing matches; the plugin never guesses a model.
function M.choose(models, wanted)
  if type(wanted) ~= "string" or wanted == "" then
    return nil
  end
  for _, model in ipairs(models or {}) do
    if model.path == wanted or model.name == wanted or model.label == wanted then
      return model
    end
  end
  return nil
end

--- Human readable list for error messages.
function M.describe(models)
  local names = {}
  for _, model in ipairs(models or {}) do
    names[#names + 1] = model.label
  end
  return table.concat(names, ", ")
end

--- Dropdown items and lookup for the settings/review UI.
function M.dropdown_items(models)
  local items = { "Select a Whisper model" }
  local lookup = { ["Select a Whisper model"] = "" }
  for _, model in ipairs(models or {}) do
    local label = string.format("%s (%s)", model.label, util.format_bytes(model.size_bytes))
    items[#items + 1] = label
    lookup[label] = model.path
  end
  return items, lookup
end

return M

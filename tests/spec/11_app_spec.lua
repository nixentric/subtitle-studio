-- Tests for app.lua: macro registration and the guard rails around the
-- handlers that are reachable without a live document.

local app = require("subtitle_studio.app")
local env = require("subtitle_studio.core.env")

local function fake_api(responses)
  local api = {
    macros = {},
    dialogs = {},
  }
  api.register_macro = function(name, description, fn)
    api.macros[#api.macros + 1] = { name = name, description = description, fn = fn }
  end
  api.dialog = {
    display = function(controls, buttons)
      api.dialogs[#api.dialogs + 1] = { controls = controls, buttons = buttons }
      local response = table.remove(responses or {}, 1)
      if response == nil then
        return "OK", {}
      end
      return response[1], response[2] or {}
    end,
  }
  return api
end

local function texts(dialog)
  local out = {}
  for _, control in ipairs(dialog.controls or {}) do
    if control.class == "label" then
      out[#out + 1] = tostring(control.label)
    end
  end
  return table.concat(out, "\n")
end

describe("app registration", function()
  it("names every macro under the Subtitle Studio menu", function()
    local count = 0
    for _, macro in pairs(app.MACROS) do
      count = count + 1
      assert_matches(macro.name, "^Subtitle Studio/")
      assert_true(type(macro.description) == "string" and macro.description ~= "")
    end
    assert_equal(count, 5)
  end)

  it("registers all macros with the host", function()
    local api = fake_api({})
    env.set(api)
    local registered = app.register()
    env.reset()

    assert_true(registered)
    assert_equal(#api.macros, 5)
    local names = {}
    for _, macro in ipairs(api.macros) do
      names[#names + 1] = macro.name
      assert_true(type(macro.fn) == "function")
    end
    assert_contains(table.concat(names, "\n"), "Subtitle Studio/AI Translate…")
    assert_contains(table.concat(names, "\n"), "Subtitle Studio/Generate Subtitles…")
    assert_contains(table.concat(names, "\n"), "Subtitle Studio/Settings…")
  end)

  it("does nothing outside Aegisub", function()
    env.reset()
    assert_false(app.register())
  end)
end)

describe("app handlers without a document", function()
  it("tells the user when there is nothing to translate", function()
    local api = fake_api({})
    env.set(api)
    app.translate({}, nil)
    env.reset()

    assert_equal(#api.dialogs, 1)
    assert_contains(texts(api.dialogs[1]), "no dialogue lines to translate")
  end)

  it("tells the user when there are no saved drafts", function()
    local api = fake_api({})
    env.set(api)
    app.review({}, nil)
    env.reset()

    assert_equal(#api.dialogs, 1)
    assert_contains(texts(api.dialogs[1]), "no saved translation drafts")
  end)

  it("tells the user when no media file was selected", function()
    local api = fake_api({ { nil, {} } })
    env.set(api)
    app.generate({}, nil)
    env.reset()

    assert_equal(#api.dialogs, 2, "prompt, then the message")
    assert_contains(texts(api.dialogs[2]), "No media file was selected")
  end)

  it("tells the user when there is nothing to proofread", function()
    local api = fake_api({})
    env.set(api)
    app.proofread({}, nil)
    env.reset()

    assert_equal(#api.dialogs, 1)
    assert_contains(texts(api.dialogs[1]), "no dialogue lines to proofread")
  end)
end)

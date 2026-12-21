-- Tests for subtitle_studio.core.json

local json = require("subtitle_studio.core.json")

describe("core.json encode", function()
  it("encodes scalars", function()
    assert_equal(json.encode(nil), "null")
    assert_equal(json.encode(true), "true")
    assert_equal(json.encode(false), "false")
    assert_equal(json.encode(0), "0")
    assert_equal(json.encode(-17), "-17")
    assert_equal(json.encode(1.5), "1.5")
    assert_equal(json.encode("hi"), '"hi"')
  end)

  it("escapes control characters and quotes", function()
    assert_equal(json.encode('a"b'), '"a\\"b"')
    assert_equal(json.encode("a\\b"), '"a\\\\b"')
    assert_equal(json.encode("a\nb"), '"a\\nb"')
    assert_equal(json.encode("\0"), '"\\u0000"')
    assert_equal(json.encode("\1"), '"\\u0001"')
    assert_equal(json.encode("\31"), '"\\u001f"')
  end)

  it("leaves UTF-8 bytes untouched", function()
    -- 日 = E6 97 A5, 本 = E6 9C AC, 語 = E8 AA 9E
    assert_equal(json.encode("日本語"), '"\230\151\165\230\156\172\232\170\158"')
    local decoded = json.decode(json.encode("日本語 — ok"))
    assert_equal(decoded, "日本語 — ok")
    assert_equal(#json.encode("日本語"), 11)
  end)

  it("encodes arrays and objects", function()
    assert_equal(json.encode({ 1, 2, 3 }), "[1,2,3]")
    assert_equal(json.encode({}), "[]")
    assert_equal(json.encode({ a = 1 }), '{"a":1}')
    assert_equal(json.encode(json.object({})), "{}")
    assert_equal(json.encode(json.array({})), "[]")
  end)

  it("sorts object keys for deterministic output", function()
    assert_equal(json.encode({ b = 1, a = 2 }), '{"a":2,"b":1}')
    assert_equal(json.encode({ z = 1, y = 2, x = 3 }), '{"x":3,"y":2,"z":1}')
  end)

  it("rejects cycles instead of hanging", function()
    local t = {}
    t.self = t
    local encoded, err = json.encode(t)
    assert_nil(encoded)
    assert_contains(tostring(err), "circular")
  end)

  it("rejects unsupported types", function()
    local encoded, err = json.encode({ fn = function() end })
    assert_nil(encoded)
    assert_contains(tostring(err), "function")
  end)

  it("encodes numbers exactly enough for cache round-trips", function()
    local encoded = json.encode({ start = 1234567890, cps = 17.25 })
    local decoded = json.decode(encoded)
    assert_equal(decoded.start, 1234567890)
    assert_equal(decoded.cps, 17.25)
  end)
end)

describe("core.json decode", function()
  it("decodes scalars", function()
    assert_equal(json.decode("true"), true)
    assert_equal(json.decode("false"), false)
    assert_equal(json.decode("0"), 0)
    assert_equal(json.decode("-0.5e2"), -50)
    assert_equal(json.decode('"x"'), "x")
    assert_equal(json.decode("null"), json.null)
  end)

  it("decodes nested structures", function()
    local value = json.decode('{"a":[1,{"b":null},[2,3]],"c":"d"}')
    assert_equal(value.a[1], 1)
    assert_equal(value.a[2].b, json.null)
    assert_equal(value.a[3][2], 3)
    assert_equal(value.c, "d")
  end)

  it("decodes escapes including surrogate pairs", function()
    assert_equal(json.decode('"a\\tb"'), "a\tb")
    assert_equal(json.decode('"\\u00e9"'), "é")
    assert_equal(json.decode('"\\ud83d\\ude00"'), "😀")
  end)

  it("preserves duplicate keys as last-wins", function()
    assert_equal(json.decode('{"a":1,"a":2}').a, 2)
  end)

  it("rejects malformed documents with positions", function()
    local cases = {
      "{",
      "[1,]",
      '{"a":}',
      '{"a" 1}',
      "{a:1}",
      "'single'",
      "01",
      "1.",
      "1e",
      '"unterminated',
      '"\\x"',
      "tru",
      "{} extra",
      '"a\nb"',
    }
    for _, text in ipairs(cases) do
      local value, err = json.decode(text)
      assert_nil(value, "expected rejection of: " .. text)
      assert_not_nil(err, "expected an error for: " .. text)
      assert_not_nil(err.message)
      assert_true(err.line >= 1)
      assert_true(err.column >= 1)
    end
  end)

  it("reports the line of the failure", function()
    local value, err = json.decode('{\n  "a": 1,\n  "b": oops\n}')
    assert_nil(value)
    assert_equal(err.line, 3)
  end)

  it("rejects lone surrogates", function()
    local value = json.decode('"\\ud83d"')
    assert_nil(value)
  end)

  it("enforces a depth limit", function()
    local deep = string.rep("[", 300) .. string.rep("]", 300)
    local value, err = json.decode(deep)
    assert_nil(value)
    assert_contains(err.message, "depth")
  end)

  it("rejects non-string input", function()
    local value, err = json.decode(nil)
    assert_nil(value)
    assert_contains(err.message, "string")
  end)
end)

describe("core.json round-trip", function()
  it("survives a realistic settings document", function()
    local doc = {
      version = 1,
      ai = { provider = "codex", model = "gpt-6.3-astra", effort = "medium", timeout_ms = 120000 },
      languages = { source = "ja", target = "en" },
      glossary = {
        { source = "先輩", target = "senpai", note = "honorific" },
      },
      flags = { debug = false, fallback = false },
    }
    local encoded = json.encode(doc, { indent = 2 })
    local decoded = json.decode(encoded)
    assert_equal(decoded, doc)
  end)

  it("keeps Unicode and ASS tags intact", function()
    local text = "{\\i1}日本語\\Nです{\\i0}"
    local encoded = json.encode({ text = text })
    assert_equal(json.decode(encoded).text, text)
  end)
end)

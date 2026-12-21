-- Tests for core.util, core.shell, core.hash

local util = require("subtitle_studio.core.util")
local shell = require("subtitle_studio.core.shell")
local hash = require("subtitle_studio.core.hash")

describe("core.util strings", function()
  it("trims ASCII whitespace", function()
    assert_equal(util.trim("  a b \n"), "a b")
    assert_equal(util.trim(""), "")
    assert_equal(util.trim(nil), nil)
  end)

  it("splits on plain separators", function()
    assert_equal(util.split("a|b|c", "|"), { "a", "b", "c" })
    assert_equal(util.split("a", "|"), { "a" })
    assert_equal(util.split("a||b", "|"), { "a", "", "b" })
    assert_equal(util.split("", "|"), { "" })
  end)

  it("does not interpret patterns in separators", function()
    assert_equal(util.split("a.b", "."), { "a", "b" })
    assert_equal(util.split("a%b", "%"), { "a", "b" })
  end)

  it("splits lines with CRLF", function()
    assert_equal(util.split_lines("a\r\nb\nc"), { "a", "b", "c" })
  end)

  it("tests prefixes and suffixes", function()
    assert_true(util.starts_with("hello", "he"))
    assert_false(util.starts_with("hello", "lo"))
    assert_true(util.ends_with("hello", "lo"))
    assert_false(util.ends_with("hi", "hello"))
  end)

  it("counts occurrences", function()
    assert_equal(util.count("aaaa", "aa"), 2)
    assert_equal(util.count("abc", "z"), 0)
  end)

  it("deep copies without aliasing", function()
    local source = { a = { b = 1 }, list = { 1, 2 } }
    local copy = util.deep_copy(source)
    copy.a.b = 2
    assert_equal(source.a.b, 1)
    assert_equal(copy.list[2], 2)
  end)

  it("merges defaults without clobbering user values", function()
    local merged = util.merge(
      { ai = { provider = "codex", timeout_ms = 5 } },
      { ai = { provider = "agy" } }
    )
    assert_equal(merged.ai.provider, "agy")
    assert_equal(merged.ai.timeout_ms, 5)
  end)

  it("fills defaults recursively", function()
    local dst = {}
    util.defaults(dst, { a = 1, nested = { b = 2 } })
    assert_equal(dst.a, 1)
    assert_equal(dst.nested.b, 2)
  end)

  it("clamps and rounds", function()
    assert_equal(util.clamp(5, 1, 3), 3)
    assert_equal(util.clamp(-1, 0, 3), 0)
    assert_equal(util.round(1.5), 2)
    assert_equal(util.round(-1.5), -2)
  end)
end)

describe("core.util UTF-8", function()
  it("counts characters not bytes", function()
    assert_equal(#"日本語", 9)
    assert_equal(util.u8_len("日本語"), 3)
    assert_equal(util.u8_len("abc"), 3)
    assert_equal(util.u8_len(""), 0)
    assert_equal(util.u8_len(nil), 0)
    assert_equal(util.u8_len("é"), 1)
    assert_equal(util.u8_len("😀"), 1)
  end)

  it("substrings by character index", function()
    assert_equal(util.u8_sub("日本語", 1, 1), "日")
    assert_equal(util.u8_sub("日本語", 2, 3), "本語")
    assert_equal(util.u8_sub("日本語", 2), "本語")
    assert_equal(util.u8_sub("日本語", 5, 6), "")
    assert_equal(util.u8_sub("abc", 1, 2), "ab")
  end)

  it("validates UTF-8", function()
    assert_true(util.u8_valid("日本語"))
    assert_true(util.u8_valid(""))
    assert_false(util.u8_valid("\255\254"))
    assert_false(util.u8_valid("\227\129"))
  end)

  it("sanitizes invalid sequences to U+FFFD", function()
    local cleaned = util.u8_sanitize("a\255b")
    assert_equal(cleaned, "a\239\191\189b")
    assert_true(util.u8_valid(cleaned))
  end)

  it("ellipsizes by characters", function()
    assert_equal(util.u8_ellipsize("abcdef", 10), "abcdef")
    assert_equal(util.u8_ellipsize("abcdef", 4), "a...")
    assert_equal(util.u8_len(util.u8_ellipsize("日本語ですよ", 4)), 4)
  end)
end)

describe("core.shell quoting", function()
  it("quotes plain words without decoration", function()
    assert_equal(shell.quote_posix("abc"), "abc")
    assert_equal(shell.quote_posix("a/b-c_d.e"), "a/b-c_d.e")
  end)

  it("quotes spaces and metacharacters", function()
    assert_equal(shell.quote_posix("a b"), "'a b'")
    assert_equal(shell.quote_posix("a;b"), "'a;b'")
    assert_equal(shell.quote_posix("$(rm -rf /)"), "'$(rm -rf /)'")
    assert_equal(shell.quote_posix("`id`"), "'`id`'")
    assert_equal(shell.quote_posix("a|b"), "'a|b'")
    assert_equal(shell.quote_posix("a&b"), "'a&b'")
  end)

  it("escapes embedded single quotes", function()
    assert_equal(shell.quote_posix("it's"), "'it'\\''s'")
  end)

  it("quotes empty strings and leading dashes", function()
    assert_equal(shell.quote_posix(""), "''")
    assert_equal(shell.quote_posix("--model"), "'--model'")
  end)

  it("keeps newlines inside quotes", function()
    local quoted = shell.quote_posix("a\nb")
    assert_equal(quoted, "'a\nb'")
  end)

  it("rejects argv with NUL bytes and non-strings", function()
    local ok, reason = shell.validate_argv({ "codex", "a\0b" })
    assert_nil(ok)
    assert_contains(reason, "NUL")

    ok, reason = shell.validate_argv({ "codex", 5 })
    assert_nil(ok)
    assert_contains(reason, "string")

    ok = shell.validate_argv({})
    assert_nil(ok)

    ok = shell.validate_argv({ "codex", "--model", "gpt" })
    assert_true(ok)
  end)

  it("joins argv safely", function()
    local command = shell.join({ "codex", "exec", "--model", "gpt 6", "prompt with $HOME" })
    assert_equal(command, "codex exec '--model' 'gpt 6' 'prompt with $HOME'")
  end)

  it("redacts credentials from log text", function()
    assert_contains(shell.redact("Authorization: Bearer abc.def"), "[REDACTED]")
    assert_not_contains(shell.redact("Authorization: Bearer abc.def"), "abc.def")
    assert_not_contains(shell.redact("key sk-abcdefghijklmnop"), "abcdefghijklmnop")
    assert_contains(shell.redact("ghp_aaaaaaaaaaaaaaaa"), "[REDACTED]")
    assert_equal(shell.redact("nothing here"), "nothing here")
  end)
end)

describe("core.hash", function()
  it("is deterministic and hex encoded", function()
    local a = hash.short("hello")
    local b = hash.short("hello")
    assert_equal(a, b)
    assert_matches(a, "^%x+$")
    assert_equal(#a, 16)
    assert_not_equal(hash.short("hello"), hash.short("hellp"))
  end)

  it("stays within exact double arithmetic", function()
    -- A long input must not lose precision (regression guard for the
    -- naive FNV-1a implementation).
    local long = string.rep("字幕テキスト", 500)
    local digest = hash.short(long)
    assert_equal(#digest, 16)
    assert_equal(digest, hash.short(long))
  end)

  it("builds unambiguous composite keys", function()
    assert_not_equal(hash.key({ "ab", "c" }), hash.key({ "a", "bc" }))
    assert_equal(hash.key({ "a", "b" }), hash.key({ "a", "b" }))
  end)

  it("distributes distinct inputs across buckets", function()
    local seen = {}
    local collisions = 0
    for i = 1, 2000 do
      local digest = hash.short("line " .. i)
      if seen[digest] then
        collisions = collisions + 1
      end
      seen[digest] = true
    end
    assert_equal(collisions, 0)
  end)
end)

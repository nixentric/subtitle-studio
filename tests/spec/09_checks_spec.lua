-- Tests for the deterministic subtitle quality checks.
--
-- These run locally with no provider and no network: they are the rules the
-- review screen can prove without trusting a model.

local checks = require("subtitle_studio.translation.checks")
local glossary = require("subtitle_studio.translation.glossary")

local function codes(issues)
  local out = {}
  for _, found in ipairs(issues) do
    out[#out + 1] = found.code
  end
  return out
end

local function find(issues, code)
  for _, found in ipairs(issues) do
    if found.code == code then
      return found
    end
  end
  return nil
end

describe("translation.checks text", function()
  it("passes a short, changed, well-formed translation", function()
    local issues = checks.check_text("Hello", "Halo", { max_line_chars = 42, max_cps = 20 })
    assert_equal(#issues, 0, table.concat(codes(issues), ","))
  end)

  it("rejects empty and invalid UTF-8", function()
    assert_equal(codes(checks.check_text("Hello", "")), { "empty" })
    assert_equal(codes(checks.check_text("Hello", "   ")), { "empty" })
    assert_equal(codes(checks.check_text("Hello", "\255\254")), { "invalid_utf8" })
  end)

  it("flags an unchanged translation as info, and can suppress it", function()
    local issues = checks.check_text("Hello", "Hello")
    local unchanged = find(issues, "unchanged")
    assert_not_nil(unchanged)
    assert_equal(unchanged.severity, "info")

    assert_nil(find(checks.check_text("Hello", "Hello", { require_change = false }), "unchanged"))
  end)

  it("flags a leftover formatting placeholder", function()
    local issues = checks.check_text("Hello", "Halo ⟦0⟧")
    local placeholder = find(issues, "placeholder_left")
    assert_not_nil(placeholder)
    assert_equal(placeholder.severity, "error")
  end)

  it("flags changed ASS markup but allows a faithful one", function()
    local changed = checks.check_text("{\\i1}Hello{\\i0}", "{\\b1}Halo{\\b0}")
    assert_not_nil(find(changed, "markup_changed"))
    assert_equal(find(changed, "markup_changed").severity, "error")

    local kept = checks.check_text("{\\i1}Hello{\\i0}", "{\\i1}Halo{\\i0}")
    assert_nil(find(kept, "markup_changed"))
  end)

  it("flags added or dropped line breaks", function()
    local dropped = checks.check_text("Hello\\Nthere", "Hello there")
    assert_not_nil(find(dropped, "line_breaks_changed"))
    assert_equal(find(dropped, "line_breaks_changed").severity, "error")
  end)

  it("flags an over-long line and an over-fast reading speed", function()
    local long = checks.check_text("Hi", string.rep("a", 50), { max_line_chars = 42 })
    local too_long = find(long, "too_long")
    assert_not_nil(too_long)
    assert_equal(too_long.detail.limit, 42)
    assert_equal(too_long.detail.length, 50)

    local fast = checks.check_text("Hi", "twelve chars!", { start_ms = 0, end_ms = 100, max_cps = 20 })
    assert_not_nil(find(fast, "too_fast"))
  end)

  it("flags a repeated word", function()
    local issues = checks.check_text("Hi", "very very good")
    local repeated = find(issues, "repeated_word")
    assert_not_nil(repeated)
    assert_equal(repeated.severity, "warning")
  end)

  it("flags a lost leading space as info", function()
    local issues = checks.check_text(" Hello", "Halo")
    local lost = find(issues, "leading_space_lost")
    assert_not_nil(lost)
    assert_equal(lost.severity, "info")

    assert_nil(find(checks.check_text(" Hello", " Halo"), "leading_space_lost"))
  end)

  it("warns when a glossary term present in the source is missing", function()
    local entries = glossary.normalize({
      { source = "server", target = "peladen" },
    })
    local missing = checks.check_text("The server is down", "Mesin mati", { glossary = entries })
    local issue = find(missing, "glossary_missing")
    assert_not_nil(issue)
    assert_equal(issue.detail.target_term, "peladen")

    local present = checks.check_text("The server is down", "Peladen mati", { glossary = entries })
    assert_nil(find(present, "glossary_missing"))
  end)

  it("does not check glossary terms absent from the source", function()
    local entries = glossary.normalize({ { source = "server", target = "peladen" } })
    local issues = checks.check_text("An apple", "Sebuah apel", { glossary = entries })
    assert_nil(find(issues, "glossary_missing"))
  end)
end)

describe("translation.checks collections", function()
  it("reports only lines that have issues", function()
    local reports = checks.check_lines({
      { id = "L1", source = "Hello", translation = "Halo" },
      { id = "L2", source = "Hello", translation = "" },
      { id = "L3", source = "Hello", translation = string.rep("x", 100) },
    }, { max_line_chars = 42 })
    assert_equal(#reports, 2)
    assert_equal(reports[1].id, "L2")
    assert_equal(reports[2].id, "L3")
  end)

  it("uses per-line timings for the speed check", function()
    local reports = checks.check_lines({
      { id = "L1", source = "Hi", translation = "twelve chars!", start_ms = 0, end_ms = 9000 },
      { id = "L2", source = "Hi", translation = "twelve chars!", start_ms = 0, end_ms = 100 },
    }, { max_cps = 20 })
    assert_equal(#reports, 1)
    assert_equal(reports[1].id, "L2")
  end)

  it("counts issues by severity", function()
    local counts = checks.count_by_severity({
      { issues = { { severity = "error" }, { severity = "warning" } } },
      { issues = { { severity = "warning" }, { severity = "info" } } },
    })
    assert_equal(counts, { error = 1, warning = 2, info = 1 })
  end)
end)

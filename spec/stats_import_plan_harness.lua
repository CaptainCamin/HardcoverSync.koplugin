-- The rules that turn KOReader's reading statistics into Hardcover history: plain data in, plain
-- steps out, no KOReader and no network.
--
-- Run with:  lua spec/stats_import_plan_harness.lua [plugin-root]

local PLUGIN = arg[1] or "."
package.path = PLUGIN .. "/?.lua;" .. PLUGIN .. "/?/init.lua;" .. package.path

local support = dofile(PLUGIN .. "/spec/support.lua")
support.preload_koreader_stubs()
local r = support.reporter()
local check = r.test

local Plan = require("hardcover/lib/stats_import_plan")

local DAY = 86400
local TZ = 11 * 3600 -- the owner's UTC+11

-- KOReader page_stat_data rows, `days` after 2026-01-05 (a Monday) at 21:00 local.
local MONDAY = Plan.dayNumber("2026-01-05")
-- One page visit: on its own it is a jump, not reading.
local function visit(days, page, total, duration)
  return { page = page, total_pages = total or 100, duration = duration or 60,
    start_time = (MONDAY + days) * DAY + 21 * 3600 - TZ }
end
-- Reading up to `page`: the ten pages before it and the page itself, as a reader turns them.
local function stat(days, page, total, duration)
  local rows = {}
  for i = 9, 0, -1 do rows[#rows + 1] = visit(days, page - i, total, duration) end
  return rows
end
-- stat() returns several rows; base() flattens nested row lists.
local function flatten(list)
  local out = {}
  for _, item in ipairs(list or {}) do
    if item.page then out[#out + 1] = item else for _, row in ipairs(item) do out[#out + 1] = row end end
  end
  return out
end

local function base(overrides)
  local input = {
    rows = {}, pages = 200, tz = TZ, granularity = "week", since = "2026-01-01", today = "2026-12-20",
    status_id = 2, open_reads = 1, read = { id = 7, started_at = nil, progress_pages = nil },
    remote_rows = {},
  }
  for key, value in pairs(overrides or {}) do input[key] = value end
  -- pairs() skips nil, so "not in the library" is spelled `library = false`
  input.rows = flatten(input.rows)
  if input.library == false then input.status_id, input.read, input.open_reads, input.library = nil, nil, 0, nil end
  return input
end

local function step(plan, kind)
  for _, s in ipairs(plan.steps or {}) do if s.kind == kind then return s end end
end

print("\n== days ==")

check("dates round-trip through day numbers", function()
  assert(Plan.dayString(Plan.dayNumber("2026-03-01")) == "2026-03-01")
  assert(Plan.dayNumber("1970-01-01") == 0)
  assert(Plan.dayNumber("2024-02-29") + 1 == Plan.dayNumber("2024-03-01"))
end)

check("rows are grouped by local day, keeping the furthest position", function()
  local days = Plan.days(flatten({ stat(0, 10), stat(0, 30), stat(1, 20) }), TZ)
  assert(#days == 2, #days .. " days")
  assert(days[1].day == "2026-01-05" and days[1].fraction == 0.3)
  assert(days[2].day == "2026-01-06" and days[2].fraction == 0.2)
end)

check("a late-night session counts on the reader's local day, not UTC's", function()
  -- 23:30 local on Jan 5 is 12:30Z on Jan 5; 00:30 local on Jan 6 is 13:30Z on Jan 5.
  local late = { page = 5, total_pages = 100, duration = 60, start_time = MONDAY * DAY + 23.5 * 3600 - TZ }
  local after = { page = 6, total_pages = 100, duration = 60, start_time = MONDAY * DAY + 24.5 * 3600 - TZ }
  local days = Plan.days({ late, after }, TZ)
  assert(days[1].day == "2026-01-05" and days[2].day == "2026-01-06")
end)

check("the device's offset gives the device's own date", function()
  local now = os.time()
  local offset = Plan.deviceOffset(now)
  assert(offset % 900 == 0 and math.abs(offset) <= 14 * 3600, offset)
  assert(Plan.dayString(math.floor((now + offset) / DAY)) == os.date("%Y-%m-%d", now))
end)

-- Paris in 2026: UTC+2 from 29 March to 25 October, else UTC+1.
local function paris(seconds)
  local from, to = Plan.dayNumber("2026-03-29") * DAY + 3600, Plan.dayNumber("2026-10-25") * DAY + 3600
  return (seconds >= from and seconds < to) and 7200 or 3600
end

-- Exercise backfill alone with the current page already synced.
local function backfill(overrides)
  overrides.read = { id = 7, progress_pages = 199 }
  return base(overrides)
end

check("with summer time, 23:30 is that day, and history is stamped 20:00 local", function()
  local late = Plan.dayNumber("2026-07-01") * DAY + 21.5 * 3600 -- 23:30 in Paris
  local days = Plan.days({ { page = 5, total_pages = 100, duration = 60, start_time = late } }, paris)
  assert(days[1].day == "2026-07-01", days[1].day)
  local rows = {}
  for page = 1, 10 do rows[#rows + 1] = { page = page, total_pages = 100, duration = 60, start_time = late } end
  local plan = Plan.forBook(backfill({ tz = paris, rows = rows }))
  assert(step(plan, "history").rows[1].action_at == Plan.dayNumber("2026-07-01") * DAY + 18 * 3600)
end)

check("glances under 5 seconds are ignored", function()
  local days = Plan.days(flatten({ stat(0, 10), visit(0, 99, 100, 2) }), TZ)
  assert(days[1].fraction == 0.1, tostring(days[1].fraction))
end)

-- n pages read one after another from `first`, on day `days`
local function run(days, first, n, total)
  local rows = {}
  for i = 0, n - 1 do rows[#rows + 1] = visit(days, first + i, total or 100) end
  return rows
end
local function join(...)
  local all = {}
  for _, rows in ipairs({ ... }) do for _, row in ipairs(rows) do all[#all + 1] = row end end
  return all
end

check("a jump to the back (notes, glossary, a peek at the ending) doesn't count as progress", function()
  local days = Plan.days(join(run(0, 1, 20), { visit(0, 95) }, { visit(0, 96) }), TZ)
  assert(days[1].fraction == 0.2, tostring(days[1].fraction))
end)

check("reading that starts in the middle (begun on another device) still counts", function()
  local days = Plan.days(run(0, 37, 10), TZ)
  assert(days[1].fraction == 0.46, tostring(days[1].fraction))
end)

check("picking a book up again mid-way: a page stayed on for a while counts on its own", function()
  local days = Plan.days({ visit(0, 37, 100, 120) }, TZ)
  assert(days[1].fraction == 0.37, tostring(days[1].fraction))
  assert(Plan.days({ visit(0, 37, 100, 30) }, TZ)[1].fraction == 0) -- a short look does not
end)

check("a look at the ending on day 1 stays a look, even after the book is read through later", function()
  local rows = { visit(0, 100, 100, 30) }
  for week = 0, 9 do
    for page = week * 10 + 1, week * 10 + 10 do rows[#rows + 1] = visit(week * 7 + 1, page) end
  end
  local days = Plan.days(rows, TZ)
  assert(days[1].fraction == 0, "day 1 counted " .. days[1].fraction)
  local plan = Plan.forBook(base({ summary = "complete", rows = rows }))
  assert(step(plan, "finish").date == Plan.dayString(MONDAY + 64), step(plan, "finish").date)
  assert(#step(plan, "history").rows >= 8)
end)

check("short looks at the same page do not add up to a stay", function()
  local rows = {}
  for week = 0, 3 do
    for page = week * 5 + 1, week * 5 + 5 do rows[#rows + 1] = visit(week * 7, page) end
    rows[#rows + 1] = visit(week * 7, 95, 100, 30)
  end
  local plan = Plan.forBook(base({ rows = rows }))
  assert(not plan.looks_finished)
  assert(step(plan, "page").pages == 40, step(plan, "page").pages)
end)

check("a page counts once most of the ten pages before it were read, even with a skipped page", function()
  local rows = join(run(0, 1, 10), run(0, 12, 5)) -- page 11 skipped
  assert(Plan.days(rows, TZ)[1].fraction == 0.16)
end)

check("a day with only a jump keeps the position reached before", function()
  local plan = Plan.forBook(backfill({ rows = join(run(0, 1, 30), { visit(7, 90) }, run(14, 31, 10)) }))
  local rows = step(plan, "history").rows
  assert(#rows == 2 and rows[2].pages == 80, #rows .. " rows, last " .. rows[#rows].pages)
end)

check("a font change (a new total) is compared as a fraction", function()
  local days = Plan.days(flatten({ stat(0, 50, 100), stat(1, 60, 300) }), TZ)
  assert(days[2].fraction == 0.2)
end)

print("\n== which books ==")

check("a book not on Hardcover is added first", function()
  local plan = Plan.forBook(base({ library = false, rows = { stat(0, 10) } }))
  assert(plan.steps[1].kind == "add", plan.steps[1].kind)
end)

check("Want to Read is moved to Currently Reading first", function()
  local plan = Plan.forBook(base({ status_id = 1, rows = { stat(0, 10) } }))
  assert(plan.steps[1].kind == "status" and plan.steps[1].status_id == 2)
end)

check("closed shelves get only history within the eligible period", function()
  local plan = Plan.forBook(base({ status_id = 3, read = { started_at = "2026-01-10", finished_at = "2026-01-19" },
    rows = { stat(0, 10), stat(7, 20), stat(14, 30), stat(21, 40) } }))
  assert(#plan.steps == 1 and #step(plan, "history").rows == 1)
  assert(step(plan, "history").rows[1].day == "2026-01-12")
  local dnf = Plan.forBook(base({ status_id = 5, rows = { stat(0, 10) } }))
  assert(#dnf.steps == 1 and step(dnf, "history"))
end)

check("several open reads are skipped", function()
  assert(Plan.forBook(base({ open_reads = 2, rows = { stat(0, 10) } })).skip:match("several open reads"))
end)

check("on hold books backfill without resuming them", function()
  local plan = Plan.forBook(base({ summary = "abandoned", rows = { stat(0, 10) } }))
  assert(#plan.steps == 1 and step(plan, "history"))
  local new = Plan.forBook(base({ library = false, summary = "abandoned", rows = { stat(0, 10) } }))
  assert(step(new, "add").status_id == 4 and not step(new, "start"))
end)

check("no reading statistics is a skip, not an empty plan", function()
  assert(Plan.forBook(base({ rows = {} })).skip == "no reading statistics")
end)

print("\n== start ==")

check("an empty start is set to the first reading day", function()
  local s = step(Plan.forBook(base({ rows = { stat(2, 10), stat(9, 20) } })), "start")
  assert(s and s.date == "2026-01-07", s and s.date)
end)

check("a later start is moved back, an earlier one is kept", function()
  local later = Plan.forBook(base({ read = { id = 7, started_at = "2026-02-01" }, rows = { stat(0, 10) } }))
  assert(step(later, "start").date == "2026-01-05")
  local earlier = Plan.forBook(base({ read = { id = 7, started_at = "2025-12-01" }, rows = { stat(0, 10) } }))
  assert(step(earlier, "start") == nil)
end)

check("a book started before `since` still gets its real start", function()
  local plan = Plan.forBook(base({ since = "2026-02-01", rows = { stat(0, 10), stat(40, 50) } }))
  assert(step(plan, "start").date == "2026-01-05")
end)

print("\n== history ==")

check("weekly: one entry per week, on its last reading day at 20:00 local", function()
  local plan = Plan.forBook(backfill({ rows = { stat(0, 10), stat(2, 20), stat(7, 30), stat(15, 40) } }))
  local rows = step(plan, "history").rows
  assert(#rows == 3, #rows .. " rows")
  assert(rows[1].day == "2026-01-07" and rows[2].day == "2026-01-12" and rows[3].day == "2026-01-20")
  assert(rows[1].action_at == (Plan.dayNumber("2026-01-07") * DAY + 20 * 3600 - TZ))
end)

check("pages are mapped by percentage onto the edition, with the page and percent before", function()
  local rows = step(Plan.forBook(backfill({ rows = { stat(0, 10), stat(7, 25) } })), "history").rows
  assert(rows[1].pages == 20 and rows[1].pages_was == 0, rows[1].pages .. "/" .. rows[1].pages_was)
  assert(rows[2].pages == 50 and rows[2].pages_was == 20)
  assert(rows[2].progress == 25 and rows[2].progress_was == 10)
end)

check("a backwards jump never lowers the page (running max), and no-gain weeks are left out", function()
  local rows = step(Plan.forBook(backfill({ rows = { stat(0, 50), stat(7, 5), stat(14, 60) } })), "history").rows
  assert(#rows == 2, #rows .. " rows")
  assert(rows[2].pages == 120 and rows[2].pages_was == 100)
end)

check("daily and monthly granularity", function()
  local rows = { stat(0, 10), stat(1, 20), stat(2, 30), stat(40, 40) }
  assert(#step(Plan.forBook(backfill({ granularity = "day", rows = rows })), "history").rows == 4)
  local monthly = step(Plan.forBook(backfill({ granularity = "month", rows = rows })), "history").rows
  assert(#monthly == 2 and monthly[1].day == "2026-01-07" and monthly[2].day == "2026-02-14")
end)

check("a months-long gap makes no empty entries", function()
  local rows = step(Plan.forBook(backfill({ rows = { stat(0, 10), stat(150, 20) } })), "history").rows
  assert(#rows == 2)
end)

check("only history from `since` on, but the first entry's `was` is the page before `since`", function()
  local rows = step(Plan.forBook(backfill({ since = "2026-02-01", rows = { stat(0, 10), stat(40, 30) } })),
    "history").rows
  assert(#rows == 1 and rows[1].pages == 60 and rows[1].pages_was == 20)
end)

check("the current period is left out", function()
  local today = Plan.dayString(MONDAY + 15)
  local rows = step(Plan.forBook(backfill({ today = today, rows = { stat(0, 10), stat(14, 20) } })), "history").rows
  assert(#rows == 1 and rows[1].day == "2026-01-05")
end)

check("an open book never gets its last page in history", function()
  local rows = step(Plan.forBook(backfill({ rows = { stat(0, 50), stat(7, 100) } })), "history").rows
  assert(rows[#rows].pages == 199, rows[#rows].pages)
end)

check("history stops before the earliest existing Hardcover row (already-synced books)", function()
  local plan = Plan.forBook(backfill({
    rows = { stat(0, 10), stat(7, 20), stat(14, 30) },
    remote_rows = { { action_at = "2026-01-10T09:00:00+00:00" }, { action_at = "2026-03-01T09:00:00+00:00" } },
  }))
  local rows = step(plan, "history").rows
  assert(#rows == 1 and rows[1].day == "2026-01-05", #rows .. " rows")
  assert(plan.cutoff == "2026-01-10", plan.cutoff)
end)

check("a stored cutoff wins over remote rows, so a resumed import keeps going", function()
  -- The import's own first chunk is on Hardcover now; it must not become the cutoff.
  local plan = Plan.forBook(backfill({
    cutoff = "2026-12-20",
    rows = { stat(0, 10), stat(7, 20), stat(14, 30) },
    remote_rows = { { action_at = "2026-01-05T09:00:00+00:00" } },
  }))
  local rows = step(plan, "history").rows
  assert(#rows == 2 and rows[1].day == "2026-01-12", #rows .. " rows")
end)

check("a period whose day already has a Hardcover row is not sent again", function()
  local plan = Plan.forBook(backfill({
    cutoff = "2026-12-20",
    rows = { stat(0, 10), stat(7, 20) },
    remote_rows = { { action_at = "2026-01-05T09:00:00+00:00" } },
  }))
  assert(#step(plan, "history").rows == 1)
end)

check("no history within a day of a Hardcover row, whatever the account's time zone", function()
  -- Hardcover keeps one progress row per read per day of the account's time zone and overwrites
  -- it on a second insert. Here the reader is in Paris and the account is on UTC+10: the finish
  -- row closes 6 January there (13:59Z), which is also the morning of 7 January in Sydney, where
  -- Paris's 5 January evening (19:00Z) falls too.
  local plan = Plan.forBook(backfill({
    tz = paris, granularity = "day", cutoff = "2026-12-20",
    rows = { stat(0, 10), stat(1, 20), stat(2, 30) },
    remote_rows = { { action_at = "2026-01-06T13:59:59.999999+00:00" } },
  }))
  local rows = step(plan, "history").rows
  assert(#rows == 1 and rows[1].day == "2026-01-07", #rows .. " rows, first " .. tostring(rows[1] and rows[1].day))
  assert(rows[1].pages_was == 40, rows[1].pages_was)
end)

check("a resumed import keeps the day after its last row when the clocks went forward", function()
  -- 28 and 29 March 2026 in Paris: the clocks go forward between them. The first chunk sent the
  -- 28th; planning again with that row on Hardcover must still send the 29th.
  local march28 = Plan.dayNumber("2026-03-28")
  local rows = {}
  for d = 0, 1 do
    for i = 9, 0, -1 do
      rows[#rows + 1] = { page = 10 * (d + 1) - i, total_pages = 100, duration = 60,
        start_time = (march28 + d) * DAY + 12 * 3600 }
    end
  end
  local input = { tz = paris, granularity = "day", cutoff = "2026-12-20", rows = rows }
  local first = step(Plan.forBook(backfill(input)), "history").rows
  assert(#first == 2, #first .. " rows")
  input.remote_rows = { { action_at = os.date("!%Y-%m-%dT%H:%M:%S+00:00", first[1].action_at) } }
  local again = step(Plan.forBook(backfill(input)), "history").rows
  assert(#again == 1 and again[1].day == "2026-03-29", #again .. " rows")
end)

check("an account ahead of the device: an entry less than a day away is never overwritten", function()
  -- device on UTC-4, account on UTC: the entry at 23:30Z on 12 December is on the account's
  -- 12 December, and so is 20:00 on the device's 11 December (00:00Z on the 12th)
  local dec11 = Plan.dayNumber("2026-12-11")
  local rows = {}
  for i = 9, 0, -1 do
    rows[#rows + 1] = { page = 20 - i, total_pages = 100, duration = 60, start_time = dec11 * DAY + 20 * 3600 }
  end
  local plan = Plan.forBook(backfill({ tz = -4 * 3600, granularity = "day", cutoff = "2026-12-20", today = "2026-12-20",
    rows = rows, remote_rows = { { action_at = "2026-12-12T23:30:00+00:00" } } }))
  assert(step(plan, "history") == nil, "a row was sent next to the existing entry")
end)

check("a re-read: only reading after the last finished read counts, and an old finish does not end it", function()
  -- read to the end in March 2024, then read again from December 2026, now at page 60 of 300
  local function reading(first_day, from, to)
    local rows = {}
    for page = from, to do
      rows[#rows + 1] = { page = page, total_pages = 300, duration = 60,
        start_time = (Plan.dayNumber(first_day) + math.floor((page - from) / 100)) * DAY + 12 * 3600 + page }
    end
    return rows
  end
  local rows = {}
  for _, r in ipairs(reading("2024-03-01", 1, 300)) do rows[#rows + 1] = r end
  for _, r in ipairs(reading("2026-12-08", 1, 60)) do rows[#rows + 1] = r end
  local plan = Plan.forBook(base({ granularity = "day", summary = "complete", after = "2024-03-03",
    read = { id = 8, started_at = "2026-12-10", progress_pages = 10 }, rows = rows,
    remote_rows = { { action_at = "2024-03-02T12:00:00+00:00" } } }))
  assert(step(plan, "finish") == nil, "the re-read was finished")
  assert(step(plan, "start").date == "2026-12-08", step(plan, "start").date)
  assert(step(plan, "page").pages == 40, step(plan, "page").pages)
  assert(not plan.looks_finished)
  assert(not step(plan, "history")) -- the page update owns the sole reread day
end)

check("history is sent in chunks of at most 50", function()
  local rows = {}
  for d = 0, 119 do rows[d + 1] = stat(d, 10 + d, 200) end -- a page further every day
  local plan = Plan.forBook(backfill({ granularity = "day", rows = rows }))
  local chunks = Plan.chunks(step(plan, "history").rows, 50)
  assert(#chunks == 3 and #chunks[1] == 50 and #chunks[3] == 20, #chunks .. " chunks")
end)

print("\n== current page and finish ==")

check("an open book: the current page is sent when KOReader is ahead", function()
  local plan = Plan.forBook(base({ read = { id = 7, progress_pages = 10 }, rows = { stat(0, 10), stat(7, 30) } }))
  local page = step(plan, "page")
  assert(page and page.pages == 60, page and page.pages)
  assert(step(plan, "finish") == nil)
end)

check("the current page is stamped like history (20:00 that day), so the day has one entry", function()
  local plan = Plan.forBook(base({ granularity = "day", rows = { stat(0, 10), stat(7, 30) } }))
  local rows = step(plan, "history").rows
  assert(#rows == 1 and step(plan, "page").action_at == rows[1].action_at + 7 * DAY)
end)

check("read today: the current page keeps the time of the last visit", function()
  local plan = Plan.forBook(base({ today = "2026-01-12", rows = { stat(0, 10), stat(7, 30) } }))
  local last = (MONDAY + 7) * DAY + 21 * 3600 - TZ
  assert(step(plan, "page").action_at == last, step(plan, "page").action_at - last)
end)

check("an open book: no page step when Hardcover is level or ahead", function()
  local plan = Plan.forBook(base({ read = { id = 7, progress_pages = 60 }, rows = { stat(0, 30) } }))
  assert(step(plan, "page") == nil)
end)

check("with KOReader as the source of truth, a Hardcover page further on is moved back", function()
  local plan = Plan.forBook(base({ koreader_wins = true, read = { id = 7, progress_pages = 160 }, rows = { stat(0, 30) } }))
  assert(step(plan, "page").pages == 60)
end)

check("finished in KOReader: a finish on the day it got there, and no page step", function()
  local plan = Plan.forBook(base({ summary = "complete", rows = { stat(0, 40), stat(7, 100), stat(9, 100) } }))
  assert(step(plan, "finish").date == "2026-01-12", step(plan, "finish").date)
  assert(step(plan, "page") == nil)
  assert(plan.steps[#plan.steps].kind == "finish")
end)

check("a finished book's history stops before the finish day (the finish writes that day)", function()
  local plan = Plan.forBook(base({ summary = "complete", rows = { stat(0, 40), stat(7, 60), stat(14, 100) } }))
  local rows = step(plan, "history").rows
  assert(#rows == 2 and rows[#rows].day == "2026-01-12", #rows .. " rows")
  assert(step(plan, "finish").date == "2026-01-19")
end)

check("past 95% without KOReader's status: flagged, finished only when ticked", function()
  local rows = { stat(0, 40), stat(7, 97) }
  local plan = Plan.forBook(base({ rows = rows }))
  assert(plan.looks_finished and step(plan, "finish") == nil)
  local ticked = Plan.forBook(base({ rows = rows, finish = true }))
  assert(step(ticked, "finish").date == "2026-01-12")
end)

check("no usable page count: preserve dates and omit page writes", function()
  for _, pages in ipairs({ false, 0, 1 }) do
    local plan = Plan.forBook(base({ pages = pages, rows = { stat(0, 10), stat(7, 30) } }))
    assert(plan.no_pages and step(plan, "start") and not step(plan, "history") and not step(plan, "page"))
    local done = Plan.forBook(base({ library = false, pages = pages, summary = "complete", rows = { stat(0, 90) } }))
    assert(step(done, "add") and step(done, "start") and step(done, "finish"))
  end
end)

check("page and finish respect nearby checkpoints, including across midnight", function()
  for _, kind in ipairs({ "page", "finish" }) do
    for _, at in ipairs({ "2026-01-12T01:00:00Z", "2026-01-13T02:00:00Z" }) do
      local plan = Plan.forBook(base({ rows = { stat(0, 10), stat(7, 100) },
        summary = kind == "finish" and "complete" or nil, remote_rows = { { action_at = at } } }))
      assert(not step(plan, kind) and plan.collision == kind)
      assert(#step(plan, "history").rows == 1)
    end
  end
end)

check("without a today, history is not cut off (and nothing breaks)", function()
  local plan = Plan.forBook(backfill({ today = false, rows = { stat(0, 10), stat(7, 30) } }))
  assert(#step(plan, "history").rows == 2)
end)

check("a week that runs into the cutoff still sends the days before it", function()
  -- Monday and Tuesday read, live sync from Wednesday (its row is the cutoff), Friday read again.
  local plan = Plan.forBook(base({ rows = { stat(0, 10), stat(1, 20), stat(4, 40) },
    remote_rows = { { action_at = "2026-01-07T09:00:00+00:00" } } }))
  local rows = step(plan, "history").rows
  assert(#rows == 1 and rows[1].day == "2026-01-06" and rows[1].pages == 40, #rows .. " rows")
end)

check("a finished book's last week still sends the days before the finish", function()
  local plan = Plan.forBook(base({ summary = "complete", rows = { stat(0, 20), stat(7, 50), stat(9, 100) } }))
  local rows = step(plan, "history").rows
  assert(rows[#rows].day == "2026-01-12" and rows[#rows].pages == 100, rows[#rows].day)
end)

check("Paused keeps its shelf and still gets its history", function()
  local plan = Plan.forBook(base({ status_id = 4, rows = { stat(0, 10), stat(7, 30) } }))
  assert(plan.steps[1].kind ~= "status" and step(plan, "history"))
end)

check("a first week with nothing counted makes no page-1 entry", function()
  local plan = Plan.forBook(base({ rows = { visit(0, 1), visit(0, 2) } }))
  assert(step(plan, "history") == nil and step(plan, "page") == nil)
end)

check("steps come in order: add, start, history, then page or finish", function()
  local plan = Plan.forBook(base({ library = false, summary = "complete",
    rows = { stat(0, 40), stat(7, 100) } }))
  local kinds = {}
  for _, s in ipairs(plan.steps) do kinds[#kinds + 1] = s.kind end
  assert(table.concat(kinds, ",") == "add,start,history,finish", table.concat(kinds, ","))
end)

check("Hardcover calendar dates distinguish adjacent finishes from collisions", function()
  local input = base({ summary = "complete", rows = { stat(7, 100) },
    remote_rows = { { action_at = "2026-01-12T02:00:00Z", journal_date = "2026-01-11" } } })
  assert(step(Plan.forBook(input), "finish"))
  input.remote_rows[1].journal_date = "2026-01-12"
  assert(Plan.forBook(input).collision == "finish")
end)

check("a genuine visit can clear a collision with the default stamp", function()
  local plan = Plan.forBook(base({ rows = { stat(7, 50) },
    remote_rows = { { action_at = "2026-01-11T09:30:00Z" } } }))
  assert(step(plan, "page").action_at == (MONDAY + 7) * DAY + 21 * 3600 - TZ)
end)

check("visits before a closed read began cannot qualify a brief last-page glance", function()
  local input = base({ status_id = 3, read = { started_at = "2026-01-12", finished_at = "2026-01-14" },
    rows = { stat(0, 99), visit(7, 100, 100, 10) } })
  assert(not step(Plan.forBook(input), "history"))
  input.rows = flatten({ stat(7, 99), visit(8, 100, 100, 10) })
  input.granularity = "day"
  local rows = step(Plan.forBook(input), "history").rows
  assert(#rows == 2 and rows[1].day == "2026-01-12" and rows[2].pages == 199)
end)

check("finish protection preserves the device day and spacing up to UTC+14", function()
  local function daily(zone)
    local visits = {}
    for d = 0, 2 do
      visits[#visits + 1] = { page = 20 + 40 * d, total_pages = 100, duration = 120,
        start_time = (MONDAY + d) * DAY + 12 * 3600 - zone }
    end
    return Plan.forBook(base({ tz = zone, granularity = "day", summary = "complete", rows = visits }))
  end
  local plan = daily(3600)
  local rows = step(plan, "history").rows
  assert(#rows == 2 and rows[2].action_at - rows[1].action_at == DAY)
  assert(math.floor((rows[2].action_at + 14 * 3600) / DAY) == MONDAY + 1)
  assert(step(plan, "finish").date == "2026-01-07")
  local west = daily(-11 * 3600)
  local earlier = step(west, "history").rows
  assert(west.finish_guard and #earlier == 1 and math.floor((earlier[1].action_at - 11 * 3600) / DAY) == MONDAY)
  assert(step(west, "finish").date == "2026-01-07")
end)

r.finish()

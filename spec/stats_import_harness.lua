-- The statistics import run against a stand-in Hardcover: which books it finds, the requests it
-- makes, stopping and starting again, failures, and the report.
--
-- Run with:  lua spec/stats_import_harness.lua [plugin-root]

local PLUGIN = arg[1] or "."
package.path = PLUGIN .. "/?.lua;" .. PLUGIN .. "/?/init.lua;" .. package.path

local support = dofile(PLUGIN .. "/spec/support.lua")
support.preload_koreader_stubs()
local r = support.reporter()
local check = r.test

local Plan = require("hardcover/lib/stats_import_plan")
local StatsImport = require("hardcover/lib/stats_import")

local DAY = 86400
local TZ = 3600
local MONDAY = Plan.dayNumber("2026-01-05")

-- Reading up to `page` on day `days` after MONDAY: the ten pages before it, as a reader turns them.
local function stat(rows, days, page, total)
  for i = 9, 0, -1 do
    rows[#rows + 1] = { page = page - i, total_pages = total or 100, duration = 60,
      start_time = (MONDAY + days) * DAY + 21 * 3600 - TZ }
  end
  return rows
end

local function iso(seconds) return os.date("!%Y-%m-%dT%H:%M:%S+00:00", seconds) end
local function seconds(text)
  local y, mo, d, h, mi, s = text:match("^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)")
  return Plan.dayNumber(string.format("%s-%s-%s", y, mo, d)) * DAY + h * 3600 + mi * 60 + s
end

-- A stand-in for Hardcover. It keeps one progress entry per read per day of the account's time
-- zone (UTC+10 here) and overwrites it on a second insert, as Hardcover does.
local ACCOUNT_TZ = 10 * 3600
local function hardcover()
  local hc = { records = {}, entries = {}, requests = 0, fail_fetch = 0, fail_writes = 0, imported = {}, next_id = 100 }
  local function nextId()
    hc.next_id = hc.next_id + 1
    return hc.next_id
  end
  local function entry(book_id, at, values)
    hc.entries[book_id] = hc.entries[book_id] or {}
    local day = math.floor((at + ACCOUNT_TZ) / DAY)
    for _, existing in ipairs(hc.entries[book_id]) do
      if math.floor((existing.at + ACCOUNT_TZ) / DAY) == day then
        -- the same page again (the current page on the day of the last history entry) is harmless
        if existing.values.pages ~= values.pages or existing.values.completion ~= values.completion then
          existing.overwritten = true
        end
        existing.at, existing.values = at, values
        return
      end
    end
    table.insert(hc.entries[book_id], { at = at, values = values })
  end
  local function record(book_id, status_id)
    local ub = { id = nextId(), book_id = book_id, status_id = status_id, privacy_setting_id = 3,
      edition_id = 7, user_book_reads = {} }
    hc.records[book_id] = ub
    return ub
  end
  local function read(ub, started_at, page)
    local rd = { id = nextId(), started_at = started_at, progress_pages = page, edition_id = 7,
      edition = { pages = 200 } }
    table.insert(ub.user_book_reads, rd)
    return rd
  end
  local function write()
    hc.requests = hc.requests + 1
    if hc.fail_writes > 0 then
      hc.fail_writes = hc.fail_writes - 1
      return false
    end
    return true
  end
  hc.record, hc.read = record, read

  hc.deps = {
    visits = function(ids)
      local rows = {}
      for _, id in ipairs(ids) do
        for _, row in ipairs(hc.visits[id] or {}) do rows[#rows + 1] = row end
      end
      return rows
    end,
    fetch = function(book_id)
      hc.requests = hc.requests + 1
      if hc.fail_fetch > 0 then
        hc.fail_fetch = hc.fail_fetch - 1
        return nil
      end
      local progress = {}
      for _, e in ipairs(hc.entries[book_id] or {}) do progress[#progress + 1] = iso(e.at) end
      return { user_book = hc.records[book_id] or false, progress = progress }
    end,
    privacy = function() return 1 end,
    add = function(book, _privacy, status_id)
      if not write() then return nil end
      hc.imported[book.book_id] = true
      read(record(book.book_id, status_id or 2), "2026-12-20", nil) -- Hardcover starts the read today
      return true
    end,
    status = function(ub)
      if not write() then return nil end
      ub.status_id = 2
      if #ub.user_book_reads == 0 then read(ub, "2026-12-20", nil) end
      return true
    end,
    add_read = function(ub, date)
      if not write() then return nil end
      read(ub, date, nil)
      return true
    end,
    start = function(rd, date)
      if not write() then return nil end
      rd.started_at = date
      return true
    end,
    history = function(book, _edition_id, privacy, rows)
      if not write() then return nil end
      hc.history_requests = (hc.history_requests or 0) + 1
      hc.privacy = privacy
      for _, row in ipairs(rows) do entry(book.book_id, row.action_at, row) end
      return #rows
    end,
    page = function(rd, _edition_id, pages, action_at)
      if not write() then return nil end
      rd.progress_pages = pages
      for _, ub in pairs(hc.records) do
        for _, candidate in ipairs(ub.user_book_reads) do
          if candidate == rd then entry(ub.book_id, action_at, { pages = pages }) end
        end
      end
      return true
    end,
    finish = function(rd, date)
      if not write() then return nil end
      rd.finished_at = date
      for _, ub in pairs(hc.records) do
        for _, candidate in ipairs(ub.user_book_reads) do
          if candidate == rd then
            ub.status_id = 3
            -- the completion entry, at the end of the finish day in the account's time zone
            entry(ub.book_id, (Plan.dayNumber(date) + 1) * DAY - ACCOUNT_TZ - 1, { completion = true })
          end
        end
      end
      return true
    end,
    cutoff = function(book_id) return hc.cutoffs[book_id] end,
    save_cutoff = function(book_id, day)
      hc.saves = (hc.saves or 0) + 1
      hc.cutoffs[book_id] = day
    end,
  }
  hc.cutoffs = {}
  hc.visits = {}
  return hc
end

local OPTIONS = { user_id = 42, granularity = "week", today = "2026-12-20", tz = TZ }

local function run(scan, limit)
  local steps = 0
  while not StatsImport.done(scan) do
    StatsImport.step(scan)
    steps = steps + 1
    if limit and steps >= limit then break end
    assert(steps < 1000, "the import does not end")
  end
  return scan
end

local function book(book_id, ids, extra)
  local b = { book_id = book_id, edition_id = 7, pages = 200, title = "Book " .. book_id, ids = ids or { book_id } }
  for k, v in pairs(extra or {}) do b[k] = v end
  return b
end

local function identity(text) return text end
local function template(text, ...)
  local args = { ... }
  return (text:gsub("%%(%d)", function(n) return tostring(args[tonumber(n)]) end))
end

print("\n== which books ==")

check("linked books are found by their KOReader checksum; two files of one book are read together", function()
  local files = {
    ["/books/a.epub"] = { book_id = 1, edition_id = 11, pages = 300, title = "A" },
    ["/books/a (2).epub"] = { book_id = 1, edition_id = 11, pages = 300, title = "A" },
    ["/books/b.epub"] = { book_id = 2, title = "B" },
    ["/books/never-opened.epub"] = { book_id = 3, title = "C" },
    ["/books/no-stats.epub"] = { book_id = 4, title = "D" },
  }
  local sidecars = {
    ["/books/a.epub"] = { md5 = "aaa" }, ["/books/a (2).epub"] = { md5 = "aa2", summary = "complete" },
    ["/books/b.epub"] = { md5 = "bbb", summary = "abandoned" }, ["/books/no-stats.epub"] = { md5 = "zzz" },
  }
  local stats = { aaa = { ids = { 10 } }, aa2 = { ids = { 12, 13 } }, bbb = { ids = { 20 } }, article = { ids = { 30 } },
    other = { ids = { 31 } } }
  local books, unlinked = StatsImport.match(files, stats, function(file) return sidecars[file] end)
  assert(#books == 2, #books .. " books")
  local a = books[1].book_id == 1 and books[1] or books[2]
  -- 13: the second record of a file whose title was edited in KOReader
  assert(#a.ids == 3 and a.summary == "complete" and a.pages == 300 and a.edition_id == 11)
  local b = a == books[1] and books[2] or books[1]
  assert(b.summary == "abandoned" and b.pages == nil)
  assert(unlinked == 2, unlinked .. " unlinked")
end)

check("a file that is not linked is left out, even with statistics", function()
  local books, unlinked = StatsImport.match({ ["/x.epub"] = { title = "no book id" } }, { m = { ids = { 1 } } },
    function() return { md5 = "m" } end)
  assert(#books == 0 and unlinked == 1)
end)

print("\n== importing ==")

check("a book not in the library: added (no feed post), started, history, then the page", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat(stat({}, 0, 20), 7, 60), 14, 100)
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1, #scan.imported .. " imported")
  assert(hc.imported[1], "added as imported")
  local rd = hc.records[1].user_book_reads[1]
  assert(rd.started_at == "2026-01-05", rd.started_at)
  assert(rd.progress_pages == 200 - 1 or rd.progress_pages == 199, tostring(rd.progress_pages))
  assert(hc.history_requests == 1 and hc.privacy == 3)
  -- The last day belongs to the page update alone.
  assert(#hc.entries[1] == 3 and not hc.entries[1][3].overwritten and hc.entries[1][3].values.pages == 199, #hc.entries[1] .. " entries")
end)

check("finished in KOReader: history, then the finish, and the finish entry is not overwritten", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat(stat({}, 0, 20), 7, 60), 8, 100)
  local scan = run(StatsImport.new({ book(1, nil, { summary = "complete" }) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1)
  local ub = hc.records[1]
  assert(ub.status_id == 3 and ub.user_book_reads[1].finished_at == "2026-01-13")
  -- the finish takes the place of a history entry on its day, as on Hardcover; the finish stays
  local last = hc.entries[1][#hc.entries[1]]
  assert(last.values.completion, "the finish entry was overwritten")
end)

check("Want to Read with no open read: moved to Currently Reading and a read started", function()
  local hc = hardcover()
  hc.record(1, 1)
  hc.visits[1] = stat(stat({}, 0, 20), 7, 60)
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1)
  local ub = hc.records[1]
  assert(ub.status_id == 2 and #ub.user_book_reads == 1 and ub.user_book_reads[1].started_at == "2026-01-05")
end)

check("over 50 history entries go in several requests", function()
  local hc = hardcover()
  local rows = {}
  for d = 0, 119 do stat(rows, d, 10 + d, 200) end
  hc.visits[1] = rows
  local scan = run(StatsImport.new({ book(1) }, hc.deps, { user_id = 42, granularity = "day", today = "2026-12-20", tz = TZ }))
  assert(#scan.imported == 1)
  assert(hc.history_requests == 3, hc.history_requests .. " history requests")
  assert(#hc.entries[1] == 120, #hc.entries[1] .. " entries") -- the page lands on the last day's entry
end)

check("the cutoff is stored once, for the account and open read", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 60)
  run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  local key = "42:1:" .. hc.records[1].user_book_reads[1].id .. ":"
  assert(hc.saves == 1 and hc.cutoffs[key] == "2026-12-20")
end)

check("stopped half way and started again: the same result, nothing sent twice", function()
  local function fresh()
    local hc = hardcover()
    local rows = {}
    for d = 0, 119 do stat(rows, d, 10 + d, 200) end
    hc.visits[1] = rows
    hc.visits[2] = stat(stat({}, 0, 20), 7, 60)
    return hc
  end
  local options = { user_id = 42, granularity = "day", today = "2026-12-20", tz = TZ }
  local whole = fresh()
  run(StatsImport.new({ book(1), book(2) }, whole.deps, options))

  local parts = fresh()
  local first = run(StatsImport.new({ book(1), book(2) }, parts.deps, options), 4)
  first.cancelled = true
  assert(StatsImport.done(first))
  local second = run(StatsImport.new({ book(1), book(2) }, parts.deps, options))
  assert(#second.imported == 2, #second.imported .. " imported")
  for id = 1, 2 do
    assert(#parts.entries[id] == #whole.entries[id], "book " .. id .. ": " .. #parts.entries[id] .. " entries")
    for _, e in ipairs(parts.entries[id]) do assert(not e.overwritten, "an entry was overwritten") end
  end
end)

check("run again after it finished: every book is up to date and nothing is sent", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 60)
  hc.visits[2] = stat(stat({}, 0, 20), 1, 100)
  local books = function() return { book(1), book(2, nil, { summary = "complete" }) } end
  run(StatsImport.new(books(), hc.deps, OPTIONS))
  local before = hc.requests
  local again = run(StatsImport.new(books(), hc.deps, OPTIONS))
  assert(#again.imported == 0 and #again.current == 2, #again.current .. " current")
  local text = StatsImport.summary(again, identity, template)
  assert(text:find("^No new reading history to import\n"), text)
  assert(hc.requests - before == 2, (hc.requests - before) .. " requests") -- one look at each book
end)

check("Hardcover not answering: the book is reported and the next one still goes", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 20)
  hc.visits[2] = stat(stat({}, 0, 20), 7, 60)
  hc.fail_fetch = 2
  local scan = run(StatsImport.new({ book(1), book(2) }, hc.deps, OPTIONS))
  assert(#scan.failed == 1 and scan.failed[1] == "Book 1")
  assert(#scan.imported == 1 and scan.imported[1] == "Book 2")
end)

check("one failed write is tried again; two in a row give the book up", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 60)
  hc.fail_writes = 1
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1)
  local hc2 = hardcover()
  hc2.visits[1] = stat(stat({}, 0, 20), 7, 60)
  hc2.fail_writes = 2
  local gave_up = run(StatsImport.new({ book(1) }, hc2.deps, OPTIONS))
  assert(#gave_up.failed == 1 and #gave_up.imported == 0)
end)

check("a book with no reading in its statistics is left out with a reason", function()
  local hc = hardcover()
  hc.visits[1] = {}
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.skipped == 1 and scan.skipped[1].reason == "no reading statistics")
  assert(hc.requests == 1)
end)

print("\n== report ==")

check("the report says what was imported, left out and what looks finished", function()
  local scan = StatsImport.new({}, {}, {})
  scan.imported = { "A", "B" }
  scan.current = { "C" }
  scan.skipped = { { title = "D", reason = "finished on Hardcover" } }
  scan.looks_finished = { "B" }
  local text = StatsImport.summary(scan, identity, template)
  local title = text:match("^[^\n]*")
  assert(title == "Imported the reading history of 2 books", title)
  assert(text:find("1 book was already up to date.", 1, true))
  assert(text:find("Left out D: already read on Hardcover.", 1, true))
  assert(text:find("look finished", 1, true) and text:find(": B.", 1, true))
end)

check("nothing new: the report says so instead of counting zero", function()
  local scan = StatsImport.new({}, {}, {})
  scan.current = { "A" }
  local text = StatsImport.summary(scan, identity, template)
  assert(text:find("^No new reading history to import\n") and text:find("1 book was already up to date.", 1, true), text)
end)

check("stopped before anything was sent: the report says so", function()
  local scan = StatsImport.new({}, {}, {})
  scan.cancelled = true
  assert(StatsImport.summary(scan, identity, template):find("^Import stopped\n"))
end)

check("a re-read on Hardcover: the earlier read's finish is passed on, and the re-read stays open", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  local old = hc.read(ub, "2026-01-05", 200)
  old.finished_at = "2026-01-06"
  hc.read(ub, "2026-12-01", 10)
  -- the first read to the end, then the re-read to 30%
  hc.visits[1] = stat(stat(stat(stat({}, 0, 50), 1, 100), 14, 20), 21, 30)
  local scan = run(StatsImport.new({ book(1, nil, { summary = "complete" }) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1)
  local reread = ub.user_book_reads[2]
  assert(not reread.finished_at and ub.status_id == 2, "the re-read was finished")
  assert(reread.started_at == "2026-01-19", reread.started_at)
  assert(reread.progress_pages == 60, tostring(reread.progress_pages))
end)

check("a stopped import says so", function()
  local scan = StatsImport.new({}, {}, {})
  scan.cancelled = true
  scan.imported = { "A" }
  local text = StatsImport.summary(scan, identity, template)
  assert(text:find("^Imported the reading history of 1 book\n") and text:find("Start it again", 1, true))
end)

check("shared checksums merge sidecars and keep distinct linked books", function()
  local files = { a = { book_id = 1 }, b = { book_id = 1 }, c = { book_id = 2 } }
  local books, missing = StatsImport.match(files, { m = { ids = { 7 } } }, function(file)
    return { md5 = "m", summary = file == "b" and "complete" or "abandoned" }
  end)
  assert(#books == 2 and missing == 0 and #books[1].ids == 1)
  assert(books[1].summary == "complete" and books[2].summary == "abandoned")
end)

check("only the preceding ten pages of this read qualify a quick visit", function()
  local rows = {}
  local function visit(page, day)
    table.insert(rows, { page = page, total_pages = 100, duration = 30, start_time = (MONDAY + day) * DAY + page })
  end
  for page = 90, 100 do visit(page, 0) end
  for page = 96, 100 do visit(page, 1) end
  assert(Plan.days(rows, TZ, MONDAY)[1].fraction == 0)
  visit(90, 1)
  assert(Plan.days(rows, TZ, MONDAY)[1].fraction == 1)
end)

check("a delayed read insert is sent once, even when the response is lost", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  hc.visits[1] = stat({}, 0, 50)
  local calls = 0
  hc.deps.add_read = function() calls = calls + 1 end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS), 5)
  assert(calls == 1 and not StatsImport.done(scan))
  hc.read(ub, "2026-01-05", nil)
  run(scan)
  assert(calls == 1 and #scan.imported == 1)
end)

check("an invisible insert times out without another insert", function()
  local hc = hardcover()
  hc.record(1, 2)
  hc.visits[1] = stat({}, 0, 50)
  local calls = 0
  hc.deps.add_read = function() calls = calls + 1; return true end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(calls == 1 and #scan.failed == 1 and scan.wrote)
end)

check("a failed second statistics query retries the whole book without writing", function()
  local hc = hardcover()
  local calls = 0
  local db = require("hardcover/lib/koreader_stats").open("mock", {
    open = function() return { prepare = function()
      calls = calls + 1
      if calls % 2 == 0 then error("unreadable") end
      local row = { 50, 100, MONDAY * DAY, 120 }
      return { bind = function() end, _ncol = function() return 4 end, close = function() end,
        step = function() local result = row; row = nil; return result end }
    end } end,
  })
  hc.deps.visits = function(ids) return db:visits(ids) end
  local scan = run(StatsImport.new({ book(1, { 1, 2 }) }, hc.deps, OPTIONS))
  assert(calls == 4 and #scan.failed == 1 and not scan.wrote)
end)

check("stopping after the first write identifies the partial book", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 50)
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS), 1)
  scan.cancelled = true
  assert(scan.wrote and StatsImport.summary(scan, identity, template):find("Partly imported: Book 1", 1, true))
end)

check("missing or invalid account privacy prevents library writes", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 50)
  local attempts = 0
  hc.deps.privacy = function()
    attempts = attempts + 1
    if attempts == 1 then return nil end
    return 99
  end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(attempts == 2 and not hc.records[1] and not scan.wrote and scan.awaiting_privacy)
  StatsImport.choosePrivacy(scan, "stop")
  assert(scan.cancelled and not scan.wrote)
end)

check("a recovered account lookup passes the verified setting into the insert", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 50)
  local attempts, add = 0, hc.deps.add
  hc.deps.privacy = function()
    attempts = attempts + 1
    if attempts == 1 then return nil end
    return "2"
  end
  hc.deps.add = function(b, privacy)
    assert(privacy == 2 and attempts == 2)
    return add(b)
  end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1 and hc.privacy == 3)
end)

check("missing book privacy never falls back to a public account", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  ub.privacy_setting_id = nil
  hc.read(ub, "2026-01-05", nil)
  hc.visits[1] = stat(stat({}, 0, 20), 7, 50)
  hc.deps.privacy = function() error("unexpected account lookup") end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(not scan.wrote and scan.awaiting_privacy and not hc.entries[1])
  hc.deps.make_private = function(record)
    record.privacy_setting_id = 3
    return record
  end
  StatsImport.choosePrivacy(scan, "private")
  run(scan)
  assert(#scan.imported == 1 and hc.privacy == 3)
end)

check("skip applies once per scan and leaves verified books alone", function()
  local hc = hardcover()
  for i = 1, 3 do hc.visits[i] = stat({}, 0, 50) end
  hc.record(3, 2)
  hc.deps.privacy = function() return nil end
  local scan = run(StatsImport.new({ book(1), book(2), book(3) }, hc.deps, OPTIONS))
  assert(scan.awaiting_privacy)
  StatsImport.choosePrivacy(scan, "skip")
  run(scan)
  assert(#scan.skipped == 2 and #scan.imported == 1 and not scan.awaiting_privacy)
  assert(run(StatsImport.new({ book(1) }, hc.deps, OPTIONS)).awaiting_privacy)
end)

check("private covers later affected books and survives a recovered lookup", function()
  local hc = hardcover()
  for i = 1, 2 do hc.visits[i] = stat({}, 0, 50) end
  local calls, add = 0, hc.deps.add
  hc.deps.privacy = function()
    calls = calls + 1
    if calls == 3 then return 1 end
    return nil
  end
  hc.deps.add = function(b, privacy)
    assert(privacy == 3)
    return add(b)
  end
  local scan = run(StatsImport.new({ book(1), book(2) }, hc.deps, OPTIONS))
  StatsImport.choosePrivacy(scan, "private")
  run(scan)
  assert(#scan.imported == 2 and not scan.awaiting_privacy)
end)

check("an unconfirmed private update cannot send history", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  ub.privacy_setting_id = nil
  hc.visits[1] = stat({}, 0, 50)
  hc.deps.make_private = function() return { privacy_setting_id = 3 } end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  StatsImport.choosePrivacy(scan, "private")
  run(scan)
  assert(scan.skipped[1].reason == "private not confirmed" and not hc.entries[1] and #ub.user_book_reads == 0)
end)

check("guesses must be confirmed before matching statistics", function()
  local files = { a = { book_id = 1, guessed_book_id = "1" }, b = { book_id = 2 } }
  local books, missing = StatsImport.match(files, { a = { ids = { 1 } }, b = { ids = { 2 } } },
    function(file) return { md5 = file } end)
  assert(#books == 1 and books[1].book_id == 2 and missing == 1)
end)

check("a successful waiting poll separates network failures", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  hc.visits[1] = stat({}, 0, 50)
  hc.deps.add_read = function() return true end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS), 1)
  for _i = 1, 2 do
    hc.fail_fetch = 1
    run(scan, 2)
    assert(not StatsImport.done(scan))
  end
  hc.read(ub, "2026-01-05", nil)
  run(scan)
  assert(#scan.imported == 1)
end)

check("a failed page after a confirmed batch reports partial and uncertain changes", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 50)
  hc.deps.page = function() return nil end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  local text = StatsImport.summary(scan, identity, template)
  assert(hc.history_requests == 1 and text:find("Partly imported: Book 1", 1, true))
  assert(text:find("Could not confirm changes to Book 1", 1, true))
  assert(not text:find("Could not import:", 1, true))
end)

check("no page count is reported before any remote write", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 50)
  local rd = hc.read(hc.record(1, 2), "2026-01-05", nil)
  rd.edition.pages = nil
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(not scan.wrote and StatsImport.summary(scan, identity, template):find("no usable page count"))
end)

check("a partially acknowledged batch is not reported as a completed import", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat(stat({}, 0, 10), 7, 20), 14, 50)
  hc.deps.history = function() return 1 end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.partial == 1 and #scan.uncertain == 1 and #scan.imported == 0)
end)

check("new books without pages keep start and finish dates", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 20), 7, 90)
  local add = hc.deps.add
  hc.deps.add = function(...)
    add(...)
    hc.records[1].user_book_reads[1].edition.pages = nil
    return true
  end
  local b = book(1, nil, { summary = "complete" })
  b.pages = nil
  local scan = run(StatsImport.new({ b }, hc.deps, OPTIONS))
  local rd = hc.records[1].user_book_reads[1]
  assert(rd.started_at == "2026-01-05" and rd.finished_at == "2026-01-12")
  assert(not hc.history_requests and StatsImport.summary(scan, identity, template):find("no usable page count"))
end)

check("private confirmation can lag several polls without another write", function()
  local hc = hardcover()
  local ub = hc.record(1, 2)
  ub.privacy_setting_id = nil
  hc.visits[1] = stat({}, 0, 50)
  local updates = 0
  hc.deps.make_private = function() updates = updates + 1; return { privacy_setting_id = 3 } end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  StatsImport.choosePrivacy(scan, "private")
  run(scan, 6)
  assert(updates == 1 and not StatsImport.done(scan))
  ub.privacy_setting_id = 3
  run(scan)
  assert(#scan.imported == 1 and updates == 1)
end)

check("retry only missing history after checking for delayed writes", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat(stat({}, 0, 10), 7, 20), 14, 50)
  local history, requests, missing = hc.deps.history
  hc.deps.history = function(b, edition, privacy, rows)
    if not requests then
      requests, missing = hc.requests, rows[2].action_at
      return history(b, edition, privacy, { rows[1] }), { [rows[1].action_at] = true }
    end
    assert(hc.requests >= requests + 10 and #rows == 1 and rows[1].action_at == missing)
    return history(b, edition, privacy, rows)
  end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1 and #hc.entries[1] == 3 and hc.history_requests == 2)
end)

check("closed read backfill leaves the latest finish and shelf untouched", function()
  local hc = hardcover()
  local ub = hc.record(1, 3)
  local rd = hc.read(ub, "2026-01-05", 200)
  rd.finished_at = "2026-01-19"
  hc.visits[1] = stat(stat(stat({}, 0, 10), 7, 20), 14, 100)
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#hc.entries[1] == 2 and rd.finished_at == "2026-01-19" and ub.status_id == 3)
  assert(#scan.imported == 1 and #ub.user_book_reads == 1 and rd.progress_pages == 200)
end)

check("a late journal response prevents a duplicate retry", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 10), 7, 50)
  local history = hc.deps.history
  hc.deps.history = function(...)
    history(...)
    return nil
  end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1 and hc.history_requests == 1 and #scan.uncertain == 0)
end)

check("on-hold books enter Paused without advancing an existing shelf", function()
  local hc = hardcover()
  hc.visits[1], hc.visits[2] = stat({}, 0, 10), stat({}, 0, 20)
  hc.record(2, 1)
  local scan = run(StatsImport.new({ book(1, nil, { summary = "abandoned" }),
    book(2, nil, { summary = "abandoned" }) }, hc.deps, OPTIONS))
  assert(hc.records[1].status_id == 4 and hc.records[2].status_id == 1)
  assert(#scan.imported == 2 and #hc.records[2].user_book_reads == 0 and hc.history_requests == 2)
end)

check("a delayed automatic read is never duplicated after adding or moving a book", function()
  for _, operation in ipairs({ "add", "status" }) do
    local hc = hardcover()
    hc.visits[1] = stat({}, 0, 40)
    if operation == "status" then hc.record(1, 1) end
    local fetch, mutate = hc.deps.fetch, hc.deps[operation]
    local writes, polls = 0, 0
    hc.deps[operation] = function(...)
      writes = writes + 1
      local result = mutate(...)
      local ub = hc.records[1]
      if #ub.user_book_reads == 0 then hc.read(ub, "2026-12-20", nil) end
      return result
    end
    hc.deps.fetch = function(id)
      local state = fetch(id)
      if writes > 0 then
        polls = polls + 1
        if polls == 1 and operation == "add" then state.user_book = false
        elseif polls <= 4 then
          state.user_book = { id = hc.records[id].id, status_id = 2, privacy_setting_id = 3, user_book_reads = {} }
        end
      end
      return state
    end
    hc.deps.add_read = function() error("inserted a second read") end
    local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
    assert(writes == 1 and #scan.imported == 1)
    local reads = hc.records[1].user_book_reads
    assert(#reads == 1 and reads[1].started_at == "2026-01-05" and reads[1].progress_pages == 80)
  end
end)

check("an invisible automatic read times out without a second insert", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 40)
  hc.deps.add = function() hc.record(1, 2); return true end
  hc.deps.add_read = function() error("inserted a second read") end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(#scan.failed == 1 and hc.requests <= 12 and not hc.entries[1])
end)

check("previous-day progress cannot occupy the finish date in the account zone", function()
  local hc = hardcover()
  hc.visits[1] = stat(stat({}, 0, 40), 1, 100)
  local fetch = hc.deps.fetch
  hc.deps.fetch = function(id)
    local state = fetch(id)
    for i, at in ipairs(state.progress) do
      local date = os.date("!%Y-%m-%d", hc.entries[id][i].at + ACCOUNT_TZ)
      state.progress[i] = { action_at = at, journal_date = date }
    end
    return state
  end
  local scan = run(StatsImport.new({ book(1, nil, { summary = "complete" }) }, hc.deps, OPTIONS))
  assert(#scan.imported == 1 and hc.records[1].status_id == 3)
  assert(hc.records[1].user_book_reads[1].finished_at == "2026-01-06")
  local entries = hc.entries[1]
  assert(#entries == 2 and entries[1].values.pages == 80 and entries[2].values.completion)
  assert(not entries[1].overwritten and not entries[2].overwritten)
end)

check("a lost add response is reconciled without repeating the write", function()
  local hc = hardcover()
  hc.visits[1] = stat({}, 0, 40)
  local add, fetch = hc.deps.add, hc.deps.fetch
  local writes, polls = 0, 0
  hc.deps.add = function(...)
    writes = writes + 1
    add(...)
    return nil
  end
  hc.deps.fetch = function(id)
    polls = polls + 1
    if polls <= 4 then return { user_book = false, progress = {} } end
    return fetch(id)
  end
  local scan = run(StatsImport.new({ book(1) }, hc.deps, OPTIONS))
  assert(writes == 1 and #scan.imported == 1 and #scan.uncertain == 0)
end)

r.finish()

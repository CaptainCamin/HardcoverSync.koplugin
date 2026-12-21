-- Turns KOReader's reading statistics for one book into the steps that put its history on
-- Hardcover. Plain data in, plain steps out: no KOReader, no network, no clock.
--
-- Input (Plan.forBook):
--   rows         KOReader page_stat_data rows: { page, total_pages, start_time, duration }
--   pages        the linked edition's page count
--   tz           the reader's UTC offset in seconds, or a function(utc_seconds) giving it (summer time),
--                such as Plan.deviceOffset
--   granularity  "day", "week" (Monday to Sunday) or "month"
--   since        "YYYY-MM-DD": history before this local day is not sent
--   today        "YYYY-MM-DD", local: the period holding it is not sent (it is still going on)
--   status_id    the Hardcover shelf, or nil when the book is not in the library
--   open_reads   how many unfinished reads the book has on Hardcover
--   read         the open read: { id, started_at, progress_pages }, or nil
--   remote_rows  this book's progress_updated rows on Hardcover: { action_at }, the import's own
--                included
--   cutoff       the stored cutoff from this book's first plan, if any (see below)
--   after        "YYYY-MM-DD", the finish of the book's last finished read on Hardcover: KOReader keeps
--                one record per file, so a re-read's statistics start with the earlier reads
--   summary      KOReader's sidecar status: "complete", "abandoned" or nil
--   finish       true when the reader ticked "looks finished"
--   koreader_wins  the current page follows KOReader even when Hardcover's is further
--
-- Output: { skip = reason } or { steps = {...}, cutoff = day, looks_finished = bool }
--   { kind = "add" }                          add to the library as Currently Reading
--   { kind = "status", status_id = 2 }        move Want to Read to Currently Reading
--   { kind = "start", date = day }            set the read's start
--   { kind = "history", rows = {...} }        progress_updated rows, oldest first:
--                                             { day, action_at, pages, pages_was, progress, progress_was }
--   { kind = "page", pages, action_at }       the current page (open books only)
--   { kind = "finish", date = day }           finish the read (moves the book to Read)
--
-- The cutoff: history stops before the earliest progress row already on Hardcover, so a book that
-- was synced only gets the past from before syncing began. It is worked out once and stored by the
-- caller; worked out again after a partial import, the import's own first rows would become the
-- cutoff and the rest would be dropped.

local Plan = {}

local DAY = 86400
local MIN_DURATION = 5       -- seconds; shorter page visits are glances, not reading
local LOOKS_FINISHED = 0.95
local EVENING = 20 * 3600    -- history rows are stamped 20:00 local

local STATUS = { WANT = 1, READING = 2, READ = 3, PAUSED = 4, DNF = 5 }

-- Days since 1970-01-01 for a civil date (proleptic Gregorian), with no os.time time zone games.
local function fromCivil(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

function Plan.dayNumber(text)
  local y, m, d = tostring(text):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
  if not y then return nil end
  return fromCivil(tonumber(y), tonumber(m), tonumber(d))
end

function Plan.dayString(number)
  return os.date("!%Y-%m-%d", number * DAY)
end

-- Seconds since the epoch for Hardcover's "2026-01-15T09:00:00+00:00" (or "Z", or a fraction).
local function isoSeconds(text)
  local y, mo, d, h, mi, s = tostring(text):match("^(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return nil end
  local t = fromCivil(tonumber(y), tonumber(mo), tonumber(d)) * DAY + h * 3600 + mi * 60 + s
  local sign, oh, om = tostring(text):match("([%+%-])(%d%d):?(%d%d)$")
  if sign then
    local offset = tonumber(oh) * 3600 + tonumber(om) * 60
    t = sign == "+" and t - offset or t + offset
  end
  return t
end

local function offsetAt(tz, seconds)
  if type(tz) == "function" then return tz(seconds) end
  return tz or 0
end

local function localDay(seconds, tz)
  return math.floor((seconds + offsetAt(tz, seconds)) / DAY)
end

-- The device's UTC offset at `seconds`, summer time included: KOReader's statistics are in UTC
-- and the reader's days are the device's.
function Plan.deviceOffset(seconds)
  local here = os.date("*t", seconds)
  local utc = os.date("!*t", seconds)
  utc.isdst = here.isdst
  return os.time(here) - os.time(utc)
end

local function periodKey(day_number, granularity)
  if granularity == "day" then return day_number end
  if granularity == "month" then
    local y, m = Plan.dayString(day_number):match("^(%d+)%-(%d+)")
    return tonumber(y) * 12 + tonumber(m)
  end
  return math.floor((day_number + 3) / 7) -- weeks run Monday to Sunday
end

-- A page is reading, not a jump, when most of the pages up to it were read before it: a look at the
-- notes, the glossary or the last chapter lands on a page or two on its own. "Before" is in time:
-- a page looked at on day one does not count later because the reader got there by then.
-- One visit of 90 s or more counts on its own: picking a book up again where it was left (on
-- paper, another device) lands on one page and stays there. Separate short looks never add up.
local WINDOW, NEEDED, DWELL = 10, 5, 90 -- 5 of the 10 pages ending at the page

-- One entry per local reading day, oldest first: { day, number, fraction, last }. `fraction` is
-- the furthest position reached by reading that day (0 when the day held only jumps).
function Plan.days(rows, tz)
  local visits = {}
  for _, row in ipairs(rows or {}) do
    local page, total = tonumber(row.page), tonumber(row.total_pages)
    local start, duration = tonumber(row.start_time), tonumber(row.duration) or 0
    if page and total and total > 0 and start and duration >= MIN_DURATION then
      visits[#visits + 1] = { page = page, total = total, start = start, duration = duration }
    end
  end
  table.sort(visits, function(a, b)
    if a.start ~= b.start then return a.start < b.start end
    return a.page < b.page
  end)

  local read = {} -- total_pages -> pages read so far
  local by_day = {}
  for _, visit in ipairs(visits) do
    local seen = read[visit.total] or {}
    read[visit.total] = seen
    seen[visit.page] = true
    local count = 0
    for q = visit.page - WINDOW + 1, visit.page do
      if seen[q] then count = count + 1 end
    end
    local number = localDay(visit.start, tz)
    local entry = by_day[number]
    if not entry then
      entry = { number = number, day = Plan.dayString(number), fraction = 0, last = visit.start }
      by_day[number] = entry
    end
    if visit.duration >= DWELL or count >= NEEDED then
      entry.fraction = math.max(entry.fraction, math.min(1, visit.page / visit.total))
    end
    entry.last = math.max(entry.last, visit.start)
  end
  local days = {}
  for _, entry in pairs(by_day) do days[#days + 1] = entry end
  table.sort(days, function(a, b) return a.number < b.number end)
  return days
end

function Plan.chunks(rows, size)
  local chunks = {}
  for index, row in ipairs(rows) do
    local chunk = math.floor((index - 1) / size) + 1
    chunks[chunk] = chunks[chunk] or {}
    table.insert(chunks[chunk], row)
  end
  return chunks
end

local function mapPage(fraction, pages)
  return math.max(1, math.floor(fraction * pages + 1e-9))
end

local function percent(page, pages)
  return math.floor(page * 10000 / pages + 0.5) / 100
end

function Plan.forBook(input)
  if input.status_id == STATUS.READ then return { skip = "finished on Hardcover" } end
  if input.status_id == STATUS.DNF then return { skip = "did not finish on Hardcover" } end
  if input.summary == "abandoned" then return { skip = "abandoned in KOReader" } end
  local days = Plan.days(input.rows, input.tz)
  -- a re-read: only the reading since the last finished read is this read's
  local after = Plan.dayNumber(input.after)
  if after then
    local since_finish = {}
    for _, entry in ipairs(days) do
      if entry.number > after then since_finish[#since_finish + 1] = entry end
    end
    days = since_finish
  end
  if #days == 0 then return { skip = "no reading statistics" } end
  if (input.open_reads or 0) > 1 then return { skip = "several open reads: tidy up on Hardcover first" } end
  -- Without a page count on Hardcover the read cannot hold a position (it shows 0%), so history
  -- goes in percent and no current page is sent.
  local pages = tonumber(input.pages)
  if pages and pages < 2 then pages = nil end

  -- The running max: a backwards jump (a look at the notes, a re-read of a chapter) never lowers it.
  local best = 0
  for _, entry in ipairs(days) do
    best = math.max(best, entry.fraction)
    entry.best = best
  end
  -- KOReader's "finished" cannot say which read it was about, so after an earlier read it also
  -- needs the end reached
  local finished = (input.summary == "complete" and (not after or best >= LOOKS_FINISHED))
    or (input.finish == true and best >= LOOKS_FINISHED)
  local finish_day
  for _, entry in ipairs(days) do
    if entry.best >= best then finish_day = entry.day; break end
  end

  local steps = {}
  local read = input.read
  if input.status_id == nil then
    steps[#steps + 1] = { kind = "add" }
  elseif input.status_id == STATUS.WANT then
    steps[#steps + 1] = { kind = "status", status_id = STATUS.READING }
  end
  local started = read and Plan.dayNumber(read.started_at)
  if not started or started > days[1].number then
    steps[#steps + 1] = { kind = "start", date = days[1].day }
  end

  -- Cutoff, and the rows Hardcover already has. Hardcover keeps one progress row per read per day
  -- of the account's time zone (not the reader's) and overwrites it on a second insert, even a
  -- finish's row, so nothing is sent less than a day from an existing row. The import's own rows
  -- are a whole number of days apart: all are stamped with one UTC offset (the last reading day's),
  -- so a change of the clocks never puts two of them 23 hours apart.
  local tz = input.tz
  local stamp_offset = offsetAt(tz, days[#days].number * DAY + EVENING)
  local function stamp(number) return number * DAY + EVENING - stamp_offset end
  local cutoff = Plan.dayNumber(input.cutoff)
  local remote_times = {}
  local earliest
  for _, row in ipairs(input.remote_rows or {}) do
    local seconds = isoSeconds(row.action_at)
    if seconds then
      remote_times[#remote_times + 1] = seconds
      local number = localDay(seconds, tz)
      -- an earlier read's rows say nothing about where this read's syncing began
      if not after or number > after then earliest = earliest and math.min(earliest, number) or number end
    end
  end
  local function nearRemote(seconds)
    for _, other in ipairs(remote_times) do
      if math.abs(other - seconds) < DAY then return true end
    end
    return false
  end
  local today = Plan.dayNumber(input.today)
  if not cutoff then cutoff = earliest or today end
  -- History is sent for days before the cutoff, and before the finish day (the finish covers it).
  local limit = cutoff or math.huge
  if finished then limit = math.min(limit, Plan.dayNumber(finish_day)) end

  -- History: the last reading day of each period, where the running max went up.
  local granularity = input.granularity or "week"
  local since = Plan.dayNumber(input.since) or -math.huge
  local current = today and periodKey(today, granularity)
  local last_of_period = {}
  local order = {}
  for _, entry in ipairs(days) do
    if entry.number < limit then -- a period running into the limit still sends its earlier days
      local key = periodKey(entry.number, granularity)
      if not last_of_period[key] then order[#order + 1] = key end
      last_of_period[key] = entry
    end
  end
  -- A position as a page (with a page count) or as a tenth of a percent (without one). An open book
  -- never reaches the end: the last page would finish the read.
  local function position(fraction)
    if fraction <= 0 then return 0 end -- nothing counted yet
    if pages then return math.min(mapPage(fraction, pages), pages - 1) end
    return math.min(math.floor(fraction * 1000 + 1e-9) / 10, 99.9)
  end
  local function asPercent(value)
    if pages then return percent(value, pages) end
    return value
  end

  local history = {}
  local shown = 0 -- the position the previous period ended on
  for _, key in ipairs(order) do
    local entry = last_of_period[key]
    local page = position(entry.best)
    if page > shown then
      local action_at = stamp(entry.number)
      if entry.number >= since and key ~= current and not nearRemote(action_at) then
        history[#history + 1] = {
          day = entry.day,
          action_at = action_at,
          pages = pages and page or nil, pages_was = pages and shown or nil,
          progress = asPercent(page), progress_was = asPercent(shown),
        }
      end
      shown = page
    end
  end
  if #history > 0 then steps[#steps + 1] = { kind = "history", rows = history } end

  if finished then
    steps[#steps + 1] = { kind = "finish", date = finish_day }
  elseif pages then
    local page = position(best)
    local have = read and tonumber(read.progress_pages) or 0
    -- Hardcover ahead is left alone, unless the reader said KOReader is the source of truth.
    if page > have or (input.koreader_wins and page ~= have) then
      -- stamped like history (20:00 that day), so its day gets one entry and not two; read today,
      -- the time of the last visit, as 20:00 may not have come yet
      local last = days[#days]
      local at = last.number == today and last.last
        or stamp(last.number)
      steps[#steps + 1] = { kind = "page", pages = page, action_at = at }
    end
  end

  return {
    steps = steps,
    cutoff = cutoff and Plan.dayString(cutoff) or nil,
    looks_finished = not finished and best >= LOOKS_FINISHED and input.summary ~= "complete",
    furthest = best,
  }
end

return Plan

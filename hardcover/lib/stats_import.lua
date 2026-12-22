-- Import KOReader's reading statistics into Hardcover: for each linked book, its reading history
-- as back-dated progress entries, then its current page or its finish (stats_import_plan.lua
-- decides what to send).
--
-- One request to Hardcover per step, so it runs under HardcoverMenu:runScan like the bulk link:
-- paced, shown with a progress bar, and stoppable. Before every write the book's state is read
-- again and the plan made again, so a lost answer is never sent twice and a stopped import can be
-- started again.
--
-- Everything that touches KOReader or the network is passed in (`deps`), so the import can be
-- driven from a spec.

local Plan = require("hardcover/lib/stats_import_plan")

local Hardcover = require("hardcover/lib/constants/hardcover")
local PRIVACY = Hardcover.PRIVACY
local StatsImport = {}

-- Seconds between steps. A step is two requests or more (a look, then a write) and Hardcover
-- allows about 60 a minute.
StatsImport.RATE = 3
-- History entries to a request.
StatsImport.CHUNK = 50
-- Steps for one book before it is given up on: only a guard against a loop, as a long history
-- takes one step per 50 days.
local MAX_STEPS = 200
-- Failed requests in a row before a book is given up on.
local MAX_ERRORS = 2
-- Wait through the observed read-after-write lag before retrying a missing row.
local VERIFY_POLLS = 10

-- Linked books with KOReader statistics, one entry per Hardcover book (two files of one book are
-- read together). `files`: { file = { book_id, edition_id, pages, title } }, the plugin's linked
-- books. `stats_books`: md5 -> { ids, title }, KOReader's statistics (a file whose title was
-- edited has more than one record). `read_sidecar(file)`: { md5, summary } from the book's KOReader
-- settings, or nil when it has none (never opened). Returns the books, by file name, and how many
-- books in the statistics are not linked.
function StatsImport.match(files, stats_books, read_sidecar)
  local names = {}
  for file in pairs(files or {}) do names[#names + 1] = file end
  table.sort(names)

  local books, by_book, used, seen, guessed = {}, {}, {}, {}, {}
  for _, file in ipairs(names) do
    local link = files[file]
    local book_id = type(link) == "table" and tonumber(link.book_id)
    local sidecar = book_id and read_sidecar(file)
    local md5 = sidecar and sidecar.md5
    local stats = md5 and stats_books[md5]
    if stats and tonumber(link.guessed_book_id) == book_id then
      guessed[md5] = link.title or stats.title or file
    elseif stats then
      used[md5] = true
      local book = by_book[book_id]
      if not book then
        book = { book_id = book_id, edition_id = tonumber(link.edition_id), pages = tonumber(link.pages),
          title = link.title or stats.title, ids = {} }
        by_book[book_id] = book
        seen[book_id] = {}
        books[#books + 1] = book
      end
      for _, id in ipairs(stats.ids) do
        if not seen[book_id][id] then
          seen[book_id][id] = true
          book.ids[#book.ids + 1] = id
        end
      end
      -- one file marked finished is enough; "abandoned" only counts when nothing says finished
      if sidecar.summary == "complete" or (sidecar.summary == "abandoned" and not book.summary) then
        book.summary = sidecar.summary
      end
    end
  end

  local unlinked = 0
  for md5 in pairs(stats_books or {}) do
    if not used[md5] then unlinked = unlinked + 1 end
  end
  local guesses = {}
  for md5, title in pairs(guessed) do
    if not used[md5] then guesses[#guesses + 1] = title end
  end
  table.sort(guesses)
  return books, unlinked, guesses
end

-- `books` from StatsImport.match. `deps`:
--   visits(ids)                   KOReader's page visits for those statistics ids
--   fetch(book_id)                { user_book = record or false, progress = { action_at, ... } },
--                                 or nil when Hardcover could not be asked
--   privacy()                     the account's default privacy, for books not in the library
--   add(book, privacy_setting_id, status_id) add as Currently Reading or Paused
--   make_private(user_book)       set privacy only and return the updated record
--   status(user_book)             move Want to Read to Currently Reading
--   add_read(user_book, date)     a new read started on `date`
--   start(read, date)             set the read's start
--   history(book, edition_id, privacy_setting_id, rows)  how many entries were written, or nil
--   page(read, edition_id, pages, action_at)
--   finish(read, date)
--   cutoff(key), save_cutoff(key, day)   the stored cutoff (see stats_import_plan.lua)
-- and options: user_id, granularity ("day", "week", "month"), today ("YYYY-MM-DD"), tz (seconds or a
-- function, see Plan.forBook).
function StatsImport.new(books, deps, options)
  return {
    books = books or {},
    deps = deps,
    options = options or {},
    index = 1,
    imported = {}, -- books something was sent for
    current = {},  -- books with nothing new to send
    skipped = {},  -- { title, reason }
    no_writes = {},
    notes = {},
    partial = {},
    uncertain = {},
    failed = {},   -- titles
    looks_finished = {}, -- titles past 95% that KOReader does not have as finished
    cancelled = false,
  }
end

function StatsImport.total(scan) return #scan.books end
-- A pause ends the progress loop, keeping the database and current book open.
function StatsImport.done(scan) return scan.cancelled or scan.awaiting_privacy or scan.index > #scan.books end

function StatsImport.position(scan) return math.min(scan.index - 1, #scan.books) end

local function isOpen(read)
  return type(read) == "table" and type(read.finished_at) ~= "string"
end

local function close(scan, book, outcome, reason)
  local uncertain = book.uncertain or book.history_unknown
  if uncertain then
    scan.uncertain[#scan.uncertain + 1] = book.title
    if outcome ~= "skipped" then outcome = "failed" end
  end
  if book.touched and (outcome == "failed" or outcome == "skipped") then
    scan.partial[#scan.partial + 1] = book.title
  end
  if outcome == "imported" or (outcome == "current" and book.touched) then
    scan.imported[#scan.imported + 1] = book.title
  elseif outcome == "current" then
    scan.current[#scan.current + 1] = book.title
  elseif outcome == "skipped" then
    scan.skipped[#scan.skipped + 1] = { title = book.title, reason = reason }
  else
    scan.failed[#scan.failed + 1] = book.title
    if not book.touched and not uncertain then scan.no_writes[#scan.no_writes + 1] = book.title end
  end
  if book.looks_finished then scan.looks_finished[#scan.looks_finished + 1] = book.title end
  book.rows, book.sent, book.attempts, book.pending = nil, nil, nil, nil
  scan.index = scan.index + 1
end

function StatsImport.choosePrivacy(scan, choice)
  if not scan.awaiting_privacy then return end
  scan.awaiting_privacy = nil
  scan.privacy_choice = choice
  local book = scan.books[scan.index]
  if choice == "skip" then
    close(scan, book, "skipped", "privacy unavailable")
  elseif choice == "private" then
    book.private_requested = true
  else
    scan.cancelled = true
  end
end

-- One request (after a read of the book's state). Returns true when it used the network.
function StatsImport.step(scan)
  local book = scan.books[scan.index]
  if not book then return false end
  local deps, options = scan.deps, scan.options

  book.steps = (book.steps or 0) + 1
  if book.steps > MAX_STEPS then
    close(scan, book, "failed")
    return false
  end

  local state = deps.fetch(book.book_id)
  if state and not book.rows then book.rows = deps.visits(book.ids) end
  if not state or not book.rows then
    book.errors = (book.errors or 0) + 1
    if book.errors >= MAX_ERRORS then close(scan, book, "failed") end
    return true
  end

  local user_book = state.user_book or nil
  local open_reads, read, after = 0, nil, nil
  local latest, previous
  for _, candidate in ipairs(user_book and user_book.user_book_reads or {}) do
    if isOpen(candidate) then
      open_reads = open_reads + 1
      read = candidate
    elseif type(candidate) == "table" and (not after or candidate.finished_at > after) then
      previous, latest, after = after, candidate, candidate.finished_at
    elseif type(candidate) == "table" and (not previous or candidate.finished_at > previous) then
      previous = candidate.finished_at
    end
  end
  if user_book and user_book.status_id == Hardcover.STATUS.FINISHED then
    if open_reads > 0 or (after and after == previous) then
      close(scan, book, "skipped", "ambiguous finish")
      return true
    end
    read, after = latest, previous
  end
  local remote_rows = {}
  for _, at in ipairs(state.progress or {}) do
    remote_rows[#remote_rows + 1] = type(at) == "table" and at or { action_at = at }
  end
  local edition = read and type(read.edition) == "table" and read.edition
  local pages = book.pages
  local target_edition = read and tonumber(read.edition_id) or user_book and tonumber(user_book.edition_id)
  if edition then
    pages = tonumber(edition.pages)
  elseif target_edition and target_edition ~= book.edition_id then
    pages = nil -- the local page count describes a different edition
  end
  -- Adding a Currently Reading book and moving one onto that shelf can both
  -- create a read. The shelf may appear several polls before its read does.
  if book.waiting then
    book.errors = 0
    local automatic = book.waiting ~= "start"
    local ready = open_reads > 0 and (not automatic or user_book.status_id == Hardcover.STATUS.READING)
    if not ready then
      book.wait_polls = (book.wait_polls or 0) + 1
      if book.wait_polls < VERIFY_POLLS then return true end
      -- Retry an unanswered shelf write once only if the original state still holds.
      local unchanged = (book.waiting == "add" and not user_book)
        or (book.waiting == "status" and user_book and user_book.status_id == Hardcover.STATUS.TO_READ)
      if not unchanged or book.uncertain ~= book.waiting or book.retried_shelf then
        close(scan, book, "failed")
        return true
      end
      book.retried_shelf = true
    elseif book.uncertain == book.waiting then
      book.uncertain = nil
      scan.wrote, book.touched = true, true
    end
    book.waiting, book.wait_polls = nil, nil
  end
  -- Shelf-only backfills may not have a read ID.
  local scope = read and read.id or (user_book and user_book.id and ("shelf-" .. user_book.id))
  local key = options.user_id and scope and table.concat({ options.user_id, book.book_id, scope, after or "" }, ":")
  local stored = key and deps.cutoff(key)

  local plan = Plan.forBook({
    rows = book.rows, pages = pages, tz = options.tz, granularity = options.granularity,
    today = options.today, status_id = user_book and user_book.status_id, open_reads = open_reads,
    read = read, remote_rows = remote_rows, cutoff = stored, summary = book.summary, after = after,
  })
  if plan.skip then
    close(scan, book, "skipped", plan.skip)
    return true
  end
  if (read or plan.history_only) and key and plan.cutoff and not stored then deps.save_cutoff(key, plan.cutoff) end
  book.looks_finished = plan.looks_finished or nil

  local note = scan.notes[scan.index] or { title = book.title }
  note.no_pages, note.history_only, note.closed = plan.no_pages, plan.history_only, plan.closed
  note.finish_guard = note.finish_guard or plan.finish_guard
  if note.nearby == nil then
    note.nearby, note.past_cutoff = plan.nearby, plan.past_cutoff
    note.ahead, note.no_position = plan.ahead, plan.no_position
  end
  scan.notes[scan.index] = note
  local step = plan.steps[1]
  if step and step.kind == "history" then
    local eligible = {}
    for _, row in ipairs(step.rows) do
      if not (book.sent and book.sent[row.action_at]) then eligible[#eligible + 1] = row end
    end
    step.rows = eligible
    if #eligible == 0 then step = plan.steps[2] end
  end
  if book.pending then
    -- Only retry still-eligible timestamps, on the same read, after repeated fresh polls.
    local missing = {}
    for at in pairs(book.pending) do
      if plan.existing[at] then
        book.sent[at], book.pending[at] = true, nil
        book.touched, scan.wrote = true, true
      end
    end
    if next(book.pending) then
      book.polls = book.polls + 1
      book.errors = 0
      if book.polls < VERIFY_POLLS then return true end
      if key == book.pending_key and step and step.kind == "history" then
        for _, row in ipairs(step.rows) do
          local at = row.action_at
          if book.pending[at] and book.attempts[at] < 2 then
            missing[#missing + 1] = row
            book.pending[at] = nil
          end
        end
      end
      for at in pairs(book.pending) do
        book.sent[at], book.unresolved = true, true
      end
    end
    book.pending = nil
    book.history_unknown = book.unresolved
    if #missing > 0 then step.rows = missing
    elseif book.unresolved then return true end
  end
  if not step then
    if plan.collision then
      close(scan, book, "skipped", plan.collision)
    elseif not book.touched and plan.no_pages then
      close(scan, book, "skipped", "no page count")
    else
      close(scan, book, "current")
    end
    return true
  end

  local edition_id = target_edition or book.edition_id
  -- An existing book can be more private than the account default. Never substitute
  -- one for the other. Retry before asking once for this scan.
  local privacy
  if user_book then
    privacy = tonumber(user_book.privacy_setting_id)
  elseif step.kind == "add" then
    local setting, err = deps.privacy()
    if err == "account changed" then
      close(scan, book, "failed")
      return true
    end
    privacy = tonumber(setting)
  end
  local unknown = privacy ~= PRIVACY.PUBLIC and privacy ~= PRIVACY.FOLLOWS and privacy ~= PRIVACY.PRIVATE
  if unknown and not book.private_requested then
    book.privacy_attempts = (book.privacy_attempts or 0) + 1
    if book.privacy_attempts < MAX_ERRORS then return true end
    if not scan.privacy_choice then
      scan.awaiting_privacy = true
      return true
    elseif scan.privacy_choice == "skip" then
      close(scan, book, "skipped", "privacy unavailable")
      return true
    end
    book.private_requested = true
  end
  local ok
  if book.private_requested and user_book and privacy ~= PRIVACY.PRIVATE then
    step = { kind = "privacy" }
    -- Do not send progress until the library record is confirmed private.
    if book.privacy_updated then
      book.errors = 0
      book.privacy_polls = (book.privacy_polls or 0) + 1
      if book.privacy_polls < VERIFY_POLLS then return true end
      close(scan, book, "skipped", "private not confirmed")
      return true
    else
      local updated = deps.make_private(user_book)
      ok = updated and tonumber(updated.privacy_setting_id) == PRIVACY.PRIVATE
      book.privacy_updated = ok
    end
  elseif step.kind == "add" then
    if book.private_requested then privacy = PRIVACY.PRIVATE end
    if step.status_id == Hardcover.STATUS.READING then book.waiting = "add" end
    ok = deps.add(book, privacy, step.status_id)
    if ok and book.private_requested then book.privacy_updated = true end
  elseif step.kind == "status" then
    if not read then book.waiting = "status" end
    ok = deps.status(user_book)
  elseif step.kind == "start" then
    if read then
      ok = deps.start(read, step.date)
    else
      book.waiting = "start"
      ok = deps.add_read(user_book, step.date)
    end
  elseif step.kind == "history" then
    local batch = Plan.chunks(step.rows, StatsImport.CHUNK)[1]
    local written, acknowledged = deps.history(book, edition_id, privacy, batch)
    book.sent = book.sent or {}
    book.attempts = book.attempts or {}
    local pending = {}
    for _, row in ipairs(batch) do
      local at = row.action_at
      book.attempts[at] = (book.attempts[at] or 0) + 1
      if written == #batch or (written and acknowledged and acknowledged[at]) then
        book.sent[at] = true
      else
        pending[at] = true
      end
    end
    if written and written > 0 then scan.wrote, book.touched = true, true end
    if written ~= #batch then
      scan.may_have_written, book.history_unknown = true, true
      book.pending, book.polls, book.pending_key = pending, 0, key
      return true
    end
    ok = true
  elseif step.kind == "page" then
    ok = read and deps.page(read, edition_id, step.pages, step.action_at)
  elseif step.kind == "finish" then
    ok = read and deps.finish(read, step.date)
  end

  if not ok then
    book.uncertain = step.kind
    scan.may_have_written = true
    book.errors = (book.errors or 0) + 1
    if book.errors >= MAX_ERRORS then close(scan, book, "failed") end
    return true
  end
  book.errors = 0
  if book.uncertain == step.kind then book.uncertain = nil end
  scan.wrote = true
  book.touched = true
  -- the page and the finish are always a book's last step
  if step.kind == "page" or step.kind == "finish" then close(scan, book, "imported") end
  return true
end

-- What the plan's skip reasons say on the report.
local function reasons(_)
  return {
    ["unknown finish"] = _("no reliable Hardcover finish date"),
    ["ambiguous finish"] = _("could not identify the finished read"),
    ["outside finished read"] = _("no earlier visits within the finished read"),
    ["private not confirmed"] = _("Hardcover did not confirm private visibility"),
    ["privacy unavailable"] = _("could not verify privacy settings"),
    ["no reading statistics"] = _("no reading recorded"),
    ["finished on Hardcover"] = _("already read on Hardcover"),
    ["several open reads: tidy up on Hardcover first"] = _("more than one open read on Hardcover"),
  }
end

-- The report at the end: its first line is the title (StatusDialogs.report). `_` and `T` are the
-- plugin's gettext and template functions.
function StatsImport.summary(scan, _, T)
  local lines = {}
  if #scan.imported == 0 then
    lines[1] = scan.cancelled and _("Import stopped")
      or (#scan.partial + #scan.uncertain + #scan.failed > 0 and _("Import incomplete"))
      or _("No new reading history to import")
  elseif #scan.imported == 1 then
    lines[1] = _("Imported the reading history of 1 book")
  else
    lines[1] = T(_("Imported the reading history of %1 books"), tostring(#scan.imported))
  end
  if scan.cancelled then lines[#lines + 1] = _("Stopped before the end. Start it again to go on.") end
  for _index, title in ipairs(scan.partial) do
    lines[#lines + 1] = T(_("Partly imported: %1."), title)
  end
  local partial = scan.cancelled and scan.books[scan.index]
  if partial and partial.touched then
    lines[#lines + 1] = T(_("Partly imported: %1."), partial.title)
  end
  local function unconfirmed(title)
    lines[#lines + 1] = T(_("Could not confirm changes to %1. Check Hardcover before retrying."), title)
  end
  for _index, title in ipairs(scan.uncertain) do unconfirmed(title) end
  if partial and (partial.uncertain or partial.history_unknown) then unconfirmed(partial.title) end
  if #scan.current == 1 then
    lines[#lines + 1] = _("1 book was already up to date.")
  elseif #scan.current > 1 then
    lines[#lines + 1] = T(_("%1 books were already up to date."), tostring(#scan.current))
  end
  if #scan.no_writes > 0 then
    lines[#lines + 1] = T(_("Could not import: %1. Try again later."), table.concat(scan.no_writes, ", "))
  end
  if scan.link_note then lines[#lines + 1] = scan.link_note end
  for index = 1, #scan.books do
    local note = scan.notes[index] or {}
    if note.no_pages then
      lines[#lines + 1] = T(_("Skipped page progress for %1: this edition has no usable page count."), note.title)
    end
    if note.closed then
      lines[#lines + 1] = T(_("Only history before the existing finish was eligible for %1. Reading dates and shelf unchanged."), note.title)
    elseif note.history_only then
      lines[#lines + 1] = T(_("History only for %1: on hold or marked did not finish. No current page or reading dates changed."), note.title)
    end
    if note.ahead then
      lines[#lines + 1] = T(_("Kept the later page already on Hardcover for %1."), note.title)
    elseif note.no_position then
      lines[#lines + 1] = T(_("Skipped progress for %1 because only brief page visits were recorded."), note.title)
    end
    if note.past_cutoff then
      lines[#lines + 1] = T(_("Skipped backfill for %1 from the start of existing Hardcover history onward."), note.title)
    end
    if note.finish_guard then
      lines[#lines + 1] = T(_("Skipped progress just before the finish of %1 to protect its finish date across time zones."), note.title)
    end
    if note.nearby then
      lines[#lines + 1] = T(_("Skipped progress near existing Hardcover entries for %1."), note.title)
    end
  end
  local said = reasons(_)
  for _index, skip in ipairs(scan.skipped) do
    if skip.reason == "page" then
      lines[#lines + 1] = T(_("Kept existing progress for %1. Current page unchanged."), skip.title)
    elseif skip.reason == "finish" then
      lines[#lines + 1] = T(_("Kept existing progress for %1. Finish date unchanged."), skip.title)
    elseif skip.reason ~= "no page count" then
      lines[#lines + 1] = T(_("Left out %1: %2."), skip.title, said[skip.reason] or skip.reason)
    end
  end
  if #scan.looks_finished > 0 then
    lines[#lines + 1] = T(_("These look finished but are not marked as finished in KOReader, so they stay on Currently Reading: %1."),
      table.concat(scan.looks_finished, ", "))
  end
  return table.concat(lines, "\n")
end

return StatsImport

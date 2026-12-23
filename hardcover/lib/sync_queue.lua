local HARDCOVER = require("hardcover/lib/constants/hardcover")

local Book = require("hardcover/lib/book")
local OfflineQueue = require("hardcover/lib/offline_queue")
local StatusSender = require("hardcover/lib/status_sender")
local ReadSender = require("hardcover/lib/read_sender")
local Actions = require("hardcover/lib/reading_actions")
local _t = require("hardcover/lib/table_util")

local SyncQueue = OfflineQueue.extend({})
SyncQueue.store_key = "pending"

-- Entries older than this were kept by file path (one per file); they are moved to the book's key
-- the first time the queue is read.
local function isBookKey(key)
  return type(key) == "string" and key:match("^%d+$") ~= nil
end

local STATUS_FIELDS = { "status_id", "status_updated_at", "finished_date", "passed_reading", "passed_reading_at", "from_status_id" }
local PAGE_FIELDS = { "mapped_page", "page_updated_at", "page_days", "first_page_date", "force_page", "reread", "conflict" }

-- Two entries for one book (it was read from two files): the one touched last is the base, and the
-- other adds its status or its page when that is newer, so neither a page nor a status is lost to the
-- other file's older one.
local function mergeEntries(a, b)
  local base, other = a, b
  if (tonumber(b.updated_at) or 0) > (tonumber(a.updated_at) or 0) then base, other = b, a end
  if other.status_id ~= nil and (base.status_id == nil
      or (tonumber(other.status_updated_at) or 0) > (tonumber(base.status_updated_at) or 0)) then
    for _, field in ipairs(STATUS_FIELDS) do base[field] = other[field] end
  end
  if other.mapped_page ~= nil and (base.mapped_page == nil
      or (tonumber(other.page_updated_at) or 0) > (tonumber(base.page_updated_at) or 0)) then
    for _, field in ipairs(PAGE_FIELDS) do base[field] = other[field] end
  end
  base.files = base.files or {}
  for file in pairs(other.files or {}) do base.files[file] = true end
  return base
end

local function migrate(pending)
  local old = {}
  for key, entry in pairs(pending) do
    if not isBookKey(key) then old[#old + 1] = { key = key, entry = entry } end
  end
  if #old == 0 then return false end
  table.sort(old, function(x, y) return tostring(x.key) < tostring(y.key) end)
  for _, item in ipairs(old) do
    pending[item.key] = nil
    local entry = item.entry
    local book_id = type(entry) == "table" and tonumber(entry.book_id)
    -- no book to send it to: it could not be sent before either
    if book_id and type(item.key) == "string" then
      entry.file, entry.files = item.key, { [item.key] = true }
      local key = tostring(book_id)
      pending[key] = pending[key] and mergeEntries(pending[key], entry) or entry
      if pending[key].file ~= item.key and (tonumber(pending[key].updated_at) or 0) <= (tonumber(entry.updated_at) or 0) then
        pending[key].file = item.key
      end
    end
  end
  return true
end

-- One entry per book, by Hardcover book id (as text): its queued page and status, and the file or
-- files it was read from (`file`: the last, `files`: all).
function SyncQueue:store()
  local pending = OfflineQueue.store(self)
  if not self.migrated then
    self.migrated = true
    local by_file = migrate(pending)
    local from_shelf = self:_takeShelfOps(pending)
    local actions_changed = false
    for _, entry in pairs(pending) do
      if type(entry) == "table" and not entry.actions then
        Actions.list(entry)
        actions_changed = true
      end
    end
    if by_file or from_shelf or actions_changed then self:persist() end
  end
  return pending
end

function SyncQueue:pending()
  return self:store()
end

-- Shelf changes were kept apart (ShelfQueue, "shelf_ops", by book id) until they moved in here: a status
-- or a removal is a change to one book, like its page. Each becomes the book's status (or removal) unless
-- the book already waits with a newer change; on a tie the one already here stands.
function SyncQueue:_takeShelfOps(pending)
  local ops = self.settings:readSetting("shelf_ops")
  if type(ops) ~= "table" then return false end
  local list = {}
  for _, op in pairs(ops) do
    local kind_ok = type(op) == "table" and tonumber(op.book_id)
      and (op.kind == "remove" or (op.kind == "status" and tonumber(op.status_id)))
    if kind_ok then list[#list + 1] = op end
  end
  table.sort(list, function(a, b) return tonumber(a.book_id) < tonumber(b.book_id) end)
  for _, op in ipairs(list) do
    local key = tostring(tonumber(op.book_id))
    local entry = type(pending[key]) == "table" and pending[key] or nil
    local have = entry and (tonumber(entry.remove_at) or tonumber(entry.status_updated_at))
    if not (entry and (entry.remove or entry.status_id ~= nil) and (tonumber(op.at) or 0) <= (have or 0)) then
      local from = tonumber(op.from_status_id) or 0
      if op.kind == "remove" then
        pending[key] = {
          book_id = tonumber(op.book_id), user_id = op.user_id, user_book_id = op.user_book_id, title = op.title,
          from_status_id = from, remove = true, remove_at = tonumber(op.at) or os.time(),
          file = entry and entry.file, files = entry and entry.files, updated_at = tonumber(op.at) or os.time(),
          held = op.held, reason = op.reason, failures = op.failures,
        }
      else
        entry = entry or { book_id = tonumber(op.book_id), user_id = op.user_id }
        entry.remove, entry.remove_at = nil, nil
        entry.title = op.title or entry.title
        entry.user_book_id = op.user_book_id or entry.user_book_id
        entry.edition_id = op.edition_id or entry.edition_id
        entry.status_id, entry.status_updated_at = tonumber(op.status_id), tonumber(op.at) or os.time()
        entry.from_status_id, entry.passed_reading, entry.finished_date = from, op.passed_reading, op.finished_date
        entry.passed_reading_at = op.passed_reading_at
        entry.held, entry.reason, entry.failures = op.held, op.reason, op.failures
        entry.updated_at = math.max(tonumber(entry.updated_at) or 0, tonumber(op.at) or 0)
        pending[key] = entry
      end
    end
  end
  self.settings:saveSetting("shelf_ops", nil)
  return true
end

-- The key of the entry for `ref`: a book id, an entry's key, or a file it was read from; nil when
-- there is none.
function SyncQueue:keyOf(ref)
  if ref == nil then return nil end
  if type(ref) == "number" then return tostring(ref) end
  local pending = self:pending()
  if pending[ref] ~= nil then return ref end
  for key, entry in pairs(pending) do
    if type(entry) == "table" and type(entry.files) == "table" and entry.files[ref] then return key end
  end
  return nil
end

-- Take the entry for `ref` out of the queue (not persisted).
function SyncQueue:_drop(ref)
  local key = self:keyOf(ref)
  if key then self:pending()[key] = nil end
end

-- a malformed entry (a hand edit, a merged settings file) is not something to send
function SyncQueue:valid(entry)
  return not self:isEmpty(entry)
end

-- `ref`: the book id, an entry's key, or a file the book was read from.
function SyncQueue:get(ref)
  local key = self:keyOf(ref)
  return key and self:pending()[key] or nil
end

-- A malformed entry (a hand edit, a merged settings file) counts as empty so
-- one bad value cannot make every queue check throw.
function SyncQueue:isEmpty(entry)
  if type(entry) ~= "table" then return true end
  if entry.mapped_page ~= nil or entry.status_id ~= nil or entry.remove then return false end
  return #Actions.readActions(entry) == 0
end

function SyncQueue:hasPending(filepath)
  if filepath then
    return not self:isEmpty(self:get(filepath))
  end

  for _, entry in pairs(self:pending()) do
    if not self:isEmpty(entry) then
      return true
    end
  end
  return false
end

-- How many books are waiting to be sent as finished. A reading goal counts these
-- on top of what the server has counted, so finishing a book offline moves the
-- number straight away.
function SyncQueue:finishedCount()
  local count = 0
  for _, entry in pairs(self:pending()) do
    if type(entry) == "table" and entry.status_id == HARDCOVER.STATUS.FINISHED then
      count = count + 1
    end
  end
  return count
end

-- The keys of the entries with something to send, in a stable order.
function SyncQueue:keys()
  local keys = {}
  for key, entry in pairs(self:pending()) do
    if not self:isEmpty(entry) then
      table.insert(keys, key)
    end
  end
  -- pairs() order is arbitrary; a stable order keeps flushes reproducible
  table.sort(keys, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
  return keys
end

-- The status waiting for the book (by Hardcover book id, whichever file it was set from),
-- or nil.
function SyncQueue:statusFor(book_id)
  book_id = tonumber(book_id)
  if not book_id then return nil end
  for _, entry in pairs(self:pending()) do
    if type(entry) == "table" and entry.status_id ~= nil and tonumber(entry.book_id) == book_id then
      return entry.status_id
    end
  end
end

function SyncQueue:pendingCount()
  return #self:keys()
end

-- How many changes are waiting, counting a page and a status separately when
-- both are queued for the same book. pendingCount() remains the number of files.
function SyncQueue:changeCount()
  local count = 0
  for _, filepath in ipairs(self:keys()) do
    local entry = self:get(filepath)
    if entry.mapped_page ~= nil then count = count + 1 end
    -- Pending changes groups a book's statuses under one cancellation control.
    if Actions.statusCount(entry) > 0 or entry.remove then count = count + 1 end
    count = count + #Actions.readActions(entry)
  end
  return count
end

function SyncQueue:clearAll()
  local pending = self:pending()
  local cleared = 0

  for filepath, entry in pairs(pending) do
    if not self:isEmpty(entry) then
      cleared = cleared + 1
    end
    pending[filepath] = nil
  end

  self:persist()

  return cleared
end

-- Does not persist: callers set their own fields first and write once. Offline
-- every page turn lands here, and each write is a flash write on the device.
-- `file` is where the change was made from; `meta.book_id` says which book it is for. Returns nil for
-- a change with no book: there is nothing to send it to.
function SyncQueue:_ensure(file, meta)
  local book_id = meta and tonumber(meta.book_id)
  if not book_id then return nil end
  local key = tostring(book_id)
  local pending = self:pending()
  local entry = pending[key] or {}
  -- what another account left for this file is not carried over to this one
  if type(entry) ~= "table" or (meta and meta.user_id ~= nil and not SyncQueue.ownedBy(entry, meta.user_id)) then
    entry = {}
  end
  Actions.list(entry)
  if meta then
    for key, value in pairs(meta) do
      if value ~= nil and key ~= "status_id" and key ~= "mapped_page" then
        entry[key] = value
      end
    end
  end
  if type(file) == "string" then
    entry.file = file
    entry.files = type(entry.files) == "table" and entry.files or {}
    entry.files[file] = true
  end
  entry.updated_at = os.time()
  pending[key] = entry
  return entry
end

function SyncQueue:enqueuePage(filepath, payload)
  -- No page to record: keep whatever is already queued rather than erase it
  if payload.mapped_page == nil then
    return self:get(filepath)
  end
  local entry = self:_ensure(filepath, payload)
  if not entry then return nil end
  -- An abandon is a barrier: a page turned after it must not be sent to the read it removes.
  if entry.abandon_barrier or Actions.hasAbandon(entry) then return entry end
  local at = os.time()
  local action = Actions.page(entry, payload.mapped_page, at, entry.reread, payload.force_page,
    payload.edition_id, payload.pages)
  action.file = filepath
  entry.first_page_date = entry.first_page_date or os.date("%Y-%m-%d", at)
  entry.failures = nil
  -- Reading on does not answer a conflict: the unsafe change stays parked, and this page waits
  -- behind it. (The question is answered in Pending changes, not by a later page turn.)
  self:persist()
  return entry
end

--
-- Record one read edit (dates, edition, an addition or a removal) for a book. `file_or_book` is the
-- book's file when it is open, or its Hardcover book id when it is not. `payload` carries
-- { kind, user_id, user_book_id, title, edition_id, read_id, local_id, base, change, clear, at }.
-- The action keeps its place behind everything already queued for the book.
--
function SyncQueue:enqueueReadEdit(file_or_book, payload)
  payload = payload or {}
  local book_id = tonumber(payload.book_id) or tonumber(file_or_book)
  if not book_id then return nil end
  local file = type(file_or_book) == "string" and file_or_book or nil
  local entry = self:_ensure(file, {
    book_id = book_id, user_id = payload.user_id, user_book_id = payload.user_book_id,
    title = payload.title, edition_id = payload.edition_id,
  })
  if not entry then return nil end
  if entry.abandon_barrier then return nil end

  local at = tonumber(payload.at) or os.time()
  -- An addition still waiting is changed in place: the reader is editing the same read, not
  -- adding a second one behind it.
  if payload.kind == "add_read" and payload.local_id then
    for _i, existing in ipairs(Actions.readActions(entry)) do
      if existing.kind == "add_read" and tostring(existing.local_id) == tostring(payload.local_id) then
        if Actions.started(existing) then return nil end
        -- The form sends only what changed: lay the change over the addition, never replace it,
        -- or an untouched finish date would be lost and the read would be inserted unfinished.
        local merged = {}
        for key, value in pairs(existing.change or {}) do merged[key] = value end
        for key, value in pairs(payload.change or {}) do merged[key] = value end
        for field in pairs(payload.clear or {}) do merged[field] = nil end
        existing.change, existing.clear = merged, {}
        existing.edition = payload.edition or existing.edition
        existing.at = at
        entry.failures, entry.held, entry.reason = nil, nil, nil
        self:persist()
        return entry, existing
      end
    end
  end
  local action
  if payload.kind == "read_dates" then
    action = Actions.readDates(entry, payload.read_id, payload.base, payload.change, payload.clear, at,
      payload.local_id)
  elseif payload.kind == "read_edition" then
    action = Actions.readEdition(entry, payload.read_id, payload.base, payload.change, payload.clear, at,
      payload.local_id)
  elseif payload.kind == "add_read" then
    action = Actions.addRead(entry, payload.change, at, payload.local_id)
    action.local_id = action.local_id or ("local:" .. tostring(action.seq))
  elseif payload.kind == "remove_read" then
    action = Actions.removeRead(entry, payload.read_id, payload.base, at)
  else
    return nil
  end
  if payload.force then action.force = true end
  if payload.kind == "add_read" then action.edition = payload.edition end
  if payload.kind == "read_edition" then
    action.current = payload.current == true
    action.target_edition_id = tonumber(payload.target_edition_id or action.change.edition_id)
    action.target_page = tonumber(payload.target_page or action.change.progress_pages)
    action.old_edition_id = tonumber(payload.old_edition_id)
    action.old_pages = tonumber(payload.old_pages)
    action.old_format = payload.old_format
    action.new_pages = tonumber(payload.new_pages)
    action.edition_format = payload.edition_format
    action.edition = payload.edition
    action.file = payload.file or (type(file_or_book) == "string" and file_or_book)
  end
  entry.failures, entry.held, entry.reason = nil, nil, nil
  self:persist()
  return entry, action
end

-- The read edits still waiting for this book, in queue order.
function SyncQueue:readActions(book_id)
  local entry = self:get(book_id)
  return entry and Actions.readActions(entry) or {}
end

-- Has the reader already queued a move of this read to the edition this file now
-- uses? Its pages will be in the destination edition's units, not the old one's.
function SyncQueue:pendingEditionMove(ref, read_id, edition_id)
  local entry = self:get(ref)
  if not entry then return false end
  for _, action in ipairs(Actions.list(entry)) do
    if action.kind == "read_edition" and read_id ~= nil
        and tostring(action.read_id) == tostring(read_id)
        and tostring(action.target_edition_id) == tostring(edition_id) then
      return true
    end
  end
  return false
end

-- Cancel one unsent read edit. An edit whose request may already have landed (`checking`) is
-- refused, like a page in flight. An unsent addition with an edit behind it is refused too: the
-- editor should change the addition in place instead.
function SyncQueue:cancelReadEdit(book_id, seq, user_id, expected_entry)
  local entry = self:get(book_id)
  if not entry or (expected_entry and entry ~= expected_entry) or not SyncQueue.ownedBy(entry, user_id) then
    return false, "missing"
  end
  if self.sending_key == self:keyOf(book_id) then return false, "sending" end
  local found
  for _, action in ipairs(Actions.readActions(entry)) do
    if action.seq == seq then found = action; break end
  end
  if not found then return false, "missing" end
  if Actions.started(found) then return false, "started" end
  local removed, reason = Actions.cancel(entry, nil, seq)
  if not removed then return false, reason end
  if not Actions.hasAbandon(entry) then
    entry.abandon_barrier = nil
    if entry.conflict and entry.conflict.kind == "abandon_remove" then entry.conflict = nil end
  end
  self:save(book_id, entry)
  return true
end

-- Abandon the active reread. With no read_id, only the queued start/page exist: cancel them
-- locally and return the shelf to restore. With a server read, append the durable action.
function SyncQueue:abandonReread(file_or_book, payload)
  payload = payload or {}
  local entry = self:get(file_or_book)
  if not entry and payload.read_id then
    entry = self:_ensure(file_or_book, {
      book_id = tonumber(payload.book_id) or tonumber(file_or_book),
      user_id = payload.user_id, user_book_id = payload.user_book_id,
      title = payload.title, edition_id = payload.edition_id,
    })
  end
  if not entry then return nil, "missing" end
  entry.user_book_id = entry.user_book_id or payload.user_book_id
  entry.title = entry.title or payload.title
  entry.edition_id = entry.edition_id or payload.edition_id
  local from = tonumber(entry.reread_restore_status_id) or tonumber(entry.from_status_id)
  if not payload.read_id then
    if payload.user_id ~= nil and not SyncQueue.ownedBy(entry, payload.user_id) then
      return nil, "missing"
    end
    local ok, reason = Actions.cancelReread(entry)
    if not ok then return nil, reason end
    entry.reread, entry.first_page_date, entry.abandon_barrier = nil, nil, nil
    self:save(file_or_book, entry)
    return entry, { cancelled = true, book_id = tonumber(entry.book_id),
      user_book_id = entry.user_book_id, from_status_id = from }
  end
  local restore = tonumber(payload.restore_status_id) or from
  if not restore or restore == 0 then restore = HARDCOVER.STATUS.FINISHED end
  -- Two taps, a retry or a screen rebuilt after a restart must not queue two deletes for one
  -- read. Reuse the action already waiting for this exact read.
  local action
  for _, existing in ipairs(Actions.readActions(entry)) do
    if existing.kind == "abandon_reread" and tostring(existing.read_id) == tostring(payload.read_id) then
      action = existing
      if not Actions.started(existing) and not existing.conflict then
        existing.base = payload.base or existing.base
        existing.previous_read = payload.previous_read or existing.previous_read
        existing.restore_status_id = restore
      end
      break
    end
  end
  action = action or Actions.abandonReread(entry, payload.read_id, payload.base,
    payload.previous_read, restore, os.time())
  action.user_book_id = entry.user_book_id
  entry.abandon_barrier = true
  -- A whole-library removal and an abandon are contradictory destructive requests. Keep the
  -- removal and the abandon action, but require an explicit choice before either proceeds.
  if entry.remove then
    entry.conflict = { kind = "abandon_remove", at = os.time(), action_seq = action.seq,
      from_status_id = from }
  end
  entry.failures, entry.held, entry.reason = nil, nil, nil
  self:persist()
  return entry, action
end

-- A reread that is still only in this device's queue, for Reading history to show before sync.
-- `reads` is the saved server history: only the exact read this queue created is already real.
function SyncQueue:pendingReread(book_id, reads, user_id)
  local entry = self:get(book_id)
  if type(entry) ~= "table" or not entry.reread then return nil end
  if user_id ~= nil and not SyncQueue.ownedBy(entry, user_id) then return nil end
  -- An earlier DNF is unfinished too, so its presence does not prove the queued start has reached
  -- Hardcover. Once the queue knows the server read, only a refreshed history can show it; do not
  -- offer local discard for a start that may already exist on the server.
  if entry.read_id ~= nil then
    for _, read in ipairs(reads or {}) do
      if tostring(read.id) == tostring(entry.read_id) and not read.finished_at then return nil end
    end
    return nil
  end
  return {
    id = entry.read_id or ("pending:" .. tostring(book_id)),
    started_at = entry.started_at or entry.first_page_date,
    progress_pages = entry.mapped_page,
    edition_id = entry.edition_id,
    pending_reread = true,
    pending_abandon = Actions.hasAbandon(entry),
  }
end

-- A page that starts the book again. The flush changes status and writes the read Hardcover creates.
function SyncQueue:startReread(filepath, payload)
  local entry = self:_ensure(filepath, payload)
  if not entry then return nil end
  entry.from_status_id = entry.from_status_id or payload.from_status_id or 0
  entry.reread_restore_status_id = entry.reread_restore_status_id or payload.from_status_id
  local at = os.time()
  local start = Actions.status(entry, HARDCOVER.STATUS.READING, at, nil, true)
  start.from_page = true
  entry.read_id, entry.started_at = nil, nil
  entry.first_page_date = os.date("%Y-%m-%d", at)
  Actions.page(entry, payload.mapped_page or 0, at, true, nil, payload.edition_id, payload.pages)
  -- a reread does not answer an unresolved conflict either: it waits with the rest
  entry.failures = nil
  self:persist()
  return entry
end

-- The final shelf on this device, irrespective of earlier unsent transitions.
function SyncQueue:statusOf(filepath)
  local entry = self:get(filepath)
  if type(entry) ~= "table" then return nil end
  return entry.status_id or (entry.reread and HARDCOVER.STATUS.READING or nil)
end

-- Is a change of the book's shelf (a status, or a re-read) waiting for this file?
function SyncQueue:shelfChangeWaiting(filepath)
  local entry = self:get(filepath)
  return type(entry) == "table" and (entry.status_id ~= nil or entry.reread == true or entry.remove == true)
end

-- `payload.from_status_id` is the shelf the book was on before the change (nil: on none), kept
-- as `from_status_id` (0 for none) so that cancelling the change can put the saved shelves back.
-- When a change is already waiting, the shelf it started from is kept.
function SyncQueue:enqueueStatus(filepath, payload)
  -- An abandon owns the shelf until it finishes or the reader answers its decision. A new shelf
  -- change here would either be sent before the restore or silently disappear, so refuse it.
  local existing = self:get(tonumber(payload.book_id) or filepath)
  if existing and existing.abandon_barrier then return nil, "abandon" end
  local held = self:shelfChangeWaiting(filepath)
  local before = held and self:get(filepath)
  -- A removal may have been recorded by book id (no file) or from another file of the same
  -- book. A new shelf change from this file still answers that removal.
  if not before and payload.book_id then
    local by_book = self:get(tonumber(payload.book_id) or payload.book_id)
    if type(by_book) == "table" and by_book.remove then before = by_book end
  end
  local origin = before and before.from_status_id
  local previous = before and before.status_id or payload.from_status_id
  local reread = payload.status_id == HARDCOVER.STATUS.READING
    and (previous == HARDCOVER.STATUS.FINISHED or previous == HARDCOVER.STATUS.DNF) or nil
  local entry = self:_ensure(filepath, payload)
  if not entry then return nil end
  if entry.abandon_barrier then return nil, "abandon" end
  -- Back from a waiting removal. If that delete may have landed, keep the edition
  -- supplied here: the replay may have to recreate the record from this status.
  -- A removal that was only kept offline still has its original record.
  if before and before.remove then
    entry.remove, entry.remove_at = nil, nil
    if not before.maybe_remote then entry.edition_id = nil end
    entry.remove_seq, entry.remove_base, entry.remove_force = nil, nil, nil
    -- putting the book back is an answer to a removal question too
    if entry.conflict and entry.conflict.kind == "remove" then entry.conflict = nil end
  end
  entry.held, entry.reason = nil, nil
  entry.from_status_id = origin or payload.from_status_id or 0
  -- The day the book was finished, kept so a sync on a later day does not become the finish date
  local at = os.time()
  local finished_date = payload.status_id == HARDCOVER.STATUS.FINISHED and os.date("%Y-%m-%d", at) or nil
  local action = Actions.status(entry, payload.status_id, at, finished_date, reread)
  if payload.shelf_edition then
    action.shelf_edition = payload.edition_id
    action.shelf_record = payload.user_book_id
    action.finished_date = nil
  end
  if reread then
    entry.read_id, entry.started_at = nil, nil
    entry.first_page_date = os.date("%Y-%m-%d", at)
    entry.reread_restore_status_id = previous
  end
  entry.failures = nil
  self:persist()
  return entry
end

function SyncQueue:save(ref, entry)
  local pending = self:pending()
  local key = self:keyOf(ref) or (type(entry) == "table" and tonumber(entry.book_id) and tostring(tonumber(entry.book_id)))
  if not key then return end
  if self:isEmpty(entry) then
    pending[key] = nil
  else
    pending[key] = entry
  end
  self:persist()
end

--
-- The book leaves the library. `user_book_id` is its record, `from_status_id` the shelf it is on.
-- `base` is what this device last knew of that record (see removalSnapshot): a removal is replayed
-- only when Hardcover still matches it. Returns "queued", or "dropped" when the book only ever went
-- on a shelf offline: there is nothing on Hardcover to remove, so what waits for it (a status, a
-- page) is thrown away. A change whose answer was lost (`maybe_remote`) may have landed, so its
-- removal is kept and the flush looks the record up before deciding.
--
-- What was already waiting for the book stays in the entry, after `remove_seq`. It is not sent while
-- the removal waits: a page or status recorded before the reader asked to remove the book belongs
-- to the record that goes, and work recorded afterwards depends on the removal's outcome. An
-- explicit shelf change (enqueueStatus) is the reader putting the book back, and cancels the
-- removal instead. (A change already on its way is not dropped: the book will exist, so the
-- removal follows it and looks the record up.)
--
function SyncQueue:queueRemove(user_id, book_id, user_book_id, title, from_status_id, base, file)
  local key = tostring(tonumber(book_id) or book_id)
  local pending = self:pending()
  local before = pending[key]
  if type(before) ~= "table" or not SyncQueue.ownedBy(before, user_id) then before = nil end
  user_book_id = tonumber(user_book_id) or (before and tonumber(before.user_book_id)) or nil
  if not user_book_id and not (before and (self.sending_key == key or before.maybe_remote)) then
    pending[key] = nil
    self:persist()
    return "dropped"
  end
  local now = os.time()
  local entry = before or {}
  Actions.list(entry)
  entry.book_id = tonumber(book_id)
  entry.user_id = user_id
  entry.user_book_id = user_book_id
  entry.title = title or (before and before.title)
  entry.from_status_id = before and before.from_status_id or from_status_id or 0
  entry.remove = true
  entry.remove_at = now
  -- the actions already waiting belong to the record that goes; later ones wait with the removal
  entry.remove_seq = entry.action_seq or 0
  -- Without a saved comparison, every field is unknown: a record with work on it will ask.
  entry.remove_base = base or (before and before.remove_base) or {
    status_known = false, rating_known = false, reads_known = false, review_known = false,
  }
  entry.remove_force = nil
  -- A page question about a record that is going is moot; a pending abandon is not. Either
  -- order of Remove and Abandon reread must ask before the whole record, and the earlier read,
  -- is deleted.
  local abandon
  for _, action in ipairs(Actions.list(entry)) do
    if action.kind == "abandon_reread" then abandon = action; break end
  end
  if abandon then
    entry.abandon_barrier = true
    entry.conflict = { kind = "abandon_remove", at = now, action_seq = abandon.seq,
      from_status_id = entry.from_status_id }
  else
    entry.conflict = nil
  end
  entry.failures, entry.held, entry.reason = nil, nil, nil
  entry.updated_at = now
  entry.file = (before and before.file) or file
  entry.files = before and before.files or (file and {} or nil)
  if file then
    entry.files = entry.files or {}
    entry.files[file] = true
  end
  pending[key] = entry
  self:persist()
  return "queued"
end

-- A change of shelf waiting for a book, as the details screens and Pending changes know it:
-- { kind ("status" or "remove"), user_id, book_id, status_id, user_book_id, edition_id, title,
-- from_status_id (nil: on none), finished_date, at, held, reason, failures }; nil
-- when the entry has none.
function SyncQueue.opOf(entry)
  if type(entry) ~= "table" or not (entry.remove or entry.status_id ~= nil) then return nil end
  local from = tonumber(entry.from_status_id)
  return {
    kind = entry.remove and "remove" or "status", user_id = entry.user_id, book_id = tonumber(entry.book_id),
    status_id = (not entry.remove) and entry.status_id or nil, user_book_id = entry.user_book_id,
    edition_id = entry.edition_id, title = entry.title, from_status_id = (from and from ~= 0) and from or nil,
    finished_date = entry.finished_date,
    at = entry.remove and entry.remove_at or entry.status_updated_at,
    held = entry.held, reason = entry.reason, failures = entry.failures,
  }
end

-- The shelf change waiting for this book, or nil. With a user_id, one made by another account is not
-- returned (an entry with no user_id, from an older version, is).
function SyncQueue:shelfOp(book_id, user_id)
  local entry = self:get(tonumber(book_id) or book_id)
  if user_id ~= nil and not SyncQueue.ownedBy(entry, user_id) then return nil end
  return SyncQueue.opOf(entry)
end

--
-- Cancel one waiting change of one book, leaving the others. The entry goes when nothing
-- is left in it. (A page that was waiting for the reader's answer to a question is no
-- longer asked about once it is cancelled.)
--
function SyncQueue:cancelPage(filepath)
  local entry = self:get(filepath)
  if type(entry) ~= "table" then return false end
  if self.sending_key == self:keyOf(filepath) or not Actions.cancel(entry, "page") then return false end
  entry.force_page, entry.first_page_date, entry.reread = nil, nil, nil
  if entry.status_id == nil then entry.from_status_id = nil end
  if entry.conflict and entry.conflict.kind ~= "remove" then entry.conflict = nil end
  entry.failures = nil
  self:save(filepath, entry)
  return true
end

-- (A question about the book's page, and the answer given to it, belong to the page: they
-- stay when only the status is cancelled.)
function SyncQueue:cancelStatus(filepath)
  local entry = self:get(filepath)
  if type(entry) ~= "table" then return false end
  if self.sending_key == self:keyOf(filepath) then return false end
  if not entry.remove and not Actions.cancel(entry, "status") then return false end
  entry.privacy_setting_id, entry.failures = nil, nil
  entry.remove, entry.remove_at, entry.held, entry.reason = nil, nil, nil, nil
  entry.remove_seq, entry.remove_base, entry.remove_force = nil, nil, nil
  if entry.conflict and (entry.conflict.kind == "remove"
      or entry.conflict.kind == "abandon_remove") then
    entry.conflict = nil
  end
  if not entry.reread then entry.from_status_id = nil end
  self:save(filepath, entry)
  return true
end

-- Cancel the exact journal row, not a newer action with the same value. A start needed by
-- later progress (or a finish needed by a reread) must be cancelled after its dependants.
function SyncQueue:cancelAction(book_id, seq, user_id, expected_entry)
  local entry = self:get(book_id)
  if not entry or entry ~= expected_entry or not SyncQueue.ownedBy(entry, user_id) then return false, "missing" end
  if self.sending_key == self:keyOf(book_id) then return false, "sending" end
  local before, origin = self:statusOf(book_id), tonumber(entry.from_status_id)
  local removed
  if entry.remove and seq == nil then
    removed = true
    entry.remove, entry.remove_at = nil, nil
    entry.remove_seq, entry.remove_base, entry.remove_force = nil, nil, nil
    if entry.conflict and entry.conflict.kind == "remove" then entry.conflict = nil end
  else
    local reason
    removed, reason = Actions.cancel(entry, nil, seq)
    if not removed then return false, reason end
  end
  if not removed then return false, "missing" end
  Actions.refresh(entry)
  local after = self:statusOf(book_id) or (origin and origin ~= 0 and origin or nil)
  entry.failures, entry.held, entry.reason = nil, nil, nil
  if entry.conflict and entry.conflict.seq == seq then entry.conflict = nil end
  self:save(book_id, entry)
  return true, { kind = "status", shelf_op = {
    kind = "status", book_id = tonumber(entry.book_id), user_book_id = entry.user_book_id,
    status_id = before, from_status_id = after, known = origin ~= nil,
  } }
end

function SyncQueue:clear(ref)
  self:_drop(ref)
  self:persist()
end

function SyncQueue:shouldFlushPage(entry)
  if not entry or entry.mapped_page == nil then
    return false
  end
  if entry.status_id == nil then
    return true
  end
  return entry.status_id == HARDCOVER.STATUS.READING
end

function SyncQueue:applyPending(filepath, book_status)
  local entry = self:get(filepath)
  if self:isEmpty(entry) or not book_status then
    return book_status
  end

  if self:statusOf(filepath) then
    book_status.status_id = self:statusOf(filepath)
  end
  if entry.privacy_setting_id then
    book_status.privacy_setting_id = entry.privacy_setting_id
  end
  if entry.mapped_page ~= nil then
    local reads = book_status.user_book_reads
    -- A finished reread still has its own progress, even though it is no longer an active
    -- reading session. Do not lay its lower page over the earlier read's higher page.
    local reread = entry.reread
    local actions = Actions.list(entry)
    for i = #actions, 1, -1 do
      if actions[i].kind == "page" then reread = actions[i].reread; break end
    end
    local read = not reread and Book:currentRead(reads)
    local cloud_edition = read and (read.edition_id or book_status.edition_id)
    if cloud_edition and entry.edition_id and tostring(entry.edition_id) ~= tostring(cloud_edition) then
      return book_status
    end
    if read then
      -- The server may already be ahead (read on another device): never show
      -- the book as further back than the cloud says.
      local shown = tonumber(read.progress_pages)
      -- (unless the reader set this page by hand: that is theirs to move backwards)
      if not shown or shown < entry.mapped_page or entry.force_page then
        read.progress_pages = entry.mapped_page
      end
      if entry.edition_id then
        read.edition_id = entry.edition_id
      end
    else
      book_status.user_book_reads = { {
        id = entry.read_id,
        progress_pages = entry.mapped_page,
        edition_id = entry.edition_id,
        started_at = entry.started_at,
      } }
    end
  end

  return book_status
end

--
-- The Currently Reading cards with what is queued laid over them, so Home shows the
-- reading done offline: a queued page further on than the card's, a book moved off
-- Currently Reading (finished, dropped, put back to want-to-read) gone, and a book set
-- to Currently Reading offline first in the list. `entries` are the saved or fetched
-- cards (not changed: copies come back); `lookup(book_id, queued)` may return the saved
-- shelf row for a book that is not among them (for its cover and page count).
--
function SyncQueue:applyToReading(entries, lookup)
  entries = type(entries) == "table" and entries or {}

  local queued = {}
  for _, filepath in ipairs(self:keys()) do
    local entry = self:get(filepath)
    local book_id = type(entry) == "table" and tonumber(entry.book_id)
    if book_id then queued[book_id] = entry end
  end
  if next(queued) == nil then return entries end

  local out, have = {}, {}
  for _, entry in ipairs(entries) do
    local id = tonumber(entry.book_id)
    local q = id and queued[id]
    if id then have[id] = true end
    local queued_status = q and self:statusOf(id)
    if not (queued_status and queued_status ~= HARDCOVER.STATUS.READING) then
      local card = _t.copy(entry)
      if q and q.mapped_page ~= nil then
        local shown = tonumber(card.progress_pages)
        if not shown or shown < q.mapped_page or q.force_page or q.reread then card.progress_pages = q.mapped_page end
      end
      out[#out + 1] = card
    end
  end

  -- books started (or put back to Currently Reading) offline, the newest first
  local fresh = {}
  for id, q in pairs(queued) do
    if self:statusOf(id) == HARDCOVER.STATUS.READING and not have[id] then fresh[#fresh + 1] = { id = id, q = q } end
  end
  table.sort(fresh, function(a, b)
    return (a.q.status_updated_at or 0) > (b.q.status_updated_at or 0)
  end)
  for i = #fresh, 1, -1 do
    local id, q = fresh[i].id, fresh[i].q
    local row = lookup and lookup(id, q)
    local card = _t.copy(type(row) == "table" and row or {})
    card.book_id = id
    card.title = card.title or q.title
    if q.mapped_page ~= nil then card.progress_pages = q.mapped_page end
    table.insert(out, 1, card)
  end
  return out
end

local function hasUserBook(user_book)
  return type(user_book) == "table" and user_book.id ~= nil
end

-- An entry the server answered for but refused this many flushes in a row is
-- held: it stays queued (the user can retry or discard it) but no longer
-- takes a turn, so one dead book cannot starve the rest.
SyncQueue.MAX_REJECTIONS = 3

function SyncQueue:isHeld(entry)
  if type(entry) ~= "table" then return false end
  if (entry.failures or 0) >= SyncQueue.MAX_REJECTIONS or entry.conflict ~= nil or entry.held == true then
    return true
  end
  -- A parked read edit holds the book; an action checking a lost response does not: the next
  -- pass reads again to find out whether it landed, without sending it again.
  for _, action in ipairs(Actions.readActions(entry)) do
    if action.conflict then return true end
  end
  return false
end

-- When the cloud is ahead of a queued page by this many pages or more the user
-- is asked which to keep; by less, the cloud quietly wins (a few pages is a
-- re-read of the same stretch, not a different place in the book).
SyncQueue.CONFLICT_PAGES = 5

-- Entries waiting for the user's answer: a list of { filepath, entry }, ordered.
function SyncQueue:conflicts()
  local list = {}
  for _, key in ipairs(self:keys()) do
    local entry = self:get(key)
    if type(entry) == "table" and entry.conflict then
      list[#list + 1] = { filepath = entry.file or key, key = key, entry = entry }
    end
  end
  return list
end

function SyncQueue:conflictCount()
  return #self:decisions()
end

-- What every conflict is, in a stable string: a notice can tell a genuinely new or changed
-- question from the same one noticed before. `exclude` is a file whose question is being shown
-- right now.
function SyncQueue:conflictSignature(exclude)
  local parts = {}
  for _, decision in ipairs(self:decisions()) do
    local entry = decision.entry
    local shown = exclude and (decision.filepath == exclude
      or (type(entry and entry.files) == "table" and entry.files[exclude]))
    if not shown then parts[#parts + 1] = tostring(decision.id) end
  end
  table.sort(parts)
  return table.concat(parts, "|")
end

-- The decisions waiting for `user_id` (nil: any), in the shared shape a review list uses:
-- { id, kind, key, filepath, book_id, user_book_id, title, entry, resolve(choice) }.
-- Other queues add their own decisions() method and appear in the same list.
-- The book's name for a decision, without pulling the UI's words module into this pure queue.
local function entryTitle(entry, key)
  if type(entry) == "table" and type(entry.title) == "string" and entry.title ~= "" then
    return entry.title
  end
  local name = tostring((type(entry) == "table" and entry.file) or key or ""):match("([^/]+)$") or ""
  return (name:gsub("%.[%w]+$", ""))
end

function SyncQueue:decisions(user_id)
  local out = {}
  for _, conflict in ipairs(self:conflicts()) do
    local entry = conflict.entry
    if user_id == nil or SyncQueue.ownedBy(entry, user_id) then
      local key = conflict.key
      out[#out + 1] = {
        id = table.concat({ tostring(key), tostring(entry.conflict.kind),
          tostring(entry.conflict.seq or entry.conflict.at or "") }, ":"),
        kind = entry.conflict.kind, key = key, filepath = conflict.filepath,
        book_id = tonumber(entry.book_id), user_book_id = entry.user_book_id,
        title = entry.title, entry = entry,
        resolve = function(choice) return self:resolve(key, choice) end,
      }
    end
  end

  -- Read edits keep their own questions on the action: one book can have a page question and a
  -- read question at the same time, and the read one names the field the reader is deciding.
  for _, key in ipairs(self:keys()) do
    local entry = self:get(key)
    if type(entry) == "table" and (user_id == nil or SyncQueue.ownedBy(entry, user_id)) then
      for _, action in ipairs(Actions.readActions(entry)) do
        if action.conflict then
          out[#out + 1] = {
            id = tostring(key) .. ":read:" .. tostring(action.seq),
            kind = action.conflict.kind, key = key, filepath = entry.file or key,
            book_id = tonumber(entry.book_id), user_book_id = entry.user_book_id,
            title = entryTitle(entry, key), entry = entry,
            action = action, conflict = action.conflict,
            resolve = function(choice) return self:resolveRead(key, action.seq, choice) end,
          }
        end
      end
    end
  end
  return out
end

-- The answer to one read edit's question.
--   read_changed: keep_hardcover drops the disputed fields, use_device sends the device's values.
--   read_gone:    add_again turns the edit into an addition, discard drops it.
--   read_reading: send_anyway sends it, wait holds it until the newer read finishes, discard drops it.
function SyncQueue:resolveRead(key, seq, choice)
  local entry = self:get(key)
  if type(entry) ~= "table" then return false end
  local action
  for _, candidate in ipairs(Actions.readActions(entry)) do
    if candidate.seq == seq then action = candidate; break end
  end
  if not action or not action.conflict then return false end
  local conflict = action.conflict
  local outcome
  local function restoreLink()
    -- If this was the current read's edition, the screen already moved the linked file. Dropping
    -- the action must put the file back on Hardcover's edition, or later pages use the wrong units.
    if action.kind == "read_edition" and action.current then
      outcome = { kind = "edition_link", action = action, book_id = tonumber(entry.book_id) }
    end
  end
  local function remove()
    Actions.ack(entry, action.seq)
    if not Actions.hasAbandon(entry) then entry.abandon_barrier = nil end
  end
  local function empty()
    return next(action.change or {}) == nil and next(action.clear or {}) == nil
  end

  if conflict.kind == "abandon_changed" then
    if choice == "keep" then
      if action.deleted or conflict.reason == "target_gone" then return false end
      remove()
    elseif choice == "abandon" then
      if action.deleted or conflict.reason == "target_finished"
          or conflict.reason == "target_not_active" then return false end
      if conflict.target then action.base = conflict.target end
      if conflict.previous then action.previous_read = conflict.previous end
      action.conflict, action.checking, action.deleted = nil, nil, false
      action.verify_attempts = nil
    elseif choice == "restore" then
      if not conflict.previous then return false end
      action.deleted, action.conflict, action.checking = true, nil, nil
      action.previous_read = conflict.previous
      action.restore_approval = { status_id = conflict.status_id,
        previous = action.previous_read, updated_at = conflict.updated_at }
      action.verify_attempts = nil
    elseif choice == "check" then
      if not action.deleted then return false end
      action.conflict, action.checking = nil, true
      action.verify_attempts = 0
    elseif choice == "leave" then
      if not action.deleted then return false end
      remove()
    else
      return false
    end
  elseif conflict.kind == "abandon_shelf" then
    if choice == "restore" then
      action.conflict = nil
      action.restore_approval = { status_id = conflict.status_id,
        previous = action.previous_read, updated_at = conflict.updated_at }
    elseif choice == "leave" then
      if not action.deleted then return false end
      remove()
    elseif choice == "keep" then
      if action.deleted then return false end
      remove()
    else
      return false
    end
  elseif conflict.kind == "read_changed" then
    if choice == "keep_hardcover" then
      for _, field in ipairs(conflict.fields or {}) do
        if action.change then action.change[field.field] = nil end
        if action.clear then action.clear[field.field] = nil end
        -- a kept Hardcover value must not be sent again through the edition move's stored target
        if field.field == "edition_id" then
          -- The queued page was converted into the edition Hardcover did not keep. Its page
          -- count for the kept edition is unknown here, so sending that number would record
          -- new-edition units against a different edition. Drop the converted page with the
          -- edition; the reader's next page turn is in the restored link's units.
          if action.change then action.change.progress_pages = nil end
          action.target_page = nil
          action.target_edition_id = nil
          -- Pages recorded after a queued move are in that proposed edition's
          -- units. Without the move they would overwrite Hardcover's progress
          -- with numbers for a different edition, so drop those unstarted pages.
          -- Only the current read's move changes the linked edition those pages use;
          -- a past read's rejected move leaves them in the kept edition's units.
          if action.current then
            local move_seq = action.seq
            local actions = Actions.list(entry)
            for i = #actions, 1, -1 do
              local later = actions[i]
              if later.kind == "page" and later.seq > move_seq and not Actions.started(later) then
                table.remove(actions, i)
              end
            end
            Actions.refresh(entry)
          end
          restoreLink()
        end
        if field.field == "progress_pages" then action.target_page = nil end
      end
      action.conflict = nil
      if empty() then remove() end
    elseif choice == "use_device" then
      action.base = action.base or {}
      for _, field in ipairs(conflict.fields or {}) do
        -- The reader chose this device: make the online value the baseline, so the sender
        -- sends the proposed value rather than asking again.
        action.base[field.field] = field.online
      end
      action.conflict = nil
    else
      return false
    end
  elseif conflict.kind == "read_gone" then
    if choice == "add_again" then
      local full = {}
      for field, value in pairs(action.base or {}) do full[field] = value end
      for field, value in pairs(action.change or {}) do full[field] = value end
      for field in pairs(action.clear or {}) do full[field] = nil end
      action.kind, action.read_id = "add_read", nil
      action.local_id = action.local_id or ("local:" .. tostring(action.seq))
      action.change, action.clear, action.base = full, {}, {}
      action.conflict = nil
    elseif choice == "discard" then
      restoreLink()
      remove()
    else
      return false
    end
  elseif conflict.kind == "read_reading" then
    if choice == "send_anyway" then
      action.force, action.conflict = true, nil
    elseif choice == "wait" then
      action.wait, action.conflict = true, nil
    elseif choice == "discard" then
      restoreLink()
      remove()
    else
      return false
    end
  else
    return false
  end

  Actions.refresh(entry)
  self:save(key, entry)
  return true, outcome
end

-- The first decision about this book, or nil.
function SyncQueue:decisionForBook(book_id, user_id)
  book_id = tonumber(book_id)
  if not book_id then return nil end
  for _, decision in ipairs(self:decisions(user_id)) do
    if decision.book_id == book_id then return decision end
  end
end

-- What still waits after a pass, for an honest result: questions only the reader can answer,
-- work held by Hardcover's refusal or a changed reading, and work that did not get a turn
-- (a connection that failed, or a pass stopped early).
function SyncQueue:waitingCounts(user_id)
  local counts = { decisions = 0, waiting = 0, failed = 0 }
  local decided = {}
  for _, decision in ipairs(self:decisions(user_id)) do
    counts.decisions = counts.decisions + 1
    decided[decision.key] = true
  end
  for _, key in ipairs(self:keys()) do
    local entry = self:get(key)
    if user_id == nil or SyncQueue.ownedBy(entry, user_id) then
      if not decided[key] then
        if entry.waiting_for_edition then
          counts.waiting = counts.waiting + 1
        elseif self:isHeld(entry) then
          -- a reading whose identity changed waits for a decision; a refusal or a missing
          -- permission is a failed send, not a dependant
          if entry.reason == "reading_changed" then
            counts.waiting = counts.waiting + 1
          else
            counts.failed = counts.failed + 1
          end
        else
          counts.failed = counts.failed + 1
        end
      end
    end
  end
  return counts
end

-- Is a write that needs the library record safe to send now? nil when it is; otherwise the
-- reason it must wait: "remove" while the book is being removed (or its removal has a
-- question), "reading" while the reading it belongs to is unsettled, "status" while a shelf
-- change for it has not gone through. Ratings need a shelf that is not about to change; a
-- review only needs the record to stay (a page question does not stop it).
function SyncQueue:bookBarrier(book_id, user_book_id, user_id, purpose)
  local entry = self:get(book_id)
  if type(entry) ~= "table" and user_book_id then
    for _, key in ipairs(self:keys()) do
      local candidate = self:get(key)
      if type(candidate) == "table" and candidate.user_book_id ~= nil
        and tostring(candidate.user_book_id) == tostring(user_book_id) then
        entry = candidate
        break
      end
    end
  end
  if type(entry) ~= "table" or not SyncQueue.ownedBy(entry, user_id) then return nil end
  if entry.abandon_barrier then return "abandon" end
  if entry.remove then return "remove" end
  local conflict = entry.conflict
  if conflict and conflict.kind == "remove" then return "remove" end
  if purpose == "rating" then
    if conflict and conflict.kind == "reread" then return "reading" end
    if entry.status_id ~= nil or entry.reread then return "status" end
    if entry.held and entry.reason == "reading_changed" then return "reading" end
  end
  return nil
end

-- One library record as a removal compares it: the fields a delete would take with it, in a
-- shape that can be saved on the queue entry and compared with a fresh lookup.
function SyncQueue.readSignature(reads)
  if type(reads) ~= "table" then return nil end
  local parts = {}
  for _, read in ipairs(reads) do
    parts[#parts + 1] = table.concat({
      tostring(read.id or ""), tostring(read.progress_pages or ""),
      tostring(read.edition_id or ""), tostring(read.started_at or ""),
      tostring(read.finished_at or ""),
    }, ":")
  end
  if #parts == 0 then return nil end
  return table.concat(parts, "|")
end

function SyncQueue.removalSnapshot(user_book)
  if type(user_book) ~= "table" then return nil end
  local has_review = user_book.has_review
  if has_review == nil and type(user_book.review_raw) == "string" then
    has_review = user_book.review_raw ~= ""
  end
  return {
    id = tonumber(user_book.id),
    updated_at = user_book.updated_at,
    status_id = tonumber(user_book.status_id),
    rating = tonumber(user_book.rating),
    has_review = has_review,
    review_raw = user_book.review_raw,
    review_has_spoilers = user_book.review_has_spoilers,
    reads = SyncQueue.readSignature(user_book.user_book_reads),
    -- this is what Hardcover answered, so every field is known (even when it is empty)
    status_known = true, rating_known = true, reads_known = true, review_known = true,
  }
end

-- Did Hardcover's record change since the device last saw it? `base` is what the device knew
-- (with _known flags saying which fields it could compare); `online` is removalSnapshot of the
-- fresh record. Unknown fields that now hold something count as a change: the reader asked to
-- remove a record, not work this device never saw. Returns changed, labels, online.
function SyncQueue.removalChanges(base, online)
  if type(online) ~= "table" then return true, { "a record this device could not check" }, nil end
  local changes = {}
  local function add(label) changes[#changes + 1] = label end

  if type(base) ~= "table" then
    return true, { "a record this device could not check" }, online
  end

  if base.updated_at ~= nil and online.updated_at ~= nil and base.updated_at ~= online.updated_at then
    add("a change")
  end
  if base.status_known then
    if base.status_id ~= online.status_id then add("a different shelf") end
  elseif online.status_id ~= nil then
    add("a shelf this device could not check")
  end
  if base.rating_known then
    if base.rating ~= online.rating then add("a rating") end
  elseif online.rating ~= nil then
    add("a rating this device could not check")
  end
  if base.reads_known then
    if base.reads ~= online.reads then add("reading progress") end
  elseif online.reads ~= nil then
    add("reading progress this device could not check")
  end
  if base.review_known then
    local base_has = base.has_review
    if base_has == nil then
      base_has = type(base.review_raw) == "string" and base.review_raw ~= "" or false
    end
    local online_has = online.has_review and true or false
    if base_has ~= online_has
      or (base_has and (base.review_raw ~= online.review_raw
        or base.review_has_spoilers ~= online.review_has_spoilers)) then
      add("a review")
    end
  elseif online.has_review then
    add("a review this device could not check")
  end

  return #changes > 0, changes, online
end

-- Apply the user's answer to one entry's conflict.
--   page:   "cloud" keeps Hardcover's page and drops ours (remembering it as the
--           place to resume); "local" sends ours.
--   reread: "yes" sends a NEW read (the old one is never touched); "no" drops
--           the queued progress.
--   remove: "keep" leaves the book and everything on it alone (its waiting work
--           may then be sent); "remove" accepts what Hardcover has now and lets
--           the next pass remove it, rechecking once more first.
-- "later" is not an answer: it leaves everything as it is. Returns true when
-- something changed.
function SyncQueue:resolve(filepath, choice)
  local entry = self:get(filepath)
  if type(entry) ~= "table" or not entry.conflict then
    return false
  end
  local kind, seq = entry.conflict.kind, entry.conflict.seq

  if kind == "abandon_remove" then
    if choice == "abandon" then
      local conflict = entry.conflict
      local from = tonumber(conflict and conflict.from_status_id)
      entry.remove, entry.remove_at, entry.remove_seq = nil, nil, nil
      entry.remove_base, entry.remove_force = nil, nil
      entry.conflict = nil
      self:persist()
      return true, {
        kind = "shelf", book_id = tonumber(entry.book_id), user_book_id = entry.user_book_id,
        status_id = (from and from ~= 0) and from or HARDCOVER.STATUS.READING,
      }
    elseif choice == "remove" then
      for _, action in ipairs(Actions.list(entry)) do
        if action.kind == "abandon_reread" then
          Actions.ack(entry, action.seq)
          break
        end
      end
      entry.abandon_barrier, entry.conflict = nil, nil
      Actions.refresh(entry)
      self:save(filepath, entry)
      return true
    end
    return false
  elseif kind == "remove" and choice == "keep" then
    local conflict = entry.conflict
    local online = conflict.online or {}
    local from = tonumber(entry.from_status_id)
    local status_id = tonumber(online.status_id) or (from and from ~= 0 and from) or nil
    entry.remove, entry.remove_at, entry.remove_seq = nil, nil, nil
    entry.remove_base, entry.remove_force = nil, nil
    entry.failures = nil
    entry.conflict = nil
    if self:isEmpty(entry) then self:_drop(filepath) end
    self:persist()
    -- The caller puts the book back on the shelf it had online; the queued removal had
    -- already taken it out of the saved shelves.
    local outcome = status_id and {
      kind = "shelf", book_id = tonumber(entry.book_id),
      user_book_id = tonumber(online.id) or entry.user_book_id,
      status_id = status_id, rating = online.rating, title = entry.title,
    } or nil
    return true, outcome
  elseif kind == "remove" and choice == "remove" then
    local conflict = entry.conflict
    entry.user_book_id = conflict.current_user_book_id or entry.user_book_id
    -- What was just shown is the new baseline: the next pass removes only if it still holds.
    entry.remove_base = conflict.online
    entry.remove_force = conflict.online == nil and true or nil
    entry.failures = nil
    entry.conflict = nil
    self:persist()
    return true
  elseif kind == "page" and choice == "cloud" then
    local resume = self.settings:readSetting("resume")
    if type(resume) ~= "table" then
      resume = {}
      self.settings:saveSetting("resume", resume)
    end
    -- the place to resume is a file's: the one asked about, else the one read last
    local file = type(entry.files) == "table" and entry.files[filepath] and filepath or entry.file or filepath
    if not entry.conflict.edition_changed then
      resume[file] = entry.conflict.cloud_page
    end
    self.settings:saveSetting("resume", resume)
  elseif kind == "page" and choice == "local" then
    for _, action in ipairs(Actions.list(entry)) do
      if action.kind == "page" and (not entry.conflict.seq or action.seq == entry.conflict.seq) then
        action.force = true
      end
    end
    Actions.refresh(entry)
  elseif kind == "reread" and choice == "yes" then
    local active = entry.conflict.seq == nil
    for _, action in ipairs(Actions.list(entry)) do
      if action.seq == entry.conflict.seq then active = true end
      if active then
        if action.kind == "page" then
          action.reread = true
        elseif action.value == HARDCOVER.STATUS.FINISHED or action.value == HARDCOVER.STATUS.DNF
          or action.value == HARDCOVER.STATUS.TO_READ then
          break
        end
      end
    end
    Actions.refresh(entry)
  elseif kind == "reread" and choice == "no" then
    -- Removed below, along with the page's metadata.
  else
    return false
  end

  entry.conflict = nil
  if (kind == "page" and choice == "cloud") or (kind == "reread" and choice == "no") then
    Actions.rejectPages(entry, seq)
  end
  entry.failures = nil
  if self:isEmpty(entry) then
    self:_drop(filepath)
  end
  self:persist()
  return true
end

-- The place to jump to the next time this file is opened, set when the user
-- chose Hardcover's page over this device's. Cleared once read.
function SyncQueue:takeResumePage(filepath)
  local resume = self.settings:readSetting("resume")
  if type(resume) ~= "table" or resume[filepath] == nil then
    return nil
  end
  local page = resume[filepath]
  resume[filepath] = nil
  self.settings:saveSetting("resume", resume)
  self:persist()
  return page
end

-- Give held entries another go.
function SyncQueue:retryHeld()
  for _, entry in pairs(self:pending()) do
    if type(entry) == "table" then
      entry.failures, entry.held, entry.reason = nil, nil, nil
    end
  end
  self:persist()
end

local function countRejection(self, filepath)
  local entry = self:get(filepath)
  if type(entry) == "table" then
    entry.failures = (entry.failures or 0) + 1
    self:persist()
  end
end

-- A status or removal did not go through. Hardcover not answering (or a busy server) says nothing about the
-- change: it is tried again later. A refusal is counted, and held at once for a missing permission.
local function failed(self, key, err)
  if err ~= nil and OfflineQueue.transient(err) then return false, "transient" end
  local entry = self:get(key)
  if type(entry) == "table" then
    OfflineQueue.reject(entry, err)
    self:persist()
  end
  return false
end

-- A status that was kept as a shelf change (no file here) went through: the screens that showed it as
-- waiting are told. The reader's own changes were shown when they were made.
local function statusSent(opts, entry, status_id, user_book)
  if not opts.on_status_sent or entry.file then return end
  local from = tonumber(entry.from_status_id)
  opts.on_status_sent({
    kind = "status", user_id = entry.user_id, book_id = tonumber(entry.book_id), status_id = status_id,
    user_book_id = entry.user_book_id, from_status_id = (from and from ~= 0) and from or nil,
  }, user_book)
end

local function latestRead(user_book)
  local reads = user_book and user_book.user_book_reads
  return reads and reads[#reads]
end

local function holdChangedReading(self, entry)
  entry.held, entry.reason = true, "reading_changed"
  self:persist()
  return nil, "reading_changed"
end

-- The status request and its remaining date/page writes are separate durable steps. Keep the
-- pre-request identity too: a lost response must not turn a remotely finished read into a reread.
function SyncQueue:_sendStatus(api, key, entry, op, user_book, status, info)
  if op.shelf_edition then
    if not hasUserBook(user_book) or user_book.id ~= op.shelf_record then
      return holdChangedReading(self, entry)
    end
    local read = Book:currentRead(user_book.user_book_reads)
    if read and not read.finished_at then
      -- A new active read owns the edition. Let the reader resolve any mismatch.
      return user_book
    end
    if tonumber(user_book.edition_id) == tonumber(op.shelf_edition) then return user_book end
    local result, err = api:updateUserBook(info.book_id, user_book.status_id,
      user_book.privacy_setting_id, op.shelf_edition)
    if hasUserBook(result) then self.last_flush_sent = true end
    return result, err
  end
  if op.status_sent then
    if not hasUserBook(user_book) or user_book.id ~= entry.user_book_id then
      return holdChangedReading(self, entry)
    end
    return user_book
  end
  local read = latestRead(user_book)
  local attempt = op.status_attempt
  -- An offline end event may have been queued without a saved shelf. If this
  -- book was already Read before we sent anything, its finish date belongs to
  -- the old reading. Only our own attempted transition may correct that date
  -- on a retry (including a request whose response was lost).
  if not attempt and status == HARDCOVER.STATUS.FINISHED
    and hasUserBook(user_book) and user_book.status_id == status then
    op.finished_date = nil
  end
  if attempt then
    local same_book = (user_book and user_book.id or 0) == attempt.user_book_id
    local same_read = (read and read.id or 0) == attempt.read_id
    local new_read = status == HARDCOVER.STATUS.READING and (attempt.read_id == 0
      or attempt.from_status == HARDCOVER.STATUS.FINISHED or attempt.from_status == HARDCOVER.STATUS.DNF)
    local applied = hasUserBook(user_book) and user_book.status_id == status
      and (same_book or attempt.user_book_id == 0)
      and (new_read and read and not read.finished_at
        and #user_book.user_book_reads == attempt.read_count + 1 or not new_read and same_read)
    if not (same_book and same_read and (user_book and user_book.status_id or 0) == attempt.from_status)
      and not applied then
      return holdChangedReading(self, entry)
    end
  end
  local result, err = user_book, nil
  if not hasUserBook(user_book) or user_book.status_id ~= status then
    op.status_attempt = attempt or { user_book_id = user_book and user_book.id or 0,
      read_id = read and read.id or 0, read_count = #(user_book and user_book.user_book_reads or {}),
      from_status = user_book and user_book.status_id or 0 }
    self:persist()
    result, err = StatusSender.upsert(api, user_book, status, info)
    if hasUserBook(result) then self.last_flush_sent = true end
    if not hasUserBook(result) then
      if err ~= nil and not OfflineQueue.transient(err) then
        op.status_attempt = nil -- a definite refusal, not an ambiguous outcome
        self:persist()
      end
      return nil, err
    end
  end
  -- Do not attach a response to an entry replaced while the network yielded.
  if self:get(key) ~= entry or entry.remove then return nil end
  op.status_sent = true
  op.read_id = latestRead(result) and latestRead(result).id
  entry.user_book_id = result.id
  self:persist()
  return result
end

-- Sends one file's pending status and page. Returns true when the entry is
-- fully sent, false when it should be kept for another attempt; the second
-- value is "transient" when the server could not be reached or asked, so the
-- caller can tell an outage from a refusal.
-- The record flush fetched for this book before the loop, used once: a later
-- entry for the same book must see what this one sent, so it asks again.
local function findUserBook(api, book_id, opts, prefetched)
  local key = tostring(book_id)
  local record = prefetched and prefetched[key]
  if record ~= nil then
    prefetched[key] = nil
    return record or nil
  end
  return api:findUserBook(book_id, opts.user_id)
end

local function removalSent(opts, op, result)
  if type(opts) == "table" and type(opts.on_removed) == "function" then
    opts.on_removed(op, result)
  end
end

local function clearRemovedSnapshots(opts, book_id)
  local settings = type(opts) == "table" and opts.settings
  if type(settings) == "table" and type(settings.clearBookSnapshotsFor) == "function" then
    settings:clearBookSnapshotsFor(book_id)
  end
end

-- A removal needs what a delete would take with it (rating, review and reads), which the
-- ordinary lookup does not ask for. Older API doubles keep working through findUserBook.
local function findRemovalRecord(api, book_id, opts)
  if type(api.findUserBookForRemoval) == "function" then
    return api:findUserBookForRemoval(book_id, opts.user_id)
  end
  return api:findUserBook(book_id, opts.user_id)
end

function SyncQueue:_flushEntry(api, filepath, opts, prefetched)
  local entry = self:get(filepath)
  if self:isEmpty(entry) then
    return true
  end

  -- A wait describes only the last successful lookup. A failed retry needs backoff.
  if entry.waiting_for_edition then
    entry.waiting_for_edition = nil
    self:persist()
  end
  local files = entry.files or {}
  local completed_here = false
  local book_id = entry.book_id
  local edition_id = entry.edition_id
  local privacy_setting_id = entry.privacy_setting_id

  if entry.remove then
    if entry.conflict and entry.conflict.kind == "abandon_remove" then return false, "conflict" end
    -- Always look the record up, even when its id is known: a removal is a delete, and the
    -- record may have gained work since the reader asked for it.
    local current, lookup_err = findRemovalRecord(api, book_id, opts)
    if lookup_err ~= nil then return false, "transient" end
    -- The reader may have put the book back while the lookup yielded: that is no longer a
    -- removal, and its new shelf change must not be dropped with the old request.
    if self:get(filepath) ~= entry or not entry.remove then return false end
    -- An abandon queued while the lookup yielded must stop the whole-record delete and ask.
    for _, action in ipairs(Actions.list(entry)) do
      if action.kind == "abandon_reread" then
        entry.abandon_barrier = true
        entry.conflict = { kind = "abandon_remove", at = os.time(), action_seq = action.seq,
          from_status_id = entry.from_status_id }
        self:persist()
        return false, "conflict"
      end
    end
    if not (type(current) == "table" and current.id) then
      -- not in the library: the removal has nothing left to do
      local now = self:get(filepath)
      if now == entry then
        local op = SyncQueue.opOf(entry)
        self:_drop(filepath)
        clearRemovedSnapshots(opts, book_id)
        removalSent(opts, op, current)
        self:persist()
        if opts.on_status_sent and not entry.file then opts.on_status_sent(op, current) end
      end
      return true
    end

    if not entry.remove_force then
      local online = SyncQueue.removalSnapshot(current)
      local replaced = entry.user_book_id ~= nil
        and tostring(entry.user_book_id) ~= tostring(current.id)
      local changed, changes = SyncQueue.removalChanges(entry.remove_base, online)
      if replaced or changed then
        entry.conflict = {
          kind = "remove", at = os.time(), current_user_book_id = current.id,
          changes = changes, replaced = replaced or nil, online = online,
        }
        self:persist()
        return false, "conflict"
      end
    end

    local removed, err = api:removeUserBook(current.id)
    if not removed then
      -- A missing answer may still have deleted the record. Remember that on the
      -- queue so putting the book back keeps its edition for a possible re-insert.
      if OfflineQueue.transient(err) and self:get(filepath) == entry then
        entry.maybe_remote = true
        self:persist()
      end
      return failed(self, filepath, err)
    end
    self.last_flush_sent = true
    -- a status made while this was out is what is left to send
    local now = self:get(filepath)
    if now == entry and entry.remove then
      local op = SyncQueue.opOf(entry)
      self:_drop(filepath)
      clearRemovedSnapshots(opts, book_id)
      removalSent(opts, op, removed)
      self:persist()
      if opts.on_status_sent and not entry.file then opts.on_status_sent(op, removed) end
    end
    return true
  end

  -- A failed lookup looks like an empty one; an error means we do not know, so
  -- send nothing rather than create a user book over a real one.
  local user_book, lookup_err = findUserBook(api, book_id, opts, prefetched)
  if lookup_err ~= nil then
    return false, "transient"
  end

  local ops = {}
  for _, action in ipairs(Actions.list(entry)) do ops[#ops + 1] = action end
  local info = {
    book_id = book_id, edition_id = edition_id, privacy_setting_id = privacy_setting_id,
  }

  local edition_page_counts = {}
  local function targetPageCount(edition_id, read)
    edition_id = tonumber(edition_id)
    if not edition_id then return nil end
    if edition_page_counts[edition_id] ~= nil then
      return edition_page_counts[edition_id] or nil
    end
    if read and type(read.edition) == "table" then
      local pages = tonumber(read.edition.pages)
      edition_page_counts[edition_id] = pages or false
      return pages
    end
    if type(api.hydrateBookFromEdition) ~= "function" then return nil end
    local ok, edition, err = pcall(function()
      return api:hydrateBookFromEdition(edition_id, opts.user_id or entry.user_id)
    end)
    local transient = err ~= nil and (OfflineQueue.transient(err)
      or (type(err) == "table" and err.status == 200 and err.errors == nil))
    if not ok or transient then
      return nil, true
    end
    if err ~= nil or type(edition) ~= "table" then return nil end
    local pages = tonumber(edition.pages)
    edition_page_counts[edition_id] = pages or false
    return pages
  end

  local function convertPage(page, from_pages, to_pages)
    page, from_pages, to_pages = tonumber(page), tonumber(from_pages), tonumber(to_pages)
    if page == 0 then return 0 end
    if not (page and from_pages and to_pages and from_pages > 0 and to_pages > 0) then return nil end
    return math.max(1, math.min(to_pages, math.floor((page / from_pages) * to_pages)))
  end

  for i, op in ipairs(ops) do
    -- A cancellation, removal or replacement while the network yielded must stop this stream.
    if self:get(filepath) ~= entry or entry.remove then return false end
    local pending = false
    for _, action in ipairs(entry.actions) do if action.seq == op.seq then pending = true break end end
    if pending then
      if Actions.isRead(op) then
        entry.sending_seq = op.seq
        local status, detail = ReadSender.send(api, entry, op, {
          user_id = opts.user_id,
          persist = function() self:persist() end,
          guard = function()
            return entry.remove or (entry.conflict and entry.conflict.kind == "abandon_remove")
          end,
          settings = opts.settings, cache = opts.cache, state = opts.state,
          file = op.file or entry.file,
        })
        entry.sending_seq = nil
        if status == "sent" then
          self.last_flush_sent = true
          if self:get(filepath) == entry and not entry.remove then
            if type(detail) == "table" and detail.id then
              user_book = detail
              entry.user_book_id = detail.id
            end
            Actions.ack(entry, op.seq)
            if op.kind == "abandon_reread" then
              entry.abandon_barrier = Actions.hasAbandon(entry) or nil
            end
            if self:isEmpty(entry) then
              self:_drop(filepath)
              completed_here = true
            end
            self:persist()
            if opts.on_read_sent then opts.on_read_sent(entry.book_id, detail, op) end
          end
        elseif status == "parked" then
          self:persist()
          return false, "conflict"
        elseif status == "checking" then
          self:persist()
          return false, "checking"
        elseif status == "waiting" then
          self:persist()
          return false, "waiting"
        elseif status == "held" then
          entry.held, entry.reason = true, detail or "library_gone"
          self:persist()
          return false
        else
          return failed(self, filepath, detail)
        end
      else
      entry.sending_seq = op.seq
      info.at = op.at
      local current = hasUserBook(user_book) and user_book.status_id
      local finished = current == HARDCOVER.STATUS.FINISHED or current == HARDCOVER.STATUS.DNF
      local starts = op.kind == "status" and op.value == HARDCOVER.STATUS.READING
        or op.kind == "page" and (not current or current == HARDCOVER.STATUS.TO_READ or op.reread and finished)
      local read = hasUserBook(user_book) and Book:currentRead(user_book.user_book_reads)
      if starts and current ~= HARDCOVER.STATUS.READING and (not read or read.finished_at or finished)
        and not op.start_date and op.at and op.at > 0 then
        -- action_at dates the journal, not the read Hardcover creates. Keep the intended date
        -- before the request: even a lost status response must leave its date correction queued.
        op.start_date = op.kind == "page" and not op.reread and op.started_at or os.date("%Y-%m-%d", op.at)
        self:persist()
      end
      if op.kind == "status" then
        local result, err = self:_sendStatus(api, filepath, entry, op, user_book, op.value, info)
        if not hasUserBook(result) then
          if err == "reading_changed" then return false end
          return failed(self, filepath, err)
        end
        user_book = result
        if op.reread and op.read_id then
          for _, read in ipairs(result.user_book_reads or {}) do
            if tostring(read.id) == tostring(op.read_id) and not read.finished_at then
              entry.read_id = op.read_id
              break
            end
          end
        end
        op.applied = true
        self:persist()
      elseif not op.applied then
        -- An implicit start is still outstanding after a lost response even if the lookup
        -- now says Reading. Reconcile its saved identity before choosing a page's target.
        if op.status_attempt or op.status_sent then
          local started, err = self:_sendStatus(api, filepath, entry, op, user_book, HARDCOVER.STATUS.READING, info)
          if err == "reading_changed" then return false end
          if not hasUserBook(started) then return failed(self, filepath, err) end
          user_book = started
        end
        if not hasUserBook(user_book) then
          local created, err = self:_sendStatus(api, filepath, entry, op, user_book, HARDCOVER.STATUS.READING, info)
          if err == "reading_changed" then return false end
          if not hasUserBook(created) then return failed(self, filepath, err) end
          user_book = created
        end
        local current = user_book.status_id
        if current == HARDCOVER.STATUS.TO_READ then
          -- Reading a Want to Read book offline means it is now being read
          local started, err = self:_sendStatus(api, filepath, entry, op, user_book, HARDCOVER.STATUS.READING, info)
          if err == "reading_changed" then return false end
          if not hasUserBook(started) then
            return failed(self, filepath, err)
          end
          user_book = started
        end

        local reads = user_book.user_book_reads
        local current_read = op.reread and reads and reads[#reads] or Book:currentRead(reads)
        local server_page = current_read and tonumber(current_read.progress_pages)
        -- A Paused book is still being read: a page on it is progress, not the start of a re-read
        local finished = current == HARDCOVER.STATUS.FINISHED or current == HARDCOVER.STATUS.DNF

        if op.read_id and (not current_read or current_read.id ~= op.read_id or finished or current_read.finished_at) then
          holdChangedReading(self, entry)
          return false
        end

        -- Finished / Did Not Finish with new progress here: this may be a
        -- re-read, which only the user can say. The old read is never touched.
        if finished and not op.reread then
          entry.conflict = { kind = "reread", local_page = op.value, cloud_status = current, cloud_page = server_page, seq = op.seq }
          self:persist()
          return false, "conflict"
        end

        -- Replay may be the first to learn about an edition changed on Hardcover.
        -- Hold these pages until the file's link and the current read agree.
        local file = op.file or entry.file
        local settings = opts.settings
        local linked_edition = file and settings and settings.readBookSetting
          and settings:readBookSetting(file, "edition_id")
        if not finished and Book:editionMismatch(user_book, linked_edition) then
          if settings.saveShelfSnapshot then settings:saveShelfSnapshot(file, user_book) end
          if opts.current_file == file and opts.state then
            opts.state.book_status = user_book
          end
          entry.waiting_for_edition = true
          self:persist()
          return false, "edition"
        end

        local page_edition_changed = false
        local send_edition
        if current_read and current_read.id then
          send_edition = current_read.edition_id or edition_id
        else
          send_edition = edition_id or user_book.edition_id
        end
        if op.edition_id and send_edition and tonumber(op.edition_id) ~= tonumber(send_edition) then
          local target_pages, transient = targetPageCount(send_edition, current_read)
          if transient then return false, "transient" end
          local converted = convertPage(op.value, op.pages, target_pages)
          if converted then
            page_edition_changed = true
            op.value, op.edition_id, op.pages = converted, tonumber(send_edition), target_pages
          else
            entry.conflict = { kind = "page", local_page = op.value, cloud_page = nil, seq = op.seq,
              edition_mismatch = true, local_edition_id = tonumber(op.edition_id),
              cloud_edition_id = tonumber(send_edition), local_pages = tonumber(op.pages),
              cloud_pages = target_pages }
            self:persist()
            return false, "conflict"
          end
        end

        -- The cloud is further along (read on another device). Far ahead: ask.
        -- Slightly ahead: it wins quietly. Never take the server backwards
        -- unless the user said to.
        local skip = false
        if not op.reread and not finished and server_page and server_page > op.value and not op.force then
          -- An earlier daily checkpoint behind the cloud is harmless when a later checkpoint
          -- before the next status reaches it. Only the segment's final position needs a choice.
          local caught_up = false
          for j = i + 1, #ops do
            if ops[j].kind ~= "page" then break end
            if ops[j].value >= server_page then caught_up = true end
          end
          if not caught_up and server_page - op.value >= SyncQueue.CONFLICT_PAGES then
            entry.conflict = { kind = "page", local_page = op.value, cloud_page = server_page,
              seq = op.seq, edition_changed = page_edition_changed or nil }
            self:persist()
            return false, "conflict"
          end
          skip = true
        end

        if op.reread and finished then
          -- Hardcover creates the new read as part of this transition.
          local reading, err = self:_sendStatus(api, filepath, entry, op, user_book, HARDCOVER.STATUS.READING, info)
          if err == "reading_changed" then return false end
          if not hasUserBook(reading) then
            return failed(self, filepath, err)
          end
          user_book = reading
          reads = user_book.user_book_reads
          current_read = reads and reads[#reads]
          if current_read and current_read.id then entry.read_id = current_read.id end
        end

        if not skip then
          if op.reread and not (current_read and current_read.id and not current_read.finished_at) then
            countRejection(self, filepath)
            return false
          end
          local action_at = op.at and op.at > 0 and os.date("!%Y-%m-%dT%H:%M:%SZ", op.at) or nil
          local result
          op.read_id = current_read and current_read.id
          if op.reread and op.read_id then entry.read_id = op.read_id end
          op.page_attempt = true
          self:persist()
          if current_read and current_read.id then
            result = api:updatePage(
              current_read.id,
              current_read.edition_id or edition_id,
              op.value,
              op.start_date or current_read.started_at or op.started_at,
              action_at
            )
          elseif user_book.id then
            result = api:createRead(
              user_book.id,
              edition_id or user_book.edition_id,
              op.value,
              op.start_date or op.started_at or os.date("%Y-%m-%d"),
              action_at
            )
          end
          if not hasUserBook(result) then
            countRejection(self, filepath)
            return false
          end
          self.last_flush_sent = true
          user_book = result
          op.read_id = op.read_id or (latestRead(result) and latestRead(result).id)
          op.applied = true
          self:persist()
        end
      end
      local target = latestRead(user_book)
      if (op.start_date or op.finished_date) and op.read_id and (not target or target.id ~= op.read_id) then
        holdChangedReading(self, entry)
        return false
      end
      local dates = {}
      if op.start_date and target and target.started_at ~= op.start_date then
        if target.finished_at or (user_book.status_id ~= HARDCOVER.STATUS.READING
          and user_book.status_id ~= HARDCOVER.STATUS.PAUSED) then
          holdChangedReading(self, entry)
          return false
        end
        dates.started_at = op.start_date
      end
      if op.finished_date and target and target.finished_at ~= op.finished_date then
        if user_book.status_id ~= HARDCOVER.STATUS.FINISHED then
          holdChangedReading(self, entry)
          return false
        end
        dates.finished_at = op.finished_date
      end
      if next(dates) then
        if op.at and op.at > 0 then dates.action_at = os.date("!%Y-%m-%dT%H:%M:%SZ", op.at) end
        local result, err = api:updateReadDates(target.id, dates)
        if not hasUserBook(result) then return failed(self, filepath, err) end
        self.last_flush_sent = true
        if result.status_id ~= user_book.status_id then
          holdChangedReading(self, entry)
          return false
        end
        -- The sparse mutation returns only its target read. Keep the full lookup's other reads.
        user_book.status_id = result.status_id
        for _, read in ipairs(result.user_book_reads or {}) do
          if read.id == target.id then
            for field, value in pairs(read) do target[field] = value end
          end
        end
      end
      if op.kind == "status" then statusSent(opts, entry, op.value, user_book) end
      entry.sending_seq = nil
      if self:get(filepath) == entry and not entry.remove then
        entry.user_book_id = user_book.id
        Actions.ack(entry, op.seq)
        if self:isEmpty(entry) then
          self:_drop(filepath)
          completed_here = true
        end
        self:persist()
      end
      end
    end
  end

  -- An empty queue is not enough: another operation may have cleared the entry while
  -- this request was out, and the saved snapshot must not resurrect a removed book.
  if completed_here then
    if opts.settings and opts.settings.saveBookSnapshot then
      for file in pairs(files) do opts.settings:saveBookSnapshot(file, user_book) end
    end
    if opts.state and opts.current_file and files[opts.current_file] then
      opts.state.book_status = user_book
      opts.state.book_status_fetched = true
    end
  end
  return self:isEmpty(self:get(filepath))
end

-- After this many entries fail back to back for want of an answer, stop: that
-- pattern means the network or the token is down, and every remaining book
-- would just wait out its own timeout.
local MAX_CONSECUTIVE_FAILURES = 2

-- Is this entry for the signed-in account? Entries from older versions carry no user_id and
-- belong to whoever is signed in (as in ShelfQueue).
function SyncQueue.ownedBy(entry, user_id)
  return type(entry) ~= "table" or entry.user_id == nil or tostring(entry.user_id) == tostring(user_id)
end

-- Every queued book's library record in one request instead of one per book.
-- nil (each entry asks for its own) when one lookup is all there is, or the
-- batch could not be asked.
function SyncQueue:_prefetchUserBooks(api, paths, user_id)
  if type(api.findUserBooks) ~= "function" then return nil end
  local ids, seen = {}, {}
  for _, key in ipairs(paths) do
    local entry = self:get(key)
    local book_id = type(entry) == "table" and entry.book_id
    if book_id and not self:isEmpty(entry) and not entry.remove
      and not seen[tostring(book_id)] then
      seen[tostring(book_id)] = true
      ids[#ids + 1] = tonumber(book_id) or book_id
    end
  end
  if #ids < 2 then return nil end
  local ok, found = pcall(api.findUserBooks, api, ids, user_id)
  if ok and type(found) == "table" then return found end
  return nil
end

function SyncQueue:flush(api, opts)
  opts = opts or {}
  if self.flushing then
    return false
  end
  -- For an honest sync result: did this pass put anything on Hardcover? (A parked question
  -- and a missing record are not sends.)
  self.last_flush_sent = false

  -- what was queued under an account that is not signed in any more is dropped, not sent to this one
  if opts.user_id ~= nil then
    local pending, dropped = self:pending(), false
    for filepath, entry in pairs(pending) do
      if not SyncQueue.ownedBy(entry, opts.user_id) then
        pending[filepath] = nil
        dropped = true
      end
    end
    if dropped then self:persist() end
  end

  local paths = {}
  for _, key in ipairs(self:keys()) do
    if not self:isHeld(self:get(key)) then
      paths[#paths + 1] = key
    end
  end
  if #paths == 0 then
    return self:heldCount() == 0
  end

  -- Without a user id every lookup would be sent with a null id
  if opts.user_id == nil then
    return false
  end

  return self:withFlushLock(false, function()
    local all_sent = true
    local consecutive_failures = 0
    local prefetched = self:_prefetchUserBooks(api, paths, opts.user_id)

    for _, filepath in ipairs(paths) do
      -- An API call that throws must not leave `flushing` set, or every later
      -- flush is refused until KOReader restarts.
      self.sending_key = filepath
      local ok, sent, reason = pcall(self._flushEntry, self, api, filepath, opts, prefetched)
      self.sending_key = nil
      if ok and sent then
        consecutive_failures = 0
      else
        all_sent = false
        if not ok or reason == "transient" then
          consecutive_failures = consecutive_failures + 1
          if consecutive_failures >= MAX_CONSECUTIVE_FAILURES then
            break
          end
        else
          consecutive_failures = 0
        end
      end
    end

    return all_sent
  end)
end

return SyncQueue

local Api = require("hardcover/lib/hardcover_api")
local Book = require("hardcover/lib/book")
local User = require("hardcover/lib/user")
local HARDCOVER = require("hardcover/lib/constants/hardcover")
local SETTING = require("hardcover/lib/constants/settings")

local NetworkManager = require("ui/network/manager")

local Cache = {}
Cache.__index = Cache

function Cache:new(o)
  return setmetatable(o, self)
end

function Cache:saveSnapshot(filename, user_book)
  if filename then
    self.settings:saveBookSnapshot(filename, user_book)
  end
end

function Cache:hydrateBookStatus(filename)
  filename = filename or self.settings:getFilePath()
  if not filename then
    return false
  end

  local book_status = self.settings:bookStatusFromSnapshot(filename)
  if not book_status then
    local book_id = self.settings:readBookSetting(filename, "book_id")
    if not book_id then
      return false
    end
    book_status = {
      book_id = book_id,
      edition_id = self.settings:readBookSetting(filename, "edition_id"),
      status_id = self.settings:readBookSetting(filename, "status_id"),
      privacy_setting_id = self.settings:readBookSetting(filename, "privacy_setting_id"),
      rating = self.settings:readBookSetting(filename, "user_rating"),
    }
  end

  if self.sync_queue then
    book_status = self.sync_queue:applyPending(filename, book_status)
    local read = Book:currentRead(book_status.user_book_reads)
    if book_status.page_tracking == false and read and self.sync_queue.pendingEditionMove
        and self.sync_queue:pendingEditionMove(filename, read.id,
          self.settings:readBookSetting(filename, "edition_id") or book_status.edition_id) then
      -- The read will move to this file's edition before its queued pages replay.
      book_status.page_tracking = true
    end
  end

  self.state.book_status = book_status
  return book_status.id ~= nil or book_status.book_id ~= nil
end

function Cache:applyLocalPage(mapped_page, edition_id, started_at, read_id)
  local book_status = self.state.book_status or {}
  local reads = book_status.user_book_reads
  local read = Book:currentRead(reads)
  if read then
    read.progress_pages = mapped_page
    if edition_id then
      read.edition_id = edition_id
    end
  else
    book_status.user_book_reads = { {
      id = read_id,
      progress_pages = mapped_page,
      edition_id = edition_id or book_status.edition_id,
      started_at = started_at,
    } }
  end
  if not book_status.status_id then
    book_status.status_id = HARDCOVER.STATUS.READING
  end
  self.state.book_status = book_status
end

function Cache:applyLocalStatus(filename, status_id, privacy_setting_id)
  local book_status = self.state.book_status or {}
  book_status.status_id = status_id
  if privacy_setting_id then
    book_status.privacy_setting_id = privacy_setting_id
  end
  if not book_status.book_id then
    book_status.book_id = self.settings:readBookSetting(filename, "book_id")
  end
  if not book_status.edition_id then
    book_status.edition_id = self.settings:readBookSetting(filename, "edition_id")
  end
  self.state.book_status = book_status
end

function Cache:queueMeta(filename)
  local book_status = self.state.book_status or {}
  local reads = book_status.user_book_reads
  local current_read = Book:currentRead(reads)
  return {
    -- the saved id only: asking Hardcover for it would block an offline queue
    user_id = User.settings and User.settings:readSetting(SETTING.USER_ID),
    title = self.settings:readBookSetting(filename, "title"),
    book_id = book_status.book_id or self.settings:readBookSetting(filename, "book_id"),
    edition_id = self.settings:readBookSetting(filename, "edition_id")
      or (current_read and current_read.edition_id)
      or book_status.edition_id,
    pages = tonumber(self.settings:readBookSetting(filename, "pages")),
    user_book_id = book_status.id,
    read_id = current_read and current_read.id,
    started_at = current_read and current_read.started_at,
    privacy_setting_id = book_status.privacy_setting_id
      or self.settings:readBookSetting(filename, "privacy_setting_id"),
  }
end

function Cache:editionMismatch(filename, status)
  local linked = self.settings:readBookSetting(filename, "edition_id")
  local read, cloud = Book:editionMismatch(status or self.state.book_status, linked)
  if read and self.sync_queue and self.sync_queue.pendingEditionMove
    and self.sync_queue:pendingEditionMove(filename, read.id, linked) then return end
  return read, cloud
end

function Cache:syncPage(filename, mapped_page)
  local book_status = self.state.book_status or {}
  if self:editionMismatch(filename, book_status) then return end
  local reads = book_status.user_book_reads
  local current_read = Book:currentRead(reads)
  local edition_id = (current_read and current_read.edition_id) or book_status.edition_id
    or self.settings:readBookSetting(filename, "edition_id")
  local started_at = current_read and current_read.started_at

  self:applyLocalPage(mapped_page, edition_id, started_at, current_read and current_read.id)

  local enqueue = function()
    local payload = self:queueMeta(filename)
    payload.mapped_page = mapped_page
    return self.sync_queue:enqueuePage(filename, payload) and { queued = true } or nil
  end

  if not NetworkManager:isConnected()
    or (self.sync_queue and self.sync_queue.hasPending and self.sync_queue:hasPending(filename)) then
    return enqueue()
  end

  -- Check before writing: Hardcover can change the edition from another device.
  -- This lookup also finds reads Hardcover creates when a book moves to Currently Reading.
  local linked_edition = self.settings:readBookSetting(filename, "edition_id")
  if book_status.id and (linked_edition or not (current_read and current_read.id)) then
    local book_id = book_status.book_id or self.settings:readBookSetting(filename, "book_id")
    local found, lookup_err = Api:findUserBook(book_id, User:getId())
    -- The page was mapped before this request. Never enqueue it under a new link.
    if self.settings:getFilePath() ~= filename
      or self.settings:readBookSetting(filename, "edition_id") ~= linked_edition then return end
    if lookup_err ~= nil then
      return enqueue()
    end
    if self:editionMismatch(filename, found) then
      self.state.book_status = found
      self:saveSnapshot(filename, found)
      return
    end
    if self.sync_queue and self.sync_queue.hasPending and self.sync_queue:hasPending(filename) then
      return enqueue()
    end
    if current_read and current_read.id and not (found and found.id) then
      -- Retain the position, but don't recreate a shelf entry removed elsewhere.
      local queued = enqueue()
      local entry = self.sync_queue:get(filename)
      if entry then
        entry.held, entry.reason = true, "reading_changed"
        self.sync_queue:persist()
      end
      self.state.book_status = { book_id = book_id, not_on_shelf = true }
      self.settings:clearBookSnapshot(filename, book_id)
      return queued
    end
    local latest = Book:currentRead(found and found.user_book_reads)
    if current_read and current_read.id and (not latest or latest.id ~= current_read.id or latest.finished_at) then
      if found and found.id then
        self.state.book_status = found
        self:saveSnapshot(filename, found)
      end
      return
    end
    if latest and latest.id and latest.finished_at == nil then
      current_read = latest
      edition_id = latest.edition_id or found.edition_id or edition_id
      started_at = latest.started_at
    end
  end

  local result
  if current_read and current_read.id then
    result = Api:updatePage(current_read.id, edition_id, mapped_page, started_at)
  elseif book_status.id then
    result = Api:createRead(book_status.id, edition_id, mapped_page, started_at or os.date("%Y-%m-%d"))
  end

  if result then
    self.state.book_status = result
    self.state.book_status_fetched = true
    self:saveSnapshot(filename, result)
    return result
  end

  return enqueue()
end

-- Keep a page the reader set by hand: shown at once, and sent when there is a connection.
-- `edition_page` is the page of the edition. A page typed in is the reader's own say, so
-- it is sent even if the cloud is further along (the sync would otherwise ask, or skip it).
function Cache:queuePage(filename, edition_page)
  if self:editionMismatch(filename) then return end
  local book_status = self.state.book_status or {}
  local reads = book_status.user_book_reads
  local current_read = Book:currentRead(reads)
  local edition_id = (current_read and current_read.edition_id) or book_status.edition_id
    or self.settings:readBookSetting(filename, "edition_id")

  self:applyLocalPage(edition_page, edition_id, current_read and current_read.started_at, current_read and current_read.id)

  local payload = self:queueMeta(filename)
  payload.mapped_page = edition_page
  payload.force_page = true
  return self.sync_queue:enqueuePage(filename, payload)
end

-- The book's shelf changed on this device: tell whoever keeps the saved shelves (the Library, Home's
-- counts), as a change made there does. `unsent`: it is waiting in the sync queue, not made on
-- Hardcover yet. `on_shelf_changed(book_id, old_status_id, status_id, user_book_id, unsent, info)` is set by
-- the plugin; without it nothing is told.
function Cache:shelfChanged(filename, old_status_id, status_id, unsent)
  local notify = self.on_shelf_changed
  if not (notify and status_id) then return end
  local book_status = self.state.book_status or {}
  local book_id = book_status.book_id or self.settings:readBookSetting(filename, "book_id")
  if not book_id then return end
  -- what is known of the book here, for a book the saved shelves have no row for
  local title = self.settings:readBookSetting(filename, "title")
  if type(title) ~= "string" or title == "" then
    local name = type(filename) == "string" and filename:match("([^/]+)$")
    title = name and (name:gsub("%.[^.]*$", "")) or nil
  end
  notify(book_id, old_status_id, status_id, book_status.id, unsent, { title = title })
end

function Cache:updateBookStatus(filename, status, privacy_setting_id)
  -- An abandon owns this book's shelf until it finishes or is answered. Do not change the reader
  -- state or saved shelves for a write the queue will refuse.
  local pending = self.sync_queue and self.sync_queue:get(filename)
  if pending and pending.abandon_barrier then return nil, "abandon" end
  local book_status = self.state.book_status or {}
  local old_status_id = book_status.status_id
  local user_book_id = book_status.id
  local settings = self.settings:readBookSettings(filename) or {}
  local book_id = settings.book_id
  local edition_id = settings.edition_id

  if not privacy_setting_id then
    privacy_setting_id = book_status.privacy_setting_id or settings.privacy_setting_id
  end

  self:applyLocalStatus(filename, status, privacy_setting_id)

  local enqueue = function()
    self:shelfChanged(filename, old_status_id, status, true)
    local payload = self:queueMeta(filename)
    payload.status_id = status
    payload.from_status_id = old_status_id
    payload.privacy_setting_id = privacy_setting_id
    -- (nil for a book with no Hardcover book to send it to)
    return self.sync_queue:enqueueStatus(filename, payload) and { queued = true } or nil
  end

  if not NetworkManager:isConnected()
    or (self.sync_queue and self.sync_queue.hasPending and self.sync_queue:hasPending(filename)) then
    return enqueue()
  end

  -- The reader can offer "Start reading" before its delayed shelf lookup has
  -- filled in the user-book id. Check Hardcover before using the insert path:
  -- this book may already be on Want to Read, and inserting it again does not
  -- move that existing record to Currently Reading.
  if not user_book_id and book_id then
    local existing, lookup_err = Api:findUserBook(book_id, User:getId())
    if lookup_err then
      return enqueue()
    end
    if existing then
      if not existing.id then
        return enqueue()
      end
      user_book_id = existing.id
      self.state.book_status = existing
      self:applyLocalStatus(filename, status, privacy_setting_id)
    end
  end

  local result
  if user_book_id then
    result = Api:updateUserBookStatus(user_book_id, status, privacy_setting_id)
  else
    result = Api:updateUserBook(book_id, status, privacy_setting_id, edition_id)
  end
  if result then
    self.state.book_status = result
    self.state.book_status_fetched = true
    self:saveSnapshot(filename, result)
    self:shelfChanged(filename, old_status_id, status, false)
    return result
  end

  return enqueue()
end

function Cache:cacheUserBook()
  local file = self.settings:getFilePath()
  local book_id, user_id = self.settings:getLinkedBookId(), User:getId()
  local status, errors = Api:findUserBook(book_id, user_id)
  if not errors and self.read_store and book_id and user_id then
    local saved = self.read_store:get(user_id, book_id)
    local reads = status and status.user_book_reads or {}
    self.read_store:put(user_id, book_id, reads)
    if not (saved and saved.editions and #saved.editions > 0) or saved.edition_languages then
      local Languages = require("hardcover/lib/edition_languages")
      local codes = {}
      for path, link in pairs(self.settings:readSetting(SETTING.BOOKS) or {}) do
        if type(link) == "table" and tonumber(link.book_id) == tonumber(book_id) then
          local language = Languages.file(path, link, self.settings.ui)
          if language then codes[language] = true end
        end
      end
      if not Languages.covers(saved, codes) then
        Api:findEditionsAsync(book_id, user_id, true, codes, function(rows)
          if rows and #rows > 0 and User.settings and User.settings:readSetting(SETTING.USER_ID) == user_id then
            self.read_store:putEditions(user_id, book_id, rows, codes)
          end
        end)
      end
    end
  end
  if status and status.id then
    self.state.book_status = status
    self.state.book_status_fetched = true
    if file then
      self:saveSnapshot(file, status)
      if self.sync_queue then
        self.sync_queue:applyPending(file, self.state.book_status)
      end
    end
    return nil
  end

  -- Asked, and the library has no record of the book: it is on no shelf. Say so, rather than fall
  -- back to the saved copy, which may be older than that.
  if not errors then
    self.state.book_status = { book_id = self.settings:getLinkedBookId(), not_on_shelf = true }
    self.state.book_status_fetched = true
    if file and self.sync_queue then
      self.sync_queue:applyPending(file, self.state.book_status)
    end
    return nil
  end

  if file then
    self:hydrateBookStatus(file)
  else
    self.state.book_status = status or {}
  end

  return errors
end

return Cache

-- wrapper around hardcover_api to add higher level methods
local _ = require("gettext")
local logger = require("logger")
local util = require("util")

local UIManager = require("ui/uimanager")

local StatusDialogs = require("hardcover/lib/ui/status_dialogs")

local Api = require("hardcover/lib/hardcover_api")
local Background = require("hardcover/lib/background")
local Book = require("hardcover/lib/book")
local ReadHistory = require("hardcover/lib/read_history")
local ReadSender = require("hardcover/lib/read_sender")
local User = require("hardcover/lib/user")

local SETTING = require("hardcover/lib/constants/settings")

local Hardcover = {}
Hardcover.__index = Hardcover

function Hardcover:new(o)
  return setmetatable(o, self)
end

function Hardcover:showLinkBookDialog(force_search, link_callback)
  -- Show first, then look the book up.
  --
  -- findBookOptions resolves identifiers and falls back to a title search, which
  -- is two round trips before anything appeared. Tapping "Link book" on a
  -- disconnected device therefore did nothing for up to six seconds per
  -- request -- and on e-ink that is indistinguishable from a crashed device.
  --
  -- The dialog opens with the title/author of the book already open, so there is
  -- something meaningful on screen immediately, and the results replace it.
  local prefill = self.ui.document and self.ui.document:getProps() or {}
  local search_value = prefill.title

  self.dialog_manager:buildLoadingSearchDialog(
    _("Select book"),
    function(callback)
      -- Two lookups (identifiers, then a title search) in the background, so the
      -- dialog that is already on screen stays alive while they run.
      Background.run(function()
        -- findBookOptions returns (title, books, err); the dialog wants
        -- (books, err).
        local ok, resolved_title, books, err = pcall(self.findBookOptions, self, force_search)
        UIManager:nextTick(function()
          if not ok then
            callback(nil, tostring(resolved_title))
            return
          end
          search_value = search_value or resolved_title
          callback(books, err)
        end)
      end)
    end,
    {
      book_id = self.settings:getLinkedBookId()
    },
    function(book)
      Background.run(function()
        if self:linkBook(book) and link_callback then link_callback(book) end
      end)
    end,
    -- Without this the dialog cannot be searched from, and the initial lookup
    -- returns nothing often enough -- a thin metadata record, an edition with
    -- no ISBN -- that the dialog would be unusable without it.
    function(search)
      self.dialog_manager:updateSearchResults(search)
      return true
    end,
    search_value
  )
end

function Hardcover:updateCurrentBookStatus(status, privacy_setting_id)
  Background.run(function()
    local result, reason = self.cache:updateBookStatus(self.ui.document.file, status, privacy_setting_id)
    if not result and reason == "abandon" then
      StatusDialogs.info(_("Finish the waiting reread before changing this book's shelf."), 3)
      return
    end
    if not self.state.book_status.id then
      self.dialog_manager:showError("Book status could not be updated")
    end
  end)
end

function Hardcover:changeBookVisibility(visibility)
  Background.run(function()
    self.cache:cacheUserBook()

    if self.state.book_status.id then
      self:updateCurrentBookStatus(self.state.book_status.status_id, visibility)
    end
  end)
end

function Hardcover:linkBook(book)
  local filename = self.ui.document.file

  local delete = {}
  local clear_keys = { "book_id", "edition_id", "edition_format", "pages", "title" }
  for _, key in ipairs(clear_keys) do
    if book[key] == nil then
      table.insert(delete, key)
    end
  end

  local props = self.ui.doc_props or {}
  local language = book.language or (book.book and book.book.language)
  if not props.language then delete[#delete + 1] = "file_language" end
  if not (type(language) == "table" and language.code2) then delete[#delete + 1] = "edition_language" end
  local new_settings = {
    file_language = props.language,
    edition_language = type(language) == "table" and language.code2 or nil,
    book_id = book.book_id,
    edition_id = book.edition_id,
    edition_format = Book:editionFormatName(book.edition_format, book.reading_format_id),
    pages = book.pages,
    title = book.title,
    _delete = delete
  }

  -- Linking to a different book: nothing of the old book's identity (user
  -- book, read, status, queued progress) may be used for the new one. Without
  -- this its page updates land on the old book's read.
  local previous = self.settings:readBookSetting(filename, "book_id")
  local old_edition = self.settings:readBookSetting(filename, "edition_id")
  local old_pages = self.settings:pages()
  if previous ~= book.book_id then
    local queue = self.cache.sync_queue
    local pending = queue and queue:get(filename)
    if pending and pending.abandon_barrier then
      StatusDialogs.error(_("Finish or cancel the waiting reread before linking this book."))
      return false
    end
    self.settings:clearBookSnapshot(filename)
    if queue then queue:clear(filename) end
    self.state.book_status = {}
  end

  -- The same book with another edition: the server is asked first, when the book is on the
  -- user's shelf, so a failure leaves the link as it was.
  local changing = book.book_id and previous == book.book_id and new_settings.edition_id
    and new_settings.edition_id ~= old_edition
  local queue = self.cache.sync_queue
  if changing and queue and (queue:hasPending(filename) or queue:hasPending(book.book_id)
    or queue.sending_key == tostring(book.book_id)) then
    StatusDialogs.error(_("Sync or cancel this book's pending changes in Settings > Sync before changing edition."))
    return false
  end
  if changing then
    if self.on_edition_change then self.on_edition_change(true, filename) end
    local ok, moved = pcall(self.moveEdition, self, filename, book, new_settings.edition_id, old_pages)
    if not ok or not moved then
      if self.on_edition_change then self.on_edition_change(false, filename) end
      if not ok then error(moved, 0) end
      StatusDialogs.error(_("The edition could not be changed. Check your connection and try again."))
      return false
    end
  end

  self.settings:updateBookSetting(filename, new_settings)
  self.cache:cacheUserBook()
  if changing and self.on_edition_change then self.on_edition_change(false, filename) end

  return true
end

-- Moves the book to another edition. A shelved book is moved on Hardcover first: the edition is on
-- the shelf entry and on the current read, and the read's progress is in the old edition's pages,
-- so the read moves first, with its progress (converted by ReadHistory.convertPage, the one rule
-- the read editor uses too). Returns false, having changed nothing on this device, when Hardcover
-- does not answer; trying again is then safe, because it works from what was saved. linkBook
-- blocks this operation while changes in the old edition are pending.
function Hardcover:moveEdition(filename, book, edition_id, old_pages)
  local status = self.state.book_status
  if status.id then
    local read = Book:currentRead(status.user_book_reads)
    if read and read.id and not read.finished_at then
      local user_book = ReadSender.moveEdition(Api, {
        read_id = read.id, book_id = book.book_id, edition_id = edition_id,
        fields = {}, page = ReadHistory.convertPage(read.progress_pages, old_pages, book.pages),
        status_id = status.status_id, privacy_setting_id = status.privacy_setting_id,
        settings = self.settings, filename = filename, cache = self.cache,
        edition_format = book.edition_format, pages = book.pages, state = self.state,
      })
      if not user_book then return false end
    else
      local user_book = Api:updateUserBook(book.book_id, status.status_id, status.privacy_setting_id, edition_id)
      if not (user_book and user_book.id) then
        return false
      end
      for key, value in pairs(user_book) do status[key] = value end
      self.cache:saveSnapshot(filename, status)
    end
  end

  return true
end

-- Offline, use the last confirmed read as the edit base. Replay checks
-- that base again before changing the read on Hardcover.
function Hardcover:resolveSavedEdition(document, book_id, linked_id, cloud_id, read_id, use_cloud)
  local status = self.state.book_status
  local read, current_id = Book:editionMismatch(status, linked_id)
  if self.ui.document ~= document or self.settings:getLinkedBookId() ~= book_id
    or self.settings:getLinkedEditionId() ~= linked_id or not read or read.id ~= read_id
    or current_id ~= cloud_id then return false end
  local user_id = User:getId()
  local store = self.dialog_manager.read_store
  local saved = store and store:get(user_id, book_id)
  local cloud = read.edition
  for _, row in ipairs(saved and saved.editions or {}) do
    if tonumber(row.edition_id) == tonumber(cloud_id) then cloud = row; break end
  end
  if not cloud then return false, _("Connect once to download this book’s editions.") end
  local file = document.file
  if use_cloud then
    self.dialog_manager:applyEditionLink(file, cloud, cloud_id, book_id)
  else
    local queue = self.cache.sync_queue
    if queue:hasPending(book_id) then return false, _("Sync pending changes before changing edition.") end
    local pages, old_pages = tonumber(self.settings:pages()), tonumber(cloud.pages)
    local page = tonumber(read.progress_pages)
    if page and page > 0 then
      if not (pages and pages > 0 and old_pages and old_pages > 0) then
        return false, _("Both page counts are needed to move progress.")
      end
      page = ReadHistory.convertPage(page, old_pages, pages)
    end
    local format = self.settings:getLinkedEditionFormat()
    local entry = queue:enqueueReadEdit(file, {
      kind = "read_edition", current = true, user_id = user_id, book_id = book_id,
      user_book_id = status.id, read_id = read.id, title = self.settings:getLinkedTitle(),
      base = { id = read.id, started_at = read.started_at, edition_id = read.edition_id,
        progress_pages = read.progress_pages },
      change = { edition_id = linked_id, progress_pages = page },
      old_edition_id = cloud_id, old_pages = old_pages, old_format = cloud.edition_format,
      new_pages = pages, edition_format = format,
      edition = { edition_id = linked_id, pages = pages, edition_format = format },
    })
    if not entry then return false end
  end
  status.page_tracking = true
  return true
end

-- Recheck the current read before applying a choice. The question can outlive
-- a change made on another device, or even the file it was opened for.
function Hardcover:resolveEditionMismatch(document, book_id, linked_id, cloud_id, read_id, use_cloud)
  local file = document.file
  local function same_link()
    return self.ui.document == document and self.settings:getLinkedBookId() == book_id
      and self.settings:getLinkedEditionId() == linked_id
  end
  local queue = self.cache.sync_queue
  if not same_link() then return false end
  local reason
  local done = queue:withFlushLock(false, function()
    local user_id = User:getId()
    local status = Api:findUserBook(book_id, user_id)
    if not same_link() or not (status and status.id) then return false end
    local read, edition_id = Book:editionMismatch(status, linked_id)
    self.state.book_status = status
    self.cache:saveSnapshot(file, status)
    if not read then return true end
    if tostring(read.id) ~= tostring(read_id) or tostring(edition_id) ~= tostring(cloud_id) then
      return false
    end

    if use_cloud then
      local edition = Api:hydrateBookFromEdition(cloud_id, user_id)
      if not same_link() or not edition or tostring(edition.book_id) ~= tostring(book_id)
        or tostring(edition.edition_id) ~= tostring(cloud_id) then return false end
      local format = Book:editionFormatName(edition.edition_format, edition.reading_format_id)
      local update = { edition_id = edition.edition_id, pages = edition.pages, edition_format = format, _delete = {} }
      for _, key in ipairs({ "pages", "edition_format" }) do
        if update[key] == nil then update._delete[#update._delete + 1] = key end
      end
      self.settings:updateBookSetting(file, update)
      return true
    end

    local page = tonumber(read.progress_pages)
    local local_pages = tonumber(self.settings:pages())
    local cloud_pages = read.edition and tonumber(read.edition.pages)
    if page and page > 0 then
      if not cloud_pages then
        local edition = Api:hydrateBookFromEdition(cloud_id, user_id)
        cloud_pages = edition and tonumber(edition.pages)
      end
      if not same_link() then return false end
      if not (local_pages and local_pages > 0 and cloud_pages and cloud_pages > 0) then
        reason = _("Choose Hardcover’s edition to keep progress when an edition has no page count.")
        return false
      end
      page = ReadHistory.convertPage(page, cloud_pages, local_pages)
    end
    local moved, _, moved_read = ReadSender.moveEdition(Api, {
      read_id = read.id, book_id = book_id, edition_id = linked_id, fields = {}, page = page,
      status_id = status.status_id, privacy_setting_id = status.privacy_setting_id,
      filename = file, cache = self.cache,
    })
    if not moved and moved_read then
      -- The read is confirmed. Keep only the outstanding shelf change for replay.
      local entry = queue:enqueueReadEdit(file, {
        kind = "read_edition", current = true, user_id = user_id, book_id = book_id,
        user_book_id = status.id, read_id = read.id, target_edition_id = linked_id,
        base = { edition_id = linked_id }, change = { edition_id = linked_id },
        new_pages = local_pages, edition_format = self.settings:readBookSetting(file, "edition_format"),
      })
      if not entry then return false end
      read.edition_id, read.progress_pages, read.edition = linked_id, page, moved_read.edition
      self.cache:saveSnapshot(file, status)
      return true
    end
    if not moved then return false end
    if same_link() then self.state.book_status = moved end
    return true
  end)
  return done, reason
end

-- could be moved to book search model
function Hardcover:findBookOptions(force_search)
  local props = self.ui.document:getProps()
  local identifiers = Book:parseIdentifiers(props.identifiers)
  local user_id = User:getId()

  if not force_search then
    local book_lookup = Api:findBookByIdentifiers(identifiers, user_id)
    if book_lookup then
      return nil, { book_lookup }
    end
  end

  local title = props.title
  if not title or title == "" then
    local _dir, path = util.splitFilePathName(self.ui.document.file)
    local filename, _suffix = util.splitFileNameSuffix(path)

    title = filename:gsub("_", " ")
  end
  local result, err = Api:findBooks(title, props.authors, user_id)
  return title, result, err
end

function Hardcover:autolinkBook(book)
  if not book then
    return false
  end

  local linked = self:linkBook(book)
  if linked then
    -- A system event that can be wrong, so a dialog with a way to correct it (not a snackbar or toast).
    UIManager:nextTick(function()
      require("hardcover/lib/ui/auto_link_dialog").show {
        book = book,
        on_change = function() self:showLinkBookDialog(true) end,
        on_unlink = function()
          self.settings:updateBookSetting(self.ui.document.file, require("hardcover/lib/bulk_link").undoGuessConfig())
        end,
      }
    end)
  end
  return linked
end

function Hardcover:linkBookByIsbn(identifiers)
  if identifiers.isbn_10 or identifiers.isbn_13 then
    local user_id = User:getId()
    local book_lookup, err = Api:findBookByIdentifiers({
      isbn_10 = identifiers.isbn_10,
      isbn_13 = identifiers.isbn_13
    },
      user_id,
      true
    )
    if book_lookup then
      return self:autolinkBook(book_lookup)
    end
    return false, err
  end
end

function Hardcover:linkBookByHardcover(identifiers)
  if identifiers.book_slug or identifiers.edition_id then
    local user_id = User:getId()
    local book_lookup, err = Api:findBookByIdentifiers(
      { book_slug = identifiers.book_slug, edition_id = identifiers.edition_id }, user_id, true)
    if book_lookup then
      return self:autolinkBook(book_lookup)
    end
    return false, err
  end
end

function Hardcover:linkBookByTitle()
  local props = self.ui.document:getProps()

  local results, err = Api:findBooks(props.title, props.authors, User:getId())
  -- Title and author are not an exact identifier: only a single result is safe
  -- to link without asking. Several results are ambiguous and are left alone.
  if results and #results == 1 then
    return self:autolinkBook(results[1])
  end
  if results and #results > 1 then return false, { ambiguous = true } end
  return false, err
end

function Hardcover:tryAutolink()
  if self.settings:bookLinked() then
    return
  end

  local props = self.ui.document:getProps()

  local identifiers = Book:parseIdentifiers(props.identifiers)
  if ((identifiers.isbn_10 or identifiers.isbn_13) and self.settings:readSetting(SETTING.LINK_BY_ISBN))
    or ((identifiers.book_slug or identifiers.edition_id) and self.settings:readSetting(SETTING.LINK_BY_HARDCOVER))
    or (props.title and self.settings:readSetting(SETTING.LINK_BY_TITLE)) then
    self.wifi:withWifi(function()
      Background.run(function()
        self:_runAutolink(identifiers)
      end)
    end)
  end
end

function Hardcover:_runAutolink(identifiers)
  local linked, err = false, nil
  if self.settings:readSetting(SETTING.LINK_BY_ISBN) then
    linked, err = self:linkBookByIsbn(identifiers)
  end

  -- An exact identifier with several matches is ambiguous: do not fall through
  -- to a looser identifier and choose one of them anyway.
  if not linked and err and err.ambiguous then return end

  if not linked and self.settings:readSetting(SETTING.LINK_BY_HARDCOVER) then
    linked, err = self:linkBookByHardcover(identifiers)
  end
  if not linked and err and err.ambiguous then return end

  if not linked and self.settings:readSetting(SETTING.LINK_BY_TITLE) then
    self:linkBookByTitle()
  end
end

return Hardcover

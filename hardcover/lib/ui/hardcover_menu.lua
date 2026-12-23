local DataStorage = require("datastorage")
local Device = require("device")
local _ = require("gettext")
local math = require("math")
local os = require("os")
local logger = require("logger")

local T = require("ffi/util").template

local Font = require("ui/font")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local logger = require("logger")

local StatusDialogs = require("hardcover/lib/ui/status_dialogs")

local Api = require("hardcover/lib/hardcover_api")
local Background = require("hardcover/lib/background")
local Book = require("hardcover/lib/book")
local BookActions = require("hardcover/lib/book_actions")
local Network = require("hardcover/lib/network")
local Github = require("hardcover/lib/github")
local Updater = require("hardcover/lib/updater")
local User = require("hardcover/lib/user")
local _t = require("hardcover/lib/table_util")

local HARDCOVER = require("hardcover/lib/constants/hardcover")
local ICON = require("hardcover/lib/constants/icons")
local SETTING = require("hardcover/lib/constants/settings")
local VERSION = require("hardcover_version")
local EndOfBook = require("hardcover/lib/end_of_book")
local Shelf = require("hardcover/lib/shelf")
local SyncConflicts = require("hardcover/lib/sync_conflicts")
local Decisions = require("hardcover/lib/decisions")

local HardcoverMenu = {}
HardcoverMenu.__index = HardcoverMenu

function HardcoverMenu:new(o)
  return setmetatable(o or {
    enabled = true
  }, self)
end

-- `anywhere` also matches after the icon some items start with
local function findItem(items, prefix, anywhere)
  for _, item in ipairs(items) do
    local text = item.text or (item.text_func and item.text_func())
    local at = type(text) == "string" and text:find(prefix, 1, true)
    if at and (anywhere or at == 1) then return item end
  end
end

-- One effective shelf for the panel and its actions: Details can change it without updating the
-- reader snapshot.
function HardcoverMenu:bookShelfStatus()
  local status = self.state.book_status or {}
  local book_id = self.settings:getLinkedBookId()
  local file = self.ui.document and self.ui.document.file
  local op = book_id and self.sync_queue and self.sync_queue:shelfOp(book_id, User:getId())
  if op and op.kind == "remove" then return nil, true end
  local status_id = (file and self.sync_queue and self.sync_queue:statusOf(file)) or (op and op.status_id) or status.status_id
  if status_id or status.not_on_shelf then return status_id, status.not_on_shelf end
  if self.settings:bookLinked() then
    local dm = self.dialog_manager
    local shelves = dm and dm.shelves and dm:shelves()
    return require("hardcover/lib/reader_panel_facts").fromShelves(
      shelves, User:getId(), book_id, require("hardcover/lib/home").statusIds())
  end
end

-- What can be done to the file's link: change the edition or unlink it from this device.
-- The book page's Edition button opens it. `on_close` is called when the list is closed.
function HardcoverMenu:showLinkActions(on_close)
  local view = self:getSubMenuItems(true)
  local edition_item = findItem(view, "Change edition")
  require("hardcover/lib/ui/settings_dialog").show {
    title = _("Edition"),
    items = {
      { text = _("Change edition"), enabled_func = edition_item and edition_item.enabled_func,
        callback = edition_item and edition_item.callback, keep_menu_open = true },
      self:getUnlinkMenuItem(),
    },
    on_close = on_close,
  }
end

-- Run a dialog-opening action immediately, arranging wifi around it.
--
-- This exists because running the action from inside an AutoWifi callback made
-- it conditional: on several paths (airplane mode, a pending connection, a
-- device that cannot restore wifi) that callback never fired and the tapped
-- menu item did nothing at all. On e-ink that reads as a screen that never
-- updates.
--
-- zlibrary.koplugin avoids this by showing every dialog directly in the menu
-- callback and dealing with connectivity separately. Do the same here: the user
-- asked for a screen, so open it. If it turns out wifi is needed, the fetch
-- fails and the dialog reports that; the wifi prompt is a convenience layered
-- on top, never a gate in front of the UI.
--
-- `needs_wifi` is false for actions that work from local data and so should
-- never prompt at all.
function HardcoverMenu:withWifiThen(action, needs_wifi)
  if not needs_wifi then
    action(false)
    return
  end

  -- Open the screen first. If wifi is already up this is the whole story.
  if NetworkMgr:isWifiOn() then
    action(false)
    return
  end

  -- Wifi is down. Show the dialog regardless, then try to bring the connection
  -- up so the fetch inside it can succeed.
  action(false)

  self.wifi:wifiPrompt(function(wifi_enabled)
    if wifi_enabled then
      UIManager:nextTick(function()
        self.wifi:wifiDisablePrompt()
      end)
    end
  end)
end

local privacy_labels = {
  [HARDCOVER.PRIVACY.PUBLIC] = "Public",
  [HARDCOVER.PRIVACY.FOLLOWS] = "Follows",
  [HARDCOVER.PRIVACY.PRIVATE] = "Private"
}

function HardcoverMenu:mainMenu()
  -- One button for both places. In the file browser (no book open) it opens the home
  -- screen, which holds everything else (Sync, Account, Settings and About are behind
  -- its cog). In the reader it opens the panel for the open book; the book details screen's
  -- Edition actions change the edition or unlink this device.
  return {
    enabled_func = function()
      return self.enabled
    end,
    text_func = function()
      if self.ui and self.ui.document and self.settings:bookLinked() then
        return _("Hardcover: " .. ICON.LINK)
      end
      return _("Hardcover")
    end,
    callback = function()
      self:open()
    end,
  }
end

-- What the Hardcover button does: the open book's panel while reading, the home
-- screen otherwise (the file browser). Also what the "Hardcover" gesture action runs.
function HardcoverMenu:open()
  if self.ui and self.ui.document then
    return self:showReaderPanel()
  end
  return self.dialog_manager:showHome()
end

-- The panel for the open book (see ui/reader_panel.lua). It is the same actions
-- the reader menu has, reached from big buttons: each one runs the menu item it
-- stands for, handed a stand-in menu whose updateItems redraws the panel, so the
-- panel and the menu cannot disagree about what an action does.
local STATUS_LABELS = {
  [HARDCOVER.STATUS.TO_READ] = "Want to Read",
  [HARDCOVER.STATUS.READING] = "Currently Reading",
  [HARDCOVER.STATUS.PAUSED] = "Paused",
  [HARDCOVER.STATUS.FINISHED] = "Read",
  [HARDCOVER.STATUS.DNF] = "Did Not Finish",
}

local function ratingText(value)
  return value == 0 and _("No rating") or string.format("%.1f", value)
end

function HardcoverMenu:maybeAskEdition(manual, on_done)
  local document = self.ui and self.ui.document
  if not (self.enabled and document and self.cache and self.cache.editionMismatch) then return false end
  local read, cloud_id = self.cache:editionMismatch(document.file)
  if not read then return false end
  if self.state.edition_question then return true end

  local book_id = self.settings:getLinkedBookId()
  local linked_id = self.settings:getLinkedEditionId()
  local key = table.concat({ tostring(book_id), tostring(read.id), tostring(linked_id), tostring(cloud_id) }, "/")
  if not manual and self.state.edition_prompt_document == document and self.state.edition_prompt_key == key then return true end
  self.state.edition_prompt_document, self.state.edition_prompt_key = document, key

  local picker
  local function close()
    self.state.edition_question = nil
  end
  local function choose(use_cloud)
    UIManager:close(picker)
    Background.run(function()
      local online = Network.connected()
      local resolve = online and self.hardcover.resolveEditionMismatch or self.hardcover.resolveSavedEdition
      local ok, done, reason = pcall(resolve, self.hardcover,
        document, book_id, linked_id, cloud_id, read.id, use_cloud)
      close()
      if not ok or not done then
        StatusDialogs.error(reason or _("Could not change edition. Try again from the reader panel."))
      end
      if on_done then on_done() end
      if ok and done and online and self.flush_sync then self.flush_sync() end
    end)
  end
  local function describe(label, format, pages, language)
    local details = {}
    if format and format ~= "" then details[#details + 1] = format end
    if language and language ~= "" then details[#details + 1] = language end
    pages = tonumber(pages)
    if pages and pages > 0 then
      details[#details + 1] = string.format(_("%d pages"), pages)
    end
    return #details > 0 and label .. " · " .. table.concat(details, " · ") or label
  end
  local cloud = read.edition or {}
  picker = require("hardcover/lib/ui/picker").new {
    title = _("Progress paused: editions differ"),
    rows = {
      { text = describe(_("Use Hardcover’s edition"),
          Book:editionFormatName(cloud.edition_format, cloud.reading_format_id), cloud.pages,
          cloud.language and (cloud.language.language or cloud.language.code2)),
        primary = true, callback = function() choose(true) end },
      { text = describe(_("Use KOReader’s edition"), self.settings:getLinkedEditionFormat(), self.settings:pages()),
        callback = function() choose(false) end },
      { text = _("Decide later"), callback = function() UIManager:close(picker); close() end },
    },
    close_callback = close,
  }
  self.state.edition_question = picker
  UIManager:show(picker)
  return true
end

function HardcoverMenu:showReaderPanel()
  if not (self.ui and self.ui.document) then
    StatusDialogs.info(_("Open a book first."))
    return
  end

  local panel
  local shim = { updateItems = function() if panel then panel:render() end end }

  -- run a menu item: a list opens as a settings-style screen, anything else is
  -- called as the menu would
  local function run(item)
    if not item then return end
    local children = item.sub_item_table_func and item.sub_item_table_func() or item.sub_item_table
    if children then
      local text = item.text or (item.text_func and item.text_func()) or ""
      require("hardcover/lib/ui/settings_dialog").show {
        title = (text:gsub("[:%s]+$", "")),
        items = children,
        on_close = function() shim.updateItems() end,
      }
    elseif item.callback then
      item.callback(shim)
    end
  end

  local function enabled(item)
    if not item then return false end
    if item.enabled_func then return item.enabled_func() and true or false end
    return true
  end

  local function model()
    local linked = self.settings:bookLinked()
    local status = self.state.book_status or {}
    -- the status the book has, with a change still waiting to be sent counted (as the page path counts it)
    local file = self.ui.document and self.ui.document.file
    local pending = file and self.sync_queue:get(file)
    local status_id, not_on_shelf = self:bookShelfStatus()
    local doc_title = self.ui.doc_props and self.ui.doc_props.display_title
    local title = (linked and self.settings:getLinkedTitle()) or doc_title or _("This book")

    local view = self:getSubMenuItems(true)
    local status_items = self:getStatusSubMenuItems()
    local pages_item = findItem(status_items, "Update page")
    local rating_item = findItem(status_items, "Set rating") or findItem(status_items, "Update rating")
    local link_item = findItem(view, "Linked book") or findItem(view, "Link book")
    local edition_item = findItem(view, "Change edition")
    -- just the statuses (and Remove); page, note and rating have buttons of their own
    local status_item = findItem(view, "Update status") and {
      text = _("Update status"),
      enabled_func = function() return self.enabled and self.settings:bookLinked() end,
      sub_item_table_func = function()
        local all = self:getStatusSubMenuItems()
        return { all[1], all[2], all[3], all[4], all[5], all[6] }
      end,
    }

    local mismatch = self.cache and self.cache.editionMismatch and self.cache:editionMismatch(file)
    local reads = status.user_book_reads
    local read = Book:currentRead(reads)
    local facts = require("hardcover/lib/reader_panel_facts").describe {
      linked = linked,
      status_id = status_id,
      not_on_shelf = not_on_shelf,
      saved_page = not mismatch and ((pending and pending.mapped_page) or (read and read.progress_pages)) or nil,
      pages = not mismatch and self.settings:pages() or nil,
      sync_on = self.settings:syncEnabled(),
      status_label = status_id and Shelf.statusLabel(status_id) or nil,
      -- (the emulator scenarios' settings stand-ins have no such method; the facts default to 5)
      start_pages = self.settings.startReadingPages and self.settings:startReadingPages() or nil,
    }
    local contextual = {
      reread = { text = _("Read again"), run = function() self:readAgain() end },
      restart = { text = _("Start over"), run = function() self:readAgain(true) end },
      resume = { text = _("Resume"), run = function() self:resumeReading() end },
      start = { text = _("Start reading"), run = function() run(findItem(status_items, "Currently Reading", true)) end },
      shelf = { text = _("Add to shelf"), run = function() run(status_item) end },
    }
    local shelf_action = facts.action and contextual[facts.action]
    if shelf_action then shelf_action.enabled = self.enabled end

    local actions = {}
    local function add(text, item, extra)
      local action = { text = text, enabled = enabled(item), run = function() run(item) end }
      for k, v in pairs(extra or {}) do action[k] = v end
      actions[#actions + 1] = action
    end

    -- the mid-book actions, as in the mock. The edition and the link are changed from the book's
    -- page (its Edition button; see showLinkActions)
    if linked then
      if mismatch then
        actions[#actions + 1] = { text = _("Choose edition"), icon = "sync",
          enabled = self.enabled, run = function() self:maybeAskEdition(true, shim.updateItems) end }
      else
        add(_("Progress"), pages_item, { icon = "sync" })
      end
      add(_("Status"), status_item, { icon = "shelf" })
      add(_("Rate"), rating_item, { icon = "star" })
      actions[#actions + 1] = {
        text = _("Journal"), icon = "edit", enabled = self.enabled,
        run = function()
          self.dialog_manager:showBookJournal(self.settings:getLinkedBookId(), self.settings:getLinkedTitle(), {
            user_book_id = status.id, status_id = status_id,
            -- the note and quote form, as "Add a note" opens it; `on_saved` refreshes the journal
            write = function(event_type, on_saved)
              local current_page = self.ui:getCurrentPage()
              self.dialog_manager:journalEntryForm("", self.ui.document, current_page, self.settings:pages(),
                nil, event_type, on_saved)
            end,
          })
        end,
      }
      actions[#actions + 1] = {
        text = _("Details"), icon = "book-open", enabled = self.enabled,
        run = function()
          self:withWifiThen(function()
            self.dialog_manager:showBookDetail(self.settings:getLinkedBookId(), self.settings:getLinkedEditionId())
          end, true)
        end,
      }
    else
      add(_("Link this book"), link_item)
    end
    -- the mock has nothing else; status, note, reviews and settings are on the book page
    -- and in the Hardcover menu

    -- the gear at the top right: Home, link or unlink, the edition, and all of the plugin's settings
    local gear_link_item = linked and self:getUnlinkMenuItem() or link_item
    local menu_rows = {
      { text = _("Hardcover Home"), run = function()
        if panel and UIManager:isWidgetShown(panel) then panel:onClose() end
        self.dialog_manager:showHome()
      end },
      { text = linked and _("Unlink book") or _("Link this book"), enabled = enabled(gear_link_item),
        run = function() run(gear_link_item) end },
    }
    if linked then
      menu_rows[#menu_rows + 1] = { text = _("Change edition"), enabled = enabled(edition_item),
        run = function() run(edition_item) end }
      menu_rows[#menu_rows + 1] = { text = _("Reading history"), enabled = self.enabled,
        run = function()
          if panel and UIManager:isWidgetShown(panel) then panel:onClose() end
          self.dialog_manager:showLinkedReadHistory()
        end }
    end
    menu_rows[#menu_rows + 1] = { text = _("All Hardcover settings"),
      run = function() self.dialog_manager:showSettings() end }

    -- Covers already saved with book details can be shown immediately, including offline.
    local cover_path
    local store = self.dialog_manager and self.dialog_manager.book_store
    if linked and store and store.rows then
      local rows = store:rows({ self.settings:getLinkedBookId() })
      local cached = rows and rows[self.settings:getLinkedBookId()]
      local book = cached and (cached.book or cached)
      local image = book and book.cached_image
      if image and image.url then
        cover_path = require("hardcover/lib/ui/image_loader"):cachedPath(image.url, "small")
      end
    end
    return {
      title = title,
      linked = linked,
      cover_path = cover_path,
      status = facts.status,
      rating = status.rating,
      progress = facts.progress,
      message = facts.message,
      pills = {},
      menu = { title = _("Settings"), rows = menu_rows },
      line = mismatch and _("Progress sync paused") or facts.line,
      shelf = facts.shelf,
      shelf_action = shelf_action,
      hint = facts.hint,
      -- the switch means "Hardcover follows this book". It is not offered for a Finished or Did not
      -- finish book: neither page progress nor a status change is sent for those, so it would do nothing.
      -- Where reading moves the book (Want to Read, no shelf) a line under it says what to do, switch on or off.
      track = facts.track and {
        checked = self.settings:syncEnabled(),
        toggle = function() self.settings:setSync(not self.settings:syncEnabled()) end,
        note = facts.track_note,
      } or nil,
      actions = actions,
    }
  end

  -- The panel opens at once, from what the device already knows (the saved copy with
  -- the offline queue over it). The book's record is fetched after, in the background:
  -- it used to be fetched first, with the screen frozen for as long as Hardcover took
  -- to answer, and the panel only appeared after that.
  panel = require("hardcover/lib/ui/reader_panel").show { model = model }
  self.reader_panel = panel
  if self.settings:bookLinked() then
    local function signature()
      local status = self.state.book_status or {}
      local reads = status.user_book_reads
      local read = Book:currentRead(reads)
      return table.concat({ tostring(status.status_id), tostring(status.rating),
        tostring(read and read.finished_at), tostring(read and read.progress_pages),
        tostring(read and read.edition_id), tostring(status.edition_id) }, "|")
    end
    local before = signature()
    Background.run(function()
      self.cache:cacheUserBook()
      -- redraw only when the answer changed what the panel shows
      if panel and UIManager:isWidgetShown(panel) then
        if signature() ~= before then panel:render() end
        self:maybeAskEdition(nil, shim.updateItems)
      end
    end)
  end
  return panel
end

-- Two menus from one definition, because the reader and the file browser have
-- different jobs.
--
--   * In the reader (book_view): tracking and information about the book that is
--     open -- linking, progress, status, rating, notes, details, sync, and the
--     tracking settings. Nothing that is about the rest of your library.
--   * In the file browser: the home screen first (your shelves), then sync,
--     account, settings and about.
--
-- Items are gated with `book_view and {...}` / `not book_view and {...}`; the
-- falsy ones are filtered out at the end.
function HardcoverMenu:getSubMenuItems(book_view)
  local menu_items = {
    book_view and {
      text_func = function()
        if self.settings:bookLinked() then
          -- need to show link information somehow. Maybe store title
          local title = self.settings:getLinkedTitle()
          if not title then
            title = self.settings:getLinkedBookId()
          end
          return _("Linked book: " .. title)
        else
          return _("Link book")
        end
      end,
      enabled_func = function()
        -- leave button enabled to allow clearing local link when api disabled
        return self.enabled or self.settings:bookLinked()
      end,
      hold_callback = function(menu_instance) self:unlinkBook(menu_instance) end,
      keep_menu_open = true,
      callback = function(menu_instance)
        if not self.enabled then
          return
        end

        local force_search = self.settings:bookLinked()

        self.hardcover:showLinkBookDialog(force_search, function()
          menu_instance:updateItems()
        end)
      end,
    },
    book_view and {
      text_func = function()
        local edition_format = self.settings:getLinkedEditionFormat()
        local title = "Change edition"

        if edition_format then
          title = title .. ": " .. edition_format
        elseif self.settings:getLinkedEditionId() then
          return title .. ": physical book"
        end

        return _(title)
      end,
      enabled_func = function()
        return self.enabled and self.settings:bookLinked()
      end,
      callback = function(menu_instance)
        if self:maybeAskEdition(true, function() menu_instance:updateItems() end) then return end
        -- Edit the current read when there is one; otherwise choose an edition for the link.
        local status = self.state and self.state.book_status
        local read = status and Book:currentRead(status.user_book_reads)
        if status and status.id and read and not read.finished_at then
          self.dialog_manager:showLinkedReadHistory { edit_current = true }
        else
          local book_id = self.settings:getLinkedBookId()
          self.dialog_manager:buildLoadingSearchDialog(
            _("Select edition"),
            function(callback)
              local user_id = User:getId()
              local store = self.dialog_manager.read_store
              local saved = store and store:get(user_id, book_id)
              local function show(rows, err)
                if not rows or #rows == 0 then rows = saved and saved.editions end
                if not rows or #rows == 0 then
                  callback(nil, err or _("Connect once to download this book’s editions."))
                  return
                end
                local choices = {}
                for _, row in ipairs(rows) do
                  if tonumber(row.reading_format_id) ~= 2 then choices[#choices + 1] = row end
                end
                callback(choices)
              end
              if not Network.connected() then return show() end
              Api:findEditionsAsync(book_id, user_id, true, function(rows, err)
                if store and rows and #rows > 0 then store:putEditions(user_id, book_id, rows) end
                show(rows, err)
              end)
            end,
            { edition_id = self.settings:getLinkedEditionId() },
            function(edition)
              Background.run(function()
                if self.settings:getLinkedBookId() ~= book_id then return end
                if not Network.connected() then
                  local file = self.ui.document.file
                  local current = self.state.book_status or {}
                  if current.id then
                    local payload = self.cache:queueMeta(file)
                    payload.status_id = current.status_id
                    payload.from_status_id = current.status_id
                    payload.edition_id = edition.edition_id
                    payload.shelf_edition = true
                    if not current.status_id or self.sync_queue:hasPending(book_id)
                      or not self.sync_queue:enqueueStatus(file, payload) then
                      StatusDialogs.error(_("Sync pending changes before changing edition."))
                      return
                    end
                  end
                  self.dialog_manager:applyEditionLink(file, edition, edition.edition_id, book_id)
                  menu_instance:updateItems()
                  StatusDialogs.info(_("Edition saved on this device."))
                elseif self.hardcover:linkBook(edition) then
                  menu_instance:updateItems()
                end
              end)
            end,
            nil,
            nil,
            true
          )
        end
      end,
      keep_menu_open = true,
      separator = true
    },
    book_view and {
      text = _("Update status"),
      enabled_func = function()
        return self.settings:bookLinked()
      end,
      sub_item_table_func = function()
        self.cache:cacheUserBook()

        return self:getStatusSubMenuItems()
      end,
      separator = true
    },
    book_view and {
      text = _("Book details"),
      enabled_func = function()
        return self.enabled and self.settings:bookLinked()
      end,
      callback = function()
        self:withWifiThen(function()
          self.dialog_manager:showBookDetail(
            self.settings:getLinkedBookId(),
            self.settings:getLinkedEditionId()
          )
        end, true)
      end,
      keep_menu_open = true,
      separator = true
    },
    book_view and self:getUnlinkMenuItem(),
    self:getSyncMenuItem(),
    self:conflictCount() > 0 and self:getSyncConflictsMenuItem(),
    -- OAuth sign-in/out. Only offered when hardcover_config.lua supplies a
    -- client_id; with a static API key there is nothing to sign in to.
    -- In the file browser always; in the reader only when there is something to do
    -- (signed out), since tracking cannot work without it.
    self.auth and self.auth:usingOAuth() and (not book_view or self.auth:needsReauth()) and self:getAccountMenuItem(),
    {
      text = _("Settings"),
      sub_item_table_func = function()
        if book_view then
          -- the reader menu already has Sync, and shows the account itself when
          -- you are signed out; signed in, the account (to sign out) lives here
          return self:getHomeSettingsItems({ sync = false, account = not (self.auth and self.auth:needsReauth()) })
        end
        return self:getSettingsSubMenuItems()
      end,
    },
  }
  return _t.filter(menu_items, function(v)
    return v
  end)
end

-- Updates: look for a newer release and install it. The result of the daily
-- background check (see DialogManager:checkForUpdate) is remembered in the
-- settings, so the row says so without asking GitHub again.
function HardcoverMenu:installUpdate(release)
  local dir = Updater.pluginDir()
  if not dir then
    StatusDialogs.info(_("Can't tell where the plugin is installed."))
    return
  end
  local progress = StatusDialogs.loading(_("Downloading the update…"))
  UIManager:nextTick(function()
    local ok, installed, err = pcall(Updater.install, release, dir)
    StatusDialogs.close(progress)
    if not ok then installed, err = false, installed end
    if not installed then
      StatusDialogs.info(T(_("The update failed: %1"), tostring(err)))
      return
    end
    self.settings:updateSetting(SETTING.UPDATE_AVAILABLE, false)
    if Device:canRestart() then
      StatusDialogs.confirm {
        title = _("Update installed"),
        text = T(_("Hardcover Sync %1 is installed. Restart KOReader to use it?"), release.version),
        ok_text = _("Restart"),
        cancel_text = _("Later"),
        ok_callback = function() UIManager:restartKOReader() end,
      }
    else
      StatusDialogs.info(T(_("Hardcover Sync %1 is installed. Restart KOReader to use it."), release.version))
    end
  end)
end

function HardcoverMenu:showRelease(release)
  if not release.version then
    StatusDialogs.info(T(_("Hardcover Sync is up to date (v%1)."), (VERSION.text or table.concat(VERSION, "."))))
    return
  end
  return require("hardcover/lib/ui/release_dialog").show {
    release = release,
    current_version = VERSION.text or table.concat(VERSION, "."),
    on_install = function() self:installUpdate(release) end,
  }
end

-- Developer option: install a branch (or pull request) straight from GitHub's archive.
function HardcoverMenu:installFromBranch()
  local InputDialog = require("hardcover/lib/ui/components/input_dialog")
  local input
  input = InputDialog:new {
    title = _("Branch or pull request"),
    input = self.settings:readSetting(SETTING.UPDATE_BRANCH) or "main",
    text = _("A branch name, or a pull request number like #123."),
    buttons = {
      { label = _("Cancel"), callback = function() UIManager:close(input) end },
      { label = _("Install"), primary = true, callback = function()
          local ref = input:getInputText()
          UIManager:close(input)
          local release, why = Updater.branchRelease(ref)
          if not release then
            StatusDialogs.info(_(why))
            return
          end
          self.settings:updateSetting(SETTING.UPDATE_BRANCH, ref)
          self:installUpdate(release)
        end },
    },
  }
  UIManager:show(input)
  if input.onShowKeyboard then input:onShowKeyboard() end
end

function HardcoverMenu:getUpdateMenuItems()
  return {
    {
      text_func = function()
        local found = Updater.available(self.settings, VERSION)
        if found then return T(_("Update available: v%1"), found.version) end
        return _("Check for updates")
      end,
      callback = function()
        local checking = StatusDialogs.loading(_("Checking for updates…"))
        Github:latestReleaseAsync(function(release, why)
          StatusDialogs.close(checking)
          if not release then
            local message = _("Couldn't reach GitHub. Try again when you're online.")
            if why == "limited" then
              message = _("GitHub is limiting requests from this connection for now. Try again in a while.")
            elseif why == "answer" then
              message = _("GitHub answered, but not with a release list. Try again in a while.")
            end
            StatusDialogs.info(message)
            return
          end
          Updater.remember(self.settings, release)
          self:showRelease(release)
        end, self.settings:readSetting(SETTING.UPDATE_BETA) == true)
      end,
      keep_menu_open = true,
    },
    {
      text = _("Check for updates automatically"),
      checked_func = function()
        return self.settings:readSetting(SETTING.UPDATE_CHECK) ~= false
      end,
      callback = function()
        self.settings:updateSetting(SETTING.UPDATE_CHECK,
          self.settings:readSetting(SETTING.UPDATE_CHECK) == false)
      end,
      keep_menu_open = true,
    },
    {
      text = _("Include beta versions"),
      checked_func = function()
        return self.settings:readSetting(SETTING.UPDATE_BETA) == true
      end,
      callback = function()
        self.settings:updateSetting(SETTING.UPDATE_BETA,
          self.settings:readSetting(SETTING.UPDATE_BETA) ~= true)
        -- ask again at the next chance, not tomorrow: the answer is different now
        self.settings:updateSetting(SETTING.UPDATE_LAST_CHECK, 0)
      end,
      keep_menu_open = true,
    },
    {
      text = _("Install from branch (developer)"),
      callback = function() self:installFromBranch() end,
      keep_menu_open = true,
    },
  }
end

-- About: version, project, settings file. Lives in the settings screen, which is
-- where the file browser's Hardcover entry (it opens Home) puts everything that
-- used to be the first menu screen.
function HardcoverMenu:getAboutMenuItem()
  return {
    text = _("About"),
    callback = function()
      local version = (VERSION.text or table.concat(VERSION, "."))
      local settings_file = DataStorage:getSettingsDir() .. "/" .. "hardcoversync_settings.lua"

      -- Build the text with a placeholder for the "latest release" note, show
      -- the box straight away, and fill the note in if GitHub answers.
      --
      -- This used to call Github:newestRelease() BEFORE showing anything, and
      -- that request had no timeout. With no route to api.github.com it
      -- blocked for a long time, so the About box never appeared at all --
      -- indistinguishable on e-ink from a screen that failed to refresh.
      -- Showing first and asking second makes the screen's appearance
      -- independent of the network.
      local Dialog = require("hardcover/lib/ui/components/dialog")
      local box
      -- latest: nil = not known; checking: the question is still out
      local function show(latest, checking)
        local line = "v" .. version
        if latest then line = line .. T(_(" (latest v%1)"), latest)
        elseif checking then line = line .. _(" \u{25CB} checking for a newer release\u{2026}") end
        if box and not box.closed then box:close() end
        box = Dialog.show {
          title = _("Hardcover Sync"),
          text = line .. "\n\n" .. _("Updates book progress and status on Hardcover.app.") .. "\n\n"
            .. "github.com/CaptainCamin/HardcoverSync.koplugin\n"
            .. _("(a fork of github.com/billiam/hardcoverapp.koplugin)") .. "\n\n" .. _("Settings:") .. "\n" .. settings_file,
          buttons = { { label = _("Close"), primary = true } },
        }
      end
      show(nil, true)

      -- Update in place once the answer arrives, if the box is still up.
      Github:newestReleaseAsync(function(new_release)
        if box and not box.closed then show(new_release, false) end
      end, self.settings:readSetting(SETTING.UPDATE_BETA) == true)
    end,
    keep_menu_open = true
  }
end

-- The Sync item's sibling: shown only while a book's offline progress disagrees
-- with Hardcover and the user has not yet said which to keep.
-- everything waiting to be sent: progress and status changes, and goal changes
function HardcoverMenu:pendingTotal()
  return self.sync_queue:changeCount() + (self.goal_queue and self.goal_queue:count() or 0)
    + (self.rating_queue and self.rating_queue:count() or 0)
    + (self.list_queue and self.list_queue:count() or 0)
    + (self.journal_queue and self.journal_queue:count() or 0)
    + (self.review_queue and self.review_queue:count() or 0)
end

function HardcoverMenu:conflictCount()
  return Decisions.count({
    user_id = User.settings and User:getId() or nil,
    sync_queue = self.sync_queue, goal_queue = self.goal_queue, rating_queue = self.rating_queue,
    list_queue = self.list_queue, journal_queue = self.journal_queue, review_queue = self.review_queue,
  })
end

-- Every change waiting to be sent, each with a way to cancel just that one, a way to discard
-- what Sync queues, and a way to send the rest. Sync opens this when something waits, and so
-- does a tap on Home's sync box.
function HardcoverMenu:showPendingChanges(menu_instance)
  -- loaded here, not at the top: the screen pulls in the settings page and its widgets
  require("hardcover/lib/ui/pending_changes_dialog").show {
    queues = {
      user_id = User:getId(),
      sync_queue = self.sync_queue, goal_queue = self.goal_queue, rating_queue = self.rating_queue,
      list_queue = self.list_queue, journal_queue = self.journal_queue,
      review_queue = self.review_queue,
    },
    on_cancel = function(row)
      self:pendingCancelled(row)
      self:queueChanged()
    end,
    on_discard = function() self:queueChanged() end,
    on_send = function() self:sendPending() end,
    on_retry = function() self:sendPending() end,
    on_sign_in = function(done)
      self.on_sign_in(function()
        self:sendPending()
        if done then done() end
      end)
    end,
    -- an answer is only useful once it is sent; this sends whatever may now be ready
    on_resolved = function(decision, outcome)
      if outcome and outcome.kind == "shelf" and self.dialog_manager
          and self.dialog_manager.removalKept then
        self.dialog_manager:removalKept(outcome)
      elseif outcome and outcome.kind == "edition_link" and self.dialog_manager
          and self.dialog_manager.restoreEditionLink then
        self.dialog_manager:restoreEditionLink(outcome.action, outcome.book_id)
      end
      if outcome and outcome.kind == "combine" and self.dialog_manager
          and self.dialog_manager.combineReview then
        self:queueChanged()
        self.dialog_manager:combineReview(outcome)
        return
      end
      self:queueChanged()
      if decision and decision.book_id and self.dialog_manager
          and self.dialog_manager.refreshBookState then
        self.dialog_manager:refreshBookState(decision.book_id)
      end
      if outcome and (outcome.kind == "rating" or outcome.kind == "review")
          and not Network.connected() then
        StatusDialogs.info(_("Choice saved; will check Hardcover when connected."), 2)
      elseif self:pendingTotal() > 0 then
        self:sendPending()
      else
        StatusDialogs.info(_("Choice saved."), 2)
      end
    end,
  }
  if menu_instance and menu_instance.updateItems then menu_instance:updateItems() end
end

-- Sends what is waiting. Syncing genuinely needs a connection, but the confirmation message
-- must still appear when it cannot be sent -- otherwise the menu item looks dead. withWifiThen
-- reports the outcome either way.
function HardcoverMenu:sendPending()
  self:withWifiThen(function() self.on_flush_sync_queue() end, true)
end

-- Home's sync box says what is waiting, so it is drawn again after a change to the queues.
function HardcoverMenu:queueChanged()
  if self.dialog_manager and self.dialog_manager.queueChanged then self.dialog_manager:queueChanged() end
end

-- A waiting change was cancelled: the screens that showed it as if it had happened go back
-- to what Hardcover has (goals right away; the open book's record is read again).
function HardcoverMenu:pendingCancelled(row)
  if row.kind == "goal" and self.dialog_manager and self.dialog_manager.applyGoals then
    self.dialog_manager:applyGoals(self.dialog_manager:savedGoals())
  end
  if (row.kind == "shelf" or row.kind == "list" or row.shelf_op)
      and self.dialog_manager and self.dialog_manager.pendingUndone then
    self.dialog_manager:pendingUndone(row)
  end
  if (row.kind == "page" or row.kind == "status" or row.kind == "rating")
      and self.cache and self.settings:bookLinked() and self.ui and self.ui.document then
    Background.run(function() self.cache:cacheUserBook() end)
  end
end

function HardcoverMenu:getSyncConflictsMenuItem()
  return {
    text_func = function()
      return SyncConflicts.menuText(self:conflictCount())
    end,
    enabled_func = function()
      return self.enabled and self:conflictCount() > 0
    end,
    callback = function(menu_instance)
      -- one home for every open question: the same group Pending changes shows
      self:showPendingChanges(menu_instance)
    end,
    keep_menu_open = true,
    tile = _("Decisions"),
  }
end

-- Unlink and discard were long presses only; they are rows now (the long press stays a shortcut).
-- Runs `scan` to its end without freezing the screen, showing a progress dialog with a Stop button.
-- `opts`: heading, step(scan) (true when it used the network), done(scan), rate (seconds to wait
-- after a network step), progress(scan) (the line under the heading), fraction(scan) (0 to 1, for the
-- bar), on_finish(scan).
-- Work that does not call Hardcover (reading a file) gives the screen a turn between steps; the
-- requests run in Background.run so they do not block it either.
function HardcoverMenu:runScan(scan, opts)
  local ProgressDialog = require("hardcover/lib/ui/components/progress_dialog")
  local progress
  local function closeProgress()
    if progress then
      progress:close()
      progress = nil
    end
  end
  local function showProgress()
    local line, fraction = opts.progress(scan), opts.fraction and opts.fraction(scan)
    if progress then
      progress:update { text = line, fraction = fraction }
    else
      progress = ProgressDialog.show { title = opts.heading, text = line, fraction = fraction,
        stop = { callback = function() scan.cancelled = true end } }
    end
  end

  showProgress()
  Background.run(function()
    local rounds = 0
    while not opts.done(scan) do
      local used_network = opts.step(scan)
      rounds = rounds + 1
      if used_network or rounds % 10 == 0 or scan.refresh_progress then
        scan.refresh_progress = nil
        showProgress()
      end
      Background.sleep(used_network and opts.rate or 0)
    end
    closeProgress()
    opts.on_finish(scan)
  end)
end

-- Saves the details of the books in `settings` (see DetailsSync.pending) that have none saved, so
-- they open offline: BATCH books to a request. `on_finish(scan)` gets the finished scan.
function HardcoverMenu:saveDetails(settings, on_finish)
  local DetailsSync = require("hardcover/lib/details_sync")
  local store = self.book_store
  local items = store and DetailsSync.pending(settings, function(book_id, edition_id)
    return store:hasDetail(book_id, edition_id)
  end) or {}
  if #items == 0 then return on_finish(nil) end

  local scan = DetailsSync.new(items, {
    fetch = function(batch) return Api:getBookDetails(batch, User:getId()) end,
    save = function(book_id, edition_id, detail) return store:saveDetail(book_id, edition_id, detail, true) end,
  })
  self:runScan(scan, {
    heading = _("Saving book details..."),
    step = DetailsSync.step,
    done = DetailsSync.done,
    rate = DetailsSync.RATE,
    progress = function(running)
      return T(_("%1 of %2 books"), tostring(running.index), tostring(DetailsSync.total(running)))
    end,
    fraction = function(running)
      local total = DetailsSync.total(running)
      return total > 0 and running.index / total or 0
    end,
    on_finish = function(finished)
      store:evict()
      on_finish(finished)
    end,
  })
end

-- One offer when upgrading an existing library. A new installation has
-- no links yet and will save editions as books are linked.
function HardcoverMenu:offerOfflineEditions()
  if self.settings:readSetting(SETTING.EDITIONS_OFFERED) then return end
  self.settings:updateSetting(SETTING.EDITIONS_OFFERED, true)
  local books = self.settings:readSetting(SETTING.BOOKS) or {}
  for _file, link in pairs(books) do
    if type(link) == "table" and tonumber(link.book_id) then
      StatusDialogs.confirm {
        title = _("Change editions offline"),
        text = _("Hardcover Sync now saves editions when you link a book online. Download edition lists for books you already linked? You can also do this later in Settings > Linking > Download editions."),
        ok_text = _("Download"),
        cancel_text = _("Later"),
        ok_callback = function() self:downloadEditions() end,
      }
      return
    end
  end
end

function HardcoverMenu:resumeEditionDownload()
  local pending = self.settings:readSetting(SETTING.EDITIONS_PENDING)
  if pending and pending == self.settings:readSetting(SETTING.USER_ID) and Network.connected() then
    self:downloadEditions()
  end
end

function HardcoverMenu:downloadEditions()
  local store = self.dialog_manager.read_store
  local user_id = self.settings:readSetting(SETTING.USER_ID)
  if not user_id or not store then
    StatusDialogs.info(_("Sign in to Hardcover to download editions."), 4)
    return
  end
  if not Network.connected() then
    self.settings:updateSetting(SETTING.EDITIONS_PENDING, user_id)
    StatusDialogs.info(_("Editions will download when you reconnect."), 4)
    return
  end
  if self.settings:readSetting(SETTING.EDITIONS_PENDING) then
    self.settings:updateSetting(SETTING.EDITIONS_PENDING, false)
  end
  local Languages = require("hardcover/lib/edition_languages")
  local ids, files = {}, {}
  local links = self.settings:readSetting(SETTING.BOOKS) or {}
  for file, link in pairs(links) do
    local id = type(link) == "table" and tonumber(link.book_id)
    if id then
      if not files[id] then
        files[id] = {}
        ids[#ids + 1] = id
      end
      table.insert(files[id], file)
    end
  end
  if #ids == 0 then return StatusDialogs.info(_("No linked books.")) end
  local function active()
    return Network.connected() and self.settings:readSetting(SETTING.USER_ID) == user_id
  end
  local pending, languages = {}, {}
  local missing, failed, unsaved = {}, {}, {}
  local function label(id)
    local file = files[id][1]
    return links[file].title or tostring(file):match("[^/]+$") or tostring(id)
  end
  self:runScan({ index = 0, saved = 0, attempted = 0 }, {
    heading = _("Downloading editions"),
    rate = 2,
    done = function(scan)
      return scan.cancelled or not active() or (scan.index == #ids and scan.attempted == #pending)
    end,
    step = function(scan)
      -- Check in short chunks so Stop works even when reading file metadata.
      if scan.index < #ids then
        for i = scan.index + 1, math.min(scan.index + 25, #ids) do
          scan.index = i
          local id = ids[i]
          local cached = store:get(user_id, id)
          local codes = {}
          if not cached or not cached.editions or #cached.editions == 0 or cached.edition_languages then
            for _, file in ipairs(files[id]) do
              local language = Languages.file(file, links[file], self.ui)
              if language then codes[language] = true end
            end
          end
          if Languages.covers(cached, codes) then
            scan.saved = scan.saved + 1
          else
            pending[#pending + 1] = id
            languages[id] = codes
          end
        end
        scan.refresh_progress = scan.index == #ids
        return false
      end
      local batch = {}
      for i = scan.attempted + 1, math.min(scan.attempted + 20, #pending) do
        batch[#batch + 1] = pending[i]
      end
      local ok, results, err = pcall(Api.findEditionBatch, Api, batch, user_id, languages)
      if scan.cancelled or not active() then return true end
      if type(err) == "table" and err.status == 429 then
        scan.cancelled, scan.limited = true, true
        return true
      end
      for _, id in ipairs(batch) do
        scan.attempted = scan.attempted + 1
        local rows = ok and results and results[id]
        if not ok or not results then
          failed[#failed + 1] = label(id)
        elseif not rows or #rows == 0 then
          missing[#missing + 1] = label(id)
        elseif store:putEditions(user_id, id, rows, languages[id]) then
          scan.saved = scan.saved + 1
        else
          unsaved[#unsaved + 1] = label(id)
        end
      end
      return true
    end,
    progress = function(scan)
      if scan.index < #ids then return _("Checking saved editions…") end
      return T(_("Editions available offline for %1 of %2 linked books."), tostring(scan.saved), tostring(#ids))
    end,
    fraction = function(scan) return scan.saved / #ids end,
    on_finish = function(scan)
      local text = T(_("Editions available offline for %1 of %2 linked books."), tostring(scan.saved), tostring(#ids))
      if scan.index < #ids then
        return StatusDialogs.report(_("Stopped checking saved editions. Existing downloads are unchanged."))
      end
      local function add(message, books)
        if #books == 0 then return end
        local names = table.concat(books, ", ", 1, math.min(8, #books))
        text = text .. "\n" .. T(message, tostring(#books)) .. " " .. names .. (#books > 8 and "…" or "")
      end
      add(_("%1 books had no matching editions. Check the link and book language."), missing)
      add(_("Download failed for %1 books."), failed)
      add(_("Could not save editions for %1 books."), unsaved)
      if scan.limited then text = text .. "\n" .. _("Hardcover rate limit reached.") end
      if scan.attempted < #pending or #failed + #unsaved > 0 then
        text = text .. "\n" .. _("Run Download editions again to retry the remaining books.")
      end
      StatusDialogs.report(text)
    end,
  })
end

-- Settings > Linking > Save details of linked books: for books linked earlier, or whose details
-- were not saved when they were linked.
function HardcoverMenu:saveLinkedDetails()
  local DetailsSync = require("hardcover/lib/details_sync")

  if not Network.connected() then
    StatusDialogs.info(_("Connect to the internet to save book details."), 3)
    return
  end
  local store = self.book_store
  local settings = self.settings:readSetting("books") or {}
  local pending = store and DetailsSync.pending(settings, function(book_id, edition_id)
    return store:hasDetail(book_id, edition_id)
  end) or {}
  if #pending == 0 then
    StatusDialogs.info(_("The details of every linked book are saved already."), 3)
    return
  end
  StatusDialogs.confirm {
    title = T(_("Save the details of %1 linked books?"), tostring(math.min(#pending, DetailsSync.MAX))),
    text = T(_("They will open on this device without a connection. This asks Hardcover about %1 books at a time, and can be stopped."),
      tostring(DetailsSync.BATCH)),
    ok_text = _("Save"),
    ok_callback = function()
      self:saveDetails(settings, function(scan)
        if scan then StatusDialogs.report(DetailsSync.summary(scan)) end
      end)
    end,
  }
end

-- Links every unlinked EPUB under the home folder that carries an ISBN or Hardcover identifier
-- (see hardcover/lib/bulk_link.lua). Files are read one per tick so the screen stays responsive, and
-- looked up on Hardcover BATCH at a time; the progress message can be tapped to stop it. Then the
-- linked books' details are saved (saveDetails) and their shelves (the existing Library sync), so
-- they show offline. If books are left over and the reader says yes, a title-and-author guess for
-- those, each marked so it can be reviewed and undone (reviewGuessedLinks).
function HardcoverMenu:linkAllBooks()
  local BulkLink = require("hardcover/lib/bulk_link")
  local DetailsSync = require("hardcover/lib/details_sync")
  local lfs = require("libs/libkoreader-lfs")

  if not Network.connected() then
    StatusDialogs.info(_("Connect to the internet to link your books."), 3)
    return
  end

  local home = G_reader_settings:readSetting("home_dir")
  local items = BulkLink.candidates(BulkLink.findFiles(home, lfs), function(file)
    return self.settings:readBookSetting(file, "book_id") ~= nil
  end)
  if #items == 0 then
    StatusDialogs.info(_("No unlinked EPUBs found in your home folder."), 3)
    return
  end

  local scan = BulkLink.new(items, {
    read_identifiers = function(file) return BulkLink.readEpubIdentifiers(file) end,
    lookup_batch = function(list) return Api:findBooksByIdentifiers(list, User:getId()) end,
    store = function(file, config) self.settings:updateBookSetting(file, config, true, { defer_flush = true }) end,
    flush = function() self.settings:flush() end,
  })

  -- the existing Library sync: saves the shelves so the linked books show offline
  local function saveShelves(linked_scan)
    local dm = self.dialog_manager
    if dm and dm.downloadShelf then
      BulkLink.syncShelves(linked_scan, require("hardcover/lib/home").statusIds(), function(status_id, opts)
        dm:downloadShelf(status_id, opts)
      end)
    end
  end

  -- the details and shelves of what `linked_scan` linked, then `show(details_scan_or_nil)`
  local function saveLinked(linked_scan, show)
    -- a stopped scan stops there; otherwise the details of what was just linked come next
    if linked_scan.cancelled or #linked_scan.linked == 0 then return show(nil) end
    self:saveDetails(BulkLink.linkedSettings(linked_scan), show)
  end

  local function finishGuesses(guess_scan)
    BulkLink.flush(guess_scan)
    saveLinked(guess_scan, function(details)
      saveShelves(guess_scan)
      local text = BulkLink.guessSummary(guess_scan)
      if details then text = text .. "\n\n" .. DetailsSync.summary(details) end
      if guess_scan.cancelled then return StatusDialogs.report(text) end
      if #guess_scan.linked == 0 then
        self:reportLinking(text)
        return
      end
      StatusDialogs.confirm {
        title = _("Check the guesses now?"),
        text = text .. "\n\n" .. _("Guesses can be wrong. You can also check them later in Settings > Linking."),
        ok_text = _("Check them"),
        cancel_text = _("Later"),
        ok_callback = function() self:reviewGuessedLinks(nil, function() self:reportLinking() end) end,
        cancel_callback = function() self:reportLinking() end,
      }
    end)
  end

  local function guess(unmatched)
    local guess_scan = BulkLink.newGuess(unmatched, {
      read_metadata = function(file) return BulkLink.readEpubMetadata(file) end,
      search_titles = function(titles) return Api:findBooksByTitles(titles, User:getId()) end,
      -- the whole title, subtitle included: findBooks cuts it at the colon, which a series needs kept
      search = function(title, author) return Api:search(title, author, User:getId()) end,
      store = function(file, config) self.settings:updateBookSetting(file, config, true, { defer_flush = true }) end,
      flush = function() self.settings:flush() end,
    })
    self:runScan(guess_scan, {
      heading = _("Guessing books by title and author..."),
      step = BulkLink.stepGuess,
      done = BulkLink.done,
      rate = BulkLink.GUESS_RATE,
      progress = function(running)
        return T(_("%1 of %2 checked, %3 linked"),
          tostring(running.checked), tostring(BulkLink.total(running)), tostring(#running.linked))
      end,
      fraction = function(running)
        local total = BulkLink.total(running)
        return total > 0 and running.checked / total or 0
      end,
      on_finish = finishGuesses,
    })
  end

  local function finish()
    BulkLink.flush(scan)
    saveLinked(scan, function(details)
      saveShelves(scan)
      local text = BulkLink.summary(scan)
      if details then text = text .. "\n\n" .. DetailsSync.summary(details) end
      if scan.cancelled then
        StatusDialogs.report(text)
        return
      end
      if #scan.unmatched == 0 then
        self:reportLinking(text)
        return
      end
      StatusDialogs.confirm {
        title = T(_("Guess the other %1 from their title and author?"), tostring(#scan.unmatched)),
        text = text .. "\n\n" .. _("A guess can be wrong, so each one is marked and you can check and undo them."),
        ok_text = _("Guess"),
        cancel_text = _("Not now"),
        ok_callback = function() guess(scan.unmatched) end,
        cancel_callback = function() self:reportLinking() end,
      }
    end)
  end

  StatusDialogs.confirm {
    title = T(_("Link %1 books to Hardcover?"), tostring(#items)),
    text = T(_("First it matches EPUBs that carry an ISBN or Hardcover identifier, %1 books at a time, and saves the linked books' details and shelves so they show offline. Then it asks whether to guess the rest from their title and author. It can be stopped."),
      tostring(BulkLink.BATCH)),
    ok_text = _("Link"),
    ok_callback = function()
      self:runScan(scan, {
        heading = _("Linking books to Hardcover..."),
        step = BulkLink.step,
        done = BulkLink.done,
        rate = BulkLink.RATE,
        progress = function(running)
          return T(_("%1 of %2 checked, %3 linked"),
            tostring(running.checked), tostring(BulkLink.total(running)), tostring(#running.linked))
        end,
        fraction = function(running)
          local total = BulkLink.total(running)
          return total > 0 and running.checked / total or 0
        end,
        on_finish = function() finish() end,
      })
    end,
  }
end

-- Settings > Linking > Import reading history from KOReader: KOReader's reading statistics for
-- the linked books, as progress entries on Hardcover, one for each day read, then each book's
-- current page or its finish (hardcover/lib/stats_import.lua). Runs like linkAllBooks: paced,
-- with a progress bar, and it can be stopped and started again.
function HardcoverMenu:importReadingHistory(review_offered)
  local KoreaderStats = require("hardcover/lib/koreader_stats")
  local Plan = require("hardcover/lib/stats_import_plan")
  local StatsImport = require("hardcover/lib/stats_import")
  local DocSettings = require("docsettings")

  self.settings:updateSetting(SETTING.STATS_IMPORT_OFFERED, true)
  if not Network.connected() then
    StatusDialogs.info(_("Connect to the internet to import your reading history."), 3)
    return
  end
  local stats = KoreaderStats.open()
  local stats_books = stats and stats:books()
  if not stats_books or next(stats_books) == nil then
    if stats then stats:close() end
    StatusDialogs.info(stats_books and _("KOReader has no reading statistics yet.")
      or _("Could not read KOReader’s reading statistics."), 3)
    return
  end

  local books, unlinked, guesses = StatsImport.match(self.settings:readSetting(SETTING.BOOKS) or {}, stats_books,
    function(file)
      if not DocSettings:hasSidecarFile(file) then return nil end
      local doc_settings = DocSettings:open(file)
      local summary = doc_settings:readSetting("summary")
      return { md5 = doc_settings:readSetting("partial_md5_checksum"),
        summary = type(summary) == "table" and summary.status or nil }
    end)
  if #guesses > 0 and not review_offered then
    stats:close()
    local function resume() self:importReadingHistory(true) end
    StatusDialogs.confirm {
      title = _("Review guessed links before importing?"),
      text = T(_("These links are unconfirmed: %1. Only confirmed links will be imported."), table.concat(guesses, ", ")),
      ok_text = _("Review guesses"),
      cancel_text = _("Skip guesses"),
      ok_callback = function() self:reviewGuessedLinks(nil, resume) end,
      cancel_callback = resume,
    }
    return
  end

  unlinked = unlinked - #guesses
  local not_linked = unlinked == 1 and _("1 book in KOReader's statistics is not linked to Hardcover and is left out.")
    or unlinked > 1 and T(_("%1 books in KOReader's statistics are not linked to Hardcover and are left out."), tostring(unlinked))
  if #guesses > 0 then
    not_linked = (not_linked and (not_linked .. "\n") or "")
      .. T(_("Skipped unconfirmed links: %1."), table.concat(guesses, ", "))
  end
  if #books == 0 then
    stats:close()
    StatusDialogs.report(_("No linked books with reading statistics") .. (not_linked and ("\n" .. not_linked) or ""))
    return
  end

  local user_id = User:getId()
  local scan = StatsImport.new(books, {
    visits = function(ids) return stats:visits(ids) end,
    fetch = function(book_id) return Api:getImportState(book_id, user_id) end,
    privacy = function()
      local me = Api:me()
      if type(me) == "table" and tonumber(me.id) and tonumber(me.id) == tonumber(user_id) then
        return tonumber(me.account_privacy_setting_id)
      end
      if type(me) == "table" and tonumber(me.id) then return nil, "account changed" end
      return nil
    end,
    add = function(book, privacy, status_id)
      return Api:updateUserBook(book.book_id, status_id, privacy, book.edition_id, nil, true)
    end,
    make_private = function(user_book)
      -- A nil status omits status_id from the update object.
      return Api:updateUserBookStatus(user_book.id, nil, HARDCOVER.PRIVACY.PRIVATE)
    end,
    status = function(user_book) return Api:updateUserBookStatus(user_book.id, 2) end,
    add_read = function(user_book, date) return Api:addRead(user_book.id, { started_at = date }) end,
    start = function(read, date) return Api:updateRead(read.id, { started_at = date }) end,
    history = function(book, edition_id, privacy_setting_id, rows)
      return Api:addProgressEntries(book.book_id, edition_id, privacy_setting_id, rows)
    end,
    page = function(read, edition_id, pages, at)
      return Api:updatePage(read.id, edition_id, pages, nil, os.date("!%Y-%m-%dT%H:%M:%SZ", at))
    end,
    finish = function(read, date) return Api:updateRead(read.id, { finished_at = date, finished_at_precision = 1 }) end,
    cutoff = function(book_id)
      return (self.settings:readSetting(SETTING.STATS_IMPORT_CUTOFFS) or {})[tostring(book_id)]
    end,
    save_cutoff = function(book_id, day)
      local cutoffs = self.settings:readSetting(SETTING.STATS_IMPORT_CUTOFFS) or {}
      cutoffs[tostring(book_id)] = day
      self.settings:updateSetting(SETTING.STATS_IMPORT_CUTOFFS, cutoffs)
    end,
  }, { user_id = user_id, granularity = "day", today = os.date("%Y-%m-%d"), tz = Plan.deviceOffset })

  scan.link_note = not_linked
  local text = _("Imports reading dates and progress for confirmed links. Without a page count, only dates and shelf changes are imported. Finished and on-hold books keep their shelf. New on-hold books are added as Paused. Existing entries are protected. You can stop at any time.")
  if not_linked then text = text .. "\n\n" .. not_linked end
  StatusDialogs.confirm {
    title = #books == 1 and _("Import the reading history of 1 book?")
      or T(_("Import the reading history of %1 books?"), tostring(#books)),
    text = text,
    ok_text = _("Import"),
    cancel_callback = function() stats:close() end,
    ok_callback = function()
      local opts
      local function askPrivacy()
        local picker
        local function choose(choice)
          StatsImport.choosePrivacy(scan, choice)
          if scan.cancelled then opts.on_finish(scan) else self:runScan(scan, opts) end
        end
        local function row(label, choice)
          return { text = label, callback = function()
            UIManager:close(picker)
            choose(choice)
          end }
        end
        picker = require("hardcover/lib/ui/picker").new {
          title = _("Could not verify Hardcover privacy settings. For this import, make affected books and their history private, skip them, or stop?"),
          rows = {
            row(_("Continue as private"), "private"),
            row(_("Skip affected books"), "skip"),
            row(_("Stop import"), "stop"),
          },
          close_callback = function() choose("stop") end,
        }
        UIManager:show(picker)
      end
      opts = {
        heading = _("Importing reading history..."),
        step = StatsImport.step,
        done = StatsImport.done,
        rate = StatsImport.RATE,
        progress = function(running)
          return T(_("%1 of %2 books"), tostring(StatsImport.position(running)), tostring(StatsImport.total(running)))
        end,
        fraction = function(running)
          local total = StatsImport.total(running)
          return total > 0 and StatsImport.position(running) / total or 0
        end,
        on_finish = function(finished)
          if finished.awaiting_privacy and not finished.cancelled then return askPrivacy() end
          stats:close()
          local dm = self.dialog_manager
          if (finished.wrote or finished.may_have_written) and dm and dm.downloadShelf then
            for _index, status_id in ipairs(require("hardcover/lib/home").statusIds()) do
              dm:downloadShelf(status_id, { check = true })
            end
          end
          StatusDialogs.report(StatsImport.summary(finished, _, T))
        end,
      }
      self:runScan(scan, opts)
    end,
  }
end

-- The end of "Link all books": its report, and once, when KOReader has reading statistics, the
-- offer to import the linked books' reading history.
function HardcoverMenu:reportLinking(text)
  local lfs = require("libs/libkoreader-lfs")
  local path = require("hardcover/lib/koreader_stats").path()
  if self.settings:readSetting(SETTING.STATS_IMPORT_OFFERED) or lfs.attributes(path, "mode") ~= "file" then
    if text then StatusDialogs.report(text) end
    return
  end
  self.settings:updateSetting(SETTING.STATS_IMPORT_OFFERED, true)
  local title, rest = (text or _("Import reading history?")):match("^([^\n]*)\n*(.*)$")
  StatusDialogs.confirm {
    title = title,
    text = (rest ~= "" and (rest .. "\n\n") or "")
      .. _("KOReader has reading statistics for your books. Import their reading history to Hardcover now? You can also do this later in Settings > Linking."),
    ok_text = _("Import"),
    cancel_text = _("Not now"),
    ok_callback = function() self:importReadingHistory() end,
  }
end

-- One book at a time: is this guessed link right?
function HardcoverMenu:reviewGuessedLinks(menu_instance, on_done)
  local BulkLink = require("hardcover/lib/bulk_link")
  if #BulkLink.guessedBooks(self.settings:readSetting("books")) == 0 then
    if on_done then on_done() end
    return
  end
  require("hardcover/lib/ui/guess_review_dialog").show {
    book_store = self.book_store,
    settings = self.settings,
    on_done = function()
      if on_done then on_done() end
      if menu_instance and menu_instance.updateItems then menu_instance:updateItems() end
    end,
  }
end

function HardcoverMenu:unlinkBook(menu_instance)
  if not self.settings:bookLinked() then return end
  self.dialog_manager:confirm({
    title = _("Unlink this book?"),
    text = _("It stays on Hardcover. This device forgets which book it is."),
    ok_text = _("Unlink"),
    ok_callback = function()
      self.settings:updateBookSetting(self.ui.document.file,
        { _delete = { 'book_id', 'edition_id', 'edition_format', 'pages', 'title', 'guessed_book_id', 'guess_preview' } })
      menu_instance:updateItems()
    end,
  })
end

function HardcoverMenu:getUnlinkMenuItem()
  return {
    text = _("Unlink book"),
    enabled_func = function() return self.settings:bookLinked() end,
    callback = function(menu_instance) self:unlinkBook(menu_instance) end,
    keep_menu_open = true,
  }
end

-- Sync: one definition for the menu and the home screen's settings. With changes waiting it
-- opens them (where they are sent, or cancelled and discarded one by one); with none it sends
-- nothing and says so.
function HardcoverMenu:getSyncMenuItem()
  return {
    text_func = function()
      local pending = self:pendingTotal()
      if pending > 0 then
        return T(_("Sync pending changes (%1)"), pending)
      end
      return _("Sync now")
    end,
    -- Greyed out when there is nothing to send. Offline with changes queued it
    -- stays enabled: tapping it is how the user learns they are saved and
    -- will sync later.
    enabled_func = function()
      return self.enabled and (self.sync_queue:hasPending() or self:pendingTotal() > 0)
    end,
    callback = function(menu_instance)
      -- opening the list needs no connection (sending in it does), so it works offline too
      if self:pendingTotal() > 0 then
        self:showPendingChanges(menu_instance)
        return
      end
      self:sendPending()
    end,
    keep_menu_open = true,
    separator = true,
    -- the settings screen shows this one as a tile at the top
    tile = _("Sync"),
    -- how Home's Sync now finds it: the tile's words are translated, so they cannot be the key
    tile_id = "sync",
  }
end

-- The account item: who you are signed in as, and signing in or out. One
-- definition for the menu and the home screen's settings.
function HardcoverMenu:getAccountMenuItem()
  return {
    text_func = function()
      -- who is signed in, by name; found out once if this account was signed in before it was kept
      User:refreshName()
      return T(_("Account: %1"), self.auth:statusText(User:getName()))
    end,
    sub_item_table_func = function()
      local items = {}

      if self.auth:needsReauth() then
        table.insert(items, {
          text = _("Sign in to Hardcover"),
          enabled_func = function()
            return self.enabled
          end,
          callback = function(menu_instance)
            -- redrawn when the sign-in finishes: the dialog is only opening now
            self.on_sign_in(function()
              if menu_instance then
                menu_instance:updateItems()
              end
            end)
          end,
          keep_menu_open = true,
        })
      else
        table.insert(items, {
          text = _("Sign in again"),
          enabled_func = function()
            return self.enabled
          end,
          callback = function()
            self.on_sign_in()
          end,
          keep_menu_open = true,
        })
        table.insert(items, {
          text = _("Sign out"),
          enabled_func = function()
            return self.enabled
          end,
          callback = function(menu_instance)
            self.dialog_manager:maybeConfirm({
              text = _("Sign out of Hardcover?"),
              ok_callback = function()
                self.on_sign_out()
                if menu_instance then
                  menu_instance:updateItems()
                end
              end,
              no_confirm_callback = function()
                if menu_instance then
                  menu_instance:updateItems()
                end
              end,
            })
          end,
          keep_menu_open = true,
        })
      end

      return items
    end,
    separator = true,
    tile = _("Account"),
  }
end

-- The groups the settings screen folds its options into (see ui/settings_dialog.lua): an item
-- names its group in `section`, which the reader's TouchMenu ignores.
local SECTION = {
  TRACKING = _("Tracking"),
  LINKING = _("Books"),
  DISPLAY = _("Home & display"),
  UPDATES = _("Updates"),
}

-- Everything the home screen's settings screen lists: sync, the account (when
-- the plugin signs in with OAuth), the settings, then About.
function HardcoverMenu:getHomeSettingsItems(opts)
  opts = opts or {}
  local items = {}
  if opts.sync ~= false then
    items[1] = self:getSyncMenuItem()
    if self:conflictCount() > 0 then
      items[#items + 1] = self:getSyncConflictsMenuItem()
    end
  end
  if opts.account ~= false and self.auth and self.auth:usingOAuth() then
    local account = self:getAccountMenuItem()
    account.separator = true
    items[#items + 1] = account
  end
  for _, item in ipairs(self:getSettingsSubMenuItems()) do
    items[#items + 1] = item
  end
  -- every cover on your shelves and lists, kept on the device (see cover_flows.lua)
  if self.dialog_manager and self.dialog_manager.downloadCoversForOffline then
    items[#items + 1] = {
      section = SECTION.DISPLAY,
      text_func = function() return self.dialog_manager:coversMenuText() end,
      keep_menu_open = true,
      callback = function() self.dialog_manager:downloadCoversForOffline() end,
    }
  end
  for _, item in ipairs(self:getUpdateMenuItems()) do
    item.section = SECTION.UPDATES
    items[#items + 1] = item
  end
  if opts.about ~= false then
    local about = self:getAboutMenuItem()
    about.keep_menu_open = nil
    items[#items + 1] = about
  end
  return items
end

function HardcoverMenu:getVisibilitySubMenuItems()
  return {
    {
      text = _(privacy_labels[HARDCOVER.PRIVACY.PUBLIC]),
      checked_func = function()
        return self.state.book_status.privacy_setting_id == HARDCOVER.PRIVACY.PUBLIC
      end,
      callback = function()
        self.hardcover:changeBookVisibility(HARDCOVER.PRIVACY.PUBLIC)
      end,
      radio = true,
    },
    {
      text = _(privacy_labels[HARDCOVER.PRIVACY.FOLLOWS]),
      checked_func = function()
        return self.state.book_status.privacy_setting_id == HARDCOVER.PRIVACY.FOLLOWS
      end,
      callback = function()
        self.hardcover:changeBookVisibility(HARDCOVER.PRIVACY.FOLLOWS)
      end,
      radio = true
    },
    {
      text = _(privacy_labels[HARDCOVER.PRIVACY.PRIVATE]),
      checked_func = function()
        return self.state.book_status.privacy_setting_id == HARDCOVER.PRIVACY.PRIVATE
      end,
      callback = function()
        self.hardcover:changeBookVisibility(HARDCOVER.PRIVACY.PRIVATE)
      end,
      radio = true
    },
  }
end

-- The actions below talk to Hardcover and are reached from menu callbacks, which
-- run outside Trapper:wrap, so each does its work inside Background.run: the
-- request then forks and yields instead of freezing KOReader until it returns.

function HardcoverMenu:setStatus(status)
  Background.run(function()
    local result, reason = self.cache:updateBookStatus(self.ui.document.file, status)
    if not result and reason == "abandon" then
      StatusDialogs.info(_("Finish the waiting reread before changing this book's shelf."), 3)
      return
    end
    -- the reader panel's action follows the status, and the write lands after the panel
    -- has already redrawn when the status dialog closed
    local panel = self.reader_panel
    if panel and UIManager:isWidgetShown(panel) then panel:render() end
  end)
end

-- The page for a book that has ended (see ui/end_page.lua). Nothing is written until a button
-- is tapped; "Mark as Read" goes through setStatus, so offline it is queued like any status.
function HardcoverMenu:showEndPage()
  local file = self.ui.document.file
  local page
  local function model()
    local status = self.state.book_status or {}
    local rating = self.rating_queue and self.rating_queue:get(status.id, self.settings:getLinkedBookId(), User:getId())
    if rating ~= nil then status.rating = rating > 0 and rating or nil end
    local pending = self.sync_queue:get(file)
    local status_id = self:bookShelfStatus()
    local waiting = pending and pending.status_id ~= nil
    local title = self.settings:getLinkedTitle() or (self.ui.doc_props and self.ui.doc_props.display_title) or _("This book")
    local finished = status_id == HARDCOVER.STATUS.FINISHED
    local label = status_id and Shelf.statusLabel(status_id) or _("Not on a shelf")
    local m = {
      heading = status_id == HARDCOVER.STATUS.DNF and _("Hardcover has this as Did not finish")
        or (finished and _("Finished") or _("You've reached the end")),
      title = title,
      status = (finished and "\226\156\147 " or "") .. label .. (waiting and (" \194\183 " .. _("waiting to send")) or ""),
      note = waiting and not NetworkMgr:isConnected()
        and _("Offline. This will be sent when you're connected. See it under Pending changes.") or nil,
      rating = status.rating,
      rows = {},
      primary = { text = _("Done") },
    }
    if status.id or (status_id and self.rating_queue) then
      m.rows[#m.rows + 1] = { text = _("Your rating"), rating = true, run = function()
        local rating = status.rating
        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Set rating"), text = _("0 clears the rating."),
          value = rating or 0, min = 0, max = 5, step = 0.5, format = ratingText,
          on_save = function(value)
            if not BookActions.ratingChange(rating, value) then return end
            self:saveRating(value, { updateItems = function() if page then page:render() end end })
          end,
        }
      end }
      m.rows[#m.rows + 1] = { text = _("Write a review"), run = function()
        self.dialog_manager:writeReview { detail = { user_book_id = status.id, status_id = status_id,
          book = { book_id = self.settings:getLinkedBookId(), title = title } } }
      end }
    end
    if not finished then
      -- stays open: the page then shows Read (or "waiting to send" offline) and a Done button
      m.primary = { text = _("Mark as Read"), stay = true, run = function()
        Background.run(function()
          local result, reason = self.cache:updateBookStatus(file, HARDCOVER.STATUS.FINISHED)
          if not result and reason == "abandon" then
            StatusDialogs.info(_("Finish the waiting reread before changing this book's shelf."), 3)
            return
          end
          if page and UIManager:isWidgetShown(page) then page:render() end
        end)
      end }
      m.secondary = { text = status_id and T(_("Keep as %1"), label) or _("Not now") }
    end
    return m
  end
  page = require("hardcover/lib/ui/end_page").show { model = model }
  return page
end

-- Removing from the reader's Status list deletes the same library record as the details
-- screen's Remove, so it takes the same route: kept with a conflict baseline when offline,
-- withdrawn immediately when the answer says it is gone.
function HardcoverMenu:removeCurrentRead(menu_instance)
  local manager = self.dialog_manager
  if not manager or not manager.removeBook then return end
  local status = self.state.book_status or {}
  local status_id = self:bookShelfStatus() or status.status_id
  local book_id = self.settings:getLinkedBookId()
  local title = self.settings:getLinkedTitle()
    or (self.ui and self.ui.doc_props and self.ui.doc_props.display_title)
    or _("This book")
  local detail = {
    book = { book_id = book_id, title = title },
    status_id = status_id,
    user_book_id = status.id,
    user_rating = status.rating,
    user_review = status.review_raw,
    review_spoilers = status.review_has_spoilers,
    review_known = status.review_known,
  }
  -- The reader's rating can be a draft awaiting sync. Compare a removal against the
  -- rating Hardcover had before that draft, so a matching server-side change is still
  -- seen as work the reader never asked to delete.
  local rating_op
  if self.rating_queue then
    local _key, op = self.rating_queue:bookOpKey(status.id, book_id, User:getId())
    rating_op = op
  end
  if rating_op then
    if type(rating_op.base) == "table" and rating_op.base.known then
      detail.user_rating = rating_op.base.rating
      detail.rating_known = true
    else
      detail.user_rating = nil
      detail.rating_known = false
    end
  end
  if manager.withPending then detail = manager:withPending(detail) end

  local function removed()
    -- the book is off the shelf: a queued page or status must not put it back
    self.state.book_status = {}
    if menu_instance and menu_instance.updateItems then menu_instance:updateItems() end
    local panel = self.reader_panel
    if panel and UIManager:isWidgetShown(panel) then panel:render() end
  end

  manager:removeBook(detail, {
    on_queued = function(outcome, abandon_waiting, lost_answer)
      removed()
      manager:removalNotice(outcome, abandon_waiting, lost_answer)
    end,
    on_failed = function(err, retry)
      StatusDialogs.retry(err, _("Removing from your library"), retry, function() end)
    end,
    on_removed = function()
      removed()
      StatusDialogs.info(_("Removed from your library."), 2)
    end,
  })
end

-- Put a paused book back on Currently Reading. Asks first.
function HardcoverMenu:resumeReading()
  StatusDialogs.confirm {
    title = _("Resume this book?"),
    text = _("It goes back to Currently Reading."),
    cancel_text = _("Cancel"),
    ok_text = _("Resume"),
    ok_callback = function() self:setStatus(HARDCOVER.STATUS.READING) end,
  }
end

-- Start a finished or Did not finish book again. Asks first.
function HardcoverMenu:readAgain(restart)
  StatusDialogs.confirm {
    title = restart and _("Start this book over?") or _("Read this book again?"),
    text = restart and _("Hardcover keeps your previous read. A new read starts now.")
      or _("Hardcover keeps your finished read. A new read starts now."),
    cancel_text = _("Cancel"),
    ok_text = restart and _("Start over") or _("Start reading again"),
    ok_callback = function() self:startReread(restart) end,
  }
end

-- The new read starts at the page the reader is on, or at the start when they are on the last
-- page. It goes through the sync queue as a re-read (SyncQueue:startReread), so the finished read
-- is never written. Online it is sent at once; offline the change shows now and is queued.
function HardcoverMenu:startReread(restart)
  local file = self.ui.document.file
  local document_page = self.ui:getCurrentPage()
  local document_pages = self.ui.document:getPageCount()
  local page = 0
  if not restart and document_page < document_pages then
    page = self.page_mapper:getMappedPage(document_page, document_pages, self.settings:pages())
  end

  local payload = self.cache:queueMeta(file)
  payload.mapped_page = page
  payload.from_status_id = self.state.book_status and self.state.book_status.status_id
  self.sync_queue:startReread(file, payload)
  -- the new read can end too: let the end-of-book prompt ask again
  require("hardcover/lib/end_of_book").forget(self.state.end_asked, file)

  Background.run(function()
    if not Network.connected() then
      local old_status_id = self.state.book_status and self.state.book_status.status_id
      self.cache:applyLocalStatus(file, HARDCOVER.STATUS.READING)
      self.cache:shelfChanged(file, old_status_id, HARDCOVER.STATUS.READING, true)
      self.state.book_status.user_book_reads = nil
      self.cache:applyLocalPage(page, payload.edition_id, os.date("%Y-%m-%d"), nil)
      self:refreshReaderPanel()
      StatusDialogs.info(_("Reading again. It will be sent when you are back online."), 3)
      return
    end

    self.sync_queue:flush(Api, {
      user_id = User:getId(),
      settings = self.settings,
      current_file = file,
      state = self.state,
      on_removed = function(op)
        if self.dialog_manager and self.dialog_manager.removalSent then
          self.dialog_manager:removalSent(op)
        end
      end,
    })
    if self.sync_queue:hasPending(file) then
      StatusDialogs.error(_("Could not start the new read. It is saved and will be sent again."), 3)
      return
    end
    self.cache:cacheUserBook()
    self:refreshReaderPanel()
    StatusDialogs.info(_("Reading again"), 2)
  end)
end

-- The book's status as the reader sees it: a change still waiting in the sync queue counts, as
-- on the reader panel (the saved state may not have it yet, e.g. a book set to Reading offline
-- and opened again before the state is rebuilt).
function HardcoverMenu:currentStatusId()
  local file = self.ui and self.ui.document and self.ui.document.file
  local queued = file and self.sync_queue and self.sync_queue:statusOf(file)
  return queued or (self.state.book_status or {}).status_id
end

function HardcoverMenu:refreshReaderPanel()
  if self.reader_panel and UIManager:isWidgetShown(self.reader_panel) then
    self.reader_panel:render()
  end
end

function HardcoverMenu:savePage(current_read, edition_page, menu_instance)
  if self:maybeAskEdition(true, function() menu_instance:updateItems() end) then return end
  Background.run(function()
    local result

    -- offline there is nothing to wait for: straight to the queue
    -- (a read made offline has no id yet, and a book set to Reading offline no user book: the
    -- queue creates both when it is sent, so there is nothing to ask Hardcover about yet)
    local file = self.ui and self.ui.document and self.ui.document.file
    if file and self.cache and self.cache.editionMismatch and self.cache:editionMismatch(file) then return end
    local pending = file and self.sync_queue and self.sync_queue:hasPending(file)
    if Network.connected() and not pending then
      local linked_id = self.settings and self.settings.getLinkedEditionId and self.settings:getLinkedEditionId()
      if linked_id then
        local document = self.ui.document
        local book_id = self.settings:getLinkedBookId()
        local found, err = Api:findUserBook(book_id, User:getId())
        if self.ui.document ~= document or self.settings:getLinkedBookId() ~= book_id
          or self.settings:getLinkedEditionId() ~= linked_id then return end
        if err then
          pending = true
        elseif not (found and found.id) then
          StatusDialogs.error(_("The current Hardcover read could not be found."))
          return
        else
          self.state.book_status = found
          self.cache:saveSnapshot(file, found)
          if self:maybeAskEdition(true, function() menu_instance:updateItems() end) then return end
          local latest = Book:currentRead(found.user_book_reads)
          if current_read and current_read.id and (not latest or latest.id ~= current_read.id or latest.finished_at) then
            StatusDialogs.error(_("The current Hardcover read changed. Open Progress again."))
            return
          end
          current_read = latest
          pending = self.sync_queue and self.sync_queue:hasPending(file)
        end
      end
    end
    if Network.connected() and not pending then
      if current_read and current_read.id then
        result = Api:updatePage(current_read.id, current_read.edition_id, edition_page,
          current_read.started_at)
      elseif self.state.book_status.id then
        local start_date = os.date("%Y-%m-%d")
        result = Api:createRead(self.state.book_status.id, self.state.book_status.edition_id, edition_page,
          start_date)
      end
    end

    if result then
      self.state.book_status = result
      menu_instance:updateItems()
    elseif self.cache and self.sync_queue and self.ui and self.ui.document then
      -- No connection (or Hardcover did not answer): keep the page on the device, show it,
      -- and send it with the rest of what is queued. Saying "could not be saved" here lost
      -- a page the reader had just set, and it was not even true.
      self.cache:queuePage(self.ui.document.file, edition_page)
      menu_instance:updateItems()
      require("hardcover/lib/ui/status_dialogs").info(
        _("Page saved on this device. It will be sent when you are back online."))
    else
      -- A failed page write used to be invisible, so a reader who set the page
      -- and saw nothing happen could not tell a rejected write from a working
      -- one; the progress would simply re-sync from the server later, looking
      -- like the change had been lost.
      self.dialog_manager:showError(_("Page could not be saved"))
    end
  end)
end

-- `quiet` is the clear-rating long press: no error when it fails, as before.
-- Offline (or when Hardcover does not answer) the rating is kept on the device, shown
-- at once, and sent when there is a connection, as it is from the details screen.
function HardcoverMenu:saveRating(value, menu_instance, quiet)
  Background.run(function()
    -- Always replace an older queued rating before sending, even if the connection or record ID
    -- arrived since that rating was saved. Otherwise the older one can overwrite the new one later.
    if self.rating_queue and (self.state.book_status.id or self.settings:bookLinked()) then
      self.rating_queue:queue(self.state.book_status.id, value,
        self.settings and self.settings.getLinkedTitle and self.settings:getLinkedTitle() or nil,
        self.settings:getLinkedBookId(), User:getId(),
        { rating = self.state.book_status.rating, known = true })
      self.state.book_status.rating = value > 0 and value or nil
      menu_instance:updateItems()
      if Network.connected() then
        if self.dialog_manager.flush_goals then self.dialog_manager.flush_goals() end
      elseif not quiet then
        require("hardcover/lib/ui/status_dialogs").info(
          _("Rating saved on this device. It will be sent when you are back online."))
      end
      return
    end

    local result
    if Network.connected() and self.state.book_status.id then
      result = Api:updateRating(self.state.book_status.id, value)
    end
    if result then
      self.state.book_status = result
      if self.settings and self.settings.saveBookRatingsFor then
        self.settings:saveBookRatingsFor(result.book_id, result.rating)
      end
      menu_instance:updateItems()
    elseif not quiet then
      self.dialog_manager:showError(_("Rating could not be saved"))
    end
  end)
end

function HardcoverMenu:getStatusSubMenuItems()
  -- A queued rating wins over an older snapshot, including after restarting offline.
  local status = self.state.book_status
  local waiting = self.rating_queue and self.rating_queue:get(status.id, self.settings:getLinkedBookId(), User:getId())
  if waiting ~= nil then status.rating = waiting > 0 and waiting or nil end
  return {
    {
      text = _(ICON.BOOKMARK .. " Want To Read"),
      enabled_func = function()
        return self.enabled
      end,
      checked_func = function()
        return self.state.book_status.status_id == HARDCOVER.STATUS.TO_READ
      end,
      callback = function(menu_instance)
        self.dialog_manager:maybeConfirm({
          text = "Mark book as Want To Read?",
          ok_callback = function()
            self:setStatus(HARDCOVER.STATUS.TO_READ)
          end,
          no_confirm_callback = function()
            menu_instance:updateItems()
          end
        })
      end,
      radio = true
    },
    {
      text = _(ICON.OPEN_BOOK .. " Currently Reading"),
      enabled_func = function()
        return self.enabled
      end,
      checked_func = function()
        return self.state.book_status.status_id == HARDCOVER.STATUS.READING
      end,
      callback = function(menu_instance)
        self.dialog_manager:maybeConfirm({
          text = "Mark book as Currently Reading?",
          ok_callback = function()
            self:setStatus(HARDCOVER.STATUS.READING)
          end,
          no_confirm_callback = function()
            menu_instance:updateItems()
          end
        })
      end,
      radio = true
    },
    {
      text = _(ICON.PAUSE_CIRCLE .. " Paused"),
      enabled_func = function()
        return self.enabled
      end,
      checked_func = function()
        return self.state.book_status.status_id == HARDCOVER.STATUS.PAUSED
      end,
      callback = function(menu_instance)
        self.dialog_manager:maybeConfirm({
          text = "Mark book as Paused?",
          ok_callback = function()
            self:setStatus(HARDCOVER.STATUS.PAUSED)
          end,
          no_confirm_callback = function()
            menu_instance:updateItems()
          end
        })
      end,
      radio = true
    },
    {
      text = _(ICON.CHECKMARK .. " Read"),
      enabled_func = function()
        return self.enabled
      end,
      checked_func = function()
        return self.state.book_status.status_id == HARDCOVER.STATUS.FINISHED
      end,
      callback = function(menu_instance)
        self.dialog_manager:maybeConfirm({
          text = "Mark book as Read?",
          ok_callback = function()
            self:setStatus(HARDCOVER.STATUS.FINISHED)
          end,
          no_confirm_callback = function()
            menu_instance:updateItems()
          end
        })
      end,
      radio = true
    },
    {
      text = _(ICON.STOP_CIRCLE .. " Did Not Finish"),
      enabled_func = function()
        return self.enabled
      end,
      checked_func = function()
        return self.state.book_status.status_id == HARDCOVER.STATUS.DNF
      end,
      callback = function(menu_instance)
        self.dialog_manager:maybeConfirm({
          text = "Mark book as Did Not Finish?",
          ok_callback = function()
            self:setStatus(HARDCOVER.STATUS.DNF)
          end,
          no_confirm_callback = function()
            menu_instance:updateItems()
          end
        })
      end,
      radio = true,
    },
    {
      text = _(ICON.TRASH .. " Remove"),
      enabled_func = function()
        return self.enabled and self.state.book_status.status_id ~= nil
      end,
      callback = function(menu_instance)
        local title = self.settings:getLinkedTitle()
          or (self.ui and self.ui.doc_props and self.ui.doc_props.display_title)
          or _("This book")
        StatusDialogs.confirmBookRemoval(title, function()
          self:removeCurrentRead(menu_instance)
        end)
      end,
      keep_menu_open = true,
      separator = true
    },
    {
      text_func = function()
        local reads = self.state.book_status.user_book_reads
        local read = Book:currentRead(reads)
        local current_page = read and read.progress_pages or 0
        local max_pages = self.settings:pages()

        if not max_pages then
          max_pages = "???"
        end

        return T(_("Update page: %1 of %2"), current_page, max_pages)
      end,
      enabled_func = function()
        return self.enabled and self:currentStatusId() == HARDCOVER.STATUS.READING
      end,
      callback = function(menu_instance)
        if self:maybeAskEdition(true, function() menu_instance:updateItems() end) then return end
        local reads = self.state.book_status.user_book_reads
        local current_read = Book:currentRead(reads)
        local last_hardcover_page = current_read and current_read.progress_pages or 0

        local document_page = self.ui:getCurrentPage()
        local document_pages = self.ui.document:getPageCount()

        -- an edition with no page count: the pages of the file stand in, as they do when the
        -- page is tracked automatically
        local remote_pages = self.settings:pages() or document_pages
        local mapped_page = self.page_mapper:getMappedPage(document_page, document_pages, remote_pages)

        local left_text = _("Edition page")
        if last_hardcover_page > 0 then
          left_text = left_text .. ": " .. T(_("was %1"), last_hardcover_page)
        end

        local was_tracking = self.settings:syncEnabled()
        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Set current page"),
          fields = {
            { label = left_text, value = mapped_page, min = 0, max = remote_pages, step = 1, big_step = 20 },
            { label = _("Local page"), value = document_page, min = 0, max = document_pages, step = 1, big_step = 20 },
          },
          -- the two pages follow each other through the page map
          on_change = function(values, moved)
            if moved == 1 then
              return { values[1], self.page_mapper:getUnmappedPage(values[1], document_pages, remote_pages) }
            end
            return { self.page_mapper:getMappedPage(values[2], document_pages, remote_pages), values[2] }
          end,
          toggle = self.settings:bookLinked() and {
            label = _("Track automatically"),
            support = _("Send this book's pages to Hardcover as you read."),
            on = was_tracking,
          } or nil,
          save_label = _("Set page"),
          on_save = function(edition_page, _local_page, track)
            -- only a real change: saving the untouched toggle would pin the global default to this book
            if track ~= nil and track ~= was_tracking then self.settings:setSync(track) end
            self:savePage(current_read, edition_page, menu_instance)
          end,
        }
      end,
      keep_menu_open = true
    },
    {
      text = _("Add a note"),
      enabled_func = function()
        return self.enabled and self.settings:bookLinked()
      end,
      callback = function()
        local current_page = self.ui:getCurrentPage()
        self.dialog_manager:journalEntryForm(
          "",
          self.ui.document,
          current_page,
          self.settings:pages(),
          nil,
          "note"
        )
      end,
      keep_menu_open = true
    },
    {
      text_func = function()
        local text
        if self.state.book_status.rating then
          text = "Update rating"
          local whole_star = math.floor(self.state.book_status.rating)
          local star_string = string.rep(ICON.STAR, whole_star)
          if self.state.book_status.rating - whole_star > 0 then
            star_string = star_string .. ICON.HALF_STAR
          end
          text = text .. ": " .. star_string
        else
          text = "Set rating"
        end

        return _(text)
      end,
      enabled_func = function()
        return self.enabled and (self.state.book_status.id ~= nil
          or (self.rating_queue ~= nil and self.settings:bookLinked() and self:bookShelfStatus() ~= nil))
      end,
      callback = function(menu_instance)
        local rating = self.state.book_status.rating

        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Set rating"),
          text = _("0 clears the rating."),
          value = rating or 0, min = 0, max = 5, step = 0.5, format = ratingText,
          on_save = function(value)
            if not BookActions.ratingChange(rating, value) then return end
            self:saveRating(value, menu_instance)
          end,
        }
      end,
      hold_callback = function(menu_instance)
        self:saveRating(0, menu_instance, true)
      end,
      keep_menu_open = true,
    },
    {
      text = _("Clear rating"),
      enabled_func = function()
        return self.enabled and self.state.book_status.rating ~= nil
          and (self.state.book_status.id ~= nil
            or (self.rating_queue ~= nil and self.settings:bookLinked() and self:bookShelfStatus() ~= nil))
      end,
      callback = function(menu_instance)
        self:saveRating(0, menu_instance, true)
      end,
      keep_menu_open = true,
      separator = true
    },
    {
      text = _("Set status visibility"),
      enabled_func = function()
        return self.enabled and self.state.book_status.id ~= nil
      end,
      sub_item_table_func = function()
        return self:getVisibilitySubMenuItems()
      end,
    },
  }
end

function HardcoverMenu:getTrackingSubMenuItems()
  return {
    {
      text = "Update periodically",
      radio = true,
      checked_func = function()
        return self.settings:trackByTime()
      end,
      callback = function()
        self.settings:setTrackMethod(SETTING.TRACK.FREQUENCY)
      end
    },
    {
      text_func = function()
        return "Every " .. self.settings:trackFrequency() .. " minutes"
      end,
      enabled_func = function()
        return self.settings:trackByTime()
      end,
      callback = function(menu_instance)
        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Track every how many minutes?"),
          value = self.settings:trackFrequency(), min = 1, max = 120, step = 1, big_step = 10,
          on_save = function(value)
            self.settings:updateSetting(SETTING.TRACK_FREQUENCY, value)
            menu_instance:updateItems()
          end,
        }
      end,
      keep_menu_open = true
    },
    {
      text = "Update by progress",
      radio = true,
      checked_func = function()
        return self.settings:trackByProgress()
      end,
      callback = function()
        self.settings:setTrackMethod(SETTING.TRACK.PROGRESS)
      end
    },
    {
      text_func = function()
        return "Every " .. self.settings:trackPercentageInterval() .. " percent completed"
      end,
      enabled_func = function()
        return self.settings:trackByProgress()
      end,
      callback = function(menu_instance)
        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Track every how many percent?"),
          value = self.settings:trackPercentageInterval(), min = 1, max = 50, step = 1, big_step = 10,
          on_save = function(value)
            self.settings:changeTrackPercentageInterval(value)
            menu_instance:updateItems()
          end,
        }
      end,
      keep_menu_open = true
    },
  }
end

function HardcoverMenu:getBookSourceSubMenuItems()
  local BookSources = require("hardcover/lib/book_sources")
  local function item(choice, text)
    return {
      text_func = function()
        if choice ~= BookSources.AUTO and not BookSources.installed(self.ui, choice) then
          return T(_("%1 (not installed)"), text)
        end
        return text
      end,
      checked_func = function() return self.settings:bookSource() == choice end,
      callback = function() self.settings:updateSetting(SETTING.BOOK_SOURCE, choice) end,
      radio = true,
    }
  end

  local items = { item(BookSources.AUTO, _("Automatic (first one installed)")) }
  for _i, source in ipairs(BookSources.SOURCES) do
    items[#items + 1] = item(source.id, source.label)
  end
  return items
end

-- Close the menu a callback was given so a long job can show its progress. The settings screen hands
-- its callbacks a stand-in (a table with updateItems), not a widget, and closing that crashes
-- KOReader; only a real widget (KOReader's own touch menu) is closed.
local function closeMenu(menu_instance)
  if type(menu_instance) == "table" and type(menu_instance.handleEvent) == "function" then
    UIManager:close(menu_instance)
  end
end

function HardcoverMenu:getSettingsSubMenuItems()
  return {
    {
      section = SECTION.TRACKING,
      text_func = function()
        return "Track progress settings: " .. ""
      end,
      sub_item_table_func = function()
        return self:getTrackingSubMenuItems()
      end,
    },
    {
      section = SECTION.TRACKING,
      text = "Always track progress by default",
      checked_func = function()
        return self.settings:readSetting(SETTING.ALWAYS_SYNC) == true
      end,
      callback = function()
        local setting = self.settings:readSetting(SETTING.ALWAYS_SYNC) == true
        self.settings:updateSetting(SETTING.ALWAYS_SYNC, not setting)
      end,
    },
    {
      section = SECTION.TRACKING,
      text_func = function()
        return T(_("Ask to start reading after %1 pages"), self.settings:startReadingPages())
      end,
      help = _("A book that is not on your Currently Reading shelf is not tracked. After this many pages in one sitting you are asked whether to start it."),
      callback = function(menu_instance)
        require("hardcover/lib/ui/components/stepper_dialog").show {
          title = _("Pages before asking to start reading"),
          value = self.settings:startReadingPages(), min = 1, max = 100, step = 1, big_step = 10,
          on_save = function(value)
            self.settings:updateSetting(SETTING.START_READING_PAGES, value)
            if menu_instance and menu_instance.updateItems then menu_instance:updateItems() end
          end,
        }
      end,
      keep_menu_open = true,
    },
    {
      section = SECTION.TRACKING,
      text = "Enable wifi on demand",
      checked_func = function()
        return self.settings:readSetting(SETTING.ENABLE_WIFI) == true
      end,
      enabled_func = function()
        return Device:hasWifiRestore()
      end,
      callback = function()
        local setting = self.settings:readSetting(SETTING.ENABLE_WIFI) == true
        self.settings:updateSetting(SETTING.ENABLE_WIFI, not setting)
      end
    },
    {
      section = SECTION.TRACKING,
      text = "Confirm changes to book read status",
      checked_func = function()
        return self.settings:menuConfirm()
      end,
      callback = function()
        local setting = self.settings:menuConfirm() == true
        self.settings:setMenuConfirm(not setting)
      end,
      separator = true,
    },
    {
      section = SECTION.LINKING,
      text = "Automatically link by ISBN",
      checked_func = function()
        return self.settings:readSetting(SETTING.LINK_BY_ISBN) == true
      end,
      callback = function()
        local setting = self.settings:readSetting(SETTING.LINK_BY_ISBN) == true
        self.settings:updateSetting(SETTING.LINK_BY_ISBN, not setting)
      end
    },
    {
      section = SECTION.LINKING,
      text = "Automatically link by Hardcover identifiers",
      checked_func = function()
        return self.settings:readSetting(SETTING.LINK_BY_HARDCOVER) == true
      end,
      callback = function()
        local setting = self.settings:readSetting(SETTING.LINK_BY_HARDCOVER) == true
        self.settings:updateSetting(SETTING.LINK_BY_HARDCOVER, not setting)
      end
    },
    {
      section = SECTION.LINKING,
      text = "Automatically link by title and author",
      checked_func = function()
        return self.settings:readSetting(SETTING.LINK_BY_TITLE) == true
      end,
      callback = function()
        local setting = self.settings:readSetting(SETTING.LINK_BY_TITLE) == true
        self.settings:updateSetting(SETTING.LINK_BY_TITLE, not setting)
      end,
    },
    {
      section = SECTION.LINKING,
      text = _("Link all books on this device"),
      help = _("Looks through your home folder for EPUBs that carry an ISBN or a Hardcover identifier and links each to its Hardcover book, so shelves show them as on this device. Needs a connection; it can be stopped."),
      callback = function(menu_instance)
        closeMenu(menu_instance)
        self:linkAllBooks()
      end,
    },
    {
      section = SECTION.LINKING,
      text = _("Import reading history from KOReader"),
      help = _("Adds the reading history in KOReader's statistics to Hardcover for your linked books: a progress entry for each day you read, then the current page, or the finish date for books KOReader has as finished. History stops where a book's entries on Hardcover begin, so it can be run again. Needs a connection; it can be stopped."),
      callback = function(menu_instance)
        closeMenu(menu_instance)
        self:importReadingHistory()
      end,
    },
    {
      section = SECTION.LINKING,
      text_func = function()
        local count = #require("hardcover/lib/bulk_link").guessedBooks(self.settings:readSetting("books"))
        if count == 0 then return _("Check guessed links") end
        return T(_("Check guessed links (%1)"), tostring(count))
      end,
      enabled_func = function()
        return #require("hardcover/lib/bulk_link").guessedBooks(self.settings:readSetting("books")) > 0
      end,
      help = _("Links made by \"Link all books on this device\" from a title and author are guesses. This goes through them one at a time: keep the link if it is right, unlink the book if it is not."),
      callback = function(menu_instance) self:reviewGuessedLinks(menu_instance) end,
      keep_menu_open = true,
    },
    {
      section = SECTION.LINKING,
      text = _("Download editions"),
      callback = function(menu_instance)
        closeMenu(menu_instance)
        self:downloadEditions()
      end,
    },
    {
      section = SECTION.LINKING,
      text = _("Save details of linked books"),
      help = _("Saves the description, ratings, editions and the rest of the details screen for the books you have linked, so they open without a connection. Opening a book's details does this for that book."),
      callback = function(menu_instance)
        closeMenu(menu_instance)
        self:saveLinkedDetails()
      end,
    },
    {
      section = SECTION.LINKING,
      text_func = function()
        local BookSources = require("hardcover/lib/book_sources")
        local choice = self.settings:bookSource()
        return T(_("Book search: %1"), choice == BookSources.AUTO and _("Automatic") or BookSources.label(nil, choice))
      end,
      sub_item_table_func = function()
        return self:getBookSourceSubMenuItems()
      end,
      help = _("Which plugin the book screen's search button hands the book to. The plugin has to be installed and enabled."),
      separator = true,
    },
    {
      section = SECTION.TRACKING,
      text = _("Ask to mark as Read on the last page"),
      checked_func = function()
        -- automatic marking skips the question, so the two switches never show on together
        return not self.settings:endAutoMark()
          and EndOfBook.promptOnLastPage(self.settings:endPrompt(), G_reader_settings:readSetting("end_document_action"))
      end,
      callback = function()
        local on = not self.settings:endAutoMark()
          and EndOfBook.promptOnLastPage(self.settings:endPrompt(), G_reader_settings:readSetting("end_document_action"))
        self.settings:updateSetting(SETTING.END_PROMPT, not on)
        if not on then self.settings:updateSetting(SETTING.END_AUTO_MARK, false) end
      end,
      help = _("When you stay on a book's last page, ask whether to mark it Read. Off by default when an end page (Hardcover's or another plugin's) is chosen in KOReader's End of document action. Turning it on turns off automatic marking."),
    },
    {
      section = SECTION.TRACKING,
      text = _("Mark as Read automatically on the last page"),
      checked_func = function()
        return self.settings:endAutoMark()
      end,
      callback = function()
        local on = not self.settings:endAutoMark()
        self.settings:updateSetting(SETTING.END_AUTO_MARK, on)
        if on then self.settings:updateSetting(SETTING.END_PROMPT, false) end
      end,
      help = _("Skip the question: reaching the last page marks the book Read. A book already Read is left alone, and Did not finish still asks. Turning it on turns off the question."),
    },
    {
      section = SECTION.DISPLAY,
      text = _("Show \"For you\" in Vibes"),
      checked_func = function()
        return self.settings:readSetting(SETTING.SHOW_FOR_YOU) ~= false
      end,
      callback = function()
        self.settings:updateSetting(SETTING.SHOW_FOR_YOU,
          self.settings:readSetting(SETTING.SHOW_FOR_YOU) == false)
      end,
      keep_menu_open = true,
    },
    {
      section = SECTION.DISPLAY,
      text = _("Pure black secondary text (beta)"),
      checked_func = function()
        return self.settings:pureBlackText()
      end,
      callback = function()
        self.settings:updateSetting(SETTING.PURE_BLACK_TEXT, not self.settings:pureBlackText())
      end,
      help = _("Draw author lines, captions and hints in pure black instead of dark grey. Screens already open change the next time they open."),
    },
  }
end

return HardcoverMenu

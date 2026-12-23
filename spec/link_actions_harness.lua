-- The Edition button on the book details screen opens HardcoverMenu:showLinkActions. It must open
-- its two actions, Change edition and Unlink book, whether the device is online or not (editions
-- are fetched later by "Change edition", which reports a missing connection itself).
--
-- The bug this pins: showLinkActions called the file-local findItem before it was defined, so it
-- was a nil global and tapping Edition raised "attempt to call global 'findItem'" and crashed.
--
-- Run with:  lua spec/link_actions_harness.lua [plugin-root]

local PLUGIN = arg[1] or "."
package.path = PLUGIN .. "/?.lua;" .. PLUGIN .. "/?/init.lua;" .. package.path

local support = dofile(PLUGIN .. "/spec/support.lua")
local r = support.reporter()

local function make()
  return setmetatable({}, {
    __index = function() return make() end,
    __call = function() return make() end,
    __add = function() return 0 end, __sub = function() return 0 end,
    __mul = function() return 0 end, __div = function() return 0 end,
    __concat = function() return "" end,
    __lt = function() return false end, __le = function() return false end,
  })
end

local online = true
package.preload["ui/network/manager"] = function()
  return { isConnected = function() return online end, isWifiOn = function() return online end,
           isOnline = function() return online end }
end
package.preload["hardcover_version"] = function() return { "0", "0", "0", "spec" } end
package.preload["gettext"] = function()
  return setmetatable({}, { __call = function(_, s) return s end })
end
package.preload["logger"] = function()
  return { dbg = function() end, info = function() end, warn = function() end, err = function() end }
end
package.preload["ffi/util"] = function()
  return { template = function(fmt) return fmt end }
end

local dialog
package.preload["hardcover/lib/ui/settings_dialog"] = function()
  return { show = function(opts) dialog = opts end }
end

local real_require = require
_G.require = function(name)
  if name:match("^hardcover/") or package.preload[name] or package.loaded[name] then
    return real_require(name)
  end
  return make()
end

local HardcoverMenu = real_require("hardcover/lib/ui/hardcover_menu")

local function newMenu()
  return setmetatable({
    enabled = true,
    settings = {
      bookLinked = function() return true end,
      getLinkedTitle = function() return "A Book" end,
      getLinkedBookId = function() return 7 end,
      getLinkedEditionId = function() return 10 end,
      getLinkedEditionFormat = function() return nil end,
      syncEnabled = function() return false end,
      pages = function() return nil end,
    },
    state = { book_status = {} },
    sync_queue = { pendingCount = function() return 0 end, changeCount = function() return 0 end,
      hasPending = function() return false end },
    auth = { usingOAuth = function() return true end, needsReauth = function() return false end },
  }, { __index = HardcoverMenu })
end

for _, mode in ipairs({ { "online", true }, { "offline", false } }) do
  online = mode[2]
  dialog = nil
  local closed = false
  local ok, err = pcall(function() newMenu():showLinkActions(function() closed = true end) end)
  r.check("Edition opens the link actions " .. mode[1], ok, err)
  r.check("the list has change edition and unlink only (" .. mode[1] .. ")",
    ok and dialog ~= nil and #dialog.items == 2 and dialog.items[1].text == "Change edition"
      and type(dialog.items[1].callback) == "function"
      and dialog.items[2].text == "Unlink book", "items missing")
  local unlink = ok and dialog and dialog.items[2]
  r.check("Unlink book is in the list and can be tapped (" .. mode[1] .. ")",
    unlink and unlink.text == "Unlink book" and type(unlink.callback) == "function"
      and unlink.enabled_func() == true, "unlink missing or disabled")
  r.check("closing the list calls back (" .. mode[1] .. ")",
    ok and type(dialog.on_close) == "function", "no on_close")
end

-- A linked book without a current read opens its own editions, even if the file
-- has a translated title that would not find the linked book in a title search.
local Api = real_require("hardcover/lib/hardcover_api")
local User = real_require("hardcover/lib/user")
local Background = real_require("hardcover/lib/background")
local original_find, original_get_id, original_run = Api.findEditionsAsync, User.getId, Background.run
local fetched_book, fetched_user, picker, linked, refreshed
local edition = { book_id = 7, edition_id = 11, language = { language = "Italian" } }
online = true
Api.findEditionsAsync = function(_, book_id, user_id, _, callback)
  fetched_book, fetched_user = book_id, user_id
  callback({ edition })
end
User.getId = function() return 42 end
Background.run = function(callback) callback() end

local menu = newMenu()
menu.hardcover = {
  showLinkBookDialog = function() error("unexpected book search") end,
  linkBook = function(_, selected) linked = selected; return true end,
}
menu.dialog_manager = {
  buildLoadingSearchDialog = function(_, title, fetch, active, select, search, _, edition_rows)
    picker = { title = title, active = active, search = search, edition_rows = edition_rows }
    fetch(function(rows) select(rows[1]) end)
  end,
}
menu:showLinkActions()
local menu_instance = { updateItems = function() refreshed = true end }
local change_ok, change_err = pcall(dialog.items[1].callback, menu_instance)
r.check("Change edition opens the linked book's editions", change_ok and picker
  and picker.title == "Select edition" and picker.active.edition_id == 10
  and picker.edition_rows and picker.search == nil and fetched_book == 7 and fetched_user == 42, change_err)
r.check("Selecting another edition updates the existing link", linked == edition and refreshed == true)

online = false
local applied
menu.ui = { document = { file = "/books/a.epub" } }
menu.dialog_manager.read_store = { get = function(_, user_id, book_id)
  assert(user_id == 42 and book_id == 7)
  return { editions = { { reading_format_id = 2 }, edition } }
end }
menu.dialog_manager.applyEditionLink = function(_, file, row, id, book_id)
  applied = file == "/books/a.epub" and row == edition and id == 11 and book_id == 7
end
local notices = real_require("hardcover/lib/ui/status_dialogs")
local old_info = notices.info
notices.info = function() end
Api.findEditionsAsync = function() error("offline picker used the network") end
dialog.items[1].callback(menu_instance)
r.check("Offline selection uses saved non-audio editions for the linked book", applied)
notices.info = old_info
online = true

local edit_current
menu.state.book_status = { id = 70, user_book_reads = { { id = 71 } } }
menu.dialog_manager.showLinkedReadHistory = function(_, opts) edit_current = opts.edit_current end
dialog.items[1].callback(menu_instance)
r.check("Change edition with a current read still opens its editor", edit_current == true)

Api.findEditionsAsync, User.getId, Background.run = original_find, original_get_id, original_run

-- The filled action is the default. Deferring leaves the mismatch available
-- from the reader without repeating the automatic question on this opening.
package.preload["hardcover/lib/ui/picker"] = function()
  return { new = function(opts) dialog = opts; return opts end }
end
online = true
local edition_menu = newMenu()
edition_menu.ui = { document = { file = "/books/a.epub" } }
edition_menu.cache = {
  editionMismatch = function() return { id = 71, edition = { pages = 800 } }, 11 end,
}
local picked
edition_menu.hardcover = {
  resolveEditionMismatch = function(_, _, _, _, _, _, use_cloud) picked = use_cloud; return true end,
}
Background.run = function(callback) callback() end
r.check("An edition mismatch opens a choice with Hardcover as the default",
  edition_menu:maybeAskEdition() and dialog.rows[1].primary == true
    and dialog.rows[1].text:match("800 pages") and #dialog.rows == 3)
dialog.rows[3].callback()
dialog = nil
r.check("Decide later keeps the mismatch and suppresses the automatic prompt",
  edition_menu:maybeAskEdition() and dialog == nil and picked == nil)
r.check("The reader can reopen the edition choice", edition_menu:maybeAskEdition(true) and dialog ~= nil)
dialog.rows[1].callback()
r.check("The primary choice uses Hardcover's edition", picked == true)
Background.run = original_run

local upgrade = newMenu()
local prefs = { books = { a = { book_id = 7, file_language = "en-US" }, b = { book_id = "7", file_language = "it", edition_language = "en" }, c = { book_id = 8 } }, user_id = 42 }
upgrade.settings.readSetting = function(_, key) return prefs[key] end
upgrade.settings.updateSetting = function(_, key, value) prefs[key] = value end
for id = 9, 28 do prefs.books[id] = { book_id = id } end
local prompt, downloads, saved
downloads = 0
notices.confirm = function(opts) assert(not prompt); prompt = opts end
upgrade.dialog_manager = { read_store = {
  get = function(_, user, id)
    assert(user == 42)
    if id == 8 then return { editions = { edition } } end
  end,
  putEditions = function(_, user, id, rows)
    assert(user == 42 and id ~= 8 and rows[1].book_id == id)
    saved = true
    return true
  end,
} }
Api.findEditionBatch = function(_, ids, user, languages)
  if languages[7] then assert(languages[7].en and languages[7].it) end
  assert(#ids == (downloads == 0 and 20 or 1) and user == 42)
  downloads = downloads + 1
  local results = {}
  for _, id in ipairs(ids) do results[id] = { { book_id = id } } end
  return results
end
upgrade.runScan = function(_, scan, opts)
  while not opts.done(scan) do opts.step(scan) end
  assert(scan.saved == 22)
end
upgrade:offerOfflineEditions()
upgrade:offerOfflineEditions()
r.check("Upgrade asks once before downloading linked editions", prompt and downloads == 0)
online = false
notices.info = function() end
prompt.ok_callback()
r.check("Offline acceptance waits for reconnect", downloads == 0 and prefs.offline_editions_pending == 42)
online = true
upgrade:resumeEditionDownload()
upgrade:resumeEditionDownload()
r.check("Download skips duplicate links and cached editions", saved and downloads == 2)
prompt, prefs = nil, {}
upgrade:offerOfflineEditions()
r.check("New installations skip the upgrade notice", not prompt)

-- A partly cached library can have gaps anywhere, even on repeated runs.
prefs = { books = {}, user_id = 42 }
for id = 1, 263 do prefs.books[id] = { book_id = id, title = "Title " .. id, file_language = "en" } end
upgrade.dialog_manager.read_store.get = function(_, _, id)
  if id % 32 ~= 0 then return { editions = { edition } } end
end
local summary
notices.report = function(text) summary = text end
upgrade.runScan = function(_, scan, opts)
  while not opts.done(scan) do
    opts.step(scan)
    if scan.refresh_progress then assert(opts.fraction(scan) == 255 / 263) end
  end
  opts.on_finish(scan)
end
Api.findEditionBatch = function(_, ids)
  assert(#ids == 8)
  for _, id in ipairs(ids) do assert(id % 32 == 0) end
  return {}
end
upgrade:downloadEditions()
r.check("255/263 reports missing matches by title without suggesting endless retries",
  summary:find("no matching editions") and summary:find("Title 256") and not summary:find("retry"))
Api.findEditionBatch = function() return nil, { status = 429 } end
upgrade:downloadEditions()
r.check("Rate limits explain why downloads stopped", summary:find("rate limit") and summary:find("retry"))
Api.findEditionBatch = function() return nil, { status = 503 } end
upgrade:downloadEditions()
r.check("Request failures are distinct from missing editions", summary:find("Download failed") and summary:find("retry"))

-- Unlink only forgets the link on this device: a confirm, then a local settings write.
-- It must work with no connection and must not call the API.
online = false
local api_calls = 0
for k, v in pairs(Api) do
  if type(v) == "function" then Api[k] = function() api_calls = api_calls + 1 end end
end
local written, refreshed, confirmed
local m = newMenu()
m.ui = { document = { file = "/books/a.epub" } }
m.settings.updateBookSetting = function(_, file, change) written = { file = file, change = change } end
m.dialog_manager = { confirm = function(_, opts) confirmed = opts; opts.ok_callback() end }
local ok, err = pcall(function()
  m:getUnlinkMenuItem().callback({ updateItems = function() refreshed = true end })
end)
r.check("Unlink book works offline", ok, err)
r.check("it asks first, then deletes the link from this book's settings only",
  confirmed ~= nil and written and written.file == "/books/a.epub"
    and written.change._delete[1] == "book_id", "no local write")
r.check("it refreshes the menu and makes no API call", refreshed == true and api_calls == 0,
  "api calls: " .. api_calls)

r.finish()

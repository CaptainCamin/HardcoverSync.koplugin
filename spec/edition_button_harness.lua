-- The Edition button on the book details screen: offered only for the book open in the reader,
-- it opens the change-edition / unlink actions, and the details follow a change.
--
-- Run with:  lua spec/edition_button_harness.lua [plugin-root]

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
local closed = {}
package.preload["ui/uimanager"] = function()
  return {
    show = function() end, close = function(_, w) closed[#closed + 1] = w end,
    isWidgetShown = function() return true end, setDirty = function() end,
    scheduleIn = function() end, unschedule = function() end, forceRePaint = function() end,
    nextTick = function(_, fn) fn() end,
  }
end
package.preload["ui/network/manager"] = function()
  return { isConnected = function() return online end }
end
package.preload["gettext"] = function()
  return setmetatable({}, { __call = function(_, s) return s end })
end
package.preload["hardcover_version"] = function() return { "0", "0", "0", "spec" } end
package.preload["logger"] = function()
  return { dbg = function() end, info = function() end, warn = function() end, err = function() end }
end
local real_require = require
_G.require = function(name)
  if name:match("^hardcover/") or package.preload[name] or package.loaded[name] then
    return real_require(name)
  end
  return make()
end

local Api = real_require("hardcover/lib/hardcover_api")
local User = real_require("hardcover/lib/user")
local Background = real_require("hardcover/lib/background")
local StatusDialogs = real_require("hardcover/lib/ui/status_dialogs")
local DialogManager = real_require("hardcover/lib/ui/dialog_manager")
User.getId = function() return 1 end
Background.run = function(fn) fn() end

local infos = {}
StatusDialogs.info = function(text) infos[#infos + 1] = text end

local check = r.test

local shown, reopened
local function newManager(opts)
  opts = opts or {}
  shown, closed, reopened = nil, {}, nil
  local store = { book_id = opts.linked_book or 7, edition_id = 10 }
  local m = setmetatable({
    ui = opts.no_document and {} or { document = { file = "/a.epub" } },
    settings = {
      getLinkedBookId = function() return store.book_id end,
      getLinkedEditionId = function() return store.edition_id end,
    },
  }, { __index = DialogManager })
  if not opts.no_menu then
    m.show_link_actions = function(on_close) shown = { on_close = on_close, store = store } end
  end
  function m:showBookDetail(book_id, edition_id) reopened = { book_id, edition_id } end
  return m
end

print("\n== when the button is offered ==")

check("only for the book the open file is linked to", function()
  local m = newManager()
  assert(m:canChangeEdition(7), "not offered for the linked book")
  assert(not m:canChangeEdition(8), "offered for another book")
  assert(not m:canChangeEdition(nil))
end)

check("not offered with no book open (opened from Home, a shelf or a list)", function()
  assert(not newManager({ no_document = true }):canChangeEdition(7))
end)

check("not offered when the plugin has no link actions to open", function()
  assert(not newManager({ no_menu = true }):canChangeEdition(7))
end)

check("changing another book's read edition does not relabel the open book", function()
  local m = newManager() -- the open file is linked to book 7
  m.settings.updateBookSetting = function() end
  m.state = { book_status = { book_id = 7, edition_id = 10 } }
  m:applyEditionLink("/a.epub", { pages = 400, edition_format = "E-book" }, 20, 8)
  assert(m.state.book_status.edition_id == 10, "book 8's edition changed book 7's status")
  m:applyEditionLink("/a.epub", { pages = 400, edition_format = "E-book" }, 20, 7)
  assert(m.state.book_status.edition_id == 20, "the linked book's edition did not follow")
end)

check("restoring a dropped edition uses the outcome's book id", function()
  local m = newManager()
  m.settings.updateBookSetting = function() end
  m.state = { book_status = { book_id = 7, edition_id = 20 } }
  m:restoreEditionLink({ file = "/a.epub", old_edition_id = 10, old_pages = 300,
    old_format = "Paperback" }, 7)
  assert(m.state.book_status.edition_id == 10, "the linked book kept the dropped edition")
  m.state.book_status.edition_id = 20
  m:restoreEditionLink({ file = "/a.epub", old_edition_id = 10, old_pages = 300,
    old_format = "Paperback" }, 8)
  assert(m.state.book_status.edition_id == 20, "another book's edition was restored")
end)

check("a new read keeps its chosen picker edition", function()
  local m = newManager()
  m.screens = function() return { open = function() return nil end } end
  m.read_store = { get = function() return nil end, put = function() end }
  local picked = { edition_id = 8, pages = 400, edition_format = "E-book" }
  local user_book = { user_book_reads = { { id = 99, edition_id = 8 } } }
  m:readSent(7, user_book, { kind = "add_read", edition = picked })
  assert(user_book.user_book_reads[1].edition == picked,
    "the new read lost the edition the picker returned")
end)

print("\n== the button opens the reader menu's link list ==")

check("tapping it opens the link actions and leaves the details alone", function()
  local m = newManager()
  m:chooseEdition({}, 7)
  assert(shown, "the link actions did not open")
  assert(reopened == nil and #closed == 0)
end)

check("closing the list with nothing changed leaves the details as they are", function()
  local m = newManager()
  m:chooseEdition({}, 7)
  shown.on_close()
  assert(reopened == nil and #closed == 0)
end)

check("another edition: the details reopen on it", function()
  local m = newManager()
  m:chooseEdition({ name = "d" }, 7)
  shown.store.edition_id = 11
  shown.on_close()
  assert(reopened and reopened[1] == 7 and reopened[2] == 11, "details not reopened on the new edition")
  assert(closed[1] and closed[1].name == "d", "old details screen left open")
end)

check("a different book: the details reopen on that book", function()
  local m = newManager()
  m:chooseEdition({}, 7)
  shown.store.book_id, shown.store.edition_id = 9, 30
  shown.on_close()
  assert(reopened and reopened[1] == 9 and reopened[2] == 30)
end)

check("unlinked: the details reopen for the same book, without the button", function()
  local m = newManager()
  m:chooseEdition({}, 7)
  shown.store.book_id, shown.store.edition_id = nil, nil
  shown.on_close()
  assert(reopened and reopened[1] == 7 and reopened[2] == nil)
  assert(not m:canChangeEdition(7), "Edition still offered after unlinking")
end)

check("More acts on the selected library file, never a different open document", function()
  local m = newManager()
  local file = "/b.epub"
  local link = { book_id = 8, edition_id = 20 }
  local dialog = { detail = { book = { book_id = 8, title = "B" } } }
  local menu, confirmation, changed
  m.settings.readSetting = function() return { [file] = link } end
  m.settings.updateBookSetting = function(_, filename, update)
    assert(filename == file, "changed the open document")
    changed = update
  end
  m.confirm = function(_, opts) confirmation = opts end
  m.chooseReadEdition = function(_, context, read, choose)
    assert(context.book_id == 8 and read.edition_id == 20)
    choose({ edition_id = 21, pages = 304, edition_format = "Paperback" })
  end
  local sheet = real_require("hardcover/lib/ui/components/action_sheet")
  local show = sheet.show
  sheet.show = function(opts) menu = opts end
  m:bookOptions(dialog, 8, file)
  sheet.show = show
  assert(not shown and menu.actions[1].label == "Change edition")
  menu.actions[1].callback()
  assert(changed.edition_id == 21 and reopened[1] == 8 and reopened[2] == 21)
  changed = nil
  assert(menu.actions[2].label == "Unlink from Hardcover")
  menu.actions[2].callback()
  assert(confirmation and not changed)
  link.book_id = 9
  confirmation.ok_callback()
  assert(not changed, "a changed link was deleted")
  link.book_id = 8
  menu.actions[2].callback()
  confirmation.ok_callback()
  assert(changed._delete[1] == "book_id" and reopened[1] == 8 and reopened[2] == nil)
end)

check("More on the active document reuses the reader's link actions", function()
  local m = newManager()
  m.settings.readSetting = function() return { ["/a.epub"] = { book_id = 7 } } end
  m:bookOptions({}, 7, "/a.epub")
  assert(shown and shown.on_close)
end)

r.finish()

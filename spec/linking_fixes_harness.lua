-- Fixes to linking from the bug review of "Link all books": a failed lookup is an
-- error and not "no match", and a silent save still reaches the open book.
--
-- Run with:  lua spec/linking_fixes_harness.lua [plugin-root]

local PLUGIN = arg[1] or "."
package.path = PLUGIN .. "/?.lua;" .. PLUGIN .. "/?/init.lua;" .. package.path

local support = dofile(PLUGIN .. "/spec/support.lua")
support.preload_koreader_stubs()
support.preload_json(PLUGIN)

package.preload["ffi/util"] = function()
  local util = { template = function(t) return t end }
  setmetatable(util, { __call = function(_, s) return tostring(s) end })
  return util
end
package.preload["hardcover_version"] = function() return { "0", "0", "0", "spec" } end
local online = true
package.preload["ui/network/manager"] = function()
  return { isConnected = function() return online end, isOnline = function() return online end }
end

package.preload["version"] = function() return { getNormalizedCurrentVersion = function() return 999999999999 end } end
package.preload["luasettings"] = function()
  return { open = function()
    local store = {}
    return {
      readSetting = function(_, key, default)
        if store[key] == nil and default ~= nil then store[key] = default end
        return store[key]
      end,
      saveSetting = function(_, key, value) store[key] = value end,
      flush = function() end,
    }
  end }
end

local r = support.reporter()
local function check(label, fn)
  local ok, err = pcall(fn)
  r.check(label, ok, err)
end

local Api = require("hardcover/lib/hardcover_api")

local reply
Api.runtime = {
  subprocess = function(fn) return true, fn() end,
  wrap = function(fn) fn() end,
  next_tick = function() end,
}
Api.transport = { post = function() return reply end }
Api.auth = nil
Api.enabled = true

print("\n== a failed lookup is not 'not found' ==")

check("an ISBN lookup that hits a rate limit returns the error", function()
  online, reply = true, "429:<html>slow down</html>"
  local book, err = Api:findBookByIdentifiers({ isbn_13 = "9780441172719" }, 1)
  assert(book == nil and err ~= nil, "no error returned")
end)

check("an ISBN lookup while offline returns an error", function()
  online = false
  local book, err = Api:findBookByIdentifiers({ isbn_13 = "9780441172719" }, 1)
  assert(book == nil and err ~= nil, "no error returned")
  online = true
end)

check("a slug lookup that fails returns the error", function()
  online, reply = true, "500:"
  local book, err = Api:findBookByIdentifiers({ book_slug = "dune" }, 1)
  assert(book == nil and err ~= nil, "no error returned")
end)

check("a lookup Hardcover answers with nothing is just not found", function()
  online, reply = true, '200:{"data":{"editions":[]}}'
  local book, err = Api:findBookByIdentifiers({ isbn_13 = "9780441172719" }, 1)
  assert(book == nil and err == nil, tostring(err))
end)

check("a title search while offline is an error, not an empty list", function()
  online = false
  local results, err = Api:search("Dune", "Frank Herbert", 1)
  assert(results == nil and err ~= nil, "got a list")
  online = true
end)

check("a title search that fails is an error", function()
  online, reply = true, "429:"
  local results, err = Api:search("Dune", "Frank Herbert", 1)
  assert(results == nil and err ~= nil)
end)

print("\n== lookups by edition id ==")

check("the edition id query declares $id with a colon", function()
  local seen
  local saved = Api.query
  Api.query = function(_, text) seen = text; return { editions = {} } end
  Api:hydrateBookFromEdition(30, 1)
  Api.query = saved
  assert(seen and seen:find("$id: Int!", 1, true), tostring(seen))
end)

print("\n== the default edition of a book Hardcover no longer has ==")

check("a null books_by_pk falls through to the next query", function()
  local saved = Api.query
  Api.query = function(_, text)
    if text:find("books_by_pk", 1, true) then return { books_by_pk = nil } end
    if text:find("user_books", 1, true) then return { user_books = {} } end
    return { editions = { { id = 7 } } }
  end
  local ok, edition = pcall(Api.findDefaultEdition, Api, 3, 1)
  Api.query = saved
  assert(ok, edition)
  assert(edition and edition.id == 7)
end)

check("findDefaultEdition uses the current reread's edition over the shelf edition", function()
  local saved = Api.query
  local oldest, latest, shelf = { id = 11, pages = 200 }, { id = 22, pages = 420 }, { id = 33, pages = 300 }
  Api.query = function(_, text)
    assert(text:find("user_book_reads(order_by: {id: asc})", 1, true), "default edition should read all reads oldest first")
    return { user_books = { { edition = shelf, user_book_reads = {
      { id = 100, finished_at = "2026-01-01T00:00:00Z", edition = oldest },
      { id = 200, progress_pages = 12, edition = latest },
    } } } }
  end
  local ok, edition = pcall(Api.findDefaultEdition, Api, 7, 1)
  Api.query = saved
  assert(ok, edition)
  assert(edition and edition.id == 22 and edition.pages == 420, "did not use the current read's edition")
end)

check("the edition picker puts the user's shelf edition ahead of a popular edition", function()
  local saved = Api.query
  Api.query = function(_, text)
    if text:find("query ($ids:", 1, true) then
      return { user_books = { { edition_id = 22 } } }
    end
    return { editions = {
      { id = 11, reading_format_id = 4, users_count = 900, title = "Popular", book = { id = 7 } },
      { id = 22, reading_format_id = 4, users_count = 2, title = "My edition", book = { id = 7 } },
    } }
  end
  local editions = Api:findEditions(7, 1)
  Api.query = saved
  assert(#editions == 2 and editions[1].edition_id == 22 and editions[2].edition_id == 11,
    "the user's edition was not first")
end)

check("findEditions fails cleanly when the reads answer has no user_books list", function()
  local saved = Api.query
  Api.query = function(_, text)
    if text:find("query ($ids:", 1, true) then return {} end
    return { editions = {
      { id = 11, reading_format_id = 4, users_count = 900, title = "Popular", book = { id = 7 } },
      { id = 22, reading_format_id = 4, users_count = 2, title = "My edition", book = { id = 7 } },
    } }
  end
  local ok, editions = pcall(Api.findEditions, Api, 7, 1)
  Api.query = saved
  assert(ok, editions)
  assert(editions == nil, "a malformed reads answer must fail the lookup, not crash it")
end)

print("\n== a file with both ISBNs ==")

check("the ISBN-10 is tried when the ISBN-13 finds nothing", function()
  local asked = {}
  local saved = Api.query
  Api.query = function(_, text)
    local key = text:match("where: { (isbn_%d+)")
    asked[#asked + 1] = key
    if key == "isbn_10" then return { editions = { { id = 5, book = { id = 9 } } } } end
    return { editions = {} }
  end
  local book = Api:findBookByIdentifiers({ isbn_13 = "9780441172719", isbn_10 = "0441172717" }, 1)
  Api.query = saved
  assert(#asked == 2 and asked[1] == "isbn_13" and asked[2] == "isbn_10", table.concat(asked, ","))
  assert(book ~= nil)
end)

check("an ISBN-10 answer wins over an ISBN-13 failure", function()
  local saved = Api.query
  Api.query = function(_, text)
    if text:find("isbn_10:", 1, true) then return { editions = { { id = 5, book = { id = 9 } } } } end
    return nil, { completed = false }
  end
  local book, err = Api:findBookByIdentifiers({ isbn_13 = "9780441172719", isbn_10 = "0441172717" }, 1)
  Api.query = saved
  assert(book ~= nil and err == nil)
end)

print("\n== a silent save still reaches the open book ==")

local HardcoverSettings = require("hardcover/lib/hardcover_settings")
local function settings(open_file)
  local s = HardcoverSettings:new("/tmp/linking_fixes_settings.lua",
    open_file and { document = { file = open_file } } or {})
  local seen = {}
  s:subscribe(function(key, value) seen[#seen + 1] = { key = key, filename = value and value.filename } end)
  return s, seen
end

check("a silent save of a book that is not open tells nobody", function()
  local s, seen = settings("/books/open.epub")
  s:updateBookSetting("/books/other.epub", { book_id = 1 }, true)
  assert(#seen == 0)
end)

check("a silent save of the open book is announced", function()
  local s, seen = settings("/books/open.epub")
  s:updateBookSetting("/books/open.epub", { book_id = 1 }, true)
  assert(#seen == 1 and seen[1].filename == "/books/open.epub", #seen)
end)

check("a silent save with no book open tells nobody", function()
  local s, seen = settings(nil)
  s:updateBookSetting("/books/other.epub", { book_id = 1 }, true)
  assert(#seen == 0)
end)

check("snapshots preserve the local link and track Hardcover's edition separately", function()
  local s = settings(nil)
  local f = "/books/snap.epub"
  s:updateBookSetting(f, { book_id = 1, edition_id = 3, pages = 657 })
  s:saveBookSnapshot(f, { id = 5, status_id = 2, edition_id = 7,
    user_book_reads = { { id = 11, progress_pages = 50, started_at = "2026-01-01" } } })
  assert(s:readBookSetting(f, "read_id") == 11 and s:readBookSetting(f, "shelf_edition_id") == 7)
  assert(s:bookStatusFromSnapshot(f).page_tracking == false)
  s:saveBookSnapshot(f, { id = 5, status_id = 2, user_book_reads = {} })
  for _, k in ipairs({ "read_id", "started_at", "last_synced_page", "shelf_edition_id" }) do
    assert(s:readBookSetting(f, k) == nil, k .. " should be gone")
  end
  assert(s:readBookSetting(f, "user_book_id") == 5)
  assert(s:readBookSetting(f, "edition_id") == 3 and s:readBookSetting(f, "pages") == 657)
end)

check("a snapshot keeps the rating, and losing it drops the saved one", function()
  local s = settings(nil)
  local f = "/books/rated.epub"
  s:saveBookSnapshot(f, { id = 5, status_id = 2, rating = 4,
    user_book_reads = { { id = 11, progress_pages = 50, started_at = "2026-01-01" } } })
  assert(s:readBookSetting(f, "user_rating") == 4, "rating was not saved")
  assert(s:bookStatusFromSnapshot(f).rating == 4, "the hydrated status lost the rating")
  s:saveBookSnapshot(f, { id = 5, status_id = 3, rating = nil,
    user_book_reads = { { id = 11, progress_pages = 50, started_at = "2026-01-01", finished_at = "2026-02-01" } } })
  assert(s:readBookSetting(f, "user_rating") == false, "a fetched 'no rating' is not marked known")
  assert(s:bookStatusFromSnapshot(f).rating == nil, "the hydrated status kept a cleared rating")
end)

check("a sent rating reaches every linked file, touching only the rating", function()
  local s = settings(nil)
  local f, g, h = "/books/epub.epub", "/books/mobi.mobi", "/books/other.epub"
  s:updateBookSetting(f, { book_id = 77, edition_id = 4, pages = 300, user_book_id = 5,
    read_id = 11, last_synced_page = 50, read_edition_id = 4 })
  s:updateBookSetting(g, { book_id = 77, edition_id = 9, pages = 412, user_book_id = 5 })
  s:updateBookSetting(h, { book_id = 78, edition_id = 9 })
  local guess = "/books/guessed.epub"
  s:updateBookSetting(guess, { book_id = 77, guessed_book_id = 77 })
  s:saveBookRatingsFor(77, 5)
  assert(s:readBookSetting(f, "user_rating") == 5 and s:readBookSetting(g, "user_rating") == 5,
    "a linked file missed the confirmed rating")
  assert(s:readBookSetting(guess, "user_rating") == nil,
    "an unconfirmed guess took a rating for what may be the wrong book")
  assert(s:readBookSetting(f, "edition_id") == 4 and s:readBookSetting(f, "last_synced_page") == 50
    and s:readBookSetting(g, "edition_id") == 9, "the rating answer overwrote local edition or read")
  assert(s:readBookSetting(h, "user_rating") == nil, "another book's file took the rating")
  -- a marker left over from before a manual relink is no live guess
  local relinked = "/books/relinked.epub"
  s:updateBookSetting(relinked, { book_id = 88, guessed_book_id = 77 })
  s:saveBookRatingsFor(88, 4)
  assert(s:readBookSetting(relinked, "user_rating") == 4,
    "a file relinked by hand was still treated as a guess")
  s:saveBookRatingsFor(77, nil)
  assert(s:readBookSetting(f, "user_rating") == false and s:readBookSetting(g, "user_rating") == false,
    "a cleared rating stayed saved or was forgotten")
end)

check("a confirmed guess takes the book's rating, or loses a stale one when cleared", function()
  local s = settings(nil)
  local f, guess = "/books/epub.epub", "/books/guessed.epub"
  s:updateBookSetting(f, { book_id = 77, user_rating = 5 })
  s:updateBookSetting(guess, { book_id = 77, guessed_book_id = 77, user_rating = 3 })
  s:restoreBookRatingOnConfirm(guess, 77)
  assert(s:readBookSetting(guess, "user_rating") == 5,
    "the confirmed link kept its stale rating")
  s:saveBookRatingsFor(77, nil)
  s:updateBookSetting(guess, { guessed_book_id = 77 })
  s:updateBookSetting(guess, { user_rating = 3 })
  s:restoreBookRatingOnConfirm(guess, 77)
  assert(s:readBookSetting(guess, "user_rating") == false,
    "a rating cleared while the link was guessed stayed saved")
  -- a confirmed copy that never learned a rating says nothing either way
  local quiet, quiet_guess = "/books/quiet.epub", "/books/quiet_guess.epub"
  s:updateBookSetting(quiet, { book_id = 88 })
  s:updateBookSetting(quiet_guess, { book_id = 88, guessed_book_id = 88, user_rating = 3 })
  s:restoreBookRatingOnConfirm(quiet_guess, 88)
  assert(s:readBookSetting(quiet_guess, "user_rating") == 3,
    "a copy that never saw a rating cleared the confirmed link's")
  local lone = "/books/lone.epub"
  s:updateBookSetting(lone, { book_id = 88, guessed_book_id = 88, user_rating = 2 })
  s:restoreBookRatingOnConfirm(lone, 88)
  assert(s:readBookSetting(lone, "user_rating") == 2,
    "a guess with no confirmed copy lost the rating it had")
end)

check("keeping a guessed link restores the book's rating for the file", function()
  support.preload_ui_stubs()
  local picker_opts
  package.preload["hardcover/lib/ui/picker"] = function()
    return { new = function(_, opts) picker_opts = opts or _; return picker_opts end }
  end
  local UIManager = require("ui/uimanager")
  UIManager.close = UIManager.close or function() end
  local s = settings(nil)
  local f, guess = "/books/epub.epub", "/books/guessed.epub"
  s:updateBookSetting(f, { book_id = 77, user_rating = 5 })
  s:updateBookSetting(guess, { book_id = 77, guessed_book_id = 77, user_rating = 3 })
  local done
  require("hardcover/lib/ui/guess_review_dialog").show {
    settings = s, on_done = function() done = true end }
  assert(picker_opts, "no guess was offered")
  picker_opts.rows[1].callback() -- "Right, keep the link"
  assert(s:readBookSetting(guess, "user_rating") == 5,
    "the kept link did not take the book's rating")
  assert(s:readBookSetting(guess, "guessed_book_id") == nil, "the guess mark stayed")
  assert(done, "the review did not finish after the last guess")
end)

check("relinking or removing drops the saved rating with the rest of the snapshot", function()
  local s = settings(nil)
  local f = "/books/rated.epub"
  s:saveBookSnapshot(f, { id = 5, book_id = 77, status_id = 2, rating = 4 })
  s:clearBookSnapshot(f)
  assert(s:readBookSetting(f, "user_rating") == nil, "the old book's rating survived its snapshot")
end)

r.finish()

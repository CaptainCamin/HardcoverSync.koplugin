--[[--
"Import reading history from KOReader" from the real settings screen, with real widgets and a real
statistics file read through KOReader's own SQLite library: the confirmation, the progress message,
the report, stopping it, and the offer at the end of "Link all books".

Hardcover is replaced by a fake that keeps what it is sent. The books are empty files with KOReader
settings (the checksum the statistics name them by), in a folder made for the run.

Screens: stats_import_confirm, stats_import_progress, stats_import_done, stats_import_offer.
]]

local fixtures = require("fixtures")

local DAY = 86400

return {
  name = "stats_import",

  run = function(emu)
    local NetworkManager = require("ui/network/manager")
    NetworkManager.isConnected = function() return true end
    local DocSettings = require("docsettings")
    local SQ3 = require("lua-ljsqlite3/init")

    -- three linked books: two with statistics (one finished in KOReader), one never opened
    local home = os.getenv("KO_HOME") .. "/stats_home"
    os.execute("rm -rf '" .. home .. "' && mkdir -p '" .. home .. "'")
    local files = {}
    for i, name in ipairs({ "Read Half", "Finished", "Never Opened" }) do
      files[i] = home .. "/" .. name .. ".epub"
      local f = assert(io.open(files[i], "w"))
      f:write("x")
      f:close()
    end
    for i = 1, 2 do
      local doc_settings = DocSettings:open(files[i])
      doc_settings:saveSetting("partial_md5_checksum", "md5-" .. i)
      if i == 2 then doc_settings:saveSetting("summary", { status = "complete" }) end
      doc_settings:flush()
    end

    local settings = fixtures.real_settings(emu)
    fixtures.install({ settings = settings })
    local SETTING = require("hardcover/lib/constants/settings")
    settings:updateSetting(SETTING.STATS_IMPORT_CUTOFFS, {})
    settings:updateSetting(SETTING.STATS_IMPORT_OFFERED, false)
    for i = 1, 3 do
      settings:updateBookSetting(files[i], { book_id = 700 + i, edition_id = 800 + i, pages = 200,
        title = "Book " .. i }, true)
    end

    -- KOReader's statistics: the two opened books, and an article that is not linked
    local path = emu.DataStorage:getSettingsDir() .. "/statistics.sqlite3"
    for _, suffix in ipairs({ "", "-wal", "-shm", "-journal" }) do os.remove(path .. suffix) end
    local conn = SQ3.open(path)
    conn:exec("CREATE TABLE book (id integer PRIMARY KEY autoincrement, title text, authors text, notes integer, last_open integer, highlights integer, pages integer, series text, language text, md5 text, total_read_time integer, total_read_pages integer)")
    conn:exec("CREATE TABLE page_stat_data (id_book integer, page integer NOT NULL DEFAULT 0, start_time integer NOT NULL DEFAULT 0, duration integer NOT NULL DEFAULT 0, total_pages integer NOT NULL DEFAULT 0, UNIQUE (id_book, page, start_time))")
    conn:exec("INSERT INTO book (id, title, md5, pages) VALUES (1, 'Read Half', 'md5-1', 100), (2, 'Finished', 'md5-2', 100), (3, 'An article', 'md5-3', 4)")
    local date = os.date("*t", os.time() - 40 * DAY)
    local start = os.time { year = date.year, month = date.month, day = date.day, hour = 12 }
    local insert = conn:prepare("INSERT INTO page_stat_data (id_book, page, start_time, duration, total_pages) VALUES (?, ?, ?, ?, ?)")
    -- book 1: up to page 20, a week later up to 50; book 2: 30, then to the end two days later
    local function read(id, day, from, to)
      for page = from, to do
        insert:reset():bind(id, page, start + day * DAY + page * 60, 60, 100):step()
      end
    end
    read(1, 0, 1, 20)
    read(1, 7, 21, 50)
    read(2, 0, 1, 30)
    read(2, 2, 31, 100)
    insert:close()
    conn:close()

    -- Hardcover: none of the books is in the library yet
    local Api = require("hardcover/lib/hardcover_api")
    local records, entries, calls = {}, {}, {}
    local next_id = 1000
    local function note(name) calls[#calls + 1] = name end
    Api.getImportState = function(_, book_id)
      note("fetch")
      local times = {}
      for _, e in ipairs(entries[book_id] or {}) do times[#times + 1] = e end
      return { user_book = records[book_id] or false, progress = times }
    end
    Api.me = function() return { id = fixtures.USER_ID, account_privacy_setting_id = 3 } end
    Api.updateUserBook = function(_, book_id, status_id, privacy, edition_id, _at, imported)
      assert(privacy == 3, "missing private account setting")
      note(imported and "add imported" or "add")
      next_id = next_id + 1
      records[book_id] = { id = next_id, book_id = book_id, status_id = status_id, edition_id = edition_id,
        privacy_setting_id = privacy, user_book_reads = { { id = next_id + 500, started_at = os.date("%Y-%m-%d"),
          edition_id = edition_id, edition = { pages = 200 } } } }
      return records[book_id]
    end
    local function readOf(read_id)
      for _, ub in pairs(records) do
        for _, rd in ipairs(ub.user_book_reads) do if rd.id == read_id then return rd, ub end end
      end
    end
    Api.updateRead = function(_, read_id, fields)
      note(fields.finished_at and "finish" or "start")
      local rd, ub = readOf(read_id)
      for k, v in pairs(fields) do rd[k] = v end
      if fields.finished_at then ub.status_id = 3 end
      return ub
    end
    Api.addProgressEntries = function(_, book_id, _edition_id, privacy, rows)
      assert(privacy == 3, "missing private book setting")
      note("history")
      entries[book_id] = entries[book_id] or {}
      for _, row in ipairs(rows) do
        table.insert(entries[book_id], os.date("!%Y-%m-%dT%H:%M:%S+00:00", row.action_at))
      end
      return #rows
    end
    Api.updatePage = function(_, read_id, _edition_id, pages, _seconds, at)
      note("page")
      local rd, ub = readOf(read_id)
      assert(#entries[ub.book_id] == 1, "the page day was already backfilled")
      table.insert(entries[ub.book_id], at)
      rd.progress_pages = pages
      return ub
    end

    local StatsImport = require("hardcover/lib/stats_import")
    StatsImport.RATE = 0

    local DialogManager = require("hardcover/lib/ui/dialog_manager")
    local manager = DialogManager:new { settings = settings }
    local shelf_downloads = 0
    manager.downloadShelf = function() shelf_downloads = shelf_downloads + 1 end
    local HardcoverMenu = require("hardcover/lib/ui/hardcover_menu")
    local menu = HardcoverMenu:new({
      settings = settings,
      enabled = true,
      dialog_manager = manager,
      sync_queue = { pendingCount = function() return 0 end, changeCount = function() return 0 end,
        hasPending = function() return false end },
      auth = { usingOAuth = function() return true end, needsReauth = function() return false end,
               statusText = function() return "Signed in" end },
    })
    manager.settings_items = function() return menu:getHomeSettingsItems() end

    local function tapButton(label)
      for _, node in ipairs(emu:screenNodes()) do
        if node.text == label then
          emu:tapExpecting(node.x + 5, node.y + 5)
          return
        end
      end
      error("no button '" .. label .. "' on screen:\n" .. emu:screenText())
    end

    local function tapRow(label)
      local screen = manager:showSettings()
      emu:pump()
      emu:screenNodes()
      local Device = require("device")
      local W, H = Device.screen:getWidth(), Device.screen:getHeight()
      local dimen
      for _ = 1, 10 do
        for _, t in ipairs(screen.taps or {}) do
          local d = t.tap and t.tap.dimen
          if t.shows:find(label, 1, true) and d and d.y >= 0 and d.y + d.h <= H - 80 then dimen = d end
        end
        if dimen then break end
        emu:tap(W - 10, H - 20) -- the scroll control's down triangle
        emu:pump()
        emu:screenNodes()
      end
      assert(dimen, "no row '" .. label .. "' on the settings screen")
      emu:tapExpecting(dimen.x + 5, dimen.y + 5)
      emu:pump()
      emu:screenNodes()
    end

    -- ---------------------------------------------------------------- stop it with the Stop button
    StatsImport.RATE = 2
    tapRow("Import reading history from KOReader")
    emu:expectText("Import the reading history of 2 books?")
    emu:expectText("1 book in KOReader's statistics is not linked")
    emu:shot("stats_import_confirm")
    tapButton("Import")
    emu:screenNodes()
    emu:expectText("Importing reading history...")
    emu:expectText("of 2 books")
    emu:shot("stats_import_progress")
    tapButton("Stop")
    os.execute("sleep 2.2")
    for _ = 1, 20 do emu:pump() end
    emu:screenNodes()
    emu:expectText("Stopped before the end")
    emu:closeAll()

    -- ---------------------------------------------------------------- start it again and let it finish
    StatsImport.RATE = 0
    tapRow("Import reading history from KOReader")
    tapButton("Import")
    for _ = 1, 300 do
      emu:pump()
      if emu:screenText():find("Imported the reading history", 1, true) then break end
    end
    emu:screenNodes()
    emu:shot("stats_import_done")
    emu:expectText("Imported the reading history of 2 books")
    assert(records[701] and records[702] and not records[703], "the wrong books were added")
    assert(calls[1] == "fetch", "it did not look before it wrote")
    for _, name in ipairs(calls) do assert(name ~= "add", "a book was added with a feed post") end
    local rd1 = records[701].user_book_reads[1]
    assert(rd1.progress_pages and rd1.progress_pages > 0 and not rd1.finished_at, "book 1: page " .. tostring(rd1.progress_pages))
    assert(rd1.started_at == os.date("%Y-%m-%d", start), "book 1 started " .. tostring(rd1.started_at))
    local rd2 = records[702].user_book_reads[1]
    assert(records[702].status_id == 3 and rd2.finished_at == os.date("%Y-%m-%d", start + 2 * DAY),
      "book 2 finished " .. tostring(rd2.finished_at))
    assert(#(entries[701] or {}) == 2, "book 1: " .. #(entries[701] or {}) .. " history entries")
    assert(#(entries[702] or {}) == 1, "book 2: " .. #(entries[702] or {}) .. " history entries")
    assert(shelf_downloads > 0, "the shelves were not refreshed")
    emu:closeAll()

    -- ---------------------------------------------------------------- once more: nothing to send
    local before = #calls
    tapRow("Import reading history from KOReader")
    tapButton("Import")
    for _ = 1, 300 do
      emu:pump()
      if emu:screenText():find("No new reading history", 1, true) then break end
    end
    emu:screenNodes()
    emu:expectText("No new reading history to import")
    emu:expectText("2 books were already up to date.")
    emu:expectText("Only history before the existing finish")
    for i = before + 1, #calls do assert(calls[i] == "fetch", "the second run sent " .. calls[i]) end
    emu:closeAll()

    -- Unconfirmed guesses can be reviewed or excluded before the import begins.
    settings:updateBookSetting(files[1], { guessed_book_id = 701 }, true)
    tapRow("Import reading history from KOReader")
    emu:expectText("Review guessed links before importing?")
    tapButton("Skip guesses")
    emu:pump()
    emu:screenNodes()
    emu:expectText("Import the reading history of 1 book?")
    emu:expectText("Skipped unconfirmed links")
    tapButton("Cancel")
    emu:closeAll()
    settings:updateBookSetting(files[1], { _delete = { "guessed_book_id" } }, true)

    -- An ordinary shelf change must not send the previously fetched visibility.
    records[701].status_id = 1
    Api.updateUserBookStatus = function(_, id, status, privacy)
      assert(id == records[701].id and status == 2 and privacy == nil)
      records[701].status_id = status
      return records[701]
    end
    tapRow("Import reading history from KOReader")
    tapButton("Import")
    for _i = 1, 300 do
      emu:pump()
      if emu:screenText():find("Imported the reading history", 1, true) then break end
    end
    assert(records[701].status_id == 2)
    emu:closeAll()

    -- A failed privacy lookup pauses before any insert. One choice covers both books.
    records, entries = {}, {}
    Api.me = function() return {} end
    for _, choice in ipairs({ "Stop import", "Skip affected books", "Continue as private" }) do
      tapRow("Import reading history from KOReader")
      tapButton("Import")
      for _i = 1, 300 do
        emu:pump()
        if emu:screenText():find("Continue as private", 1, true) then break end
      end
      emu:screenNodes()
      emu:expectText("Could not verify Hardcover privacy")
      assert(not next(records))
      tapButton(choice)
      local expected = choice == "Stop import" and "Import stopped"
        or choice == "Skip affected books" and "could not verify privacy settings"
        or "Imported the reading history of 2 books"
      for _i = 1, 300 do
        emu:pump()
        if emu:screenText():find(expected, 1, true) then break end
      end
      emu:screenNodes()
      emu:expectText(expected)
      emu:closeAll()
    end

    -- ---------------------------------------------------------------- the offer after linking
    settings:updateSetting(SETTING.STATS_IMPORT_OFFERED, false)
    menu:reportLinking("Linking finished\nLinked: 2")
    emu:pump()
    emu:screenNodes()
    emu:expectText("Import their reading history to Hardcover now?")
    emu:shot("stats_import_offer")
    tapButton("Not now")
    emu:pump()
    assert(settings:readSetting(SETTING.STATS_IMPORT_OFFERED) == true, "the offer would come again")
    menu:reportLinking("Linking finished\nLinked: 2")
    emu:pump()
    emu:screenNodes()
    assert(not emu:screenText():find("Import their reading history", 1, true), "the offer came twice")
    emu:closeAll()

    -- the settings file is shared with the other scenarios: leave no linked books behind
    for _, file in ipairs(files) do
      settings:updateBookSetting(file, { _delete = { "book_id", "edition_id", "pages", "title" } }, true)
    end
    settings:updateSetting(SETTING.STATS_IMPORT_CUTOFFS, {})
    for _, suffix in ipairs({ "", "-wal", "-shm", "-journal" }) do os.remove(path .. suffix) end
  end,
}

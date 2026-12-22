-- Reads KOReader's reading statistics: the Statistics plugin's statistics.sqlite3, opened read
-- only. Its `book` table names each book by `md5`, KOReader's partial checksum of the file (also in
-- the book's settings as partial_md5_checksum), and `page_stat_data` has one row per page visit:
-- page, total_pages (the page count at the time), start_time (UTC) and duration in seconds.
--
-- Only SQL lives here; stats_import.lua takes plain tables. Checked in the emulator against
-- KOReader's own SQLite library.

local KoreaderStats = {}
KoreaderStats.__index = KoreaderStats

function KoreaderStats.path()
  return require("datastorage"):getSettingsDir() .. "/statistics.sqlite3"
end

-- A reader, or nil when there is no statistics file or it cannot be opened. `sqlite` can be handed
-- in (the emulator does); otherwise KOReader's lua-ljsqlite3.
function KoreaderStats.open(path, sqlite)
  local ok, conn = pcall(function()
    local SQ3 = sqlite or require("lua-ljsqlite3/init")
    return SQ3.open(path or KoreaderStats.path(), "ro") -- read only: never creates the file
  end)
  if not ok or not conn then return nil end
  return setmetatable({ conn = conn }, KoreaderStats)
end

-- Every row of a statement, with integers made Lua numbers (lua-ljsqlite3 hands them back as
-- 64-bit cdata), or nil when it raised (a damaged file, or one from a KOReader too old for it).
local function rows(conn, sql, ...)
  local ok, out = pcall(function(...)
    local stmt = conn:prepare(sql)
    local list = {}
    local inner_ok, err = pcall(function(...)
      stmt:bind(...)
      local n = stmt:_ncol()
      local row = stmt:step()
      while row do
        local copy = {}
        for i = 1, n do
          local v = row[i]
          copy[i] = type(v) == "cdata" and tonumber(v) or v
        end
        list[#list + 1] = copy
        row = stmt:step()
      end
    end, ...)
    stmt:close()
    if not inner_ok then error(err) end
    return list
  end, ...)
  return ok and out or nil
end

-- md5 -> { ids, title }, or nil when the file cannot be read. A file has more than one record
-- when its title or authors were edited in KOReader.
function KoreaderStats:books()
  local list = rows(self.conn, "SELECT id, md5, title FROM book")
  if not list then return nil end
  local out = {}
  for _, row in ipairs(list) do
    local md5 = row[2]
    if md5 then
      out[md5] = out[md5] or { ids = {}, title = row[3] }
      table.insert(out[md5].ids, row[1])
    end
  end
  return out
end

-- The page visits of the given books: { page, total_pages, start_time, duration }.
function KoreaderStats:visits(ids)
  local out = {}
  for _, id in ipairs(ids or {}) do
    local list = rows(self.conn,
      "SELECT page, total_pages, start_time, duration FROM page_stat_data WHERE id_book = ?", id)
    if not list then return nil end
    for _, row in ipairs(list) do
      out[#out + 1] = { page = row[1], total_pages = row[2], start_time = row[3], duration = row[4] }
    end
  end
  return out
end

function KoreaderStats:close()
  if self.conn then pcall(self.conn.close, self.conn) end
  self.conn = nil
end

return KoreaderStats

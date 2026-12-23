-- Hardcover stores two-letter language codes. Prefer the file's language,
-- since a translation can initially be linked to the original edition.
local Languages = {}

local function code(value)
  if type(value) ~= "string" then return end
  local tag = value:lower():match("^%s*([a-z]+)")
  if tag and #tag == 2 then return tag end
end

function Languages.file(path, link, ui)
  local props = ui and ui.document and ui.document.file == path and ui.doc_props
  local language = code(props and props.language) or code(link.file_language)
  if language then return language end
  local ok, metadata = pcall(function()
    local docs = require("docsettings")
    if docs:hasSidecarFile(path) then return docs:open(path):readSetting("doc_props") end
  end)
  language = ok and code(metadata and metadata.language)
  if not language and type(path) == "string" and path:lower():match("%.epub$") then
    local book = require("hardcover/lib/bulk_link").readEpubMetadata(path)
    language = code(book and book.language)
  end
  return language or code(link.edition_language)
end

-- Older caches and full online picker results already cover every language.
function Languages.covers(saved, codes)
  if not (saved and saved.editions and #saved.editions > 0) then return false end
  if not saved.edition_languages then return true end
  for language in pairs(codes) do
    if not saved.edition_languages[language] then return false end
  end
  return next(codes) ~= nil
end

-- A direct language_id predicate avoids a relationship lookup for every edition.
local language_ids
function Languages.filter(api, codes)
  if not codes or not next(codes) then return "" end
  if not language_ids then
    local data = api:query("{ languages { id code2 } }")
    language_ids = {}
    for _, row in ipairs(data and data.languages or {}) do
      if row.code2 and tonumber(row.id) then language_ids[row.code2] = tonumber(row.id) end
    end
  end
  local ids, complete = {}, true
  for language in pairs(codes) do
    if language_ids[language] then
      ids[#ids + 1] = language_ids[language]
    else
      complete = false
    end
  end
  if complete then
    table.sort(ids)
    return ", language_id: {_in: [" .. table.concat(ids, ",") .. "]}"
  end
  -- Some servers limit the language directory. Fall back to the code predicate.
  local values = {}
  for language in pairs(codes or {}) do
    if type(language) == "string" and code(language) == language then values[#values + 1] = '"' .. language .. '"' end
  end
  if #values == 0 then return "" end
  table.sort(values)
  return ", language: {code2: {_in: [" .. table.concat(values, ",") .. "]}}"
end

return Languages

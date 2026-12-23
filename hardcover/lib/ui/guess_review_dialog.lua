-- Asks, one book at a time, whether a guessed link (made by "Link all books on this device" from a
-- title and author) is right. "Keep link" keeps the link and drops the guess mark; "Unlink" forgets the
-- link. "Decide later" (or backing out) leaves the guess as it is.

local _ = require("gettext")
local T = require("ffi/util").template
local UIManager = require("ui/uimanager")

local BulkLink = require("hardcover/lib/bulk_link")
local Picker = require("hardcover/lib/ui/picker")

local GuessReviewDialog = {}

local function comparison(window, width, height, pick, store)
  local HorizontalGroup = require("ui/widget/horizontalgroup")
  local VerticalGroup = require("ui/widget/verticalgroup")
  local Theme = require("hardcover/lib/ui/theme")
  local Clamp = require("hardcover/lib/ui/clamp")
  local CoverCells = require("hardcover/lib/ui/cover_cells")
  local Shelf = require("hardcover/lib/shelf")
  local detail = store and store:detail(pick.book_id, pick.edition_id)
  local summary = Shelf.detailSummary(detail)
  local preview = pick.preview or {}
  local ok, meta = pcall(BulkLink.readEpubMetadata, pick.file)
  meta = ok and meta or {}
  local gap = Theme.px(12)
  local col = math.floor((width - gap) / 2)
  local function label(text, size, lines, w, strong)
    local face, bold = Theme.mmdFace(strong and "strong" or "text", size)
    return (Clamp.text { text = text, face = face, bold = bold, lines = lines,
      alignment = "center", width = w or col, fgcolor = strong and Theme.BLACK or Theme.DARK_GREY })
  end
  local function pair(left, right)
    return HorizontalGroup:new { align = "top", left, Theme.hspan(gap), right }
  end
  local function author(name)
    return name and name ~= "" and name or _("Author unknown")
  end
  local heading = pair(label(_("On device"), 18, 1, col, true), label(_("Hardcover"), 18, 1, col, true))
  local info = VerticalGroup:new { align = "left",
    pair(label(meta.title or pick.name, 20, 2, col, true), label(pick.title or summary.title, 20, 2, col, true)),
    Theme.span(Theme.px(4)),
    pair(label(author(meta.author), 18, 2), label(author(summary.authors or preview.authors), 18, 2)),
    Theme.span(gap), label(T(_("File: %1"), pick.file:match("[^/]+$") or pick.name), 16, 2, width),
    Theme.span(Theme.px(18)), Theme.rule(width, true) }
  local h = math.min(Theme.px(168), math.floor(col * 1.3), height - heading:getSize().h - info:getSize().h - 2 * gap - 2 * Theme.line.hair)
  local group = VerticalGroup:new { align = "left", heading, Theme.span(gap) }
  local cells = CoverCells:new { window = window, loader = function() return require("hardcover/lib/ui/image_loader") end }
  local device_cover
  if h >= Theme.px(48) then
    local w = math.floor(h * 2 / 3)
    local device = cells:cell(nil, w, h)
    local loaded, bb = pcall(function()
      return require("apps/filemanager/filemanagerbookinfo"):getCoverImage(nil, pick.file)
    end)
    if loaded and bb then
      device_cover = bb
      cells:showPicture(device, bb, w, h)
    end
    local remote = cells:cell(summary.cover and summary.cover.url or preview.url, w, h)
    local inset = math.floor((col - device:getSize().w) / 2)
    group[#group + 1] = HorizontalGroup:new {
      Theme.hspan(inset), device, Theme.hspan(col + gap - device:getSize().w), remote }
    group[#group + 1] = Theme.span(gap)
    cells:finish()
  end
  group[#group + 1] = info
  return group, function()
    cells:release()
    if device_cover then device_cover:free() end
  end
end

-- opts: settings (HardcoverSettings), on_done(kept, undone) when the books run out.
function GuessReviewDialog.show(opts)
  local settings = opts.settings
  local kept, undone, skipped, skipped_count = 0, 0, {}, 0
  local total = #BulkLink.guessedBooks(settings:readSetting("books"))

  local function next_one()
    local pick
    for _i, guess in ipairs(BulkLink.guessedBooks(settings:readSetting("books"))) do
      if not skipped[guess.file] then
        pick = guess
        break
      end
    end
    if not pick then
      if opts.on_done then opts.on_done(kept, undone) end
      return
    end

    local picker
    local function answer(config, counter)
      return function()
        UIManager:close(picker)
        settings:updateBookSetting(pick.file, config, true)
        if counter == "kept" then
          kept = kept + 1
          -- rating writes skipped the file while its link was only guessed
          settings:restoreBookRatingOnConfirm(pick.file, pick.book_id)
        else
          undone = undone + 1
        end
        next_one()
      end
    end
    picker = Picker.new {
      title = total == 1 and _("Same book?") or
        T(_("Same book?  %1 of %2"), tostring(kept + undone + skipped_count + 1), tostring(total)),
      preview = function(window, width, height)
        return comparison(window, width, height, pick, opts.book_store)
      end,
      rows = {
        { text = _("Keep link"), callback = answer(BulkLink.confirmGuessConfig(), "kept") },
        { text = _("Unlink"), callback = answer(BulkLink.undoGuessConfig(), "undone") },
        {
          text = _("Decide later"),
          callback = function()
            UIManager:close(picker)
            skipped[pick.file] = true
            skipped_count = skipped_count + 1
            next_one()
          end,
        },
      },
      close_callback = function()
        skipped[pick.file] = true
        skipped_count = skipped_count + 1
        next_one()
      end,
    }
    UIManager:show(picker)
  end

  next_one()
end

return GuessReviewDialog

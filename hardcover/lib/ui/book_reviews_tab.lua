-- Community summary and a spoiler-safe preview. The full reviews screen owns paging and reveals.
local _ = require("gettext")
local T = require("ffi/util").template
local Center = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local Horizontal = require("ui/widget/horizontalgroup")
local Vertical = require("ui/widget/verticalgroup")
local UIManager = require("ui/uimanager")
local Theme = require("hardcover/lib/ui/theme")
local Draw = require("hardcover/lib/ui/components/draw")
local Button = require("hardcover/lib/ui/components/button")
local Clamp = require("hardcover/lib/ui/clamp")
local Reviews = require("hardcover/lib/reviews")
local Community = require("hardcover/lib/community")
local TextScreen = require("hardcover/lib/ui/text_screen")
local px = Theme.px
local Tab = {}

local function text(label, size, strong, width)
  return Theme.mmdText(label, strong and "strong" or "text", size, { width = width, secondary = not strong })
end

local function ends(width, left, right)
  return Horizontal:new { align = "center", left,
    Theme.hspan(math.max(0, width - left:getSize().w - right:getSize().w)), right }
end

local function stars(value)
  local group = Horizontal:new { align = "center" }
  for i = 1, 5 do
    local icon = value >= i and "star-filled" or (value >= i - 0.5 and "star-half" or "star")
    table.insert(group, Theme.icon(icon, px(19)))
  end
  return group
end

local function summary(dialog, book, width)
  local dist = Community.distribution(book)
  local count = tonumber(book.ratings_count) or (dist and dist.total) or 0
  local average = tonumber(book.rating) or (dist and dist.average)
  local score_w = dist and math.min(px(155), math.floor(width * 0.4)) or width
  local score = Vertical:new { align = "center" }
  if average and average > 0 then
    dialog.reviews_average = text(string.format("%.1f", average), 43, true)
    table.insert(score, dialog.reviews_average)
    table.insert(score, stars(average))
    table.insert(score, Theme.span("xs"))
  end
  dialog.reviews_counts = text(count == 1 and _("1 rating") or T(_("%1 ratings"), count), 17, false, score_w)
  table.insert(score, dialog.reviews_counts)
  score = Center:new { dimen = Geom:new { w = score_w, h = math.max(score:getSize().h, dist and px(120) or 0) }, score }
  if not dist then return score end

  -- Group half stars with the next whole star. The full screen retains all ten buckets.
  local chart = Vertical:new { align = "left" }
  local probe = text(dist.total, 15)
  local count_w = probe:getSize().w
  probe:free()
  local track = math.max(1, width - score_w - px(30) - 3 * Theme.space.s - count_w)
  for i = 5, 1, -1 do
    local n = dist.counts[2 * i] + dist.counts[2 * i - 1]
    local bar = Draw.drawn(track, px(14), function(bb, x, y, w, h)
      bb:paintRect(x, y, w, h, Theme.TRACK)
      if n > 0 then bb:paintRect(x, y, math.max(1, math.floor(w * n / dist.total)), h, Theme.BLACK) end
    end)
    table.insert(chart, Horizontal:new { align = "center",
      Center:new { dimen = Geom:new { w = px(16), h = px(24) }, text(i, 15, true) },
      Theme.icon("star-filled", px(14)), Theme.hspan("s"), bar, Theme.hspan("s"), text(n, 15) })
  end
  return Horizontal:new { align = "center", score, Theme.hspan("s"), chart }
end

local function appendPreview(dialog, block, review, width, viewport)
  local by = Horizontal:new { align = "center" }
  if review.rating_value then
    table.insert(by, stars(review.rating_value))
    table.insert(by, Theme.hspan("s"))
  end
  local date = review.date and text(" · " .. review.date, 16)
  local room = width - (review.rating_value and (5 * px(19) + Theme.space.s) or 0) - (date and date:getSize().w or 0)
  table.insert(by, text(review.reviewer, 17, true, math.max(0, room)))
  if date then table.insert(by, date) end
  table.insert(block, by)
  table.insert(block, Theme.span("s"))
  local excerpt = Clamp.text { text = review.excerpt or review.text, face = Theme.face("body"), width = width, lines = 5 }
  table.insert(block, excerpt)
  local link = Horizontal:new { align = "center", text(_("Read full review"), 17, true),
    Theme.hspan("s"), Draw.chevron("right") }
  local row = ends(width, link, text(review.likes or "", 16, false, math.max(0, width - link:getSize().w)))
  dialog.full_review = Theme.touchable(row, width, function()
    UIManager:show(TextScreen:new { title = _("Review"), heading = Reviews.headline(review), text = review.text }, "full")
  end, viewport)
  table.insert(block, dialog.full_review)
end

function Tab.build(dialog, width, viewport, book)
  local block = Vertical:new { align = "left", Theme.span("s"), summary(dialog, book, width), Theme.span("m") }
  local detail = dialog.detail or {}
  if dialog.on_review then
    local has_review = type(detail.user_review) == "string" and detail.user_review ~= ""
    dialog.review_button = Button.new {
      label = has_review and _("Edit your review") or _("Write your review"),
      w = width, h = Theme.TOUCH_MIN, viewport = viewport, callback = function() dialog.on_review(dialog) end,
    }
    table.insert(block, dialog.review_button)
    table.insert(block, Theme.span("m"))
  end
  local review
  for _, row in ipairs(dialog.preview_rows or {}) do
    local mine = row.id and tostring(row.id) == tostring(detail.review_id or detail.user_book_id)
    if not mine and not row.has_spoilers and row.text and row.text ~= "" and row.text ~= detail.user_review then
      review = row
      break
    end
  end
  local n = tonumber(book.reviews_count) or 0
  local all = n == 1 and _("1 review") or (n > 1 and T(_("All %1 reviews"), n) or _("All reviews"))
  local right = Horizontal:new { align = "center", text(all, 17, true, math.floor(width * 0.5)),
    Theme.hspan("s"), Draw.chevron("right") }
  local left = text(review and _("Top review") or _("Community"), 21, true, width - right:getSize().w - Theme.space.s)
  dialog.reviews_heading = Theme.touchable(ends(width, left, right), width, function()
    if dialog.on_reviews then dialog.on_reviews(dialog) end
  end, viewport)
  dialog.reviews_heading.text = _("Reviews")
  if not dialog.on_reviews then dialog.reviews_heading.ges_events = {} end
  table.insert(block, Theme.dottedRule(width))
  table.insert(block, dialog.reviews_heading)
  if review then
    appendPreview(dialog, block, review, width, viewport)
  elseif dialog.preview_loading then
    table.insert(block, text(_("Loading reviews…"), 17))
  elseif n == 0 and (not dialog.preview_rows or #dialog.preview_rows == 0) then
    table.insert(block, text(_("No reviews yet"), 17))
  end
  dialog.reviews_section = block
  return block
end

return Tab

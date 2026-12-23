-- "More in this series": a strip of covers you page through.
--
-- Horizontal swipes and the heading arrows page through three covers at a time.
-- The current book has a heavier frame. Tapping another book opens its details.
--
-- Turning a page swaps the strip's contents in place and never rebuilds the
-- screen around it, so the page the reader is on does not jump back to the top.
-- That only works if every page is exactly the same size, so every piece of text
-- here has a fixed height and short pages are padded.
--
-- It lives inside a scrolling page, so every tappable part is limited to what the
-- scroll area is showing (see viewport.lua).

local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local _ = require("gettext")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local CoverBox = require("hardcover/lib/ui/cover_box")
local TapRow = require("hardcover/lib/ui/tap_row")
local Theme = require("hardcover/lib/ui/theme")
local Viewport = require("hardcover/lib/ui/viewport")


local SeriesCarousel = {}
SeriesCarousel.__index = SeriesCarousel

--
-- opts:
--   card          Shelf.seriesCard's result
--   width         the width available
--   viewport      function returning the visible rectangle of the scroll area
--   on_open       function(book_id), called when a cover is tapped
--   image_loader  something with loadImages(urls, callback) -> batch, halt
--   on_change     function(get_dimen, picture), called after the strip changes, to repaint;
--                 get_dimen returns the painted box that changed (a cover, or the
--                 whole strip when a page was turned), so only that need be refreshed.
--                 picture is true when that box now shows a cover, so it is drawn dithered
--
function SeriesCarousel:new(opts)
  local o = setmetatable(opts, self)
  o.generation = 0
  o.boxes = {}
  o:build()
  o:render()
  return o
end

function SeriesCarousel:build()
  local width = self.width
  local items = self.card.items

  self.arrow_width = Theme.TOUCH_MIN
  self.per_page = 3
  if self.card.loading then
    -- empty covers where the books will be: as many as the strip shows at once (the
    -- dialog's own card is left as it is)
    items = {}
    for i = 1, self.per_page do items[i] = { number = " ", title = " " } end
    self.card = setmetatable({ items = items }, { __index = self.card })
  end
  self.item_width = math.floor(width / self.per_page)
  self.cover_width = math.floor(self.item_width * 0.67)
  self.cover_height = math.floor(self.cover_width * 1.5)
  self.text_width = self.item_width - 8

  self.number_face = Theme.face("small")
  self.status_face = Theme.face(14)

  -- measure one item so the arrows and the padding can match it
  local sample = self:buildItem(items[1])
  self.item_height = sample:getSize().h
  self:releaseBoxes()

  self.paged = #items > self.per_page
  if self.paged then
    local icon = math.floor(self.arrow_width * 0.85)
    self.prev = Button:new {
      icon = "chevron.left",
      icon_width = icon,
      icon_height = icon,
      width = self.arrow_width,
      bordersize = 0,
      margin = 0,
      padding = 0,
      callback = function() self:turn(-1) end,
    }
    self.next = Button:new {
      icon = "chevron.right",
      icon_width = icon,
      icon_height = icon,
      width = self.arrow_width,
      bordersize = 0,
      margin = 0,
      padding = 0,
      callback = function() self:turn(1) end,
    }
    Viewport.limitButton(self.prev, self.viewport)
    Viewport.limitButton(self.next, self.viewport)
  end

  self.holder = FrameContainer:new {
    bordersize = 0,
    padding = 0,
    margin = 0,
    HorizontalGroup:new {},
  }
  -- a swipe along the strip turns its page, like the arrows. Only where the strip is
  -- showing (see viewport.lua), and only for a strip with more than one page.
  self.swipe_area = InputContainer:new { self.holder }
  if self.paged then
    local holder = self.holder
    self.swipe_area.ges_events = {
      CarouselSwipe = {
        GestureRange:new {
          ges = "swipe",
          range = Viewport.range(function() return holder.dimen end, self.viewport),
        },
      },
    }
    self.swipe_area.onCarouselSwipe = function(_, _, ges)
      local direction = ges and ges.direction
      if direction == "west" then
        self:swipe(1)
      elseif direction == "east" then
        self:swipe(-1)
      else
        return false -- a swipe up or down is the page's to scroll
      end
      return true
    end
  end

  -- Reserve the same header height for a loading strip and its replacement.
  self.widget = VerticalGroup:new { align = "left" }
  local controls = HorizontalGroup:new { align = "center" }
  self.pages = math.ceil(#items / self.per_page)
  if self.paged then
    local probe = Theme.mmdText(self.pages .. " / " .. self.pages, "strong", 16)
    self.counter = CenterContainer:new {
      dimen = Geom:new { w = probe:getSize().w + Theme.space.s, h = Theme.TOUCH_MIN }, probe,
    }
    table.insert(controls, self.prev)
    table.insert(controls, self.counter)
    table.insert(controls, self.next)
  end
  local room = width - controls:getSize().w - Theme.space.s
  local name = self.card.title_first and _("Similar books") or self.card.title
  local title = VerticalGroup:new { align = "left", Theme.mmdText(name, "strong", 20, { width = room }) }
  if self.card.subtitle then
    table.insert(title, Theme.mmdText(self.card.subtitle, "text", 13, { width = room, secondary = true }))
  end
  local header = HorizontalGroup:new { align = "center", title,
    Theme.hspan(math.max(0, width - title:getSize().w - controls:getSize().w)), controls }
  table.insert(self.widget, CenterContainer:new {
    dimen = Geom:new { w = width, h = Theme.TOUCH_MIN }, header,
  })
  table.insert(self.widget, Theme.span("xs"))
  table.insert(self.widget, self.swipe_area)
end

-- One cover with its number, title and status, as a cell of fixed size.
function SeriesCarousel:buildItem(item)
  local thick, thin = Theme.px(6), Theme.line.hair
  -- Grow the picture inside thin borders so all the frames share a baseline.
  local extra = item.current and 0 or 2 * (thick - thin)
  local box = CoverBox:new {
    width = self.cover_width + extra,
    height = self.cover_height + extra,
    border = item.current and thick or thin,
    padding = 0,
  }
  self.boxes[#self.boxes + 1] = { box = box, url = item.cover and item.cover.url }

  local group = VerticalGroup:new { align = "center" }
  table.insert(group, box:widget())
  table.insert(group, VerticalSpan:new { width = 4 })
  local number = TextWidget:new {
    text = item.number,
    face = self.card.title_first and self.status_face or self.number_face,
    bold = not self.card.title_first,
    max_width = self.text_width,
  }
  local title = Theme.mmdText(item.title, "strong", 15, { width = self.text_width })
  -- a series strip puts the book's number first, then its title; a strip of other
  -- books (card.title_first) puts the bold title first, then the line under it (the author)
  if self.card.title_first then
    table.insert(group, title)
    table.insert(group, number)
  else
    table.insert(group, number)
    table.insert(group, title)
  end
  -- a space, not nothing, so a book with no status takes the same room
  table.insert(group, TextWidget:new {
    text = item.current and _("This book") or item.status or " ",
    face = self.status_face,
    max_width = self.text_width,
  })

  local cell = CenterContainer:new {
    dimen = Geom:new { w = self.item_width, h = self.item_height or group:getSize().h },
    group,
  }

  -- the book on screen, and the empty covers of a strip still loading, are not tappable
  if item.current or self.card.loading then
    return cell
  end

  return TapRow:new {
    viewport = self.viewport,
    callback = function()
      if self.on_open then self.on_open(item.book_id) end
    end,
    cell,
  }
end

-- Lay out the current page of the strip, in place.
function SeriesCarousel:render()
  self:releaseBoxes()

  local items = self.card.items
  -- A short final page leaves room to centre the current volume by overlapping
  -- one cover at the first page break. Keep the same boundaries in both directions.
  local current = self.card.current_index or 1
  local shift = current > 1 and current % self.per_page == 1 and #items % self.per_page ~= 0 and 1 or 0
  local page = math.floor(((self.first or current) - 1 + shift) / self.per_page) + 1
  self.page = math.max(1, math.min(self.pages, page))
  self.first = math.max(1, (self.page - 1) * self.per_page + 1 - shift)
  self.last = math.min(#items, self.first + self.per_page - 1)
  if self.counter then
    self.counter[1]:free()
    self.counter[1] = Theme.mmdText(self.page .. " / " .. self.pages, "strong", 16)
  end

  local row = HorizontalGroup:new { align = "center" }
  -- the tappable covers on this page, in order (the book on screen is not one)
  self.targets = {}
  for i = self.first, self.last do
    local cell = self:buildItem(items[i])
    if not items[i].current and not self.card.loading then self.targets[#self.targets + 1] = cell end
    table.insert(row, cell)
  end
  -- a short page is padded so the strip is always the same width
  for _ = self.last - self.first + 2, self.per_page do
    table.insert(row, HorizontalSpan:new { width = self.item_width })
  end
  self.holder[1] = row

  if self.paged then
    if self.page > 1 then self.prev:enable() else self.prev:disable() end
    if self.page < self.pages then self.next:enable() else self.next:disable() end
  end

  self:loadCovers()
end

-- Turn the page: -1 for earlier books, 1 for later ones.
function SeriesCarousel:turn(direction)
  self.first = (self.page - 1 + direction) * self.per_page + 1
  self:render()
  if self.on_change then
    self.on_change(function()
      local d = self.holder.dimen
      if not (d and d.y) then return end
      local h = self.widget:getSize().h
      return { x = d.x, y = d.y + d.h - h, w = self.width, h = h }
    end)
  end
end

-- A swipe: the same as the arrow, except that at either end there is nothing to turn to
-- (and so nothing to redraw).
function SeriesCarousel:swipe(direction)
  if direction > 0 and self.last >= #self.card.items then return end
  if direction < 0 and self.first <= 1 then return end
  self:turn(direction)
end

-- Ask for the covers on this page, in one batch.
function SeriesCarousel:loadCovers()
  if not self.image_loader then return end

  local urls, boxes_by_url = {}, {}
  for _, entry in ipairs(self.boxes) do
    if entry.url then
      if not boxes_by_url[entry.url] then
        boxes_by_url[entry.url] = {}
        urls[#urls + 1] = entry.url
      end
      table.insert(boxes_by_url[entry.url], entry.box)
    end
  end
  if #urls == 0 then return end

  local generation = self.generation
  local _, halt = self.image_loader:loadImages(urls, function(url, content)
    -- the page was turned (or the screen closed) while this was on its way
    if generation ~= self.generation then return end
    for _, box in ipairs(boxes_by_url[url] or {}) do
      if box:setImage(content) and self.on_change then
        self.on_change(function() return box.frame.dimen end, true)
      end
    end
  end)
  self.halt = halt
end

-- Stop fetching and give back the pictures on the current page.
function SeriesCarousel:releaseBoxes()
  self.generation = self.generation + 1
  if self.halt then
    self.halt()
    self.halt = nil
  end
  for _, entry in ipairs(self.boxes) do
    entry.box:release()
  end
  self.boxes = {}
end

-- For the owner to call when it goes away.
function SeriesCarousel:release()
  self:releaseBoxes()
end

return SeriesCarousel

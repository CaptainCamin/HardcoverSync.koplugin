-- Loading, error, info and retry surfaces shared by every Hardcover screen.
--
-- This module exists because the plugin had no shared way to say any of those
-- things, and each screen improvised its own -- which is how four code paths
-- ended up showing an error before the screen it belonged to, and how a failed
-- rating save could be reported by calling a misspelled field and raising.
--
-- The rule it encodes: whatever the user tapped puts something on screen BEFORE
-- any network result exists. Callers show their dialog, then call loading(),
-- then fill the dialog in from the callback.
--
-- Adapted from ZlibraryKO/zlibrary.koplugin -- zlibrary/ui.lua showLoadingMessage,
-- showErrorMessage, closeMessage and showRetryErrorDialog, and
-- zlibrary/dialog_manager.lua showErrorMessage's icon and self-closing widgets.

local UIManager = require("ui/uimanager")
local _ = require("gettext")

local SD = {}

-- A loading indicator: a small box in the middle of the screen with one line, drawn by the plugin
-- (an Overlay, so it is dismissed with SD.close or message:close() like any other).
function SD.loading(text)
  return require("hardcover/lib/ui/components/loading").show(text)
end

-- Close a message this module returned.
--
-- Prefers the widget's own close(); UIManager:close is the fallback for
-- anything without one. The "full" setDirty afterwards is not decoration: after
-- the panel has been covered by a message. (No forced full-panel flash here: it
-- would black out the screen on every "Loading..." that closes.)
function SD.close(message)
  if not message then return end
  if type(message.close) == "function" then
    message:close()
  else
    UIManager:close(message)
  end
end

-- A failure the user must notice. A snackbar (MMD): a short line along the bottom edge after
-- something the reader did, that goes away on its own.
function SD.error(text, timeout)
  require("hardcover/lib/ui/components/snackbar").show { message = text, timeout = timeout or 4 }
end

-- Something that worked, or a neutral notice. Same snackbar, a little shorter.
function SD.info(text, timeout)
  require("hardcover/lib/ui/components/snackbar").show { message = text, timeout = timeout or 2 }
end

-- A yes/no question, as an MMD dialog: a title that says what it is about, one short text, the
-- answer filled on top and the other button outlined under it. A dialog with one button is an
-- acknowledgement, and its button is outlined.
--
-- options { title, text, ok_text, ok_callback, cancel_text, cancel_callback }. With no cancel_text
-- the dialog has one button, for a notice that only needs acknowledging. Both callbacks run after the
-- dialog has closed, so the caller never closes it.
function SD.confirm(options)
  options = options or {}
  local buttons = {}
  if options.cancel_text ~= false then
    buttons[#buttons + 1] = { label = options.cancel_text or _("Cancel"), callback = options.cancel_callback }
  end
  buttons[#buttons + 1] = { label = options.ok_text or _("OK"), primary = #buttons > 0, callback = options.ok_callback }
  local title, text = options.title, options.text
  if not title then
    if text and #text <= 60 and not text:find("\n") then
      title, text = text, nil -- "Sign out of Hardcover?" says it all
    else
      title = options.ok_text or _("Are you sure?")
    end
  end
  return require("hardcover/lib/ui/components/dialog").show {
    title = title,
    text = text,
    buttons = buttons,
    on_dismiss = options.cancel_callback,
  }
end

-- Removing a book deletes its library record (status, rating, review and reads), but Hardcover
-- keeps the book's journal entries, with their privacy as it was; the review record may hold the
-- review text (docs/hardcover-journal-api.md). Every entry point asks with the same words that
-- say so, and never depends on the optional status-change confirmation.
function SD.confirmBookRemoval(title, ok_callback)
  if type(title) ~= "string" or title == "" then title = _("This book") end
  return SD.confirm {
    text = string.format(_("Remove \"%s\" from your library? Its status, rating and review are deleted. Its journal entries stay on Hardcover: notes, quotes, reading history and the review record, which may keep the review text. Public entries stay public."), title),
    ok_text = _("Remove"),
    ok_callback = ok_callback,
  }
end

-- The result of something that ran for a while and must be read: its first line is the title, the
-- rest the text, and one outlined button closes it. For feedback on a tap, use SD.info.
function SD.report(text)
  local title, rest = tostring(text):match("^([^\n]*)\n*(.*)$")
  SD.confirm { title = title, text = rest ~= "" and rest or nil, ok_text = _("Close"), cancel_text = false }
end

-- Offer to try a failed operation again.
--
-- The frame is deliberately impersonal -- "Could not complete X" -- with the
-- operation name as the object rather than the subject. Naming it as the subject
-- means the verb has to agree with it in every language, and these names are a
-- mix of singular and plural, so ten of z-library's fourteen locales produced
-- "Kommentare ist fehlgeschlagen" before the frame was rewritten this way.
--
-- The underlying error text is included rather than replaced: a caller that
-- collapses every failure into one sentence cannot tell a DNS failure from a
-- dropped connection, and the user cannot either. Nothing here claims the failure
-- was temporary, because for a walled server or a wrong host it is not, and
-- "temporary" invites a retry that cannot work.
local function hasText(value)
  return type(value) == "string" and value:find("%S")
end

local function describeStatus(status)
  if status == 401 then
    return _("Hardcover rejected your sign-in. If retrying fails, sign in again.")
  elseif status == 403 then
    return _("Hardcover denied access. Check your account permissions.")
  elseif status == 404 then
    return _("Hardcover could not find the requested item.")
  elseif status == 408 or status == 504 then
    return _("The request to Hardcover timed out. Try again later.")
  elseif status == 429 then
    return _("Hardcover received too many requests. Wait before retrying.")
  elseif status >= 500 then
    return string.format(_("Hardcover had a server error (HTTP %d). Try again later."), status)
  elseif status >= 400 then
    return string.format(_("Hardcover rejected the request (HTTP %d)."), status)
  end
  return _("Hardcover sent a response the app could not read.")
end

function SD.describe(err)
  if hasText(err) then return err end
  if type(err) == "table" then
    if hasText(err.message) then return err.message end
    -- GraphQL can report a specific failure even with HTTP 200.
    if type(err.errors) == "table" then
      for _, entry in ipairs(err.errors) do
        if type(entry) == "table" then entry = entry.message end
        if hasText(entry) then return entry end
      end
    end
    local status = tonumber(err.status)
    if status and status >= 100 and status < 600 then
      local delay = tonumber(err.retry_after)
      if (status == 429 or status == 503) and delay and delay > 0 then
        local problem = status == 429 and _("Hardcover received too many requests.")
          or _("Hardcover is unavailable.")
        if delay == 1 then return string.format(_("%s Try again in one second."), problem) end
        return string.format(_("%s Try again in %s seconds."), problem, tostring(delay))
      end
      return describeStatus(status)
    end
  end
  return _("No response from Hardcover. Check your internet connection and try again.")
end

function SD.retry(err, operation_name, retry_callback, cancel_callback)
  return SD.confirm{
    title = _("Hardcover request failed"),
    text = string.format(
      _("Could not complete \"%s\".\n\n%s"),
      tostring(operation_name), SD.describe(err)),
    ok_text = _("Retry"),
    cancel_text = _("Cancel"),
    ok_callback = retry_callback,
    cancel_callback = cancel_callback,
  }
end

return SD

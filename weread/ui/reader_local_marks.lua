-- Manage annotations attached to the open file in KOReader's own sidecar.
local ButtonDialog = require("ui/widget/buttondialog")
local UI = require("ui/uimanager")
local _ = require("weread.lib.plugin_util").tr
local M = {}

function M.cancel(host)
    local dialog = host._reader_local_marks
    if dialog then
        host._reader_local_marks = nil
        UI:close(dialog)
    end
end

-- Creating a quick-menu button must not enumerate the document's annotations.
function M.action(host, reader, is_current)
    local bookmark = reader.bookmark
    if not bookmark or type(bookmark.onShowBookmark) ~= "function" then return end
    return function()
        local function current()
            return not host._weread_suspended and host.ui == reader and reader.bookmark == bookmark and is_current()
        end
        if not current() or UI:getTopmostVisibleWidget() ~= reader then return end
        M.cancel(host)
        local dialog
        local function choose(action)
            return function()
                if host._reader_local_marks ~= dialog or UI:getTopmostVisibleWidget() ~= dialog then return end
                M.cancel(host)
                if action and current() and UI:getTopmostVisibleWidget() == reader then action() end
            end
        end
        local buttons = {}
        if type(bookmark.getCurrentPageNumber) == "function" and type(bookmark.isPageBookmarked) == "function"
            and type(bookmark.onToggleBookmark) == "function" then
            -- For reflowable files KOReader returns an XPointer, for PDFs a page number.
            local page = bookmark:getCurrentPageNumber()
            if page then
                local marked = bookmark:isPageBookmarked(page)
                buttons[#buttons + 1] = {{ id = "local_page_bookmark",
                    text = marked and _("Remove local bookmark from this page") or _("Bookmark this page on device"),
                    callback = choose(function()
                        if bookmark:getCurrentPageNumber() == page and bookmark:isPageBookmarked(page) == marked then
                            bookmark:onToggleBookmark()
                        end
                    end),
                }}
            end
        end
        buttons[#buttons + 1] = {{ id = "local_marks_list", text = _("Show bookmarks and notes for this file"),
            callback = choose(function() bookmark:onShowBookmark() end) }}
        if type(bookmark.onSearchBookmark) == "function" then
            buttons[#buttons + 1] = {{ id = "local_marks_search", text = _("Search bookmarks and notes in this file"),
                callback = choose(function() bookmark:onSearchBookmark() end) }}
        end
        if type(host.showLocalNotesExport) == "function" then
            buttons[#buttons + 1] = {{ id = "local_marks_export", text = _("Export local notes"),
                callback = choose(function() host:showLocalNotesExport() end) }}
        end
        buttons[#buttons + 1] = {{ text = _("Cancel"), callback = choose() }}
        dialog = ButtonDialog:new{ title = _("Local bookmarks and notes"), buttons = buttons }
        local on_close = dialog.onCloseWidget
        dialog.onCloseWidget = function(widget, ...)
            if host._reader_local_marks == widget then host._reader_local_marks = nil end
            if on_close then return on_close(widget, ...) end
        end
        host._reader_local_marks = dialog
        UI:show(dialog)
    end
end

return M

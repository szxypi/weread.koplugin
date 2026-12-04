package.path = "./?.lua;" .. package.path
local reader = {}
local stack = {reader}
local UI = {}
function UI:getTopmostVisibleWidget() return stack[#stack] end
function UI:close(widget)
    for i = #stack, 2, -1 do
        if stack[i] == widget then table.remove(stack, i); break end
    end
    if widget.onCloseWidget then widget:onCloseWidget() end
end
function UI:show(widget) stack[#stack + 1] = widget end
package.loaded["ui/uimanager"] = UI
package.loaded["ui/widget/buttondialog"] = { new = function(_, opts) return opts end }
package.loaded["weread.lib.plugin_util"] = { tr = function(text) return text end }
local Marks = require("weread.ui.reader_local_marks")
local valid, page, marked = true, "original-page", false
local opens, edits, probes, exports = 0, 0, 0, 0
local searches = 0
local host = {ui = reader, showLocalNotesExport = function() exports = exports + 1 end}
local current = function() return valid end
assert(not Marks.action(host, reader, current))
local bookmark = {
    getCurrentPageNumber = function() return page end,
    isPageBookmarked = function(_, at) assert(page == at); probes = probes + 1; return marked end,
    onToggleBookmark = function() assert(UI:getTopmostVisibleWidget() == reader); edits = edits + 1; marked = not marked end,
    onSearchBookmark = function() assert(UI:getTopmostVisibleWidget() == reader); searches = searches + 1 end,
    onShowBookmark = function() assert(UI:getTopmostVisibleWidget() == reader); opens = opens + 1 end,
}
reader.bookmark = bookmark
local action = Marks.action(host, reader, current)
assert(type(action) == "function" and probes == 0, "quick menu inspected annotations before opening the local panel")

local function button(id)
    local dialog = assert(host._reader_local_marks)
    assert(UI:getTopmostVisibleWidget() == dialog)
    for _, row in ipairs(dialog.buttons) do
        if row[1].id == id then return row[1] end
    end
end
action()
local add = button("local_page_bookmark")
assert(add.text == "Bookmark this page on device")
add.callback()
add.callback()
assert(edits == 1 and marked and UI:getTopmostVisibleWidget() == reader)
action()
local remove = button("local_page_bookmark")
assert(remove.text == "Remove local bookmark from this page")
remove.callback()
assert(edits == 2 and not marked)
action()
button("local_marks_list").callback()
action()
local search = assert(button("local_marks_search"))
assert(searches == 0 and search.text == "Search bookmarks and notes in this file")
search.callback()
search.callback()
assert(searches == 1)
action()
search = button("local_marks_search")
valid = false
search.callback()
assert(searches == 1)
valid = true
action()
button("local_marks_export").callback()
assert(opens == 1 and exports == 1)

action()
local stale = button("local_page_bookmark")
page = "next-page"
stale.callback()
assert(not marked and edits == 2, "another page acquired a bookmark")
action()
stale = button("local_page_bookmark")
marked = true
stale.callback()
assert(marked and edits == 2, "an existing bookmark got removed by an old add action")
action()
stale = button("local_marks_list")
local over = {}
UI:show(over)
stale.callback()
assert(UI:getTopmostVisibleWidget() == over and opens == 1)
UI:close(over)
host._weread_suspended = true
stale.callback()
assert(opens == 1 and not host._reader_local_marks)
action()
assert(UI:getTopmostVisibleWidget() == reader)
host._weread_suspended = false
action()
stale = button("local_marks_export")
valid = false
stale.callback()
assert(exports == 1 and not host._reader_local_marks)
valid = true
action()
stale = button("local_page_bookmark")
reader.bookmark = {}
stale.callback()
assert(edits == 2)
reader.bookmark = bookmark
action()
stale = button("local_marks_list")
Marks.cancel(host)
stale.callback()
assert(opens == 1 and UI:getTopmostVisibleWidget() == reader)
bookmark.onToggleBookmark = nil
bookmark.onSearchBookmark = nil
action()
assert(not button("local_marks_search"))
assert(not button("local_page_bookmark"))
button("local_marks_list").callback()
assert(opens == 2)
print("PASS local reader bookmark and note actions")

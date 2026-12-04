package.path='./?.lua;'..package.path
local account = 'a'
local UI = {}
function UI:show() end
function UI:close(widget) if widget.onCloseWidget then widget:onCloseWidget() end end
package.preload['ui/uimanager'] = function() return UI end
package.preload['ui/widget/confirmbox'] = function() return { new = function(_, value) return value end } end
package.preload['weread.lib.plugin_util'] = function() return { tr = function(text) return text end } end
local Popup = require('weread.ui.shelf_popup')
local History = require('weread.lib.downloaded_query_history')
local Screen = require('weread.ui.downloaded_query_history')
local records = {}
local db = {
    accountKey = function() return account end,
    getProfileState = function() return records[account] end,
    compareProfileState = function(_, key, original, after)
        assert(key == History.KEY)
        if records[account] ~= original then return false end
        records[account] = after
        return true
    end,
}
local suspended = false
local host = { library_db = db }
function host:showList(_, rows)
    return { item_table = rows, page = 1, getPageNumber = function(_, index) return math.ceil(index/2) end }
end
function host:showInfo(message) self.info = message end
local input, selected = {}, nil
local function current() return account == 'a' and not suspended end
local function open()
    Screen.open(host, 'a', input, current, function(term, mode) selected = { term, mode } end, false)
    return input._shelf_popup
end
assert(not open() and host.info == 'No recent searches yet.')
assert(History.record(db, account, 'Same', true) and History.record(db, account, 'Lower', false))
local menu = assert(open())
local second = menu.item_table[2]
assert(second.text == 'Same' and second.mandatory == 'Ignore English case')
menu.page = 2
second.callback()
assert(not selected)
menu.page = 1
second.callback()
assert(selected[1] == 'Same' and selected[2])
selected = nil
menu = assert(open())
local first = menu.item_table[1]
menu:onMenuHold(first)
assert(menu._shelf_popup).cancel_callback()
assert(not menu._shelf_popup and #History.read(db, account) == 2)
menu:onMenuHold(first)
local dialog = assert(menu._shelf_popup)
account = 'b'
dialog.ok_callback()
first.callback()
assert(not selected and not records.b)
account = 'a'
assert(#History.read(db, account) == 2)
Popup.close(input)
menu = assert(open())
menu:onMenuHold(menu.item_table[1])
dialog = assert(menu._shelf_popup)
assert(History.record(db, account, 'Changed', true))
dialog.ok_callback()
assert(#History.read(db, account) == 3 and host.info:find('changed', 1, true))
menu = assert(open())
menu:onMenuHold(menu.item_table[1])
dialog = assert(menu._shelf_popup)
suspended = true
dialog.ok_callback()
assert(#History.read(db, account) == 3)
suspended = false
Popup.close(input)
menu = assert(open())
menu:onMenuHold(menu.item_table[1])
assert(menu._shelf_popup).ok_callback()
assert(#History.read(db, account) == 2)
menu = assert(open())
menu.page = 2
menu.item_table[3].callback()
assert(menu._shelf_popup).ok_callback()
assert(#History.read(db, account) == 0)
print('Downloaded history respects visible rows, cancellation, account changes, concurrent writes and suspension')

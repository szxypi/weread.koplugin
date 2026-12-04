local History = require('weread.lib.downloaded_query_history')
local Popup = require('weread.ui.shelf_popup')
local _ = require('weread.lib.plugin_util').tr
local M = {}

function M.open(host, account, input, current, search, unicode_available)
    if not current() or input._shelf_popup then return end
    local db = host.library_db
    local entries, original = History.read(db, account)
    if not current() then return end
    if not entries then host:showInfo(_('Could not load recent searches.')); return end
    if #entries == 0 then host:showInfo(_('No recent searches yet.')); return end
    local menu
    local function ready(row)
        return current() and Popup.current(input, menu) and not menu._shelf_popup and row
            and menu.item_table[row.index] == row and menu:getPageNumber(row.index) == menu.page
    end
    local function confirm(row)
        if not ready(row) then return end
        local index = row.entry and row.index
        local dialog
        dialog = require('ui/widget/confirmbox'):new{
            text = _(index and 'Remove this search from recent searches?' or 'Clear recent downloaded chapter searches?'),
            ok_text = _(index and 'Remove' or 'Clear'), cancel_text = _('Cancel'), keep_dialog_open = true,
            ok_callback = function()
                if not Popup.current(menu, dialog) then return end
                Popup.close(menu)
                if not ready(row) then return end
                local saved = History.remove(db, account, original, index)
                Popup.close(input)
                if current() and not saved then
                    host:showInfo(_('Recent searches changed or could not be saved. Please try again.'))
                end
            end,
            cancel_callback = function() if Popup.current(menu, dialog) then Popup.close(menu) end end,
        }
        Popup.show(menu, dialog)
    end
    local rows = {}
    for index, entry in ipairs(entries) do
        local mode = entry.ignore_case and (unicode_available and 'Ignore case' or 'Ignore English case') or 'Match case'
        local row = { text = entry.keyword, mandatory = _(mode), entry = entry, index = index }
        row.callback = function()
            if not ready(row) then return end
            Popup.close(input)
            if current() then search(entry.keyword, entry.ignore_case) end
        end
        rows[index] = row
    end
    local clear = { text = _('Clear recent searches'), index = #rows + 1 }
    clear.callback = function() confirm(clear) end
    rows[clear.index] = clear
    menu = host:showList(_('Recent downloaded chapter searches'), rows, nil, { subtitle = _('Hold a search for options') })
    if not menu then return end
    function menu:onMenuHold(row)
        if row and row.entry then confirm(row) end
        return true
    end
    local closed = menu.onCloseWidget
    menu.onCloseWidget = function(widget, ...)
        Popup.close(widget)
        if closed then return closed(widget, ...) end
    end
    return Popup.show(input, menu, function() end)
end

return M

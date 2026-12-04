local UI = require('ui/uimanager')
local DeviceEPUB = require('weread.ui.device_epub')
local Recent = require('weread.lib.device_epub_recent')
local Popup = require('weread.ui.shelf_popup')
local Scope = require('weread.ui.page_scope')
local _ = require('weread.lib.plugin_util').tr
local M = {}

-- Two editions can share both a title and a filename. Show just enough of
-- their parent directories to tell them apart in the native list.
local function label(row, rows)
    local suffix = row.path:match('[^/]+$')
    local duplicate
    for _, other in ipairs(rows) do
        if other ~= row and other.title == row.title then
            duplicate = true
            while other.path:sub(-#suffix-1) == '/'..suffix do
                local parent = row.path:sub(1, -#suffix-2):match('[^/]+$')
                if not parent then return row.title..' · '..row.path:gsub('%c',' ') end
                suffix = parent..'/'..suffix
            end
        end
    end
    if duplicate then return row.title..' · '..suffix:gsub('%c',' ') end
    return row.title
end

local function entries(rows)
    local items = {}
    for index, row in ipairs(rows) do
        items[index] = {text=label(row, rows), record=row, index=index}
    end
    return items
end

function M.show(host)
    if host._weread_suspended or not host.ui then return end
    DeviceEPUB.cancel(host)
    local rows = Recent.list(host)
    if #rows == 0 then
        return host:showInfo(_('No local reading history. Open a local EPUB to start.'))
    end
    local owner = host.shelf_view
    local scope = Scope.capture(host, owner)
    local state, items, menu = {}, entries(rows)
    local function active(item)
        return host._device_epub_picker == state and state.chooser == menu and not host._weread_suspended
            and scope() and (not owner or Popup.current(owner, menu))
            and item and items[item.index] == item and menu:getPageNumber(item.index) == menu.page
    end
    menu = host:showList(_('Local reading history'), items, nil, {
        subtitle = _('Tap to resume. Hold for the file path and other actions.'),
        on_choice = function(item)
            if active(item) and UI:getTopmostVisibleWidget() == menu then
                DeviceEPUB.resume_entry(host, item.record)
            end
        end,
    })
    state.chooser = menu
    host._device_epub_picker = state
    menu.onMenuHold = function(_widget, item)
        if not active(item) or UI:getTopmostVisibleWidget() ~= menu then return true end
        local box
        local later = DeviceEPUB.read_later_action(host, item.record, function()
            return active(item) and Recent.matches_entry(host, item.record)
                and menu.button_dialog == box and UI:getTopmostVisibleWidget() == box
        end, function()
            menu.button_dialog = nil
            UI:close(box)
        end)
        box = require('ui/widget/confirmbox'):new{
            text = item.record.path:gsub('%c', ' '),
            other_buttons = later and {{later}},
            ok_text = _('Remove from local reading history'),
            cancel_callback = function() if menu.button_dialog == box then menu.button_dialog = nil end end,
            ok_callback = function()
                if not active(item) or menu.button_dialog ~= box or UI:getTopmostVisibleWidget() ~= box then return end
                Recent.forget_entry(host, item.record)
                menu.button_dialog = nil
                if owner and owner.home_layout then
                    Popup.redraw(owner, function()
                        if not host._weread_suspended and scope() then host:showHome(nil, nil, nil, true) end
                    end)
                end
                items = entries(Recent.list(host))
                if #items == 0 then DeviceEPUB.cancel(host)
                else menu:switchItemTable(nil, items, math.min(item.index, #items)) end
            end,
        }
        menu.button_dialog = box
        UI:show(box)
        return true
    end
    local close = menu.onCloseWidget
    menu.onCloseWidget = function(widget, ...)
        if host._device_epub_picker == state then host._device_epub_picker = nil end
        if widget.button_dialog and UI:isWidgetShown(widget.button_dialog) then UI:close(widget.button_dialog) end
        if close then return close(widget, ...) end
    end
    if owner then Popup.show(owner, menu, function() end) end
    return menu
end

return M

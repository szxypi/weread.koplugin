local UI = require('ui/uimanager')
local Popup = require('weread.ui.shelf_popup')
local lfs = require('libs/libkoreader-lfs')
local canonical = require('ffi/util').realpath
local _ = require('weread.lib.plugin_util').tr
local M = {}

local function key(host, setting)
    local prefix = host.settings.mock_endpoint and 'weread_mock_device_library_' or 'weread_device_library_'
    return prefix..setting
end

function M.sort(host)
    return G_reader_settings:readSetting(key(host,'sort')) == 'modified' and 'modified' or 'name'
end

function M.set_sort(host, order)
    if (order == 'name' or order == 'modified') and M.sort(host) ~= order then
        G_reader_settings:saveSetting(key(host,'sort'),order)
        G_reader_settings:flush()
    end
end

function M.get(host)
    local value = G_reader_settings:readSetting(key(host,'root'))
    if type(value) == 'string' and value:sub(1,1) == '/' and not value:find('%z') then return value end
end

local function available(path)
    return type(path) == 'string' and path ~= '' and lfs.attributes(path,'mode') == 'directory'
end

local function initial_path(host, saved)
    if available(saved) then return saved end
    local ui = host.ui
    local dir = ui.file_chooser and ui.file_chooser.path
        or ui.document and ui.document.file and ui.document.file:match('^(.+)/')
    if available(dir) then return dir end
    local home = G_reader_settings:readSetting('home_dir')
    if available(home) then return home end
    return require('device').home_dir or '/'
end

function M.choose(host, parent, current, done)
    if not current() or UI:getTopmostVisibleWidget() ~= parent then return end
    local slot, original = key(host,'root'), M.get(host)
    local chooser = require('ui/widget/pathchooser'):new{
        path=initial_path(host,original), select_directory=true, select_file=false, show_files=false,
        title=_('Long-press a folder to use it as your EPUB library'),
    }
    local function active()
        return not host._weread_suspended and current() and key(host,'root') == slot and M.get(host) == original
    end
    chooser.onConfirm = function(path)
        if not active() or not Popup.current(parent,chooser) then return end
        local top = UI:getTopmostVisibleWidget()
        if top ~= chooser and top ~= chooser.button_dialog then return end
        local selected = type(path) == 'string' and canonical(path)
        UI:nextTick(function()
            if not active() or parent._shelf_popup or UI:getTopmostVisibleWidget() ~= parent then return end
            if not selected or canonical(selected) ~= selected or not available(selected) then
                return host:showInfo(_('This library folder is unavailable.'))
            end
            G_reader_settings:saveSetting(slot,selected)
            G_reader_settings:flush()
            done(selected)
        end)
    end
    local closed = chooser.onCloseWidget
    chooser.onCloseWidget = function(widget,...)
        if widget.button_dialog and UI:isWidgetShown(widget.button_dialog) then UI:close(widget.button_dialog) end
        if closed then return closed(widget,...) end
    end
    return Popup.show(parent,chooser)
end

return M

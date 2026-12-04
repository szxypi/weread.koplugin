local Device = require("device")
local UI = require("ui/uimanager")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local LocalExport = require("weread.lib.local_export")
local Recent = require("weread.lib.device_epub_recent")
local CachedOpen = require("weread.ui.cached_chapter_open")
local Scope = require("weread.ui.page_scope")
local Popup = require("weread.ui.shelf_popup")
local _ = require("weread.lib.plugin_util").tr

local M = { recent = Recent.recent }

local function epub(name)
    return type(name) == "string" and name:lower():match("%.epub$") ~= nil
end

local function directory(host)
    local ui = host.ui
    local path = ui.file_chooser and ui.file_chooser.path
        or ui.document and ui.document.file and ui.document.file:match("^(.+)/")
    if path and lfs.attributes(path, "mode") == "directory" then return path end
    local home = G_reader_settings:readSetting("home_dir")
    if home and lfs.attributes(home, "mode") == "directory" then return home end
    return Device.home_dir or "/"
end

function M.cancel(host)
    local state = host._device_epub_picker
    host._device_epub_picker = nil
    local chooser = state and state.chooser
    if chooser then
        if chooser.button_dialog and UI:isWidgetShown(chooser.button_dialog) then UI:close(chooser.button_dialog) end
        UI:close(chooser)
    end
end

local function open_path(host, target, stamp, current)
    local ui, session = host.ui, host._reader_session_gen
    local document = ui.document
    if document and host._device_epub_document == document and ffiUtil.realpath(document.file) == target
        and LocalExport.opened_stamp(document) == stamp then
        Recent.remember(host, target, stamp)
        host:closeWeReadUI()
        return true
    end
    local check = CachedOpen.dispatch_guard(host, target, stamp)
    local function remember(reader)
        if not current or current(reader.weread) then
            Recent.remember(reader.weread, target, stamp)
        end
    end
    return LocalExport.open_resume(host, target, remember, {
        unlinked = true,
        dispatch_guard = function()
            return host.ui == ui and ui.document == document and host._reader_session_gen == session
                and (not current or current(host)) and ffiUtil.realpath(target) == target and check()
        end,
    }) ~= false
end

local function resume(host, expected, matches, entry_stamp)
    local function current(plugin) return matches(plugin, expected) end
    if host._weread_suspended or not host.ui or not current(host) then return false end
    local stamp = (entry_stamp or Recent.entry_stamp)(host, expected)
    if not stamp then
        host:showInfo(_("This EPUB is no longer available."))
        return false
    end
    M.cancel(host)
    return open_path(host, expected.path, stamp, current)
end

function M.resume(host, expected) return resume(host, expected, Recent.matches) end
function M.resume_entry(host, expected) return resume(host, expected, Recent.matches_entry) end

function M.resume_read_later(host, expected)
    local later = require("weread.lib.read_later")
    return resume(host, expected, later.contains, later.device_stamp)
end

local function read_later_action(host, record, current, dismiss, verify_removal)
    if not record then return end
    local later = require("weread.lib.read_later")
    local saved, reason = later.find_device(host, record.path)
    local same = saved and saved.checksum == record.checksum and CachedOpen.same_opened_file(saved.stamp, record.stamp)
    local used = false
    return {
        text = _(same and "Remove from Read later" or "Add to Read later"),
        callback = function()
            if used or host._weread_suspended or not current() then return end
            used = true
            if dismiss then dismiss() end
            local ok, err
            if reason then err = reason
            elseif saved and not same then err = "other_file"
            elseif saved and verify_removal and not Recent.entry_stamp(host, record) then err = "unavailable"
            elseif saved then ok, err = later.remove(host, saved)
            else ok, err = later.add_device(host, record) end
            if not ok then
                local message = err == "unavailable" and "This EPUB is no longer available."
                    or err == "full" and "Read later is full. Remove a book and try again."
                    or err == "other_file" and "Another copy at this path is in Read later. Remove the old entry from the list first."
                    or err == "stale" and "Read later has changed. Reopen this book and try again."
                    or "Could not update Read later. Check local storage and try again."
                return host:showInfo(_(message))
            end
            host:showTransientInfo(_(same and "Removed from Read later." or "Added to Read later."))
        end,
    }
end

function M.read_later_action(host, record, current, dismiss)
    return read_later_action(host, record, current, dismiss, false)
end

function M.library_read_later_action(host, root, row, current, dismiss)
    if host._weread_suspended or not host.ui then return end
    local record = Recent.library_entry(host, root, row)
    return read_later_action(host, record, current, dismiss, true)
end

function M.open_library_entry(host, root, row, current)
    if not host.ui or host._weread_suspended or not current() then return false end
    if not row or row.kind ~= "file" or not require("weread.lib.device_library_catalog").current(root, row) then
        host:showInfo(_("This EPUB is no longer available."))
        return false
    end
    return open_path(host, row.path, row.stamp)
end

function M.open(host)
    M.cancel(host)
    if host._weread_suspended or not host.ui then return false end
    local owner = host.shelf_view
    local current = Scope.capture(host, owner)
    local state, chooser = {}
    host._device_epub_picker = state
    local function choose(path)
        if host._device_epub_picker ~= state or state.chooser ~= chooser
            or host._weread_suspended or not current() then return end
        state.chooser = nil
        local target = epub(path) and ffiUtil.realpath(path)
        local stamp = epub(target) and CachedOpen.stamp(target)
        UI:nextTick(function()
            if host._device_epub_picker ~= state then return end
            host._device_epub_picker = nil
            if host._weread_suspended or not current() then return end
            if not stamp or CachedOpen.stamp(target) ~= stamp then
                host:showInfo(_("This EPUB is no longer available."))
                return
            end
            open_path(host, target, stamp)
        end)
    end
    chooser = require("ui/widget/pathchooser"):new{
        path = directory(host), select_directory = false, select_file = true,
        file_filter = epub, title = _("Open local EPUB"), onConfirm = choose,
    }
    state.chooser = chooser
    local select_item = chooser.onMenuSelect
    chooser.onMenuSelect = function(widget, item)
        if host._device_epub_picker ~= state or state.chooser ~= widget or host._weread_suspended or not current() then return true end
        if item.is_file and epub(item.path) then
            choose(item.path)
            UI:close(widget)
            return true
        end
        return select_item(widget, item)
    end
    local close = chooser.onCloseWidget
    chooser.onCloseWidget = function(widget, ...)
        if host._device_epub_picker == state and state.chooser == widget then host._device_epub_picker = nil end
        if close then return close(widget, ...) end
    end
    if owner then Popup.show(owner, chooser) else UI:show(chooser) end
    return true
end

return M

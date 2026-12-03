-- Saved shelf-status requests are reviewed explicitly on reconnect.
local UI=require('ui/uimanager')
local Flags=require('weread.lib.shelf_flags')
local NetworkLink=require('weread.lib.network_link')
local Queue=require('weread.lib.finish_queue_store')
local Contract=require('weread.lib.shelf_flag_change_contract')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

function M.queue(host,kind) return Queue:new(host.library_db,{kind=kind}) end
function M.supports(id,kind)
    return kind=='pinned' and Contract.pin_id(id) or kind=='private' and Contract.id(id)
        or kind=='reading' and require('weread.lib.reading_state').id(id)
end
function M.get(host,id,kind)
    if M.supports(id,kind) then return M.queue(host,kind):get(id) end
end
function M.action(kind,desired)
    if kind=='pinned' then return _(desired and 'Pin in WeRead' or 'Unpin in WeRead') end
    if kind=='reading' then return _(desired and 'Mark as started' or 'Mark as not started') end
    return _(desired and 'Make private' or 'Make public')
end
function M.cancel(host)
    local dialog=host._shelf_flag_offline_dialog;host._shelf_flag_offline_dialog=nil
    if dialog then UI:close(dialog) end
end

function M.started(host,id)
    local cache=require('weread.lib.reading_state_cache'):new(host.library_db,host.library_db:accountKey())
    local saved=cache:read(id)
    if saved and type(saved.started)=='boolean' then return saved.started end
    return nil
end
local function known(host,id,kind)
    local ok,snapshot=pcall(host.library_db.getShelfStatus,host.library_db,id)
    if not ok or type(snapshot)~='table' or snapshot.present~=true then return nil end
    if kind=='reading' then return M.started(host,id) end
    return Flags.flag(snapshot.book,Flags.FIELDS[kind]).value
end

function M.open(host,id,kind,service_unavailable)
    if not M.supports(id,kind) then return false end
    M.cancel(host)
    local account,epoch,session=host.library_db:accountKey(),host.discovery_epoch,host._reader_session_gen
    local menu,parent=host._shelf_state_menu,host._book_detail_view
    local document=host.ui and host.ui.document;local file=document and document.file
    local function current()
        return not host._weread_suspended and account and host.library_db:accountKey()==account and host.discovery_epoch==epoch
            and host._reader_session_gen==session and host._shelf_state_menu==menu and host._book_detail_view==parent
            and (host.ui and host.ui.document)==document and (not document or document.file==file)
    end
    if not current() then return false end
    local queue=M.queue(host,kind)
    local saved,reason=queue:get(id)
    local function failed() host:showInfo(_('Could not save the offline change. Refresh the bookshelf and try again.')) end
    if reason then failed();return false end
    local function with_dialog(text,label,accept,other_buttons)
        local dialog
        local function valid() return current() and host._shelf_flag_offline_dialog==dialog end
        local function choose(callback)
            if not valid() then return end
            M.cancel(host)
            if current() then callback() end
        end
        if other_buttons then
            for _,button in ipairs(other_buttons[1]) do
                local callback=button.callback;button.callback=function() choose(callback) end
            end
        end
        dialog=require('ui/widget/confirmbox'):new{text=text,ok_text=label,cancel_text=_('Back'),keep_dialog_open=true,
            ok_callback=function() choose(accept) end,other_buttons=other_buttons}
        local on_close=dialog.onCloseWidget
        dialog.onCloseWidget=function(instance,...)
            if host._shelf_flag_offline_dialog==instance then host._shelf_flag_offline_dialog=nil end
            if on_close then return on_close(instance,...) end
        end
        host._shelf_flag_offline_dialog=dialog;UI:show(dialog)
        return true
    end
    local function refresh(message)
        require('weread.ui.shelf_state').show(host,id);host:showInfo(_(message))
    end
    local function remove()
        if saved.phase=='dispatching' then
            local module=kind=='reading' and 'weread.ui.reading_state_change' or 'weread.ui.shelf_flag_change'
            local pending,err=require(module).pending(host)
            if pending or err then host:showInfo(_('Check the pending shelf-status change before removing this saved request.'));return end
        end
        if queue:remove(saved) then refresh('The saved offline change was removed.') else failed() end
    end
    local function remove_dialog()
        return with_dialog(_(saved.phase=='dispatching'
            and 'This offline change may have been sent. Remove its local record without retrying? Check the current cloud status separately; a delayed change may still appear.'
            or 'Remove this saved shelf-status request?'),_('Remove saved change'),remove)
    end
    local protected=NetworkLink.protected(host)
    if saved then
        if protected or saved.phase~='queued' then return remove_dialog() end
        local text=T(_('Saved request: %1. The cloud state will be checked before you confirm.'),M.action(kind,saved.desired))
        return with_dialog(text,_('Review saved change'),function()
            if kind=='reading' then
                require('weread.ui.reading_state_change').open(host,id,false,nil,saved)
            else
                require('weread.ui.shelf_flag_change').open(host,id,false,kind,saved)
            end
        end,{{{text=_('Remove saved change'),callback=remove_dialog}}})
    end
    local before=known(host,id,kind)
    if type(before)~='boolean' then
        host:showInfo(_(kind=='reading' and 'Check the started-reading status online before saving a request.'
            or 'The saved bookshelf does not provide this status. Refresh it online first.'));return false
    end
    local text=T(protected and _('Save this change on this device? %1. WeRead online access is paused.')
        or _('Save this request for later? %1. It takes effect in WeRead after you review and confirm it online.'),M.action(kind,not before))
    if service_unavailable and not protected then text=_('WeRead is temporarily unavailable.')..'\n\n'..text end
    return with_dialog(text,_('Save offline change'),function()
        if known(host,id,kind)==before and current() and queue:put(id,before,not before) then
            refresh(protected and 'The change was saved on this device. WeRead online access is paused.'
                or 'Shelf-status request saved. Review it online from Offline changes.')
        else failed() end
    end)
end
return M

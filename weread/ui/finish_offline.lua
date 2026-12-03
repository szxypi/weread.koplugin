-- Offline queue UI and lifecycle bridge. No queued action is sent twice.
local UI=require('ui/uimanager')
local Flags=require('weread.lib.shelf_flags')
local NetworkLink=require('weread.lib.network_link')
local ShelfSnapshot=require('weread.lib.shelf_snapshot')
local Util=require('weread.lib.plugin_util')
local Paused=require('weread.ui.offline_paused')
local Retry=require('weread.ui.offline_shelf_retry')
local _=Util.tr
local M={}
local function queue(host)
    if not host._finish_offline_queue then
        host._finish_offline_queue=require('weread.lib.finish_queue_store'):new(host.library_db)
    end
    return host._finish_offline_queue
end
M.queue=queue
function M.list(host)
    if not host.library_db or not host.library_db.open then return nil,'storage' end
    return queue(host):list()
end
function M.get(host,id)
    if not host.library_db or not host.library_db.open then return nil end
    return queue(host):get(id)
end
function M.snapshot(host)
    if not host.library_db or not host.library_db.open then return nil end
    local entries=queue(host):list()
    if not entries then return nil end
    local result={}
    for _,entry in ipairs(entries) do result[entry.book_id]={desired=entry.desired,phase=entry.phase} end
    return result
end
local function apply_finished(books,id,finished)
    local changed=false
    for _,book in ipairs(books or {}) do
        if ShelfSnapshot.persisted_id(book)==id then
            if Flags.display(book,'finished')~=finished then changed=true end
            book.finishReading=finished and 1 or 0
        end
    end
    return changed
end

-- Project only the confirmed flag; keep local progress and the database intact.
function M.reconcile_view(host,view)
    local dirty=view and view._finish_dirty
    if not dirty then return true end
    for id in pairs(dirty) do
        local ok,state=pcall(host.library_db.getShelfStatus,host.library_db,id)
        if not ok or type(state)~='table' then return false end
        if state.present==true and type(state.book)=='table' then
            local value=Flags.display(state.book,'finished')
            if type(value)=='boolean' then
                local changed=apply_finished(view.books,id,value)
                if view._finish_shelf_source~=view.books then
                    changed=apply_finished(view._finish_shelf_source,id,value) or changed
                end
                view._finish_status_changed=changed or view._finish_status_changed
            end
        end
        dirty[id]=nil
    end
    view._finish_dirty=nil
    return true
end
function M.redraw_preserving_focus(host,view,render)
    local selected=view.selected
    local x,y=selected and selected.x,selected and selected.y
    render()
    local fresh=host.shelf_view
    if fresh and fresh~=view and type(x)=='number' and type(y)=='number'
        and fresh.layout and fresh.layout[y] and fresh.layout[y][x] and fresh.moveFocusTo then
        fresh:moveFocusTo(x,y,require('ui/widget/focusmanager').FOCUS_ONLY_ON_NT)
    end
end
function M.flush_view(host)
    local view=host.shelf_view
    if not view or view._shelf_closed or not view._finish_dirty or type(view._finish_redraw)~='function' then return end
    -- The detail screen owns focus. Its existing return path rebuilds the
    -- retained shelf and calls reconcile_view after the detail is dismissed.
    if host._book_detail_view or host._shelf_state_menu then return end
    local current=require('weread.ui.page_scope').capture(host,view)
    require('weread.ui.shelf_popup').redrawForMetadata(host,view,function()
        if not current() or host._book_detail_view or host._shelf_state_menu or not M.reconcile_view(host,view) then return end
        view._finish_redraw()
    end)
end
function M.refresh_view(host,id)
    local view=host.shelf_view
    if not view or view._shelf_closed or type(view._finish_redraw)~='function' then return end
    view._finish_dirty=view._finish_dirty or {};view._finish_dirty[id]=true
    M.flush_view(host)
end
local function ui_blocked(host)
    return Paused.dialog_open(host) or (host._membership_offline_sync and host._membership_offline_sync.job)
end
local retry=Retry:new{
    key='_finish_offline_retry',get=M.get,blocked=ui_blocked,
    pump=function(host) return M.pump(host) end,
    exhausted=function(host)
        host:showTransientInfo(_('Offline finished mark could not sync. Refresh the bookshelf to try again.'),5)
    end,
}
function M.resume_retry(host) retry:resume(host) end
function M.cancel_sync(host,preserve_retry)
    local sync,account=host._finish_offline_sync,host._finish_offline_account
    local job=sync and sync.job
    if not preserve_retry then
        retry:clear(host)
        Paused.clear(host,'finish')
    end
    if sync then sync:cancel() end
    host._finish_offline_sync=nil;host._finish_offline_account=nil
    if preserve_retry then Paused.capture(host,'finish',account,job) end
end
local function allowed(host,account)
    if host._weread_suspended or not account or host.library_db:accountKey()~=account or not NetworkLink.available(host)
        or ui_blocked(host) then return false end
    local private,private_error=require('weread.ui.shelf_flag_change').pending(host)
    if private or private_error then return false end
    local reading,reading_error=require('weread.ui.reading_state_change').pending(host)
    if reading or reading_error then return false end
    if host.shelf_membership then
        local member,member_error=host.shelf_membership:pending()
        if member or member_error then return false end
    end
    return true
end
function M.can_resume_paused(host,account)
    return host.client and host.library_db and host.library_db.open and allowed(host,account)
        and not retry:scheduled(host) and not (host._finish_offline_sync and host._finish_offline_sync.job)
end
function M.pump(host,force)
    if NetworkLink.protected(host) or not host.library_db or not host.library_db.open or not host.client then return false end
    local account=host.library_db:accountKey()
    if host._finish_offline_sync and host._finish_offline_account~=account then M.cancel_sync(host) end
    if not allowed(host,account) then return false end
    if not retry:begin_pump(host,force) then return false end
    Paused.clear(host,'finish')
    if not host._finish_offline_sync then
        host._finish_offline_account=account
        host._finish_offline_sync=require('weread.lib.finish_queue_sync'):new{
            queue=queue(host),service=require('weread.ui.finish_change').service(host),
            allowed=function() return allowed(host,account) end,
            notify=function(phase,entry)
                if host._finish_offline_account~=account then return end
                if phase=='confirmed' or phase=='unconfirmed' then retry:clear(host) end
                if (phase=='confirmed' or phase=='unconfirmed') and entry then M.refresh_view(host,entry.book_id) end
                if phase=='confirmed' then
                    if host.showTransientInfo then host:showTransientInfo(_('Offline finished mark synced.'),3) end
                    UI:nextTick(function() if host._finish_offline_account==account then M.pump(host);require('weread.ui.membership_offline').pump(host) end end)
                elseif phase=='unconfirmed' and host.showTransientInfo then
                    host:showTransientInfo(_('An offline finished mark needs review. It will not be sent again.'),5)
                elseif phase=='retryable' then
                    retry:schedule(host,account,entry)
                    Paused.wake(host)
                elseif phase=='login' and host.showTransientInfo then
                    host:showTransientInfo(_('Offline finished mark needs E-Ink authorization. Renew it, then refresh the bookshelf.'),5)
                elseif phase=='rate_limited' and host.showTransientInfo then
                    host:showTransientInfo(_('WeRead is limiting requests. Refresh the bookshelf later to retry the offline mark.'),5)
                end
            end,
        }
    end
    return host._finish_offline_sync:pump()
end
local function context(host)
    return {account=host.library_db:accountKey(),epoch=host.discovery_epoch or 0,session=host._reader_session_gen,
        document=host.ui and host.ui.document,parent=host._book_detail_view,menu=host._shelf_state_menu}
end
local function current(host,owner)
    return owner.account and owner.account==host.library_db:accountKey() and owner.epoch==(host.discovery_epoch or 0)
        and owner.session==host._reader_session_gen and owner.document==(host.ui and host.ui.document)
        and owner.parent==host._book_detail_view and owner.menu==host._shelf_state_menu
end
function M.open(host,id,service_unavailable)
    local owner=context(host)
    if not current(host,owner) then return false end
    local pending,reason=queue(host):get(id)
    if reason then host:showInfo(_('Could not read offline finished marks.'));return false end
    local ok,snapshot=pcall(host.library_db.getShelfStatus,host.library_db,id)
    local before
    if ok and snapshot and snapshot.present==true then before=Flags.display(snapshot.book,'finished') end
    if not pending and type(before)~='boolean' then
        host:showInfo(_('The saved bookshelf has no verified finished mark for this book. Refresh it online first.'));return false
    end
    local protected=NetworkLink.protected(host)
    local text,label
    if pending then
        if pending.phase=='dispatching' then
            local active,err=require('weread.ui.finish_change').pending(host)
            if active or err then
                host:showInfo(_('This offline change may have been sent. Check the pending finished-mark change first.'));return false
            end
            text=_('This offline change may have been sent. Remove its local record without retrying? Check the current cloud status separately; a delayed change may still appear.')
        else text=_('Cancel this saved offline finished-mark change? No request will be sent.') end
        label=_('Remove saved change')
    elseif protected then
        text=Util.T(_('Save this change on this device? %1. WeRead online access is paused.'),
            _(before and 'Mark as unfinished' or 'Mark as finished'))
        label=_('Save offline change')
    elseif service_unavailable then
        text=before and _('WeRead is temporarily unavailable. Save an offline request to mark this book unfinished?')
            or _('WeRead is temporarily unavailable. Save an offline request to mark this book finished?')
        label=_('Save offline change')
    else
        text=before and _('Save an offline request to mark this book unfinished? It will sync after reconnecting.')
            or _('Save an offline request to mark this book finished? It will sync after reconnecting.')
        label=_('Save offline change')
    end
    local dialog
    dialog=require('ui/widget/confirmbox'):new{text=text,ok_text=label,keep_dialog_open=true,ok_callback=function()
        if host._finish_offline_dialog~=dialog or not current(host,owner) then return end
        host._finish_offline_dialog=nil;UI:close(dialog)
        local saved
        if pending then saved=queue(host):remove(pending)
        else
            local valid,fresh=pcall(host.library_db.getShelfStatus,host.library_db,id)
            if valid and fresh and fresh.present==true and Flags.display(fresh.book,'finished')==before and current(host,owner) then
                saved=queue(host):put(id,before,not before)
            end
        end
        if not saved then
            host:showInfo(_('Could not save the offline change. Refresh the bookshelf and try again.'))
            Paused.wake(host);return
        end
        if not pending and service_unavailable and NetworkLink.available(host) then
            retry:schedule(host,owner.account,saved)
        end
        require('weread.ui.shelf_state').show(host,id)
        host:showInfo(pending and _('The saved offline change was removed.')
            or protected and _('The change was saved on this device. WeRead online access is paused.')
            or service_unavailable and _('Offline finished mark saved. It will sync when WeRead is reachable again.')
            or _('Offline finished mark saved. It will sync after reconnecting.'))
        if not pending and not service_unavailable then M.pump(host) end
        Paused.wake(host)
    end,cancel_callback=function()
        if host._finish_offline_dialog==dialog then host._finish_offline_dialog=nil;UI:close(dialog);Paused.wake(host) end
    end}
    local on_close=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if host._finish_offline_dialog==widget then host._finish_offline_dialog=nil;Paused.wake(host) end
        if on_close then return on_close(widget,...) end
    end
    host._finish_offline_dialog=dialog;UI:show(dialog);return true
end
function M.cancel_dialog(host)
    local dialog=host._finish_offline_dialog;host._finish_offline_dialog=nil
    if dialog then UI:close(dialog);Paused.wake(host) end
end
return M

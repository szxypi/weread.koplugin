local UI=require('ui/uimanager')
local Confirm=require('ui/widget/confirmbox')
local NetworkLink=require('weread.lib.network_link')
local Popup=require('weread.ui.shelf_popup')
local Util=require('weread.lib.plugin_util');local _=Util.tr
local T=require('ffi/util').template
local M={}
local function current(host,ctx)
    return host._native_position_review_ui==ctx and ctx.current()
end
local function close_dialog(ctx)
    local dialog=ctx.dialog;ctx.dialog=nil
    if not dialog then return end
    if not ctx.owner then UI:close(dialog)
    elseif Popup.current(ctx.owner,dialog) then Popup.close(ctx.owner) end
end
function M.cancel(host)
    local ctx=host._native_position_review_ui;host._native_position_review_ui=nil
    if not ctx then return end
    ctx.task:cancel()
    close_dialog(ctx)
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
end
function M.close_inventory(host,owner)
    local ctx=host._native_position_review_ui
    if ctx and ctx.owner==owner then M.cancel(host) end
end
function M.view_changed(host)
    local ctx=host._native_position_review_ui
    if ctx and (not current(host,ctx) or ctx.token and not ctx.task:current(ctx.token)) then M.cancel(host) end
end
local function error_text(reason)
    if reason=='login' then return _('Check E-Ink login in account settings, then check the pending position again.') end
    if reason=='changed' then return _('Cloud reading state changed during the check. The previous record and local position are kept. Check again.') end
    return _('Could not check or archive the previous sync. The record and local position are kept. Check network, login and storage, then try again.')
end
local function new_task(host)
    return require('weread.lib.native_position_review'):new{settings=host.settings,client=host.client,library=host.library_db,scheduler=UI}
end
local function review(host,ctx,record,title)
    local task=ctx.task
    host._native_position_review_ui=ctx
    local function cancel() if host._native_position_review_ui==ctx then M.cancel(host) end end
    local function fail(why)
        if host._native_position_review_ui~=ctx then return end
        M.cancel(host);if why~='cancelled' then host:showInfo(error_text(why)) end
    end
    local function show(dialog)
        local on_close=dialog.onCloseWidget
        dialog.onCloseWidget=function(widget,...)
            if ctx.dialog==widget then ctx.dialog=nil;cancel() end
            if on_close then return on_close(widget,...) end
        end
        ctx.dialog=dialog
        if not ctx.owner then UI:show(dialog)
        elseif not Popup.current(ctx.owner,nil) or not Popup.show(ctx.owner,dialog) then cancel() end
    end
    local function dialog_current(dialog)
        return ctx.dialog==dialog and (not ctx.owner or Popup.current(ctx.owner,dialog))
    end
    local function inspect()
        if not current(host,ctx) then cancel();return end
        close_dialog(ctx)
        host:showBusy(_('Checking the current cloud position…'),cancel);ctx.busy=host.busy_message
        local started,why=task:start(function() return current(host,ctx) end,function(result,token)
            if host._native_position_review_ui~=ctx then return end
            if not current(host,ctx) then cancel();return end
            if host.busy_message==ctx.busy then host:closeBusy() end;ctx.busy=nil
            if result.kind~='observed' then fail(result.kind);return end
            ctx.token=token
            local text=T(_('Current cloud position for “%1”: %2%. Archiving keeps the old request result and your local position; it does not resend or undo anything. A delayed cloud change may still arrive.'),title,string.format('%.0f',result.percent))
            if result.no_chapter then
                text=T(_('WeRead has no chapter position for “%1”. Archiving keeps the old request result and your local position; it does not resend or undo anything. A delayed cloud change may still arrive.'),title)
            end
            if result.phase=='pending' then text=_('The previous request has no confirmed receipt. A matching cloud position does not prove that request succeeded.')..'\n\n'..text end
            local dialog
            dialog=Confirm:new{title=_('Review previous sync'),text=text,
                ok_text=_(ctx.owner and 'Archive previous sync' or 'Archive and compare again'),keep_dialog_open=true,
                cancel_text=_('Keep pending record'),cancel_callback=function() if dialog_current(dialog) then cancel() end end,
                ok_callback=function()
                    if not dialog_current(dialog) then return end
                    if not current(host,ctx) or not task:current(token) then cancel();return end
                    local accepted=task:archive(token);M.cancel(host)
                    if not accepted then host:showInfo(error_text('storage'));return end
                    ctx.archived()
                end}
            show(dialog)
        end,record)
        if not started then fail(why) end
    end
    local dialog
    dialog=Confirm:new{title=_('Review previous sync'),
        text=T(_('A previous position sync for “%1” needs review. Check the current cloud state without resending the old request?'),title),
        ok_text=_('Check cloud position'),keep_dialog_open=true,ok_callback=function() if dialog_current(dialog) then inspect() end end,
        cancel_callback=function() if dialog_current(dialog) then cancel() end end}
    show(dialog);return true
end
function M.open(host)
    if not host.library_db or not host.library_db.open or not host.source_upload then return false end
    M.cancel(host)
    local task=new_task(host)
    local record,reason=task:pending()
    if reason then host:showInfo(error_text(reason));return true end
    if not record then return false end
    local sync=host.progress_sync
    if sync.uploading or sync.pulling then host:showInfo(_('A progress sync is still running. Wait for it to finish, then check again.'));return true end
    if not sync.is_online() then host:showInfo(error_text('offline'));return true end
    host.source_upload:cancel()
    sync:begin_native_review()
    local scope,document,marker=sync:_scope(),sync.get_document(),sync:_recovery_marker()
    if not document or not marker then host:showInfo(error_text('unavailable'));return true end
    local title=_('Previous book');local book=host.library_db:getBook(record.metadata.book_id)
    if type(book)=='table' and type(book.title)=='string' and #book.title>0 and #book.title<=4096 then title=book.title end
    return review(host,{task=task,current=function()
        return sync.is_online() and sync:_session_current(scope) and scope.navigation_generation==sync.navigation_generation
            and document==sync.get_document() and marker==sync:_recovery_marker()
    end,archived=function() sync:compare_after_native_review() end},record,title)
end
function M.open_inventory(host,owner,row,selected,archived)
    if not selected() or not Popup.current(owner,nil) then return false end
    if NetworkLink.protected(host) then host:showWeReadDeviceProtection();return true end
    if not NetworkLink.available(host) then host:showOffline(_('Check cloud position'));return true end
    local sync=host.progress_sync
    local function syncing()
        return host._native_direct_position or host._offline_time_transfer_lock or host.source_upload and host.source_upload.job
            or sync and (sync.uploading or sync.pulling)
    end
    if host._native_position_review_ui or host.busy_message or syncing() then
        host:showInfo(_('A progress sync is still running. Wait for it to finish, then check again.'));return true
    end
    local task=new_task(host)
    local record,reason=task:pending()
    if reason then host:showInfo(error_text(reason));return true end
    if not require('weread.lib.pending_reading_positions').matches_review(row,record) then
        host:showInfo(_('The saved offline position changed. Please open it again.'));return true
    end
    local document=sync and sync.get_document()
    local marker=document and sync:_recovery_marker()
    local generation=sync and sync.navigation_generation
    return review(host,{task=task,owner=owner,current=function()
        return selected() and NetworkLink.available(host) and not syncing() and sync==host.progress_sync
            and (not sync or generation==sync.navigation_generation and document==sync.get_document()
                and (not document or marker==sync:_recovery_marker()))
    end,archived=archived},record,row.title or _('Previous book'))
end
return M

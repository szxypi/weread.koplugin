-- Native file chooser and cancellable upload; unknown outcomes stay pending.
local Model=require('weread.lib.personal_upload')
local Journal=require('weread.lib.personal_upload_journal')
local Access=require('weread.lib.native_read_access')
local NetworkLink=require('weread.lib.network_link')
local UI=require('ui/uimanager')
local Confirm=require('ui/widget/confirmbox')
local _=require('weread.lib.plugin_util').tr
local T=require('ffi/util').template
local M={}
local function owner(host)
    return {account=host.library_db and host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        document=host.ui and host.ui.document,file=host.ui and host.ui.document and host.ui.document.file,
        session=host._reader_session_gen}
end
local function current(host,ctx)
    local scope=ctx.owner
    return not host._weread_suspended and host._personal_upload_ui==ctx
        and scope.account~=nil and scope.account==(host.library_db and host.library_db:accountKey())
        and scope.epoch==(host.discovery_epoch or 0) and scope.document==(host.ui and host.ui.document)
        and scope.file==(host.ui and host.ui.document and host.ui.document.file) and scope.session==host._reader_session_gen
end
function M.cancel(host)
    local ctx=host._personal_upload_ui;host._personal_upload_ui=nil
    if not ctx then return end
    ctx.review=nil
    if host.personal_upload_worker then host.personal_upload_worker:cancel() end
    if ctx.dialog then UI:close(ctx.dialog);ctx.dialog=nil end
    if ctx.chooser then UI:close(ctx.chooser);ctx.chooser=nil end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
end
function M.network_disconnected(host)
    local ctx=host._personal_upload_ui
    if ctx and ctx.review then ctx.review.on_disconnect() end
end
local function message(host,kind)
    host:showInfo(kind=='login' and _('Check E-Ink authorization in account settings, then try again.')
        or kind=='unconfirmed' and _('The upload result is unconfirmed. Check the cloud bookshelf before clearing the pending record; it will not be sent again automatically.')
        or _('Could not upload this book. Check its format, size, login, network and storage, then try again.'))
end
local function confirmed(result,record)
    return type(result)=='table' and result.kind=='confirmed' and record.receipt
        and result.book_id==record.receipt.book_id and Model.observation(result.snapshot,record.receipt)=='confirmed'
end
local function save_confirmation(host,ctx,scope,record,snapshot)
    if not ctx.journal:owns(scope,record) then return false end
    local saved,accepted=pcall(host.library_db.cacheShelf,host.library_db,snapshot.books,snapshot.archive)
    if saved and accepted and ctx.journal:finish(scope,record) then
        host:applyShelfSnapshot(snapshot.books,snapshot.archive)
        return true
    end
    return false
end
local function worker(host)
    if not host.personal_upload_worker then
        local ok,value=pcall(function()
            return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=Model.MAX_RESULT,timeout=1800}
        end)
        if ok then host.personal_upload_worker=value end
    end
    return host.personal_upload_worker
end
local pending
local function review(host,ctx,record)
    if not NetworkLink.available(host) then host:showOffline(_('Verify upload in cloud bookshelf'));return end
    local selected=Access.capture(host.settings)
    if not selected or selected.renewal_pending then message(host,'login');return end
    if not ctx.journal:owns(selected.scope,record) then message(host,'unconfirmed');return end
    local ready=worker(host)
    if not ready then message(host,'unconfirmed');return end

    local dialog=ctx.dialog;ctx.dialog=nil;UI:close(dialog)
    local job={};ctx.review=job
    local function owns_view()
        return ctx.review==job and current(host,ctx) and Access.matches(host.settings,selected)
    end
    local function restore()
        if ctx.review~=job then return end
        local live=owns_view()
        ctx.review=nil;ready:cancel()
        if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
        ctx.busy=nil
        if live and ctx.journal:owns(selected.scope,record) then pending(host,ctx,record)
        elseif host._personal_upload_ui==ctx then M.cancel(host) end
    end
    job.on_disconnect=function()
        restore()
        if current(host,ctx) then host:showOffline(_('Verify upload in cloud bookshelf')) end
    end
    host:showBusy(_('Checking uploaded book…\nTap or press a key to cancel.'),restore);ctx.busy=host.busy_message
    local ok,started=pcall(ready.start,ready,function()
        return Model.review(host.client,host.settings,selected,ctx.journal,record,function()
            return owns_view() and NetworkLink.available(host)
        end)
    end,function(result)
        if ctx.review~=job then return end
        if not owns_view() or not ctx.journal:owns(selected.scope,record) then restore();return end
        if not NetworkLink.available(host) then job.on_disconnect();return end
        if not confirmed(result,record) then restore();message(host,'unconfirmed');return end
        local finished=save_confirmation(host,ctx,selected.scope,record,result.snapshot)
        M.cancel(host)
        host:showInfo(finished and _('Book uploaded and verified in the cloud bookshelf.')
            or _('The uploaded book was found, but the local confirmation could not be saved. Check the pending record.'))
    end)
    if ctx.review==job and (not ok or not started) then restore();message(host,'unconfirmed') end
end
pending=function(host,ctx,record)
    local dialog
    local buttons={
        {{text=_('Open cloud bookshelf'),callback=function()
            if not current(host,ctx) or ctx.dialog~=dialog then return end
            M.cancel(host);host:showBookshelf(false)
        end}},
        {{text=_('Clear pending upload record'),callback=function()
            if not current(host,ctx) or ctx.dialog~=dialog then return end
            ctx.dialog=nil;UI:close(dialog)
            local confirm
            confirm=Confirm:new{text=_('The previous upload may have completed. Check the cloud bookshelf first. Clear this local record? This does not resend or undo the upload.'),
                ok_text=_('Clear pending record'),cancel_callback=function() if current(host,ctx) then M.cancel(host) end end,
                ok_callback=function()
                    if not current(host,ctx) or ctx.dialog~=confirm then return end
                    local scope=host.settings:get_auth_scope();local cleared=scope and ctx.journal:finish(scope,record)
                    M.cancel(host);host:showInfo(cleared and _('Pending upload record cleared.') or _('Could not clear the pending upload record.'))
                end}
            ctx.dialog=confirm;UI:show(confirm)
        end}},
    }
    if record.receipt then
        table.insert(buttons,1,{{text=_('Verify upload in cloud bookshelf'),callback=function()
            if current(host,ctx) and ctx.dialog==dialog then review(host,ctx,record) end
        end}})
    end
    dialog=require('ui/widget/buttondialog'):new{title=_('Previous upload needs review'),buttons=buttons}
    ctx.dialog=dialog;UI:show(dialog)
end
local function start(host,ctx,input)
    if not current(host,ctx) then M.cancel(host);return false end
    if not host:isNetworkConnected() then M.cancel(host);host:showOffline(_('Upload local book'));return false end
    local selected=Access.capture(host.settings)
    if not selected or selected.renewal_pending then M.cancel(host);message(host,'login');return false end
    local record=ctx.journal:begin(selected.scope,input.path,input.size)
    if not record then M.cancel(host);message(host,'unconfirmed');return false end
    ctx.record=record;ctx.selected=selected
    host:showBusy(_('Uploading book…\nCancelling may leave the result unconfirmed.'),function()
        if current(host,ctx) then M.cancel(host);message(host,'unconfirmed') end
    end);ctx.busy=host.busy_message
    local ready=worker(host)
    if not ready then M.cancel(host);message(host,'unconfirmed');return false end
    local function guard()
        return current(host,ctx) and Access.matches(host.settings,selected)
    end
    local ok,started=pcall(ready.start,ready,
        function() return Model.run(host.client,host.settings,selected,input,ctx.journal,record,guard) end,function(result)
            local latest=guard() and ctx.journal:current_intent(selected.scope,record)
            if not latest then if host._personal_upload_ui==ctx then M.cancel(host) end;return end
            if confirmed(result,latest) then
                local finished=save_confirmation(host,ctx,selected.scope,latest,result.snapshot)
                local notice=finished and _('Book uploaded and verified in the cloud bookshelf.')
                    or _('The uploaded book was found, but the local confirmation could not be saved. Check the pending record.')
                if finished then
                    local ok,linked=pcall(function()
                        return require('weread.lib.personal_original').remember(host,result.book_id,input,result.source_sha256)
                    end)
                    if input.name:lower():match('%.pdf$') then
                        notice=ok and linked and _('Book uploaded. Its original PDF is available in book details for local reading without cloud sync.')
                            or _('Book uploaded, but its original PDF could not be linked for local reading.')
                    elseif ok and linked then
                        notice=_('Book uploaded. Its original file is available for local reading in book details.')
                    end
                end
                M.cancel(host);host:showInfo(notice)
                return
            end
            local unsent=not latest.receipt and type(result)=='table' and result.put_attempted==false and result.notify_attempted==false
            local finished=unsent and ctx.journal:finish(selected.scope,latest)
            local kind=finished and result.kind or 'unconfirmed'
            M.cancel(host);message(host,kind)
        end)
    if not ok or not started then M.cancel(host);message(host,'unconfirmed');return false end
    return true
end
function M.choose(host,ctx,path)
    if not current(host,ctx) then return end
    local captured,input=pcall(Model.capture,path)
    if not captured or not input then M.cancel(host);host:showInfo(_('Choose an EPUB, PDF, MOBI, TXT or AZW3 file up to 200 MiB.'));return end
    local text=T(_('Upload “%1” to your cloud bookshelf?\n\nThe original file remains on this device.'),input.name)
    if input.name:lower():match('%.pdf$') then
        text=text..'\n\n'.._('WeRead conversion may change PDF layout or omit images.')
    end
    local dialog
    dialog=Confirm:new{text=text,
        ok_text=_('Upload'),cancel_callback=function() if current(host,ctx) then M.cancel(host) end end,
        ok_callback=function()
            if not current(host,ctx) or ctx.dialog~=dialog then return end
            ctx.dialog=nil;UI:close(dialog);start(host,ctx,input)
        end}
    ctx.dialog=dialog;UI:show(dialog)
end
function M.open(host)
    M.cancel(host)
    if not host.library_db or not host.library_db:accountKey() then message(host,'login');return false end
    local scope=host.settings:get_auth_scope()
    if not scope or not host.settings:auth_scope_matches(scope) then message(host,'login');return false end
    local ctx={owner=owner(host),journal=Journal:new(host.settings,host.client)};host._personal_upload_ui=ctx
    local record,reason=ctx.journal:read(scope)
    if not record then M.cancel(host);message(host,reason=='session_changed' and 'login' or 'unconfirmed');return false end
    if record.phase=='pending' then pending(host,ctx,record);return true end
    if not Access.capture(host.settings) then M.cancel(host);message(host,'login');return false end
    local root=host.ui and host.ui.file_chooser and host.ui.file_chooser.path
        or G_reader_settings and G_reader_settings:readSetting('home_dir') or '/'
    local chooser
    chooser=require('ui/widget/pathchooser'):new{path=root,select_directory=false,select_file=true,file_filter=Model.accepts_name,
        title=_('Choose a book to upload'),onConfirm=function(path)
            if not current(host,ctx) or ctx.chooser~=chooser then return end
            ctx.chooser=nil;UI:nextTick(function() if current(host,ctx) then M.choose(host,ctx,path) end end)
        end}
    local close=chooser.onCloseWidget
    chooser.onCloseWidget=function(instance,...)
        if current(host,ctx) and ctx.chooser==instance then ctx.chooser=nil;M.cancel(host) end
        if close then return close(instance,...) end
    end
    ctx.chooser=chooser;UI:show(chooser);return true
end
return M

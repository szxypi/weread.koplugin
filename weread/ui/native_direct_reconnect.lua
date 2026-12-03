-- KOReader saves the local page; this account-bound reminder never grants
-- authority to send a cloud position.
local UI=require('ui/uimanager')
local Context=require('weread.lib.source_context')
local LocalExport=require('weread.lib.local_export')
local Path=require('weread.lib.native_direct_path')
local Contract=require('weread.lib.native_position_contract')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}
local CHECKPOINT_DELAY=60
local CHECKPOINT_RETRY_DELAY=15
local CHECKPOINT_RETRIES=2
local function same_entry(entry,record)
    return type(entry)=='table' and type(record)=='table' and record.file_id==entry.file_id
        and record.book_id==entry.book_id and record.chapter_uid==entry.chapter_uid
        and record.version==entry.book_version and record.source_sha256==entry.source_sha256
        and record.key==entry.key and record.copy==entry.copy
end

local function online(host)
    local method=host.isNetworkConnected or host.isNetworkOnline
    if type(method)~='function' then return false end
    local ok,value=pcall(method,host)
    return ok and value==true
end
local function location(ctx)
    return Context.location(ctx.document,ctx.reader.view and ctx.reader.view.view_mode or 'page')
end
local function local_only(ctx)
    return ctx.offline or ctx.service_unavailable
end
local function same_reader(host,ctx)
    return host._native_direct_reconnect==ctx and host.ui==ctx.reader and ctx.reader.document==ctx.document
        and ctx.document.file==ctx.file and (host._reader_session_gen or 0)==ctx.session
end
local function current(host,ctx)
    if not same_reader(host,ctx)
        or not host.settings:auth_scope_matches(ctx.scope) or not host.library_db
        or host.library_db:accountKey()~=ctx.account or not Open.exact_active_file(host,ctx.file) then return false end
    return true
end
local function dismiss(ctx)
    if ctx.task then UI:unschedule(ctx.task);ctx.task=nil end
    if ctx.dialog then local dialog=ctx.dialog;ctx.dialog=nil;UI:close(dialog) end
    ctx.replace_token=nil
end
local function cancel_autosave(ctx)
    if ctx.autosave_task then UI:unschedule(ctx.autosave_task);ctx.autosave_task=nil end
end
local function warn(host)
    if host.showTransientInfo then
        host:showTransientInfo(_('Could not save the offline sync reminder. Your local reading page is kept.'),3)
    end
end
local function visible(host,ctx,point)
    local ok,value=pcall(function()
        if ctx.reader.view and ctx.reader.view.view_mode=='scroll' then
            local get_height=host.progress_sync and host.progress_sync.get_viewport_height
            local height=get_height and get_height() or ctx.reader.view.dimen and ctx.reader.view.dimen.h
            local geometry=require('weread.lib.reader_position')
            local frame=geometry.snapshot(ctx.document,'scroll',height)
            return geometry.contains_anchor(ctx.document,frame,point)
        end
        return ctx.document:isXPointerInCurrentPage(point)
    end)
    return ok and value==true
end
local function flush_page(ctx,point,guard)
    local config=ctx.reader.doc_settings
    if not config then return false end
    local previous=config:readSetting('last_xpointer')
    config:saveSetting('last_xpointer',point.xpointer)
    local ok,saved=pcall(config.flush,config,nil,true)
    if ok and saved and guard() then return true end
    if previous then config:saveSetting('last_xpointer',previous) else config:delSetting('last_xpointer') end
    return false
end
local function can_replace_reminder(ctx)
    return not ctx.conflict and (not ctx.record or ctx.autosave_record==ctx.record)
end
function M.checkpoint(host,replace_conflict,force,idle)
    local ctx=host._native_direct_reconnect
    if not ctx then return nil end
    local required=force or local_only(ctx) and ctx.dirty or ctx.pending_dirty
    if not required and not idle then return nil end
    if ctx.conflict and not (replace_conflict or idle) then return false end
    local point=location(ctx)
    -- The reader's sidecar and the comparison reminder can advance separately.
    local save_page=idle and point and not Context.same_location(ctx.flushed_page,point)
    local save_backup=idle and (save_page or Context.same_location(ctx.home_backup_retry,point))
    local save_reminder=required and (replace_conflict or can_replace_reminder(ctx))
    -- Reconnection can finish its local checkpoint while an older reminder
    -- remains available for explicit review.
    local preserve_reminder=idle and ctx.pending_dirty and not save_reminder
    if not save_backup and not save_reminder and not preserve_reminder then return nil end
    if not point or not ctx.entry or not current(host,ctx)
        or ctx.pending_dirty and not Context.same_location(ctx.unsaved,point) then return false end
    local identity=require('weread.lib.book_file_identity').read_document(ctx.document,ctx.entry.book_id)
    if identity.file_id~=ctx.entry.file_id or identity.book_id~=ctx.entry.book_id
        or identity.book_version~=ctx.entry.book_version then return false end
    local lease=require('weread.lib.native_direct_cache').acquire(host.settings,ctx.scope.vid,ctx.entry.book_id)
    if not lease then return false end
    local restored=ctx.restored_reminder
    local function guard() return lease:owns() and current(host,ctx) and Context.same_location(point,location(ctx)) end
    if save_page then
        if not guard() or not flush_page(ctx,point,guard) then lease:release();return false end
        ctx.flushed_page=point
        ctx.saved_page=point
    end
    if save_backup then
        if not guard() then lease:release();return false end
        local home=package.loaded['weread.ui.native_home_resume']
        if home then
            local ok,saved=pcall(home.save_checkpoint,host,ctx.entry,point,guard)
            ctx.home_backup_retry=(not ok or saved==false) and point or nil
        end
        if not guard() then lease:release();return false end
    end
    if not save_reminder then
        lease:release()
        if preserve_reminder then ctx.pending_dirty,ctx.unsaved,ctx.attempted_pending=false,nil,nil end
        return true,save_page
    end
    local estimate
    if ctx.weights then
        local viewport=require('weread.lib.reader_progress_context').capture(host)
        if viewport then
            estimate=require('weread.lib.native_direct_catalog_store').estimate_from_weights(ctx.weights,viewport.percent)
        end
    end
    local expected=restored and restored.record or ctx.record
    local render_sha256=ctx.render_sha256 or restored and restored.record.render_sha256
        or ctx.record and ctx.record.xpointer==point.xpointer and ctx.record.render_sha256
    local function owns_reminder()
        return guard() and (not restored or ctx.restored_reminder==restored and ctx.entry.copy==restored.copy
            and Open.matches_opened_file(ctx.file,restored.stamp))
    end
    local ok,saved=pcall(require('weread.lib.native_direct_pending').save,host.library_db,host.settings,ctx.scope,
        ctx.entry,point.xpointer,owns_reminder,expected,estimate,idle and 0 or nil,render_sha256)
    lease:release()
    if not ok then return false end
    if not saved then return false end
    ctx.record={file_id=ctx.entry.file_id,book_id=ctx.entry.book_id,chapter_uid=ctx.entry.chapter_uid,
        version=ctx.entry.book_version,source_sha256=ctx.entry.source_sha256,key=ctx.entry.key,
        copy=ctx.entry.copy,xpointer=point.xpointer,render_sha256=render_sha256}
    ctx.autosave_record=ctx.record;ctx.restored_reminder=nil
    cancel_autosave(ctx)
    ctx.pending_dirty=false;ctx.unsaved=nil;ctx.attempted_pending=nil;ctx.conflict=nil
    ctx.saved_page=point
    if local_only(ctx) then ctx.baseline=point;ctx.dirty=false end
    return true,true
end
local function can_autosave(ctx)
    return ctx.entry and ctx.reminder_loaded and (local_only(ctx) or ctx.pending_dirty or ctx.home_backup_retry)
end
local function schedule_autosave(host,ctx,delay,point)
    if ctx.autosave_task or not can_autosave(ctx) then return end
    if not ctx.pending_dirty and not ctx.home_backup_retry and (not ctx.dirty or not can_replace_reminder(ctx))
        and Context.same_location(ctx.flushed_page,point or location(ctx)) then return end
    -- Keep one deadline across repeated page turns and a bounded retry when
    -- the local store is temporarily busy.
    local remaining=CHECKPOINT_RETRIES-(ctx.pending_dirty and 1 or 0)
    local function save()
        if ctx.autosave_task~=save then return end
        ctx.autosave_task=nil
        -- A retry of the local backup can finish while the online reminder is open.
        local backup_only=ctx.home_backup_retry and not local_only(ctx) and not ctx.pending_dirty
        if not current(host,ctx) or host._weread_suspended or not can_autosave(ctx)
            or not ctx.pending_dirty and ((ctx.dialog or ctx.task) and not backup_only
                or not ctx.home_backup_retry and not ctx.service_unavailable and online(host)) then return end
        local pending=ctx.pending_dirty
        local waiting=pending and ctx.pending
        if pending then ctx.attempted_pending=ctx.unsaved end
        local saved,position_saved=M.checkpoint(host,false,false,true)
        if position_saved and (not pending or waiting) then ctx.dismissed=nil end
        if saved and waiting and not ctx.pending_dirty and online(host) then M.connected(host) end
        if (saved==false or ctx.home_backup_retry) and remaining>0 then
            remaining=remaining-1
            ctx.autosave_task=save
            UI:scheduleIn(CHECKPOINT_RETRY_DELAY,save)
        end
    end
    ctx.autosave_task=save
    UI:scheduleIn(delay or CHECKPOINT_DELAY,save)
end
local function checkpoint_reconnect(host,ctx,point)
    if not ctx.pending_dirty or not ctx.entry or ctx.autosave_task or ctx.attempted_pending==ctx.unsaved then return end
    ctx.attempted_pending=ctx.unsaved
    local saved=M.checkpoint(host,false,false,true)
    if saved==false then warn(host) end
    if saved==false or ctx.home_backup_retry then schedule_autosave(host,ctx,CHECKPOINT_RETRY_DELAY,point) end
end
local function offer_replace(host,ctx,entry,point)
    if not point or not ctx.record or ctx.pending_dirty and not Context.same_location(ctx.unsaved,point) then
        warn(host);return false
    end
    dismiss(ctx)
    local previous=ctx.record;local token={point=point,record=previous}
    local unresolved=ctx.pending_dirty or ctx.offline and ctx.dirty
    ctx.replace_token=token
    if unresolved then ctx.conflict=token end
    local dialog
    local function valid()
        return current(host,ctx) and not host._weread_suspended and ctx.entry==entry
            and ctx.record==previous and ctx.replace_token==token
            and (not unresolved or ctx.conflict==token) and Context.same_location(point,location(ctx))
    end
    local function close()
        if ctx.dialog==dialog then ctx.dialog=nil;ctx.pending=nil;ctx.replace_token=nil;UI:close(dialog) end
    end
    dialog=require('ui/widget/confirmbox'):new{
        text=_('This chapter already has an offline reminder. Save the current page and replace that reminder? The cloud position will not change.'),
        ok_text=_('Save current page'),cancel_text=_('Keep previous reminder'),keep_dialog_open=true,
        cancel_callback=function() if ctx.dialog==dialog then ctx.dialog=nil;ctx.pending=nil;ctx.replace_token=nil end end,
        ok_callback=function()
            if ctx.dialog~=dialog or not valid() then close();return end
            local saved=M.checkpoint(host,true,true);close()
            if not saved then warn(host);return end
            ctx.dismissed=nil;ctx.pending=location(ctx);M.connected(host,true)
        end,
    }
    ctx.pending=point;ctx.dialog=dialog;UI:show(dialog)
    return true
end
function M.open_manual(host,entry,record)
    local ctx=host._native_direct_reconnect
    if not ctx and M.ready(host) then ctx=host._native_direct_reconnect end
    if not ctx or not current(host,ctx) or host._weread_suspended
        or not require('weread.lib.native_direct_cache').valid_entry(entry,entry and entry.book_id,ctx.scope.vid)
        or record~=nil and not same_entry(entry,record) then return false end
    local identity=require('weread.lib.book_file_identity').read_document(ctx.document,entry.book_id)
    if identity.book_id~=entry.book_id or identity.file_id~=entry.file_id
        or identity.book_version~=entry.book_version then return false end
    local accepted=ctx.autosave_record and ctx.record==ctx.autosave_record and same_entry(entry,ctx.record)
        and record and record.xpointer==ctx.record.xpointer
    ctx.entry=entry;ctx.record=record;ctx.autosave_record=accepted and record or nil
    ctx.reminder_loaded=true
    if ctx.pending_dirty or local_only(ctx) and ctx.dirty then
        if ctx.record then
            return offer_replace(host,ctx,entry,location(ctx))
        end
        if M.checkpoint(host)~=true then warn(host);return false end
    end
    if not ctx.record then
        if host.showInfo then host:showInfo(_('No verified offline position reminder is available for this chapter.')) end
        return false
    end
    ctx.conflict=nil
    dismiss(ctx);ctx.dismissed=nil;ctx.pending=location(ctx)
    if not ctx.pending then return false end
    return M.connected(host,true)
end
function M.bind(host,entry,record,weights,reminder_loaded,render_sha256,rebound_record)
    local ctx=host._native_direct_reconnect
    if not ctx or not current(host,ctx) then return end
    if weights or not ctx.entry or ctx.entry.file_id~=entry.file_id then ctx.weights=weights end
    if render_sha256 or not ctx.entry or ctx.entry.file_id~=entry.file_id or ctx.entry.key~=entry.key
        or ctx.entry.copy~=entry.copy then ctx.render_sha256=render_sha256 end
    ctx.entry=entry
    if not ctx.restored_reminder and same_entry(entry,record)
        and not (ctx.autosave_record and ctx.autosave_record==ctx.record) then
        ctx.record=record
        -- A successful exact-copy rebind lets a later page turn advance that
        -- row. Other older reminders on a different page remain reviewable.
        if record==rebound_record or ctx.baseline.xpointer==record.xpointer
            or not ctx.dirty and visible(host,ctx,record.xpointer) then
            ctx.autosave_record=record
        end
    end
    if reminder_loaded and not ctx.reminder_loaded then
        ctx.reminder_loaded=true;ctx.attempted_pending=nil
    end
    checkpoint_reconnect(host,ctx)
    if not ctx.pending_dirty then schedule_autosave(host,ctx) end
    if ctx.record and online(host) and not ctx.offline and not ctx.dismissed then
        ctx.pending=location(ctx);M.connected(host)
    end
end
function M.restored_copy(host,entry,record,stamp)
    local ctx=host._native_direct_reconnect
    if not ctx or ctx.entry~=entry or ctx.pending_dirty or ctx.conflict or not current(host,ctx) then return end
    local point=location(ctx)
    if not point then return end
    cancel_autosave(ctx)
    ctx.baseline=point;ctx.dirty=false
    -- Keep the old row intact until the reader turns a page and saves it.
    ctx.restored_reminder=entry and record and stamp and record.copy~=entry.copy
        and {record=record,copy=entry.copy,stamp=stamp} or nil
    if ctx.restored_reminder then ctx.record=nil;ctx.autosave_record=nil end
    schedule_autosave(host,ctx)
end
function M.synced(host,entry,point)
    local ctx=host._native_direct_reconnect
    if not ctx or not ctx.entry or ctx.entry.file_id~=entry.file_id or not current(host,ctx)
        or not Context.same_location(point,location(ctx)) then return end
    ctx.saved_page=point
    if ctx.service_unavailable then
        if not ctx.home_backup_retry then cancel_autosave(ctx) end
        ctx.service_unavailable=nil;ctx.baseline=point;ctx.dirty=false
    end
    if ctx.pending_dirty and Context.same_location(ctx.unsaved,point) then
        ctx.pending_dirty=false;ctx.unsaved=nil;ctx.attempted_pending=nil
    end
    if not same_entry(entry,ctx.record) then return end
    if ctx.conflict then
        ctx.conflict=nil;ctx.pending_dirty=false;ctx.unsaved=nil;ctx.dirty=false;ctx.baseline=point
    end
    if not visible(host,ctx,ctx.record.xpointer) then return end
    local record=ctx.record
    local function guard() return current(host,ctx) and Context.same_location(point,location(ctx)) end
    if require('weread.lib.native_direct_pending').remove(host.library_db,host.settings,ctx.scope,entry,record,guard) then
        ctx.record=nil;ctx.autosave_record=nil;ctx.dismissed=nil
    end
end
function M.cancel(host)
    local ctx=host._native_direct_reconnect
    if not ctx then return end
    host._native_direct_reconnect=nil;cancel_autosave(ctx);dismiss(ctx)
end
function M.position_check_started(host)
    local ctx=host._native_direct_reconnect
    if ctx and same_reader(host,ctx) and (ctx.task or ctx.dialog) then
        dismiss(ctx);ctx.pending=nil;ctx.dismissed=true
    end
end
function M.settings_saving(host)
    local ctx=host._native_direct_reconnect
    if ctx and ctx.flushed_page and same_reader(host,ctx)
        and not Context.same_location(ctx.flushed_page,location(ctx)) then
        -- KOReader is about to write its own position. This event offers no
        -- flush result, so stop treating the previous page as durable.
        ctx.flushed_page=nil
    end
end
function M.ready(host)
    M.cancel(host)
    local reader=host.ui;local doc=reader and reader.document;local file=doc and doc.file
    local scope=host.settings:get_auth_scope();local db=host.library_db
    if not Path.contains(host.settings,file) or type(scope)~='table' or not db or not db:accountKey()
        or db:accountKey()~=Contract.account_key(scope.vid) or not host.settings:auth_scope_matches(scope)
        or not Open.exact_active_file(host,file) then return false end
    local ctx={reader=reader,document=doc,file=file,scope=scope,account=db:accountKey(),
        session=host._reader_session_gen or 0,offline=LocalExport.in_local_resume(host) or not online(host)}
    ctx.baseline=location(ctx)
    if not ctx.baseline then return false end
    ctx.saved_page=ctx.baseline
    ctx.flushed_page=ctx.baseline
    host._native_direct_reconnect=ctx
    return true
end
function M.view_changed(host)
    local ctx=host._native_direct_reconnect
    if not ctx then return end
    -- Page events only update local, in-memory state. Recheck the account
    -- before showing a prompt or opening a position operation, not per page.
    if not same_reader(host,ctx) then M.cancel(host);return end
    local now=location(ctx)
    if not now then M.cancel(host);return end
    if ctx.home_backup_retry and not Context.same_location(ctx.home_backup_retry,now) then ctx.home_backup_retry=nil end
    local pending_changed=ctx.pending_dirty and not Context.same_location(ctx.unsaved,now)
    if ctx.pending and not Context.same_location(ctx.pending,now) then
        local waiting=pending_changed and not ctx.dialog
        dismiss(ctx);ctx.pending=waiting and now or nil
        if not waiting and ctx.record then ctx.dismissed=true end
    end
    if pending_changed then
        -- Carry the unfinished local write forward without moving its deadline.
        ctx.unsaved=now
        schedule_autosave(host,ctx,CHECKPOINT_RETRY_DELAY,now)
    end
    if local_only(ctx) or not online(host) then
        if not ctx.service_unavailable then ctx.offline=true end
        ctx.dirty=not Context.same_location(ctx.baseline,now)
        if not ctx.pending_dirty then
            if not ctx.dirty then ctx.conflict=nil end
            schedule_autosave(host,ctx,nil,now)
        end
    else
        ctx.baseline=now
        if ctx.pending_dirty then return end
        local config=host.settings:get('sync',{})
        if ctx.record and not ctx.dismissed and type(config)=='table' and config.pull_on_open==true then
            ctx.pending=now;M.connected(host)
        end
    end
end
function M.service_unavailable(host,entry)
    local ctx=host._native_direct_reconnect
    if not ctx or not current(host,ctx) or host._weread_suspended
        or ctx.entry and ctx.entry.file_id~=entry.file_id then return end
    if not ctx.service_unavailable then
        if not ctx.offline then ctx.baseline=ctx.saved_page end
        ctx.service_unavailable=true
    end
    M.view_changed(host)
end
function M.disconnected(host)
    local ctx=host._native_direct_reconnect
    if not ctx then return end
    if not current(host,ctx) then M.cancel(host);return end
    dismiss(ctx)
    if not local_only(ctx) then ctx.baseline=location(ctx);ctx.dirty=false end
    if not ctx.baseline then M.cancel(host);return end
    ctx.offline=true;ctx.service_unavailable=nil
end
function M.suspend(host)
    local ctx=host._native_direct_reconnect
    if ctx then
        cancel_autosave(ctx)
        local save_local=local_only(ctx) or ctx.pending_dirty or ctx.home_backup_retry~=nil
        if M.checkpoint(host,false,false,save_local)==false then warn(host) end
        dismiss(ctx)
    end
end
function M.resume(host)
    local ctx=host._native_direct_reconnect
    if not ctx or host._weread_suspended then return end
    if not current(host,ctx) then M.cancel(host);return end
    ctx.attempted_pending=nil
    local connected
    if not ctx.service_unavailable and online(host) then connected=M.connected(host) end
    if host._native_direct_reconnect==ctx then schedule_autosave(host,ctx,CHECKPOINT_RETRY_DELAY) end
    return connected
end
function M.connected(host,manual)
    local ctx=host._native_direct_reconnect
    if not ctx then return end
    if not current(host,ctx) then M.cancel(host);return end
    if host._weread_suspended or not manual
        and (LocalExport.in_local_resume(host) or ctx.service_unavailable or not online(host)) then return end
    local now=location(ctx)
    if not now then M.cancel(host);return end
    local settings=host.settings:get('sync',{})
    if not manual then
        local was_offline=ctx.offline
        local changed=ctx.offline and ctx.dirty and not Context.same_location(ctx.baseline,now)
        if ctx.offline and not ctx.pending_dirty then cancel_autosave(ctx) end
        if ctx.offline and not ctx.autosave_task then ctx.attempted_pending=nil end
        ctx.offline=false;ctx.baseline=now;ctx.dirty=false
        if changed then ctx.pending=now;ctx.unsaved=now;ctx.pending_dirty=true end
        checkpoint_reconnect(host,ctx,now)
        if was_offline and ctx.home_backup_retry then schedule_autosave(host,ctx,CHECKPOINT_RETRY_DELAY,now) end
        if type(settings)~='table' or settings.pull_on_open~=true then
            if not ctx.pending_dirty then ctx.pending=nil end
            return
        end
    end
    if not ctx.pending and ctx.record and not ctx.dismissed then ctx.pending=now end
    if not ctx.pending or not Context.same_location(ctx.pending,now) then ctx.pending=nil;return end
    if not manual and ctx.pending_dirty then return end
    if ctx.dialog or ctx.task then return end
    local snapshot,expected_entry,expected_record=ctx.pending,ctx.entry,ctx.record
    local function same_record(record)
        return record==expected_record or expected_record and same_entry(expected_entry,record)
            and record.xpointer==expected_record.xpointer
    end
    local function same_prompt()
        if not same_reader(host,ctx) or host._weread_suspended or host._native_direct_position
            or ctx.entry~=expected_entry and not same_entry(ctx.entry,expected_record) or not same_record(ctx.record)
            or not Context.same_location(snapshot,location(ctx)) then return false end
        if manual then return true end
        local config=host.settings:get('sync',{})
        return not ctx.pending_dirty and not ctx.service_unavailable and not LocalExport.in_local_resume(host)
            and online(host) and type(config)=='table' and config.pull_on_open==true
    end
    local function valid() return same_prompt() and current(host,ctx) end
    local delay,waited=.5,false
    local function matching_reminder()
        if not waited or not expected_record then return true end
        local saved=require('weread.lib.native_direct_pending').read(host.library_db,host.settings,ctx.scope,expected_entry,valid)
        return same_record(saved)
    end
    local function abandon()
        if Context.same_location(snapshot,ctx.pending) then ctx.pending=nil;ctx.dismissed=true end
    end
    local function show()
        if ctx.task~=show then return end
        ctx.task=nil
        if not Context.same_location(snapshot,ctx.pending) or not same_prompt() then abandon();return end
        if host.busy_message then
            -- Avoid rereading settings from disk while another operation owns
            -- the screen. Verify the durable reminder once the window closes.
            local scope=host.settings:get_auth_scope()
            if not scope or scope.vid~=ctx.scope.vid or scope.epoch~=ctx.scope.epoch or not host.library_db
                or host.library_db:accountKey()~=ctx.account then abandon();return end
            waited=true;ctx.task=show
            UI:scheduleIn(delay,show)
            delay=math.min(delay*2,2)
            return
        end
        if not current(host,ctx) or not matching_reminder() then abandon();return end
        local dialog
        local function choose(action)
            if ctx.dialog~=dialog then return end
            local allowed=valid() and (not action or matching_reminder())
            ctx.dialog=nil;ctx.pending=nil;ctx.dismissed=true;UI:close(dialog)
            if allowed and action=='replace' and ctx.record and ctx.entry and not ctx.pending_dirty then
                offer_replace(host,ctx,ctx.entry,snapshot)
            elseif allowed and action=='discard' and ctx.record and ctx.entry and not ctx.pending_dirty then
                local record,entry=ctx.record,ctx.entry
                local confirm
                local function close_confirm()
                    if ctx.dialog==confirm then ctx.dialog=nil;ctx.pending=nil;UI:close(confirm) end
                end
                local function cancel_confirm()
                    if ctx.dialog==confirm then ctx.dialog=nil;ctx.pending=nil end
                end
                confirm=require('ui/widget/confirmbox'):new{
                    text=_('Remove this offline position reminder? The local reading page and cloud position will not change.'),
                    ok_text=_('Remove reminder'),cancel_text=_('Keep reminder'),keep_dialog_open=true,
                    cancel_callback=cancel_confirm,
                    ok_callback=function()
                        if ctx.dialog~=confirm or ctx.record~=record or ctx.pending_dirty or not valid() then close_confirm();return end
                        local function guard()
                            return ctx.dialog==confirm and ctx.record==record and not ctx.pending_dirty and valid()
                        end
                        local called,removed=pcall(require('weread.lib.native_direct_pending').remove,
                            host.library_db,host.settings,ctx.scope,entry,record,guard)
                        close_confirm()
                        if called and removed then ctx.record=nil;ctx.autosave_record=nil;ctx.conflict=nil end
                        if host.showInfo then host:showInfo(_(called and removed and 'Offline reminder removed.'
                            or 'Could not remove the offline reminder. It was kept.')) end
                    end,
                }
                ctx.pending=snapshot;ctx.dialog=confirm;UI:show(confirm)
            elseif allowed and action=='restore' and ctx.record and ctx.entry then
                local saved=require('weread.lib.native_direct_pending').read(host.library_db,host.settings,ctx.scope,
                    ctx.entry,function() return valid() and ctx.record~=nil end)
                if not same_entry(ctx.entry,saved) or saved.xpointer~=ctx.record.xpointer then
                    if host.showInfo then host:showInfo(_('The saved offline position changed. Please open it again.')) end
                    return
                end
                local identity=require('weread.lib.book_file_identity').read_document(ctx.document,ctx.entry.book_id)
                local ok,found=pcall(ctx.document.isXPointerInDocument,ctx.document,ctx.record.xpointer)
                if identity.file_id==ctx.entry.file_id and identity.book_id==ctx.entry.book_id
                    and identity.book_version==ctx.entry.book_version and ok and found then
                    local moved=require('weread.lib.reader_position').goto_xpointer(ctx.reader,ctx.record.xpointer)
                    if moved and current(host,ctx) and visible(host,ctx,ctx.record.xpointer) then
                        ctx.dismissed=nil;ctx.pending=location(ctx)
                        ctx.autosave_record=ctx.record;ctx.conflict=nil
                        if manual and local_only(ctx) then
                            ctx.baseline=ctx.pending;ctx.dirty=false
                        end
                        M.connected(host,manual);return
                    end
                end
                if host.showInfo then host:showInfo(_('Could not confirm the saved offline position. Please check the current page.')) end
            elseif allowed and action then
                if online(host) then require('weread.ui.native_direct_navigation').open_position(host,action)
                elseif host.showOffline then host:showOffline(_('Check native reading position')) end
            end
        end
        local restore=ctx.record and not ctx.pending_dirty and not visible(host,ctx,ctx.record.xpointer)
        local buttons={}
        if restore then
            buttons={{{text=_('Open offline position'),id='reconnect_restore',callback=function() choose('restore') end}},
                {{text=_('Save current page instead'),id='reconnect_replace',callback=function() choose('replace') end}}}
        elseif online(host) then
            buttons={{{text=_('Compare cloud position'),id='reconnect_cloud',callback=function() choose('cloud') end}},
                {{text=_('Sync this page'),id='reconnect_upload',callback=function() choose('upload') end}}}
        end
        if ctx.record and not ctx.pending_dirty then
            buttons[#buttons+1]={{text=_('Remove offline reminder'),id='reconnect_discard',callback=function() choose('discard') end}}
        end
        buttons[#buttons+1]={{text=_('Later'),id='reconnect_later',callback=function() choose() end}}
        dialog=require('ui/widget/buttondialog'):new{
            title=restore and _('This chapter has an offline reminder for a different page.')
                or not online(host) and _('The saved offline position is on this page.')
                or _('You changed pages offline. Your local page is kept. Compare with the cloud or sync this page?'),
            buttons=buttons,
            close_callback=function() if ctx.dialog==dialog then ctx.dialog=nil;ctx.pending=nil;ctx.dismissed=true end end,
        }
        ctx.dialog=dialog;UI:show(dialog)
    end
    ctx.task=show;UI:scheduleIn(.2,show)
    return true
end
return M

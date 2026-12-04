-- Native personal-thought editor. Local drafts survive cancellation; a
-- pending dispatch is recovered only by GET, never by replaying its body.
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local Contract=require('weread.lib.thought_edit_contract')
local Store=require('weread.lib.thought_edit_store')
local NetworkLink=require('weread.lib.network_link')
local CloudRequest=require('weread.ui.cloud_note_request')
local _=require('weread.lib.plugin_util').tr
local M={}
local DRAFT_RESULT_LIMIT=6*Contract.MAX_CONTENT+8192 -- JSON escaping and bounded draft metadata.
local AUTOSAVE_DELAY=2
local RECOVERY_SAVED='Recovery copy saved. Open Local thought drafts to recover the text.'
local DELETION_TITLE='Thought deletion request'
-- Reserve a slot while input is open, so closing a widget can always keep its
-- text after a failed write. Slots survive ReaderUI/FileManager replacement.
local recovery_slots={}
function M.can_create(row,local_draft)
    if type(row)=='table' and row.selection then
        return require('weread.lib.selection_reference').valid(row,row.source and row.source.book_id,local_draft)
    end
    return type(row)=='table' and require('weread.lib.my_mark_target').can_locate(row)
        and type(row.markText)=='string' and #row.markText<=4096
end
function M.can_edit(row) return type(row)=='table' and Contract.key(row.reviewId) and (row.isPrivate==0 or row.isPrivate==1) end
local function store(host) return Store:new(host.library_db,host.client) end
local function alive(ctx) return ctx.owner.editor==ctx and ctx.current(ctx.host,ctx.owner) end
local function connected(ctx) return alive(ctx) and NetworkLink.available(ctx.host) end
local function local_current(ctx)
    return ctx.owner.account~=nil and ctx.owner.account==ctx.host.library_db:accountKey()
        and ctx.host.settings:auth_scope_matches(ctx.owner.scope)
end
local function drafts_changed(host,book)
    local display=package.loaded['weread.ui.personal_marks']
    if display then display.drafts_changed(host,book) end
end
local function draft_book(ctx)
    return ctx.draft_only and ctx.draft.book_id or ctx.owner.id
end
local function recovery_store(ctx)
    if not ctx.recovery_store then
        ctx.recovery_store=require('weread.lib.thought_recovery_store'):new(ctx.host.settings.data_dir,ctx.owner.account)
    end
    return ctx.recovery_store
end
local function clear_checkpoint(slot)
    slot.content,slot.id,slot.revision,slot.checkpoint_text,slot.autosaved=nil,nil,nil,nil,nil
end

local function clear_reverted_input(ctx)
    local slot=ctx.recovery_slot
    if slot and slot.autosaved and local_current(ctx) and recovery_store(ctx):remove(slot) then
        clear_checkpoint(slot)
    end
end

local function save(ctx,text)
    if not Contract.valid_content(text) then return false,'invalid_content' end
    if not local_current(ctx) then return false end
    local book_id=draft_book(ctx)
    local slot=ctx.recovery_slot
    local checkpoint=slot and slot.id and slot or nil
    local draft=ctx.journal:save_draft(book_id,ctx.operation,ctx.reference_id,ctx.base_hash,text,
        ctx.draft and ctx.draft.token or false,checkpoint)
    if not draft then return false end
    ctx.draft,ctx.text,ctx.saved_input=draft,text,text
    if checkpoint then recovery_store(ctx):remove(checkpoint) end
    if slot then clear_checkpoint(slot) end
    if ctx.draft_only or ctx.reference.selection then drafts_changed(ctx.host,book_id) end
    return true
end
local function save_input_changes(ctx,text)
    if text==ctx.saved_input then clear_reverted_input(ctx);return true end
    return save(ctx,text)
end
local function checkpoint_recovery(ctx,text,reason)
    local slot=ctx.recovery_slot
    if reason=='invalid_content' or not slot or not slot.account then return false end
    slot.content=text
    slot.book_id,slot.operation,slot.reference_id,slot.base_hash=draft_book(ctx),ctx.operation,ctx.reference_id,ctx.base_hash
    slot.token=ctx.draft and ctx.draft.token or false
    if not local_current(ctx) then return false end
    local recovery=recovery_store(ctx)
    if text~=slot.checkpoint_text or not recovery:matches(slot) then
        local saved_copy=recovery:put(slot)
        if not saved_copy then return false end
        slot.id,slot.revision,slot.checkpoint_text=saved_copy.id,saved_copy.revision,text
    end
    slot.content=nil
    return true
end
local function cancel_autosave(ctx)
    if not ctx.autosave then return end
    UI:unschedule(ctx.autosave)
    ctx.autosave=nil
end

-- Persist an independent recovery copy once typing settles. The normal draft
-- save still checks the original draft version and records recovery receipts.
local function queue_autosave(ctx,input)
    cancel_autosave(ctx)
    local function run()
        if ctx.autosave~=run then return end
        ctx.autosave=nil
        if ctx.suspended or ctx.host._weread_suspended or ctx.close_prompt or not alive(ctx)
            or ctx.input~=input or not Popup.current(ctx.owner.menu,input) or not local_current(ctx) then return end
        local text=input:getInputText()
        local slot=ctx.recovery_slot
        if text==ctx.saved_input then
            clear_reverted_input(ctx)
        elseif text~=slot.checkpoint_text and Contract.valid_content(text) and checkpoint_recovery(ctx,text) then
            slot.autosaved=true
        end
    end
    ctx.autosave=run
    UI:scheduleIn(AUTOSAVE_DELAY,run)
end

local function save_on_close(ctx,input)
    local text=input:getInputText()
    local saved,reason=save_input_changes(ctx,text)
    local slot=ctx.recovery_slot
    if saved or reason=='invalid_content' or not slot or not slot.account then return end
    local recovered=checkpoint_recovery(ctx,text,reason)
    ctx.host:showInfo(_(recovered and RECOVERY_SAVED
        or 'Draft could not be saved. Open Local thought drafts to recover the text before exiting KOReader.'))
end
local function cancel_drafts_read(ctx)
    local job=ctx.draft_job
    if not job then return end
    ctx.draft_job=nil
    UI:unschedule(job.notice)
    job.worker:cancel()
    if job.busy and ctx.host.busy_message==job.busy then ctx.host:closeBusy() end
end
local function detach(ctx)
    if ctx.owner.editor~=ctx then return end
    cancel_autosave(ctx)
    local background=package.loaded['weread.ui.cached_chapter_open']
    if background then background.cancel(ctx.host,ctx) end
    ctx.owner.editor=nil;ctx.dialog=nil
    CloudRequest.clear(ctx)
    local slot=ctx.recovery_slot
    if slot then
        ctx.recovery_slot=nil;slot.active=nil
        if not slot.content then
            for i,item in ipairs(recovery_slots) do
                if item==slot then table.remove(recovery_slots,i);break end
            end
        end
    end
    local prompt=ctx.close_prompt
    ctx.close_prompt=nil
    if prompt then UI:close(prompt) end
    ctx.service:cancel()
    cancel_drafts_read(ctx)
    if ctx.restore_worker then ctx.restore_worker:cancel() end
    if ctx.source_worker then ctx.source_worker:cancel() end
    if ctx.source_lease then ctx.source_lease:release();ctx.source_lease=nil end
end
function M.cancel(_host,owner)
    local ctx=owner.editor;if not ctx then return end
    if ctx.input and ctx.dialog==ctx.input then
        save_on_close(ctx,ctx.input)
    end
    local dialog=ctx.dialog;detach(ctx)
    if Popup.current(owner.menu,dialog) then Popup.close(owner.menu) end
end
local function show(ctx,dialog,input)
    cancel_autosave(ctx)
    ctx.dialog=nil;ctx.input=nil
    Popup.show(ctx.owner.menu,dialog,function(widget)
        ctx.dialog=widget;ctx.input=input and widget or nil
        if input then ctx.host:showInputDialog(widget) else UI:show(widget) end
    end)
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(instance,...)
        if ctx.dialog==instance and ctx.owner.editor==ctx then
            if ctx.input==instance then save_on_close(ctx,instance) end
            detach(ctx)
        end
        if closed then return closed(instance,...) end
    end
end
local function done(ctx)
    local dialog=ctx.dialog;detach(ctx)
    if Popup.current(ctx.owner.menu,dialog) then Popup.close(ctx.owner.menu) end
end
function M.suspend(host,owner)
    local ctx=owner and owner.editor
    if not ctx then return false end
    cancel_autosave(ctx)
    if not ctx.input or ctx.dialog~=ctx.input or not alive(ctx) or not local_current(ctx) then
        M.cancel(host,owner);return false
    end
    local text=ctx.input:getInputText()
    local saved,reason=save_input_changes(ctx,text)
    if saved then
        done(ctx);return false
    end
    checkpoint_recovery(ctx,text,reason)
    -- The live input keeps its source pinned until the primary save succeeds
    -- or the editor closes. The fallback copy is only for local recovery.
    ctx.suspended=true
    return true
end
function M.wake(host,owner)
    local ctx=owner and owner.editor
    if not ctx or not ctx.suspended then return end
    ctx.suspended=nil
    if not alive(ctx) or not local_current(ctx) or not Popup.current(owner.menu,ctx.input) then
        done(ctx);return
    end
    local text=ctx.input:getInputText()
    local saved,reason=save_input_changes(ctx,text)
    if not saved then
        local recovered=checkpoint_recovery(ctx,text,reason)
        if not ctx.close_prompt then
            host:showInfo(_(recovered and RECOVERY_SAVED or reason=='invalid_content' and 'Thought draft text is empty or invalid.'
                or 'Could not save this draft. It may have changed elsewhere, or storage is full.'))
        end
    end
end
local function message(ctx,key)
    if alive(ctx) then done(ctx);ctx.host:showInfo(_(key)) end
end
local function interrupted(ctx)
    if ctx.owner.editor~=ctx then return end
    local owned=alive(ctx)
    M.cancel(ctx.host,ctx.owner)
    if not owned then return end
    if ctx.redraw then ctx.redraw(ctx.host,ctx.owner) end
    ctx.host:showInfo(_(CloudRequest.interrupted))
end
local function failure(ctx,reason)
    local key=reason=='source_login' and 'Log in again to verify the selected text. Your local draft is kept.'
        or (reason=='pending' or reason=='unconfirmed') and 'A thought change needs checking. Use Check last thought change before submitting again.'
        or (reason=='login' or reason=='native_expired') and 'Authorize or renew E-Ink login in settings, then try again.'
        or 'The thought or quoted highlight changed, or could not be checked. Your local draft is kept. Refresh and try again.'
    message(ctx,key)
end
local function viewer(ctx,title,text,buttons)
    show(ctx,require('weread.ui.thought_text').viewer{title=_(title),text=_(text),buttons_table=buttons,add_default_buttons=true})
end
local function busy(ctx,label)
    viewer(ctx,label,'Closing this window stops the check. Any submitted change will only be checked, never sent again.')
end
local function reload(ctx)
    local snapshot=ctx.cache:read(ctx.owner.id)
    if ctx.owner.thoughts then ctx.owner.value=snapshot or ctx.owner.value end
    local display=package.loaded['weread.ui.personal_marks']
    if snapshot and display and type(display.thoughts_changed)=='function' then display.thoughts_changed(ctx.host,snapshot) end
    if not ctx.operation or ctx.reference.selection then drafts_changed(ctx.host,ctx.owner.id) end
    if ctx.redraw then ctx.redraw(ctx.host,ctx.owner) end
end
local function editor_title(operation)
    return operation=='create' and 'Write private thought' or 'Edit this thought'
end
local show_input
local function return_to_draft(ctx)
    if ctx.operation=='delete' or not ctx.draft or not alive(ctx) or not local_current(ctx) then return false end
    CloudRequest.clear(ctx)
    ctx.service:cancel()
    show_input(ctx,editor_title(ctx.operation),ctx.text)
    ctx.host:showTransientInfo(_('Could not reach WeRead. You can continue editing the local draft.'))
    return true
end
local function deletion_draft(ctx)
    return ctx.journal:draft(Store.draft_key(ctx.owner.id,'delete',ctx.reference_id))
end
local function offer_deletion(ctx)
    if ctx.operation~='delete' or ctx.draft or not alive(ctx) or not local_current(ctx)
        or ctx.reference.attachment_state and not Contract.hash(ctx.reference.attachment_digest) then return false end
    CloudRequest.clear(ctx)
    ctx.service:cancel()
    local dialog
    dialog=require('ui/widget/confirmbox'):new{
        text=_('Save a deletion request on this device? You can check and submit it after reconnecting.'),
        ok_text=_('Save deletion request'),keep_dialog_open=true,ok_callback=function()
            if not alive(ctx) or not local_current(ctx) or not Popup.current(ctx.owner.menu,dialog) then return end
            local previous,err=deletion_draft(ctx)
            local saved=not err and previous and previous.base_hash==ctx.base_hash
            if not err and not saved then
                local row=ctx.reference
                local text=row.content~='' and row.content or row.abstract
                local preview=require('weread.lib.protocol').utf8_substr(text,160):gsub('[%z%c]',' ')
                if not Contract.valid_content(preview) then preview=_('No thought text was returned.') end
                saved=ctx.journal:save_draft(ctx.owner.id,'delete',ctx.reference_id,ctx.base_hash,preview,
                    previous and previous.token or false)
            end
            message(ctx,saved and 'Thought deletion request saved. Open Local thought drafts to submit it.'
                or 'Could not save this deletion request.')
        end}
    show(ctx,dialog)
    return true
end
local function recover_before_send(ctx)
    return offer_deletion(ctx) or return_to_draft(ctx)
end
local function submit(ctx)
    if not alive(ctx) then return end
    if ctx.operation~='delete' then
        local text=ctx.input:getInputText()
        local saved,reason=save(ctx,text)
        if not saved then
            local recovered=checkpoint_recovery(ctx,text,reason)
            ctx.host:showInfo(_(recovered and 'Recovery copy saved. Save the local draft before submitting.'
                or 'Enter thought text, then save a local draft before submitting. Draft storage may be full.'))
            return
        end
    end
    if not NetworkLink.available(ctx.host) then
        if ctx.operation=='delete' then
            if not offer_deletion(ctx) then done(ctx);ctx.host:showOffline(_('Thought')) end
        else ctx.host:showInfo(_('Thought draft saved on this device. Connect to Wi-Fi to continue.')) end
        return
    end
    CloudRequest.track(ctx,function(active)
        if not recover_before_send(active) then interrupted(active) end
    end)
    busy(ctx,'Checking this thought…')
    local input={book_id=ctx.owner.id,operation=ctx.operation,reference=ctx.reference,content=ctx.text,draft=ctx.draft,source_file=ctx.source_file}
    local started,reason=ctx.service:prepare(input,function() return connected(ctx) end,function(plan,why)
        if not alive(ctx) then return end
        if not plan then
            if (why=='temporary' or not NetworkLink.available(ctx.host)) and recover_before_send(ctx) then return end
            failure(ctx,why)
            return
        end
        local title=ctx.operation=='create' and 'Create private thought?' or ctx.operation=='edit' and 'Save changes to this thought?' or 'Delete this thought?'
        local privacy=ctx.operation=='create' or ctx.reference.isPrivate==1
        local text=ctx.operation=='delete' and _(ctx.reference.attachment_state
                and 'This deletes the selected thought and its attachments from WeRead. This cannot be undone.'
                or 'This deletes only the selected thought from WeRead. This cannot be undone.')
            or privacy and _('This thought is private. Only the text shown below will be saved.')
            or _('This thought is public. Editing keeps it public. Only the text shown below will be saved.')
        if ctx.operation=='delete' and ctx.draft then
            text=_('This permanently deletes the selected thought and any attachments from WeRead.')..'\n\n'..ctx.draft.content
        elseif ctx.operation~='delete' then
            if ctx.reference.selection then text=text..'\n\n'.._('Quoted text')..'\n'..ctx.reference.markText..'\n\n'.._('Thought') end
            text=text..'\n\n'..ctx.text
        end
        local dialog
        dialog=require('weread.ui.thought_text').viewer{title=_(title),text=text,add_default_buttons=true,
            buttons_table={{{id='confirm_thought_change',text=_(ctx.operation=='delete' and 'Delete this thought' or 'Save thought'),callback=function()
                if not alive(ctx) or not Popup.current(ctx.owner.menu,dialog) then return end
                if not NetworkLink.available(ctx.host) then
                    if not recover_before_send(ctx) then ctx.host:showOffline(_('Thought')) end
                    return
                end
                CloudRequest.track(ctx,interrupted)
                busy(ctx,'Saving this thought…')
                local sent,err=ctx.service:commit(plan,function(result,finished)
                    if not alive(ctx) then return end
                    if finished and result.kind=='confirmed' then
                        reload(ctx);message(ctx,'Cloud thought change verified.')
                    elseif finished and result.kind=='noop' then message(ctx,'Thought unchanged. Your local draft is kept.')
                    elseif finished then failure(ctx,result.kind)
                    else failure(ctx,'unconfirmed') end
                end)
                if not sent then failure(ctx,err) end
            end}}}}
        show(ctx,dialog)
    end)
    if not started and (NetworkLink.available(ctx.host) or not recover_before_send(ctx)) then failure(ctx,reason) end
end
show_input=function(ctx,title,input,recovery)
    local slot=recovery or ctx.recovery_slot
    if not slot then
        if #recovery_slots>=Store.MAX_DRAFTS then
            message(ctx,'Recover or discard unsaved thoughts in Local thought drafts before opening another editor.');return
        end
        slot={account=ctx.owner.account,data_dir=ctx.host.settings.data_dir}
        recovery_slots[#recovery_slots+1]=slot
    end
    slot.active=true;ctx.recovery_slot=slot
    ctx.saved_input=not recovery and input or nil
    local dialog
    local function valid() return not ctx.suspended and alive(ctx) and Popup.current(ctx.owner.menu,dialog) end
    local buttons={{id='save_thought_draft',text=_('Save local draft'),callback=function()
        if not valid() then return end
        local text=dialog:getInputText()
        local saved,reason=save(ctx,text)
        if saved then message(ctx,'Thought draft saved on this device.')
        else
            local recovered=checkpoint_recovery(ctx,text,reason)
            ctx.host:showInfo(_(recovered and RECOVERY_SAVED
                or 'Could not save this draft. It may have changed elsewhere, or storage is full.'))
        end
    end}}
    if not ctx.draft_only then
        buttons[#buttons+1]={id='submit_thought',text=_('Continue'),callback=function()
            if valid() then submit(ctx) end
        end}
    end
    buttons[#buttons+1]={id='close',text=_('Close'),callback=function()
        if not valid() or ctx.close_prompt then return end
        if not local_current(ctx) then done(ctx);return end
        local text=dialog:getInputText()
        local saved,reason=save_input_changes(ctx,text)
        if saved then done(ctx);return end
        local has_copy=slot.id and recovery_store(ctx):matches(slot)
        local prompt
        prompt=require('ui/widget/confirmbox'):new{
            text=_(has_copy and 'Discard the recovery copy and the unsaved text?'
                or reason=='invalid_content' and 'Thought draft text is empty or invalid.'
                or 'Could not save this draft. It may have changed elsewhere, or storage is full.'),
            cancel_text=_('Keep editing'),
            ok_text=_('Discard unsaved changes'),
            flush_events_on_show=true,
            ok_callback=function()
                if ctx.close_prompt~=prompt or not valid() then return end
                ctx.close_prompt=nil
                if slot.id and (not local_current(ctx) or not recovery_store(ctx):remove(slot)) then
                    ctx.host:showInfo(_('Could not remove the recovery copy. Try again.'));return
                end
                slot.content=nil
                done(ctx)
            end,
        }
        local closed=prompt.onCloseWidget
        prompt.onCloseWidget=function(instance,...)
            if ctx.close_prompt==instance then ctx.close_prompt=nil end
            if closed then return closed(instance,...) end
        end
        ctx.close_prompt=prompt
        UI:show(prompt)
    end}
    local rows={buttons}
    if recovery then
        local device=require('device')
        if device.hasClipboard and device:hasClipboard() then
            rows[2]={{id='copy_unsaved_thought',text=_('Copy thought text'),callback=function()
                if not valid() or not local_current(ctx) then return end
                local ok,copied=pcall(device.input.setClipboardText,dialog:getInputText())
                ctx.host:showInfo(_(ok and copied~=false and 'Thought text copied.' or 'Could not copy thought text.'))
            end}}
        end
        rows[2]=rows[2] or {}
        rows[2][#rows[2]+1]={id='export_thought_draft',text=_('Export draft text (TXT)'),callback=function()
            if not valid() or not local_current(ctx) or ctx.close_prompt then return end
            local content=dialog:getInputText()
            local id,revision=slot.id,slot.revision
            local function current_text()
                return valid() and local_current(ctx) and not ctx.close_prompt and ctx.recovery_slot==slot
                    and slot.active and slot.id==id and slot.revision==revision and dialog:getInputText()==content
            end
            local function current_copy()
                if not id then return true end -- This editor may hold the only copy after a storage failure.
                local receipts=ctx.journal:recovery_receipts({slot})
                return recovery_store(ctx):matches(slot) and (not receipts or (receipts[id] or 0)<revision)
            end
            require('weread.ui.thought_draft_export').start(ctx,content,current_text,current_copy)
        end}
    end
    dialog=require('weread.ui.thought_text').input{title=_(title),input=input,
        input_type='text',allow_newline=true,use_available_height=true,buttons=rows,
        edited_callback=function() if dialog and ctx.input==dialog and valid() then queue_autosave(ctx,dialog) end end}
    show(ctx,dialog,true)
    if not ctx.input then detach(ctx) end
end
local function read_drafts(ctx,read,complete,keep_list)
    cancel_drafts_read(ctx)
    local host,owner=ctx.host,ctx.owner
    local function unavailable()
        if keep_list then host:showInfo(_('Could not load local thought drafts.'))
        else message(ctx,'Could not load local thought drafts.') end
    end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true,
            max_bytes=DRAFT_RESULT_LIMIT}
    end)
    if not ok or not worker then unavailable();return false end
    local job={worker=worker};ctx.draft_job=job
    local function valid()
        return alive(ctx) and local_current(ctx) and Popup.current(owner.menu,ctx.dialog)
    end
    job.notice=function()
        if ctx.draft_job~=job then return end
        if not valid() then done(ctx);return end
        if not keep_list then
            viewer(ctx,'Loading local thought drafts…','Closing this window stops the check.')
        elseif not host.busy_message and not ctx.dialog._shelf_popup then
            host:showBusy(_('Searching thought drafts…'),function()
                if ctx.draft_job==job then cancel_drafts_read(ctx) end
            end)
            job.busy=host.busy_message
        end
    end
    UI:scheduleIn(.35,job.notice)
    local started,active=pcall(worker.start,worker,read,function(result)
        if ctx.draft_job~=job then return end
        cancel_drafts_read(ctx)
        if not valid() then done(ctx);return end
        if type(result)~='table' then unavailable();return end
        complete(result)
    end)
    if not started or not active then cancel_drafts_read(ctx);unavailable();return false end
    return true
end

local function read_draft(journal,key)
    local draft,reason=journal:draft(key)
    return {draft=draft,readable=reason==nil}
end

local function new_context(host,owner,current,redraw)
    require('weread.ui.mark_editor').cancel(host,owner)
    M.cancel(host,owner)
    local journal=store(host)
    local cache=require('weread.lib.my_cloud_marks_store'):new(host.library_db,host.client,'thoughts')
    local ctx={host=host,owner=owner,current=current,redraw=redraw,journal=journal,cache=cache}
    ctx.service=require('weread.lib.thought_edit_service'):new{settings=host.settings,client=host.client,scheduler=UI,journal=journal,cache=cache}
    owner.editor=ctx;return ctx
end
local function start_editor(host,owner,operation,reference,current,redraw,restore,source,loaded)
    if not current(host,owner) then return false end
    local source_file=type(reference)=='table' and reference.selection
        and (source and source.path or owner.source_file or host.ui and host.ui.document and host.ui.document.file) or nil
    local direct=source_file and require('weread.lib.native_direct_path').contains(host.settings,source_file)
    if operation=='create' and not M.can_create(reference,direct)
        or operation~='create' and (operation~='edit' and operation~='delete' or not M.can_edit(reference))
        or not require('weread.lib.my_cloud_marks').id(owner.id) and operation~='create' and reference.isPrivate~=1 then return false end
    local ctx=new_context(host,owner,current,redraw)
    ctx.operation,ctx.reference=operation,reference
    ctx.source_file=source_file
    ctx.reference_id=operation=='create' and reference.bookmarkId or reference.reviewId
    ctx.base_hash=Contract.reference_hash(operation,reference)
    if operation=='delete' then
        if NetworkLink.available(host) then
            local saved=deletion_draft(ctx)
            if saved and saved.base_hash==ctx.base_hash then ctx.draft=saved end
        end
        submit(ctx)
        return owner.editor==ctx
    end
    local draft_key=restore and restore.draft_key or Store.draft_key(owner.id,operation,ctx.reference_id)
    local function open_editor(result)
        if not alive(ctx) then return end
        local draft=result and result.draft
        if restore then
            if not draft or draft.draft_key~=restore.draft_key or draft.token~=restore.token or draft.book_id~=owner.id
                or draft.operation~=operation or draft.reference_id~=ctx.reference_id then
                message(ctx,'This draft changed or is unavailable. Open local thought drafts again.');return
            end
        elseif not result or result.readable~=true then
            message(ctx,'Could not load local thought drafts.');return
        end
        if draft and draft.base_hash~=ctx.base_hash then
            message(ctx,'This draft refers to an older cloud version. You can still edit its text in Local thought drafts.');return
        end
        ctx.draft=draft
        local input=draft and draft.content or operation=='edit' and reference.content or ''
        show_input(ctx,editor_title(operation),input)
    end
    local expected_file=source and source.file_id or not source and owner.direct_entry and owner.direct_entry.file_id
    local expected_entry=source and source.entry
    if source and source.file_id and (not direct or not Contract.hash(source.file_id)) then
        message(ctx,'The selected source is unavailable or changed. Your local draft is kept.');return false
    end
    if direct then
        local cache=require('weread.lib.native_direct_cache')
        local vid=type(owner.scope)=='table' and owner.scope.vid
        local opened,lease=pcall(cache.acquire,host.settings,vid,owner.id)
        if not opened then lease=nil end
        if not lease then message(ctx,'This chapter is being updated or cleaned. Try opening the thought again.');return false end
        ctx.source_lease=lease
        viewer(ctx,'Checking selected text…','Closing this window stops the check.')
        local worker_ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=DRAFT_RESULT_LIMIT}
        end)
        if not worker_ok or not worker then message(ctx,'The selected source is unavailable or changed. Your local draft is kept.');return false end
        ctx.source_worker=worker
        local started_ok,started=pcall(ctx.source_worker.start,ctx.source_worker,function()
            local entry=cache.identify(host.settings,vid,ctx.source_file,function()
                return local_current(ctx) and lease:owns()
            end)
            return {entry=entry,draft=entry and draft_key and read_draft(ctx.journal,draft_key)}
        end,function(result)
            if not alive(ctx) or not local_current(ctx) then
                if owner.editor==ctx then M.cancel(host,owner) end;return
            end
            local entry=type(result)=='table' and result.entry
            if type(entry)~='table' or not lease:owns() or entry.book_id~=owner.id
                or entry.chapter_uid~=reference.source.chapter_uid or entry.source_sha256~=reference.source.raw_sha256
                or expected_file and entry.file_id~=expected_file
                or expected_entry and (entry.key~=expected_entry.key or entry.copy~=expected_entry.copy
                    or entry.chapter_idx~=expected_entry.chapter_idx or not cache.same_edition(expected_entry,entry)
                    or not cache.open_current(host.settings,vid,entry,source.file)) then
                message(ctx,'The selected source is unavailable or changed. Your local draft is kept.');return
            end
            open_editor(result.draft)
        end)
        if not started_ok or not started then message(ctx,'The selected source is unavailable or changed. Your local draft is kept.');return false end
        return true
    end
    if draft_key and not loaded then
        Popup.close(owner.menu)
        return read_drafts(ctx,function() return read_draft(ctx.journal,draft_key) end,open_editor)
    end
    open_editor(loaded and {draft=loaded})
    return owner.editor==ctx
end
M.start=start_editor
function M.check(host,owner,current,redraw,expected)
    if not current(host,owner) then return false end
    local ctx=new_context(host,owner,current,redraw)
    local record,read_error=ctx.journal:read()
    if not record then failure(ctx,read_error);return false end
    local function changed()
        message(ctx,'Offline changes have changed. The list was refreshed.')
        if redraw then redraw(host,owner) end
        return false
    end
    if expected and not Store.same_intent(record,expected) then return changed() end
    if record.phase=='idle' then message(ctx,'No thought change needs checking.');return false end
    if record.phase=='prepared' then
        -- The atomic phase check refuses cancellation once a worker has
        -- claimed dispatch. A prepared operation is safe to clear offline.
        if local_current(ctx) and ctx.journal:finish(record,'prepared') then
            message(ctx,'The unsent change was cancelled. Your local draft is kept.')
            if redraw then redraw(host,owner) end
            return true
        end
        if expected then return changed() end
        failure(ctx,'pending');return false
    end
    if not NetworkLink.available(host) then done(ctx);host:showOffline(_('Thought'));return false end
    CloudRequest.track(ctx,interrupted)
    busy(ctx,'Checking last thought change…')
    local started,reason=ctx.service:prepare({},function() return connected(ctx) end,function(plan,why)
        if not alive(ctx) then return end
        if not plan then
            if why=='no_pending' then message(ctx,'No thought change needs checking.') else failure(ctx,why) end;return
        end
        if plan.unsent or plan.confirmed then
            local ok=ctx.service:resolve(plan)
            if ok then reload(ctx);message(ctx,plan.unsent and 'The unsent change was cancelled. Your local draft is kept.' or 'Cloud thought change verified.')
            else failure(ctx,'unconfirmed') end
            return
        end
        local dialog
        dialog=require('weread.ui.thought_text').viewer{title=_('Thought change not confirmed'),
            text=_('The cloud does not match the expected change. No request was sent again. You can keep checking, or accept the current cloud state. Accepting does not undo a change; a delayed change may still appear. Check your thoughts before creating another copy.'),
            add_default_buttons=true,buttons_table={{{id='accept_thought_state',text=_('Accept current thought state'),callback=function()
                if not alive(ctx) or not Popup.current(owner.menu,dialog) then return end
                local confirm
                confirm=require('ui/widget/confirmbox'):new{text=_('Accept the current cloud state and unlock future thought changes? Your draft is kept, and this does not resend or undo anything.'),
                    ok_text=_('Accept current thought state'),ok_callback=function()
                        if not alive(ctx) or not Popup.current(owner.menu,confirm) then return end
                        local ok=ctx.service:resolve(plan,true)
                        if ok then reload(ctx);message(ctx,'Current cloud thought state accepted. Review it before making another change.') else failure(ctx,'unconfirmed') end
                    end}
                show(ctx,confirm)
            end}}}}
        show(ctx,dialog)
    end,true,expected)
    if not started then
        if reason=='intent_changed' then return changed() end
        if reason=='no_pending' then message(ctx,'No thought change needs checking.') else failure(ctx,reason) end
    end
    return started
end
local function resume_draft(ctx,draft,local_source)
    local host,owner,current,redraw=ctx.host,ctx.owner,ctx.current,ctx.redraw
    if draft.operation=='delete' then
        if local_source or not owner.thoughts or not local_current(ctx) then done(ctx);return false end
        ctx.operation,ctx.draft='delete',draft
        ctx.reference={reviewId=draft.reference_id,delete_hash=draft.base_hash}
        submit(ctx)
        return owner.editor==ctx
    end
    local selection=draft.operation=='create' and require('weread.lib.selection_reference').parse(draft.reference_id)
    if local_source and not selection then done(ctx);return false end
    if not selection and ((draft.operation=='edit')~=owner.thoughts) then
        message(ctx,'The original thought or highlight is unavailable. Refresh its notes and try again.');return false
    end
    local reference
    for _i,row in ipairs(not local_source and owner.value and (owner.thoughts and owner.value.reviews or owner.value.updated) or {}) do
        if (owner.thoughts and row.reviewId or row.bookmarkId)==draft.reference_id then reference=row end
    end
    if reference and Contract.reference_hash(draft.operation,reference)==draft.base_hash then
        return start_editor(host,owner,draft.operation,reference,current,redraw,draft,nil,draft)
    end
    if not selection then
        message(ctx,'The original thought or highlight is unavailable. Refresh its notes and try again.');return false
    end
    local source_file=host.ui and host.ui.document and host.ui.document.file
    if local_source and local_source.file~=source_file then done(ctx);return false end
    local entry=local_source and local_source.entry or owner.direct_entry
    local exact_direct=entry and (local_source or owner.direct) and entry.chapter_uid==selection.chapter_uid
        and entry.source_sha256==selection.raw_sha256
    local unavailable='The selected source is unavailable or changed. Your local draft is kept.'
    viewer(ctx,'Checking selected text…','Closing this window stops the check.')
    local function restore_local()
        if exact_direct then
            local refs=require('weread.lib.native_direct_reference')
            local row,reason=refs.restore_cached(host.settings,host.library_db,entry,source_file,draft.reference_id,owner.scope)
            if row then
                return {reference=row,source=local_source and {path=source_file,file_id=entry.file_id} or nil}
            end
            if reason=='source_changed' or reason=='offline_source_unavailable' then
                local alternate,source=refs.restore_downloaded(host.settings,host.library_db,owner.scope,owner.id,draft.reference_id,entry)
                if alternate then return {reference=alternate,source=source} end
            end
            return {needs_online=not local_source and reason=='offline_source_unavailable'}
        end
        if local_source and local_source.entry then return {} end
        local book=host.settings:get_book(owner.id)
        if book then
            book.chapters=host.library_db:getChapters(owner.id)
            local row,_,file=require('weread.lib.selection_reference').restore(book,source_file,draft.reference_id)
            if row and (not local_source or source_file==file) then return {reference=row,source=file and {path=file} or nil} end
        end
        if local_source then return {} end
        local row,source=require('weread.lib.native_direct_reference').restore_downloaded(
            host.settings,host.library_db,owner.scope,owner.id,draft.reference_id)
        return {reference=row,source=source}
    end
    local function restore_online()
        local NativeAccess=require('weread.lib.native_read_access');local Source=require('weread.lib.source_currentness')
        local native,web=NativeAccess.capture(host.settings),Source.capture(host.settings)
        local function current_source() return host.settings:auth_scope_matches(owner.scope)
            and NativeAccess.matches(host.settings,native) and Source.matches(host.settings,web) end
        if native and not native.renewal_pending and web and web.web
            and current_source() and host:isNetworkOnline() and current_source() then
            local row=require('weread.lib.native_direct_reference').restore(host.client,host.settings,entry,source_file,
                draft.reference_id,native,web,current_source,host.library_db)
            return {reference=row}
        end
    end
    local function valid()
        return alive(ctx) and local_current(ctx) and Popup.current(owner.menu,ctx.dialog)
    end
    local function restore(task,online)
        local ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true}
        end)
        if not ok or not worker then message(ctx,unavailable);return false end
        ctx.restore_worker=worker
        if online then CloudRequest.track(ctx,function()
            if valid() then message(ctx,unavailable) else done(ctx) end
        end) end
        local start_ok,started=pcall(worker.start,worker,task,function(result)
            if ctx.restore_worker~=worker then return end
            ctx.restore_worker=nil
            if online then CloudRequest.clear(ctx) end
            if not valid() then done(ctx);return end
            if not online and type(result)=='table' and result.needs_online and NetworkLink.available(host) then
                restore(restore_online,true);return
            end
            local row=type(result)=='table' and result.reference
            if row and Contract.reference_hash('create',row)==draft.base_hash then
                start_editor(host,owner,'create',row,current,redraw,draft,result.source)
            else message(ctx,unavailable) end
        end)
        if not start_ok or not started then message(ctx,unavailable);return false end
        return true
    end
    return restore(restore_local,false)
end
-- Resume only the revision shown to the user. A source check may take time;
-- re-read the draft after it before showing editable text.
function M.resume(host,owner,key,version,current,redraw,local_source)
    if not current(host,owner) then return false end
    local ctx=new_context(host,owner,current,redraw)
    return read_drafts(ctx,function() return read_draft(ctx.journal,key) end,function(result)
        local draft=result.draft
        if not draft or draft.draft_key~=key or draft.token~=version or draft.book_id~=owner.id then
            message(ctx,'This draft changed or is unavailable. Open local thought drafts again.');return
        end
        resume_draft(ctx,draft,local_source)
    end)
end
local function cross_book(host,owner,current,draft,ctx)
    if not alive(ctx) or not current(host,owner) then return false end
    local notebook=host._notebook_owner
    local inherited=notebook and (notebook==owner or notebook.child==owner)
    local request={book_id=draft.book_id,key=draft.draft_key,token=draft.token,operation=draft.operation,
        selection=draft.operation=='create' and require('weread.lib.selection_reference').parse(draft.reference_id)~=nil}
    done(ctx)
    return require('weread.ui.my_cloud_marks').open(host,draft.book_id,draft.operation~='create' and 'thoughts' or nil,{
        resume_draft=request,
        source=owner.menu,
        current=function() return current(host,owner) and not owner.menu._shelf_popup end,
        on_open=function(child)
            if inherited and host._notebook_owner==notebook then notebook.child=child end
        end,
    })
end
local function draft_book_label(host,id)
    local ok,book=pcall(function() return host.library_db.getBook and host.library_db:getBook(id) end)
    local title=ok and type(book)=='table' and book.title or nil
    if type(title)~='string' or title=='' or #title>4096 or title:find('[%z%c]') then
        return _('Book ID')..' '..id
    end
    return title
end
local function present_draft(ctx,preview,draft)
    if type(draft)~='table' or draft.draft_key~=preview.draft_key
        or draft.token~=preview.token or draft.book_id~=preview.book_id then
        message(ctx,'This draft changed or is unavailable. Open local thought drafts again.')
        return
    end
    local host,owner=ctx.host,ctx.owner
    local deletion=draft.operation=='delete'
    local dialog
    local function valid() return alive(ctx) and local_current(ctx) and Popup.current(owner.menu,dialog) end
    local buttons={{{id=deletion and 'discard_thought_deletion' or 'delete_thought_draft',
        text=_(deletion and 'Discard deletion request' or 'Delete local draft'),callback=function()
        if not valid() then return end
        if ctx.journal:delete_draft(draft) then
            if not deletion then drafts_changed(host,draft.book_id) end
            message(ctx,deletion and 'Local deletion request discarded.' or 'Local thought draft deleted.')
        else message(ctx,deletion and 'Could not discard this deletion request. Check the pending thought change first.'
            or 'Could not load local thought drafts.') end
    end}}}
    local selection=draft.operation=='create' and require('weread.lib.selection_reference').parse(draft.reference_id)
    local same_book=draft.book_id==owner.id and ((draft.operation~='create')==owner.thoughts or selection)
    buttons[1][2]={id=deletion and 'submit_thought_deletion' or same_book and 'resume_thought_draft' or 'resume_other_book_draft',
        text=_(deletion and 'Check and submit deletion' or same_book and 'Resume draft' or 'Open book and resume draft'),callback=function()
        if not valid() then return end
        if deletion and not NetworkLink.available(host) then host:showOffline(_('Thought'));return end
        if same_book then M.resume(host,owner,draft.draft_key,draft.token,ctx.current,ctx.redraw)
        else cross_book(host,owner,ctx.current,draft,ctx) end
    end}
    if not deletion then
        buttons[2]={{id='edit_local_thought_text',text=_('Edit draft text'),callback=function()
            if not valid() then return end
            ctx.draft_only=true
            ctx.draft,ctx.operation,ctx.reference_id,ctx.base_hash=draft,draft.operation,draft.reference_id,draft.base_hash
            show_input(ctx,'Edit draft text',draft.content)
        end},{id='export_thought_draft',text=_('Export draft text (TXT)'),callback=function()
            if valid() then
                require('weread.ui.thought_draft_export').start(ctx,draft.content,valid,
                    function() return ctx.journal:matches_text_draft(draft) end)
            end
        end}}
    end
    local text=draft.content
    if deletion then text=_('Connect to check and confirm thought deletion.')..'\n\n'..text end
    dialog=require('weread.ui.thought_text').viewer{title=_(deletion and DELETION_TITLE or 'Local thought draft'),
        text=text,buttons_table=buttons,add_default_buttons=true}
    show(ctx,dialog)
end
local function draft_filter(ctx,query,book_label)
    if query=='' then return end
    local Search=require('weread.lib.shelf_search')
    local terms=Search.terms(Search.prepare(query))
    local fold=Search.cached_fold()
    local marks=require('weread.lib.my_cloud_marks_store'):new(ctx.host.library_db,ctx.host.client)
    local last_book,last_store,rows
    local function quote(draft)
        local highlight=draft.operation=='create'
        local source=highlight and marks or ctx.cache
        if draft.book_id~=last_book or source~=last_store then
            local saved=source:read(draft.book_id)
            rows=saved and (highlight and saved.updated or saved.reviews) or {}
            last_book,last_store=draft.book_id,source
        end
        for _,row in ipairs(rows) do
            if (highlight and row.bookmarkId or row.reviewId)==draft.reference_id then
                if Contract.reference_hash(draft.operation,row)==draft.base_hash then
                    return highlight and row.markText or row.abstract
                end
                return
            end
        end
    end
    return function(draft)
        local title=fold(book_label(draft.book_id))
        local body=fold(draft.content)
        local excerpt
        for _,term in ipairs(terms) do
            if not (title:find(term,1,true) or draft.book_id:find(term,1,true) or body:find(term,1,true)) then
                excerpt=excerpt or fold(quote(draft) or '')
                if not excerpt:find(term,1,true) then return false end
            end
        end
        return #terms>0
    end
end

local function read_saved_previews(ctx,query)
    local host,owner=ctx.host,ctx.owner
    local labels={}
    local function book_label(id)
        local label=labels[id]
        if not label then label=draft_book_label(host,id);labels[id]=label end
        return label
    end
    local values=ctx.journal:draft_previews(draft_filter(ctx,query or '',book_label))
    if not values then return {} end
    for _,draft in ipairs(values) do
        if draft.book_id~=owner.id then
            local label=book_label(draft.book_id)
            local short=require('weread.lib.protocol').utf8_substr(label,20)
            draft.label=#short<#label and short..'…' or short
        end
    end
    return {drafts=values}
end
local function show_saved_previews(ctx,result)
    local values=result.drafts
    if type(values)~='table' then message(ctx,'Could not load local thought drafts.');return end
    if #values==0 then message(ctx,'No local thought drafts.');return end
    local host,owner=ctx.host,ctx.owner
    local menu,unfiltered_position
    local query=''
    local function valid()
        return alive(ctx) and local_current(ctx) and Popup.current(owner.menu,menu)
    end
    local function items(drafts,position)
        local rows,selected={}
        for index,preview in ipairs(drafts) do
            local text=preview.operation=='delete' and _(DELETION_TITLE)..' · '..preview.preview or preview.preview
            local row={text=text,mandatory=preview.label,draft_key=preview.draft_key}
            row.callback=function()
                if not valid() or menu._shelf_popup or menu.item_table[index]~=row then return end
                read_drafts(ctx,function()
                    return read_draft(ctx.journal,preview.draft_key)
                end,function(value)
                    present_draft(ctx,preview,value.draft)
                end)
            end
            rows[index]=row
            if position and row.draft_key==position.key then selected=index end
        end
        if #rows==0 then rows[1]={text=_('No matching thought drafts.'),select_enabled=false} end
        return rows,selected
    end
    menu=require('weread.ui.thought_text').menu{title=_('Local thought drafts'),item_table=items(values),
        title_bar_left_icon='appbar.search',title_bar_fm_style=true,is_popout=true,is_borderless=false}
    menu.onLeftButtonTap=function()
        if not valid() or menu._shelf_popup or host.busy_message then return true end
        cancel_drafts_read(ctx)
        local dialog
        local function apply_query(value)
            if not valid() or not Popup.current(menu,dialog) then return end
            local next_query=require('weread.lib.search_query').trim(value)
            if #next_query>1024 or next_query:find('[%z%c]') then host:showInfo(_('Search text is too long or invalid.'));return end
            Popup.close(menu)
            if next_query==query then return end
            local position
            if query=='' then
                local focus=menu:getFocusItem()
                local row=focus and menu.item_table[focus.idx]
                position={key=row and row.draft_key,first=menu:getFirstVisibleItemIndex()}
            end
            read_drafts(ctx,function() return read_saved_previews(ctx,next_query) end,function(found)
                if type(found.drafts)~='table' then host:showInfo(_('Could not load local thought drafts.'));return end
                if position then unfiltered_position=position end
                query=next_query
                local restore=query=='' and unfiltered_position or nil
                local rows,selected=items(found.drafts,restore)
                local short=require('weread.lib.protocol').utf8_substr(query,24)
                if #short<#query then short=short..'…' end
                menu.subtitle=query~='' and require('ffi/util').template(_('Search: %1'),short) or ''
                menu.itemnumber=selected
                menu:switchItemTable(nil,rows,selected or restore and restore.first,nil,menu.subtitle)
                menu.itemnumber=nil
            end,true)
        end
        dialog=require('weread.ui.thought_text').input{title=_('Search thought drafts'),input=query,input_type='text',buttons={{
            {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
            {text=_('Clear'),id='clear_draft_search',callback=function() apply_query('') end},
            {text=_('Search'),id='submit_draft_search',is_enter_default=true,callback=function() apply_query(dialog:getInputText()) end},
        }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        Popup.close(widget)
        if closed then return closed(widget,...) end
    end
    show(ctx,menu)
end
local function show_saved_drafts(ctx)
    return read_drafts(ctx,function() return read_saved_previews(ctx) end,function(result)
        show_saved_previews(ctx,result)
    end)
end
local function show_recoveries(ctx,previews,saved)
    local host,owner=ctx.host,ctx.owner
    local function same_account(slot)
        return slot.account==owner.account and slot.data_dir==host.settings.data_dir
    end
    local function available(slot)
        return slot.content and not slot.active and same_account(slot)
    end
    local function open_recovery(slot)
        ctx.draft_only=true;ctx.draft={book_id=slot.book_id,token=slot.token}
        ctx.operation,ctx.reference_id,ctx.base_hash=slot.operation,slot.reference_id,slot.base_hash
        show_input(ctx,'Recover unsaved thought',slot.content,slot)
    end
    local items,seen,menu={},{}
    local function valid()
        return alive(ctx) and local_current(ctx) and Popup.current(owner.menu,menu)
    end
    local function add(preview,callback)
        local text=require('weread.lib.protocol').utf8_substr(preview,60):gsub('[%z%c]',' ')
        items[#items+1]={text=text,mandatory=_('Unsaved thought'),callback=callback}
    end
    for _i,slot in ipairs(recovery_slots) do
        if slot.id and same_account(slot) then seen[slot.id]=true end
        if available(slot) then
            add(slot.content,function()
                if not valid() then return end
                if not available(slot) then message(ctx,'This draft changed or is unavailable. Open local thought drafts again.');return end
                open_recovery(slot)
            end)
        end
    end
    for _i,preview in ipairs(previews) do
        if not seen[preview.id] then
            add(preview.preview,function()
                if not valid() or ctx.draft_job then return end
                read_drafts(ctx,function()
                    local receipts=ctx.journal:recovery_receipts({preview})
                    return {slot=not (receipts and (receipts[preview.id] or 0)>=preview.revision)
                        and recovery_store(ctx):read(preview) or nil}
                end,function(result)
                    if not result.slot then message(ctx,'This draft changed or is unavailable. Open local thought drafts again.');return end
                    if #recovery_slots>=Store.MAX_DRAFTS then
                        message(ctx,'Recover or discard unsaved thoughts in Local thought drafts before opening another editor.');return
                    end
                    local slot=result.slot
                    for _,active in ipairs(recovery_slots) do
                        if active.id==slot.id and same_account(active) then
                            message(ctx,'This draft changed or is unavailable. Open local thought drafts again.');return
                        end
                    end
                    slot.account=owner.account;slot.data_dir=host.settings.data_dir
                    slot.checkpoint_text=slot.content
                    recovery_slots[#recovery_slots+1]=slot
                    open_recovery(slot)
                end)
            end)
        end
    end
    if #items==0 then
        if saved then show_saved_previews(ctx,saved);return true end
        return show_saved_drafts(ctx)
    end
    items[#items+1]={text=_('Saved local thought drafts'),callback=function()
        if valid() then show_saved_drafts(ctx) end
    end}
    menu=require('weread.ui.thought_text').menu{title=_('Local thought drafts'),item_table=items,is_popout=true,is_borderless=false}
    show(ctx,menu)
    return true
end
function M.drafts(host,owner,current,redraw)
    if not current(host,owner) then return false end
    local ctx=new_context(host,owner,current,redraw)
    if not local_current(ctx) then done(ctx);return false end
    local recovery=recovery_store(ctx)
    if not recovery:exists() then return show_recoveries(ctx,{}) end
    return read_drafts(ctx,function()
        local previews=recovery:previews()
        local receipts=previews and #previews>0 and ctx.journal:recovery_receipts(previews)
        local visible={}
        for _,row in ipairs(previews or {}) do
            if receipts and (receipts[row.id] or 0)>=row.revision then
                if local_current(ctx) then recovery:remove(row) end
            else visible[#visible+1]=row end
        end
        return {previews=visible,unavailable=previews==nil,saved=#visible==0 and read_saved_previews(ctx) or nil}
    end,function(result)
        show_recoveries(ctx,result.previews,result.saved)
        if result.unavailable then host:showInfo(_('Could not read the recovery copies. Try again.')) end
    end)
end
return M

-- Native existing-translation download; original EPUB and its notes stay intact.
local Fetch=require('weread.lib.translation_fetch')
local Source=require('weread.lib.position_source')
local Context=require('weread.lib.source_context')
local Dom=require('weread.lib.source_dom')
local Output=require('weread.lib.notes_export_file')
local WorkerSettings=require('weread.lib.worker_settings')
local Link=require('weread.lib.network_link')
local Open=require('weread.ui.cached_chapter_open')
local Isolation=require('weread.lib.translation_record_isolation')
local LocalExport=require('weread.lib.local_export')
local UIManager=require('ui/uimanager')
local _,T=require('weread.lib.plugin_util').tr,require('weread.lib.plugin_util').T
local M={}
local function stat(path) return require('libs/libkoreader-lfs').symlinkattributes(path) end
local function same(a,b) return a and b and a.mode=='file' and b.mode=='file' and a.ino==b.ino and a.dev==b.dev and a.size==b.size and a.modification==b.modification end
local function owner(host)
    local doc=host.ui and host.ui.document
    local id=tostring(host:detectWeReadBook() or '')
    local account=host.library_db and host.library_db:accountKey()
    if not doc or not host.ui.doc_settings or not require('weread.lib.read_access').book_id(id) or not account then return nil end
    local mode=host.ui.view and host.ui.view.view_mode or 'page'
    local location=Context.location(doc,mode)
    local member=location and Dom.member(doc,location.xpointer)
    local source=member and Source.document_metadata(doc,id,nil,member.render_path)
    local info=stat(doc.file)
    if not source or source.record.format~='web_xhtml' or not info or info.mode~='file' then return nil end
    return {document=doc,file=doc.file,book_id=id,account=account,session=host._reader_session_gen,
        scope=host.settings:get_auth_scope(),auth=WorkerSettings.fingerprint(host.settings),stat=info,
        mode=mode,location=location,source=source,doc_settings=host.ui.doc_settings}
end
local function current_view(host,o)
    return o and not host._weread_suspended and host.ui and host.ui.document==o.document and o.document.file==o.file
        and tostring(host:detectWeReadBook() or '')==o.book_id and host._reader_session_gen==o.session
        and host.library_db:accountKey()==o.account and host.settings:auth_scope_matches(o.scope)
        and same(stat(o.file),o.stat)
        and Context.same_location(o.location,Context.location(o.document,o.mode))
end
local function current(host,o)
    return current_view(host,o) and WorkerSettings.fingerprint(host.settings)==o.auth
end
local function close_result(host)
    local dialog=host._translation_fetch_result;host._translation_fetch_result=nil
    host._translation_fetch_owner=nil
    if dialog then UIManager:close(dialog) end
end
local function close_resume_prompt(host)
    local prompt=host._translation_resume_prompt;host._translation_resume_prompt=nil;host._translation_resume_owner=nil
    if prompt then UIManager:close(prompt) end
end
local function cancel_fetch(host)
    local job=host.translation_fetch_job;host.translation_fetch_job=nil
    if not job then return end
    if host.translation_fetch_worker then host.translation_fetch_worker:cancel() end
    if job.renewal and job.renewal.request then require('weread.ui.web_renewal').cancel(host,job.renewal.request) end
    if job.output then job.output:abort() end
    if job.gate then job.gate:release() end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end
function M.cancel(host)
    local generation=package.loaded['weread.ui.translation_generation'];if generation then generation.cancel(host) end
    local annotations=package.loaded['weread.ui.translation_annotations'];if annotations then annotations.cancel(host) end
    local relocation=package.loaded['weread.ui.translation_original_relocation'];if relocation then relocation.cancel(host) end
    close_resume_prompt(host)
    close_result(host)
    cancel_fetch(host)
end
function M.view_changed(host)
    local generation=package.loaded['weread.ui.translation_generation'];if generation then generation.view_changed(host) end
    local annotations=package.loaded['weread.ui.translation_annotations'];if annotations then annotations.view_changed(host) end
    local relocation=package.loaded['weread.ui.translation_original_relocation'];if relocation then relocation.view_changed(host) end
    local job=host.translation_fetch_job
    if job and not (job.renewal and current_view(host,job.owner) or current(host,job.owner)) then M.cancel(host) end
    if host._translation_resume_owner and not current(host,host._translation_resume_owner) then M.cancel(host) end
    if host._translation_fetch_owner and not current(host,host._translation_fetch_owner) then close_result(host) end
end
local function failed(host,missing,full,limit,range)
    host:showInfo(_(range and (limit and 'The selected chapters exceed the translation size limit. The original book is kept.'
        or missing and 'No existing translation was found in the selected chapters. The original book is kept.'
        or 'Could not download the selected chapters. Check login, network and storage. The original book is kept.')
        or limit and 'This book exceeds the current full-book translation size limit. The original book is kept.'
        or missing and (full and 'No existing translation was found for this book. The original book is kept.'
        or 'No existing translation was found for this chapter. The original book is kept.')
        or full and 'Could not download the full-book translation copy. Check login, network and storage. The original book is kept.'
        or 'Could not download this chapter’s translation. Check login, network and storage. The original book is kept.'))
end
local function input_for(o,book)
    return {book_id=o.book_id,chapter_uid=o.source.chapter_uid,metadata=o.source.metadata,path=o.file,
        directory=o.file:match('^(.*)/[^/]+$'),title=book and book.title,author=book and book.author,xpointer=o.location.xpointer}
end
local function publish(output,directory,title,bytes)
    if not output:accept(bytes) then return false end
    -- Reserve the final name exclusively, then replace only our empty
    -- placeholder. A prior accepted copy never becomes an overwrite target.
    local reserved=Output.create(directory,title,'epub')
    if not reserved then return false end
    if not reserved:close() or not reserved:owns() or (stat(reserved.path) or {}).size~=0
        or not output:owns() or not os.rename(output.path,reserved.path) then reserved:abort();return false end
    output.path,reserved.path=reserved.path,nil
    return true
end
local function saved_unavailable(host)
    host:showInfo(_('The saved translated copy is unavailable or has changed.'))
    return false
end
local function open_copy(host,o,path,result,after_open,proof)
    if not current(host,o) then return false end
    local stamp=Open.stamp_info(stat(path))
    if not stamp or proof and proof.stamp~=stamp then return saved_unavailable(host) end
    local separate,source_hash=Isolation.check(o.file,path)
    if not separate then
        host:showInfo(_('The translated copy may share reading records with the original book, so it cannot be opened safely. The original notes are kept.'))
        return false
    end
    local sync=host.progress_sync
    if sync and (sync.uploading or sync.pulling) or host.read_report and host.read_report.job then
        host:showInfo(_('The reader is busy. Please try again shortly.'));return false
    end
    local settings,db=host.settings,host.library_db
    local function dispatch_guard(closed)
        if host.settings~=settings or host.library_db~=db or not current(host,o) then return false end
        if Open.stamp_info(stat(path))~=stamp then return saved_unavailable(host) end
        if not closed then return true end
        if not Isolation.check(o.file,path,nil,nil,nil,source_hash)
            or proof and not Isolation.destination_records(proof,o.account,proof.records)
            or Open.stamp_info(stat(path))~=stamp then
            return saved_unavailable(host)
        end
        local pref=require('docsettings'):open(path)
        pref:saveSetting('weread_translation',{schema=1,book_id=o.book_id,mode='bilingual',scale=host._translation_scale or 100})
        pref:saveSetting('weread_translation_original',{schema=1,book_id=o.book_id,account=o.account,
            path=o.file,file_id=o.source.identity.file_id,chapter_uid=o.source.chapter_uid,copy_file_id=result.file_id})
        local good,saved=pcall(pref.flush,pref)
        if not good or not saved then failed(host);return false end
        pcall(require('weread.ui.downloaded_translations').remember,host,o,path,result,source_hash)
        if Open.stamp_info(stat(path))~=stamp then return saved_unavailable(host) end
        if sync then sync:begin_cloud_source_navigation() end
        return true
    end
    return LocalExport.open(host,path,function(reader)
        local next_host=reader and reader.weread
        if not next_host or not reader.document or reader.document.file~=path
            or next_host.library_db:accountKey()~=o.account or not next_host.settings:auth_scope_matches(o.scope)
            or tostring(next_host:detectWeReadBook() or '')~=o.book_id
            or not Open.matches_opened_file(path,stamp) then return end
        if next_host.progress_sync then next_host.progress_sync:begin_cloud_source_navigation() end
        if result.target and reader.document:isXPointerInDocument(result.target) then reader.rolling:onGotoXPointer(result.target) end
        if next_host.source_position then next_host.source_position:on_view_changed(true) end
        if after_open then after_open(reader,next_host) end
    end,{dispatch_guard=dispatch_guard})~=false
end
M.open_copy=open_copy
M.is_current=current
M.capture_owner=owner
local function relocated_entry(host,o,entry)
    local copy,reason=require('weread.lib.translation_saved_copies').find_relocated(host.library_db,o.account,
        o.file,o.book_id,o.source.identity.file_id,entry.file_id)
    if copy and copy.bytes~=entry.bytes then return nil,'invalid' end
    return copy,reason
end
local function saved_entry(host,o,with_relocation)
    local copies=o.doc_settings:readSetting('weread_translation_copies',{})
    local dir=o.file:match('^(.*)/[^/]+$')
    for _,key in ipairs({'__range_'..o.source.chapter_uid,'__full',o.source.chapter_uid}) do
        local entry=type(copies)=='table' and copies[key]
        if type(entry)=='table' and entry.schema==1 and entry.book_id==o.book_id and entry.account==o.account
            and entry.source_file_id==o.source.identity.file_id and type(entry.path)=='string' and #entry.path<=4096
            and not entry.path:find('[%z%c]') and entry.path:match('^(.*)/[^/]+$')==dir and entry.path~=o.file
            and type(entry.file_id)=='string' and #entry.file_id==64 and entry.file_id:match('^[a-f0-9]+$') then
            if with_relocation then
                local relocated,reason=relocated_entry(host,o,entry)
                if relocated then return entry,o,nil,relocated end
                if reason then return end
            end
            local info=stat(entry.path)
            if info and info.mode=='file' and info.size==entry.bytes
                and not (info.ino==o.stat.ino and info.dev==o.stat.dev) then return entry,o,info end
        end
    end
end
function M.saved_entry(host,with_relocation)
    local good,o=pcall(owner,host)
    if good and o then return saved_entry(host,o,with_relocation) end
end
local function open_relocated(host,o,entry,registration,input)
    local Downloads=require('weread.ui.downloaded_translations')
    local Store=require('weread.lib.translation_saved_copies')
    local function active() return current(host,o) end
    return Open.start(host,o.document,active,function()
        local copy=Downloads.verify_relocated(registration,o.account)
        local result=copy and Fetch.saved(input,copy.path)
        if result and result.ok and result.file_id==entry.file_id and result.bytes==entry.bytes then return copy end
    end,function(copy)
        if type(copy)~='table' or copy.relocated~=true or copy.path~=registration.path
            or copy.file_id~=registration.file_id or not Store.same(registration,relocated_entry(host,o,entry)) then
            return saved_unavailable(host)
        end
        return Downloads.open_verified(host,o.account,o.scope,copy,active)
    end,{message=_('Checking saved translation…'),max_bytes=64*1024})
end
function M.open_saved(host)
    local entry,o,info,relocated=M.saved_entry(host,true)
    if not entry then failed(host);return false end
    local input=input_for(o)
    host:closeWeReadUI()
    if relocated then return open_relocated(host,o,entry,relocated,input) end
    local job={owner=o,started=os.time()};host.translation_fetch_job=job
    host:showBusy(_('Checking saved translation…'),function() if host.translation_fetch_job==job then M.cancel(host) end end)
    job.busy=host.busy_message
    if not host.translation_fetch_worker then
        local made,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client} end)
        if not made then M.cancel(host);failed(host);return false end;host.translation_fetch_worker=worker
    end
    host.translation_fetch_worker.timeout=75
    local stamp=Open.stamp_info(info)
    local good,started=pcall(host.translation_fetch_worker.start,host.translation_fetch_worker,function()
        local copy={path=entry.path,stamp=stamp}
        if Open.stamp_info(stat(copy.path))~=stamp then return end
        copy.records=Isolation.destination_records(copy,o.account)
        if not copy.records then return end
        copy.saved=Fetch.saved(input,copy.path)
        if Open.stamp_info(stat(copy.path))==stamp then return copy end
    end,function(copy)
        if host.translation_fetch_job~=job then return end
        if not current(host,o) then M.cancel(host);return end
        M.cancel(host)
        local result=type(copy)=='table' and copy.saved
        if type(result)~='table' or not result.ok or result.file_id~=entry.file_id or result.bytes~=entry.bytes
            or copy.path~=entry.path or copy.stamp~=stamp or type(copy.records)~='table' then return saved_unavailable(host) end
        return open_copy(host,o,entry.path,result,nil,copy)
    end)
    if not good or not started then M.cancel(host);failed(host);return false end
    return true
end

local function hash(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end
function M.original_link(host)
    local ui=host.ui
    local doc=ui and ui.document
    local copy_directory=doc and Isolation.epub_directory(doc.file)
    local entry=copy_directory and ui.doc_settings and ui.doc_settings:readSetting('weread_translation_original')
    local account=host.library_db and host.library_db:accountKey()
    local route=entry and tostring(host:detectWeReadBook() or '')
    local access=require('weread.lib.read_access')
    if type(entry)~='table' or entry.schema~=1 or not account or entry.account~=account
        or type(entry.book_id)~='string' or access.book_id(entry.book_id)~=entry.book_id
        or route~='' and route~=entry.book_id or not access.book_id(entry.chapter_uid)
        or not Isolation.epub_directory(entry.path) or entry.path==doc.file
        or not hash(entry.file_id) or not hash(entry.copy_file_id) or entry.file_id==entry.copy_file_id then return end
    if route=='' or Isolation.epub_directory(entry.path)~=copy_directory then
        local matched
        if not require('weread.lib.translation_saved_copies').visit(host.library_db,account,nil,doc.file,function(copy)
            matched=copy.relocated and Isolation.matches_link(entry,copy,account)
        end) or not matched then return end
    end
    return entry
end

function M.original_entry(host)
    local entry=M.original_link(host)
    if entry and require('weread.lib.book_file_identity').read_document(host.ui.document,entry.book_id).file_id==entry.copy_file_id then
        return entry
    end
end

function M.open_original(host,profile,expected)
    local entry=M.original_entry(host)
    if entry~=expected then return false end
    local scope=host.settings:get_auth_scope()
    if not entry or not scope or not host.settings:auth_scope_matches(scope) then return false end
    local ui,session=host.ui,host._reader_session_gen
    local doc,copy_path=ui.document,ui.document.file
    local Relocate=require('weread.ui.translation_original_relocation')
    local Store=require('weread.lib.translation_saved_copies')
    local registration=Relocate.registration(host,entry,copy_path)
    local original_path=registration and registration.source_alias or entry.path
    local account=entry.account
    local view_mode=ui.view and ui.view.view_mode or 'page'
    local location=Context.location(doc,view_mode)
    if not location then return false end
    local copy_info,copy_stamp=stat(copy_path),Open.stamp(copy_path)
    local function unavailable()
        host:showInfo(_('The original book is unavailable or has changed.'))
        return false
    end
    if not copy_stamp or not copy_info or copy_info.mode~='file' then return unavailable() end
    local function same_account(next_host)
        return next_host.library_db:accountKey()==account and next_host.settings:auth_scope_matches(scope)
    end
    local function active()
        return not host._weread_suspended and host.ui==ui and ui.document==doc and doc.file==copy_path
            and host._reader_session_gen==session and same_account(host)
            and M.original_entry(host)==entry
            and Open.stamp(copy_path)==copy_stamp
            and Context.same_location(location,Context.location(doc,view_mode))
    end
    local sync=host.progress_sync
    local function busy()
        return sync and (sync.uploading or sync.pulling) or host.read_report and host.read_report.job
    end
    local function show_busy()
        host:showInfo(_('The reader is busy. Please try again shortly.'))
        return false
    end
    if busy() then return show_busy() end
    local member=Dom.member(doc,location.xpointer)
    local snapshot=member and Source.document_metadata(doc,entry.book_id,nil,member.render_path)
    local pointer=member and member.xpointer or location.xpointer
    local mapped=require('weread.lib.translation').remap_xpointer(profile,pointer,'original')
    local function registered()
        return Store.same(registration,Relocate.registration(host,entry,copy_path))
            and require('weread.ui.translation').is_opened_copy(host,account,{
                path=copy_path,stamp=copy_stamp,book_id=entry.book_id,file_id=entry.copy_file_id,
                source=entry.path,source_file_id=entry.file_id,chapter_uid=entry.chapter_uid})
    end
    local function open_target(path,choosing)
        local moved=choosing or registration and registration.source_alias~=nil
        local function rejected()
            if not choosing then return unavailable() end
            host:showInfo(_('The selected file could not be verified as the moved original.'))
            return false
        end
        local info,stamp=stat(path),Open.stamp(path)
        if not stamp or not info or info.mode~='file' or info.dev==copy_info.dev and info.ino==copy_info.ino
            or moved and not registered() then return rejected() end
        local input={book_id=entry.book_id,original_chapter_uid=entry.chapter_uid,original_path=path,
            copy_path=copy_path,original_file_id=entry.file_id,copy_file_id=entry.copy_file_id,xpointer=mapped or pointer}
        if snapshot then input.current={book_id=entry.book_id,chapter_uid=snapshot.chapter_uid,metadata=snapshot.metadata} end
        return Open.start(host,doc,active,function()
            local proof=moved and Relocate.verify(host,registration,account,path,copy_stamp)
            if moved and not proof or not moved and not Isolation.check(copy_path,path) then return end
            local result=Fetch.original(input)
            if result and result.ok then return {result=result,proof=proof} end
        end,function(value)
            local result=type(value)=='table' and value.result
            local proof=result and value.proof
            local function verified()
                return active() and same(stat(path),info) and Open.stamp(path)==stamp
                    and (not moved or proof and proof.path==path and proof.stamp==stamp
                        and Relocate.current(host,registration,account,proof))
            end
            if type(result)~='table' or result.ok~=true or moved and not registered() or not verified() then return rejected() end
            if busy() then return show_busy() end
            if choosing and not Store.relocate_original(host.library_db,account,registration,path,function()
                return verified() and Relocate.missing(original_path)
            end) then return rejected() end
            if sync then sync:begin_cloud_source_navigation() end
            local launch=moved and LocalExport.open_resume or LocalExport.open
            launch(host,path,function(reader)
                local next_host=reader and reader.weread
                local original=reader and reader.document
                if not next_host or not original or original.file~=path or not same_account(next_host)
                    or not Open.matches_opened_file(path,stamp)
                    or require('weread.lib.book_file_identity').read_document(original,input.book_id).file_id~=entry.file_id then return end
                if moved and reader.doc_settings and not reader.doc_settings:has('weread_translation_source') then
                    -- Bind any new KOReader sidecar to the verified source so a
                    -- later return never mistakes unrelated metadata for ours.
                    reader.doc_settings:saveSetting('weread_translation_source',Isolation.original_record(registration,account))
                end
                if next_host.progress_sync then next_host.progress_sync:begin_cloud_source_navigation() end
                local target=result.target
                if type(target)=='string' and #target<=4096 and original:isXPointerInDocument(target) then
                    require('weread.lib.reader_position').goto_xpointer(reader,target)
                end
            end)
            return true
        end,{message=_('Checking saved translation…'),max_bytes=64*1024,timeout=moved and 180 or nil})
    end
    host:closeWeReadUI()
    if registration and Relocate.missing(original_path) and registered() then
        return Relocate.choose(host,original_path,active,function(path)
            if busy() then return show_busy() end
            return open_target(path,true)
        end)
    end
    return open_target(original_path,false)
end
local function offer_saved(host,o,message)
    if not saved_entry(host,o,true) then return false end
    local dialog
    dialog=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
        text=message,ok_text=_('Open saved translated copy'),cancel_text=_('Close'),
        ok_callback=function()
            if host._translation_fetch_result==dialog and current(host,o) then
                close_result(host)
                M.open_saved(host)
            end
        end,
    }
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if host._translation_fetch_result==widget then host._translation_fetch_result=nil;host._translation_fetch_owner=nil end
        if closed then return closed(widget,...) end
    end
    host._translation_fetch_result=dialog;host._translation_fetch_owner=o;UIManager:show(dialog)
    return true
end
function M.network_disconnected(host)
    local job=host.translation_fetch_job
    local online=job and job.online
    local o=online and job.owner or host._translation_resume_owner
    if not o then return end
    if online then cancel_fetch(host) end
    close_resume_prompt(host)
    if not host._weread_suspended and current(host,o) then
        local message=_('Translation download interrupted. Your current reading position is kept.')
        if not offer_saved(host,o,message) then host:showInfo(message) end
    end
    return true
end
local function success(host,o,output,result,full,cleanup_failed,range)
    local dialog
    dialog=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
        text=(range and T(_('Downloaded existing translations for %1 of %2 selected chapters as a separate copy. The original file and its notes are kept.'),result.translated_chapters,result.chapters)
            or full and T(_('Downloaded existing translations for %1 of %2 chapters as a separate book copy. The original file and its notes are kept.'),result.translated_chapters,result.chapters)
            or T(_('Downloaded %1 translated blocks as a separate chapter copy. The original file and its notes are kept.'),result.blocks))
            ..'\n\n'.._(((full or range) and result.matched or not full and not range and result.target) and 'Open at the matching original paragraph.' or 'No unique matching paragraph was found. Open from this chapter’s beginning.')
            ..(cleanup_failed and '\n\n'.._('The copy was saved, but interrupted chapters could not be removed. You can delete them from the download menu.') or ''),
        ok_text=_('Open translated copy'),cancel_text=_('Close'),
        cancel_callback=function() if host._translation_fetch_result==dialog then host._translation_fetch_result=nil;host._translation_fetch_owner=nil end end,
        ok_callback=function()
            if host._translation_fetch_result~=dialog or not current(host,o) then return end
            if not output:owns() or (stat(output.path) or {}).size~=result.bytes then close_result(host);failed(host);return end
            close_result(host);open_copy(host,o,output.path,result)
        end}
    host._translation_fetch_result=dialog;host._translation_fetch_owner=o;UIManager:show(dialog)
end
local function checkpoint_for(book_id,token)
    return type(book_id)=='string' and type(token)=='table' and token.book_id==book_id and type(token.generation)=='string'
        and #token.generation==32 and token.generation:match('^[a-f0-9]+$')~=nil
end
function M.start(host,full,resume)
    local range=full=='range'
    full=full==true
    local multiple=full or range
    host:closeWeReadUI()
    local captured,o=pcall(owner,host)
    if not captured or not o then failed(host,false,full,false,range);return false end
    if not Link.available(host) then
        if offer_saved(host,o,_('Connect to download translations. You can still open the saved copy.')) then return true end
        host:showOffline(_(range and 'Download existing translations for next chapters'
            or full and 'Download existing translations for full book' or 'Download existing translation'));return false
    end
    if not host:requireLogin(true,false) then return false end
    local resume_store,resume_id
    if multiple and type(host.library_db.open)=='function' then
        local Store=require('weread.lib.translation_resume')
        local file_id=o.source.identity.file_id
        if range then resume_id=Store.range_id(o.book_id,file_id,o.source.chapter_uid) else resume_id=o.book_id end
        if resume_id then resume_store=Store:new(host.library_db,host.client,o.scope) end
        local saved=resume_store and resume==nil and resume_store:summary(resume_id,file_id)
        if saved then
            local dialog
            local dated,when=pcall(os.date,'%Y-%m-%d %H:%M',saved.started)
            if not dated or type(when)~='string' then when=_('Unknown') end
            local function choose(value)
                if host._translation_resume_prompt~=dialog or not current(host,o) then return end
                host._translation_resume_prompt,host._translation_resume_owner=nil,nil
                UIManager:close(dialog);M.start(host,range and 'range' or true,value)
            end
            local token={book_id=resume_id,generation=saved.generation}
            dialog=require('ui/widget/buttondialog'):new{
                title=T(_(range and 'An interrupted download started at %1 has %2 saved chapters. Translations may have changed since then. Continue with these chapters, or download the selected chapters again?'
                    or 'An interrupted download started at %1 has %2 saved chapters. Translations may have changed since then. Continue with these chapters, or download the whole book again?'),when,saved.count),
                buttons={{{text=_('Continue download'),callback=function() choose(range and token or true) end}},
                    {{text=_('Download again'),callback=function() choose(false) end}},
                    {{text=_('Delete saved chapters'),callback=function()
                        if host._translation_resume_prompt~=dialog or not current(host,o) then return end
                        host._translation_resume_prompt,host._translation_resume_owner=nil,nil
                        UIManager:close(dialog)
                        if resume_store:clear(token) then
                            host:showInfo(_('The interrupted download was removed.'))
                        else host:showInfo(_('Could not remove the interrupted download. Check storage and try again.')) end
                    end}},
                    {{text=_('Cancel'),callback=function() if host._translation_resume_prompt==dialog then M.cancel(host) end end}}},
            }
            host._translation_resume_prompt,host._translation_resume_owner=dialog,o;UIManager:show(dialog);return true
        end
    end
    if host.downloader and (host.downloader._active_job or host.downloader._pending_start or host.downloader._scheduled_start) then
        host:showInfo(_('The reader is busy. Please try again shortly.'));return false
    end
    local directory=o.file:match('^(.*)/[^/]+$')
    local locked,gate=pcall(function() return require('weread.lib.book_operation').prepare(directory) end)
    if not locked or not gate then failed(host,false,full,false,range);return false end
    local book=host.settings:get_book(o.book_id) or {}
    local title=(book.title or _('WeRead'))..(range and '-partial-translation' or full and '-full-translation' or '-translation')
    local created,output=pcall(Output.create,directory,title,'epub_part')
    if not created or not output then gate:release();failed(host,false,full,false,range);return false end
    local input=input_for(o,book)
    local job={owner=o,output=output,gate=gate,online=true};host.translation_fetch_job=job
    job.cancel=function() if host.translation_fetch_job==job then M.cancel(host) end end
    local function fail_download(missing,limit)
        M.cancel(host);failed(host,missing,full,limit,range)
    end
    local download_title=_(range and 'Download existing translations for next chapters' or 'Download existing translations for full book')
    local function show_download()
        if multiple then
            if job.busy then job.busy:setTitle(download_title);return end
            local dialog=require('weread.ui.download_dialog'):new{
                title=download_title,
                description=_(range and 'Downloading the current and next two chapters, then checking the copy.'
                    or 'Downloading chapters and checking the completed copy. Completed chapters are saved when storage is available.'),
                buttons={{{text=_('Cancel'),callback=job.cancel}}},
            }
            host:closeBusy();host.busy_message=dialog;job.busy=dialog;dialog:show()
        else
            host:showBusy(_('Downloading existing translation…\nTap or press a key to cancel.'),job.cancel)
        end
        job.busy=host.busy_message
    end
    if not host.translation_fetch_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client} end)
        if not ok then fail_download();return false end;host.translation_fetch_worker=worker
    end
    local worker,settings=host.translation_fetch_worker,host.settings
    local timeout=range and 300 or full and 3600 or 75
    local function within_deadline()
        local elapsed=os.time()-job.started
        return elapsed>=0 and elapsed<timeout
    end
    local function download(progress,resume_choice)
        local capture=WorkerSettings.capture(settings)
        local checkpoint
        local good,result=pcall(multiple and Fetch.run_book or Fetch.run,host.client,settings,input,output,progress,resume_store,
            resume_choice,range and 3 or nil,function(token) checkpoint=token end)
        if not good then
            -- Cookie rotations in a worker are local until a verified download
            -- succeeds. A 401 under changed credentials cannot renew the parent.
            if result==Fetch.WEB_EXPIRED and WorkerSettings.fingerprint(settings)==o.auth then
                return {ok=false,reason='web_expired',checkpoint=checkpoint}
            end
            if multiple and (result=='translation_fetch/source_limit' or result=='translation_fetch/asset_limit'
                or result=='translation_fetch/content_limit' or result=='translation_fetch/chapter_limit') then return {ok=false,reason='limit'} end
            error(result,0)
        end
        if result.ok and output:owns() then
            local fingerprint=require('weread.ui.downloaded_translations').fingerprint
            result.archive_sha256,result.archive_stamp=fingerprint(output.path,result.bytes)
            result.source_archive_sha256,result.source_archive_stamp=fingerprint(o.file,o.stat.size,
                require('weread.lib.personal_upload').MAX_BYTES)
        end
        result.auth=capture();return result
    end
    local launch
    local function renew(checkpoint)
        if job.renewal_attempted or checkpoint and not (resume_store and checkpoint_for(resume_id,checkpoint)) then
            fail_download();return
        end
        local Auth=require('weread.lib.web_authorization')
        local valid_original,original=pcall(Auth.capture,settings)
        if not valid_original then fail_download();return end
        job.renewal_attempted=true
        local Renewal=require('weread.ui.web_renewal')
        local recovery={started=os.time()};job.renewal=recovery
        local function same_action()
            local age=os.time()-recovery.started
            return host.translation_fetch_job==job and job.renewal==recovery and host.settings==settings and host.busy_message==job.busy
                and age>=0 and age<=180 and within_deadline() and current_view(host,o)
        end
        local function renewal_failed(reason)
            M.cancel(host)
            local message=Renewal.error_text(reason)
            if not offer_saved(host,o,message) then host:showInfo(message) end
        end
        if multiple then
            job.busy:setTitle(_('Renewing WeRead login…'))
        else
            host:showBusy(_('Renewing WeRead login…\nTap or press a key to cancel.'),job.cancel)
            job.busy=host.busy_message
        end
        local called,started,request=pcall(Renewal.run,host,{
            is_current=function() return same_action() and Link.available(host) end,
            expected_revision=original.revision,
        },function(ok,receipt)
            if host.translation_fetch_job~=job or job.renewal~=recovery then return end
            local live=same_action();job.renewal=nil
            if not live then M.cancel(host);return end
            if not ok then
                if not Link.available(host) then M.network_disconnected(host)
                elseif receipt=='session_changed' then M.cancel(host)
                else renewal_failed(receipt) end
                return
            end
            local verified,fresh=pcall(Auth.capture,settings)
            if not verified or type(receipt)~='table' or receipt.revision~=fresh.revision
                or fresh.scope.vid~=original.scope.vid or fresh.scope.epoch~=original.scope.epoch then
                M.cancel(host);return
            end
            o.auth=WorkerSettings.fingerprint(settings)
            if not Link.available(host) then M.network_disconnected(host);return end
            launch(checkpoint or resume or false)
        end)
        if host.translation_fetch_job==job and job.renewal==recovery then
            if called and started and request then recovery.request=request
            else renewal_failed(called and request or 'renewal_unconfirmed') end
        elseif called and started and request then
            Renewal.cancel(host,request)
        end
    end
    local function completed(result)
        local target=type(result)=='table' and result.target
        local number,tail
        if type(target)=='string' then number,tail=target:match('^/body/DocFragment%[(%d+)%](/body.*)$') end
        local ordinal=number and tonumber(number)
        local valid_range=true
        if range then
            local ids=type(result)=='table' and result.chapter_ids
            valid_range=type(ids)=='table' and #ids>=1 and #ids<=3 and #ids==result.chapters and ids[1]==input.chapter_uid
            local seen={}
            if valid_range then
                for key,value in pairs(ids) do
                    if type(key)~='number' or key%1~=0 or key<1 or key>#ids or type(value)~='string'
                        or not require('weread.lib.read_access').book_id(value) or seen[value] then valid_range=false;break end
                    seen[value]=true
                end
            end
        end
        if type(result)~='table' or result.ok~=true or result.chapter_uid~=input.chapter_uid or not valid_range
            or type(result.bytes)~='number' or result.bytes<1 or result.bytes>Fetch.MAX_OUTPUT or result.bytes%1~=0
            or type(result.blocks)~='number' or result.blocks<1 or result.blocks>20000 or result.blocks%1~=0
            or type(result.file_id)~='string' or not result.file_id:match('^[a-f0-9]+$') or #result.file_id~=64
            or multiple and (type(result.chapters)~='number' or result.chapters%1~=0 or result.chapters<1 or result.chapters>Fetch.MAX_BOOK_CHAPTERS
                or type(result.translated_chapters)~='number' or result.translated_chapters%1~=0
                or result.translated_chapters<1 or result.translated_chapters>result.chapters or type(result.matched)~='boolean' or not target)
            or target~=nil and (not ordinal or ordinal<1 or ordinal>(multiple and result.chapters or 1) or #target>4096
                or tail~='/body' and tail:sub(1,6)~='/body/' and tail:sub(1,6)~='/body.') then
            local missing=type(result)=='table' and result.reason=='missing'
            if missing and range and resume_store and checkpoint_for(resume_id,result.resume_token) then
                resume_store:clear(result.resume_token)
            end
            local limit=type(result)=='table' and result.reason=='limit';fail_download(missing,limit);return
        end
        if result.auth and not WorkerSettings.merge(host.settings,o.auth,result.auth) then fail_download();return end
        o.auth=WorkerSettings.fingerprint(host.settings)
        local committed,published=pcall(publish,output,directory,title,result.bytes)
        if not committed or not published then fail_download();return end
        if result.archive_stamp then
            if Open.matches_opened_file(output.path,result.archive_stamp) then result.archive_stamp=Open.stamp(output.path)
            else result.archive_sha256,result.archive_stamp=nil,nil end
        end
        local cleanup_failed=false
        -- A changed catalog can require a fresh fetch after an explicit
        -- continue. Retire the original generation only after publication.
        local finished_checkpoint=result.resume_token or range and resume
        if resume_store and checkpoint_for(resume_id,finished_checkpoint) then
            cleanup_failed=not resume_store:clear(finished_checkpoint)
        end
        job.output=nil;M.cancel(host)
        -- Keep an offline entry on the original document's existing sidecar;
        -- it never replaces its native bookmarks or current book cache path.
        local copies=o.doc_settings:readSetting('weread_translation_copies',{})
        local records={};for k,v in pairs(type(copies)=='table' and copies or {}) do records[k]=v end
        local entry={schema=1,book_id=o.book_id,account=o.account,source_file_id=o.source.identity.file_id,
            path=output.path,file_id=result.file_id,bytes=result.bytes,blocks=result.blocks,target=result.target}
        if range then
            for _,uid in ipairs(result.chapter_ids) do records['__range_'..uid]=entry end
        else
            if full then for key in pairs(records) do
                if type(key)=='string' and key:match('^__range_[1-9]%d*$') then records[key]=nil end
            end end
            records[full and '__full' or input.chapter_uid]=entry
        end
        o.doc_settings:saveSetting('weread_translation_copies',records)
        local saved,where=pcall(o.doc_settings.flush,o.doc_settings)
        if not saved or not where then host:showInfo(_('The translated copy was saved, but its offline shortcut could not be saved. Check storage.')) end
        pcall(require('weread.ui.downloaded_translations').remember,host,o,output.path,result)
        success(host,o,output,result,full,cleanup_failed,range)
    end
    launch=function(resume_choice)
        local now=os.time();job.started=job.started or now
        local elapsed=now-job.started
        if elapsed<0 or elapsed>=timeout then fail_download();return false end
        worker.timeout=timeout-elapsed
        local shown=pcall(show_download)
        if not shown then fail_download();return false end
        local attempt={};job.attempt=attempt
        local function active() return host.translation_fetch_job==job and job.attempt==attempt end
        local called,started=pcall(worker.start,worker,function(progress) return download(progress,resume_choice) end,function(result)
            if not active() then return end
            job.attempt=nil
            if host.settings~=settings or host.busy_message~=job.busy or not current(host,o) or not within_deadline() then
                M.cancel(host);return
            end
            if not Link.available(host) then M.network_disconnected(host);return end
            if type(result)=='table' and result.ok==false and result.reason=='web_expired' then renew(result.checkpoint)
            else completed(result) end
        end,multiple and function(value)
            if not active() then return end
            if not current(host,o) or host.busy_message~=job.busy then M.cancel(host);return end
            if type(value)=='number' and value%1==0 and value>=0 and value<=98 and value>(job.progress or -1) then
                job.progress=value;job.busy:reportProgress(value)
            end
        end or nil)
        if (not called or not started) and active() then fail_download();return false end
        return called and started==true
    end
    return launch(resume or false)
end
return M

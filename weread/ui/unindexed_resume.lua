-- Verify a local-only chapter selection off the UI thread before opening it.
local Cache=require('weread.lib.cached_book_search')
local Open=require('weread.ui.cached_chapter_open')
local Access=require('weread.lib.read_access')
local Claims=require('weread.lib.chapter_cache_claim')
local Context=require('weread.lib.source_context')
local Hint=require('weread.lib.unindexed_resume')
local Scope=require('weread.ui.page_scope')
local Source=require('weread.lib.position_source')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local function account(host) return host.library_db and host.library_db:accountKey() end
local function epoch(host) return host.settings:get('auth_epoch',0) end
local function same(a,b)
    if type(a)~='table' or type(b)~='table' then return false end
    for key,value in pairs(a) do
        if value~=b[key] then return false end
    end
    for key in pairs(b) do if a[key]==nil then return false end end
    return true
end
local function verify_path(book,path,hint)
    if hint.schema==2 then
        local Task=require('weread.lib.chapter_link_worker')
        local verified
        if hint.combined then verified=Task.read_combined(book,path,hint.chapter_uid,hint.file_id)
        else verified=Task.read(path,hint.book_id,hint.chapter_uid,hint.file_id) end
        if verified and verified.sha256==hint.render_sha256 then return true,verified.combined end
    else
        local snapshot=Cache.snapshot(path,hint.book_id,hint.chapter_uid)
        if snapshot and snapshot.identity.file_id==hint.file_id and snapshot.record.raw_sha256==hint.raw_sha256
            and Source.coordinate_basis(snapshot.record.format)==hint.basis then return true end
    end
end

local function verify_document(document,hint,combined)
    if hint.schema==2 then
        local matches=combined and Claims.document_matches(combined,document,hint.book_id)
            or not combined and Claims.document_single(document,hint.book_id,hint.chapter_uid)
        local identity=matches and require('weread.lib.book_file_identity').read_document(document,hint.book_id)
        return identity and identity.file_id==hint.file_id and identity
    end
    local snapshot=Source.document_metadata(document,hint.book_id,hint.chapter_uid)
    if snapshot and snapshot.identity.file_id==hint.file_id and snapshot.record.raw_sha256==hint.raw_sha256
        and Source.coordinate_basis(snapshot.record.format)==hint.basis then return snapshot.identity end
end
local function mapped_paths(book,uid)
    local preferred,alternate=Access.cached_chapter_candidates(book.cached_chapters,uid)
    return type(preferred)=='string' and preferred or false,type(alternate)=='string' and alternate or false
end
-- These are the inputs that can change which old cache is considered a full book.
-- The worker resolves the role; the UI only compares these inputs and file stamps.
local function full_claim(book)
    local full=type(book.cached_full_book)=='string' and book.cached_full_book or false
    local legacy=type(book.cached_file)=='string' and book.cached_file or false
    local shared,mapped=Claims.shared(book,legacy)
    return {full=full,full_stamp=Open.stamp(full) or false,full_shared=Claims.shared(book,full),
        legacy=legacy,legacy_stamp=Open.stamp(legacy) or false,legacy_shared=shared,legacy_mapped=mapped,
        legacy_retained=Claims.retained_single(book,legacy) or false,chapters_type=type(book.cached_chapters)}
end
local function same_claim(book,claim,opened_path)
    local latest=full_claim(book)
    for key,value in pairs(latest) do
        -- The selected file's stamp is checked by matches_opened_file after KOReader touches it.
        local opened_stamp=opened_path and (key=='full_stamp' and latest.full==opened_path
            or key=='legacy_stamp' and latest.legacy==opened_path)
        if claim[key]~=value and not opened_stamp then return false end
    end
    return true
end
function M.cancel(host)
    local job=host._unindexed_resume_job;host._unindexed_resume_job=nil
    if not job then return end
    if job.worker then job.worker:cancel() end
    local confirm=job.confirm;job.confirm=nil
    if confirm then UI:close(confirm) end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    if job.pending_shelf_redraw then require('weread.ui.shelf_popup').resumeMetadata(host,job) end
end
function M.view_changed(host)
    local job=host._unindexed_resume_job
    if job and not job.origin_current() then M.cancel(host) end
end
function M.start(host,book,hint,paths,options)
    M.cancel(host)
    if host._weread_suspended then return false end
    local id=tostring(book.book_id or book.bookId or '')
    local cloud=type(options)=='table' and options.cloud_view==true and id:sub(1,3)=='CB_'
    local field=cloud and 'cb_cloud_view_resume' or 'unindexed_resume'
    local owner=account(host);local auth_epoch=epoch(host)
    if not Hint.valid(hint,id,owner,auth_epoch) or cloud and hint.schema~=1
        or type(paths)~='table' or #paths<1 or #paths>4 then return false end
    local candidates={}
    for _i,path in ipairs(paths) do
        if type(path)~='string' or path=='' or #path>4096 or path:find('[%z%c]') then return false end
        candidates[#candidates+1]=path
    end
    hint=Hint.make({book_id=hint.book_id,chapter_uid=hint.chapter_uid,file_id=hint.file_id,
        raw_sha256=hint.raw_sha256,basis=hint.basis,render_sha256=hint.render_sha256,combined=hint.combined,
        upload_verified=false},id,owner,auth_epoch)
    local scope=Scope.capture(host,host.shelf_view)
    local settings,library,ui=host.settings,host.library_db,host.ui
    local auth=settings:get_auth_scope()
    local sync,document=host.progress_sync,ui and ui.document
    local file=document and document.file
    local generation,navigation=sync and sync.generation,sync and sync.chapter_navigation_generation
    local function location()
        return document and Context.location(document,ui.view and ui.view.view_mode)
    end
    local point=location()
    local job={id=id,hint=hint,paths=candidates,owner=owner,auth=auth,auth_epoch=auth_epoch,
        document=document,session=host._reader_session_gen or 0,discovery_epoch=host.discovery_epoch or 0,started=os.time(),
        shelf_owner=not host._book_detail_view and host.shelf_view or nil}
    local function same_auth(candidate)
        if account(candidate)~=owner or epoch(candidate)~=auth_epoch then return false end
        local current=candidate.settings:get_auth_scope()
        if not auth then return current==nil end
        return current and candidate.settings:auth_scope_matches(auth)
    end
    local function session_current()
        local age=os.time()-job.started
        return not host._weread_suspended and age>=0 and age<=120
            and host.settings==settings and host.library_db==library and host.ui==ui and (ui and ui.document)==document
            and (host._reader_session_gen or 0)==job.session and same_auth(host)
            and host.progress_sync==sync
            and (not sync or sync.generation==generation and sync.chapter_navigation_generation==navigation)
            and (not document or document.file==file)
            and (not point or Context.same_location(point,location()))
    end
    function job.origin_current()
        return scope() and session_current()
    end
    local function saved_current(candidate,receipt,opened_path)
        local latest=candidate.settings:get_book(id)
        if not latest or not Hint.valid(latest[field],id,owner,auth_epoch) or not same(latest[field],hint) then return false end
        local mapped,alternate=mapped_paths(latest,hint.chapter_uid)
        if mapped~=receipt.mapped or alternate~=receipt.alternate
            or receipt.full and not same_claim(latest,receipt.full,opened_path) then return false end
        return latest
    end
    local function current(receipt)
        return host._unindexed_resume_job==job and job.origin_current() and saved_current(host,receipt)
    end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=65536}
    end)
    if not ok or not worker then return false end
    job.worker=worker;host._unindexed_resume_job=job
    host:showBusy(_('Checking downloaded chapter…'),function() if host._unindexed_resume_job==job then M.cancel(host) end end)
    job.busy=host.busy_message
    local started,accepted=pcall(worker.start,worker,function()
        local mapped,alternate=mapped_paths(book,hint.chapter_uid)
        local receipt={mapped=mapped,alternate=alternate}
        local full
        for _,path in ipairs(candidates) do
            if path~=mapped and path~=alternate then
                if path~=book.cached_full_book and path~=book.cached_file then return end
                if not receipt.full then
                    receipt.full=full_claim(book)
                    full=host:getFullBookCachePath(book)
                    if not same_claim(book,receipt.full) then return end
                end
                if path~=full and not Claims.combined(book,path) then return end
            end
        end
        for _i,path in ipairs(candidates) do
            local stamp=Open.stamp(path)
            local verified,combined
            if stamp then verified,combined=verify_path(book,path,hint) end
            if verified then
                if Open.stamp(path)~=stamp then return {changed=true,receipt=receipt} end
                return {valid=true,path=path,stamp=stamp,receipt=receipt,combined=combined}
            end
        end
        return {valid=false,receipt=receipt}
    end,function(result)
        local receipt=type(result)=='table' and result.receipt
        if type(receipt)~='table' or not current(receipt) then
            local live=host._unindexed_resume_job==job and job.origin_current()
            if host._unindexed_resume_job==job then M.cancel(host) end
            if live then host:showInfo(_('Reading position or cache changed. Please try again.')) end
            return
        end
        local path=type(result)=='table' and result.path
        local candidate=false;for _i,value in ipairs(candidates) do if value==path then candidate=true end end
        if type(result)=='table' and (result.changed or result.valid==true and candidate
            and (type(result.stamp)~='string' or Open.stamp(path)~=result.stamp)) then
            M.cancel(host)
            host:showInfo(_('Reading position or cache changed. Please try again.'))
            return
        end
        if type(result)~='table' or result.valid~=true or not candidate then
            if job.busy and host.busy_message==job.busy then host:closeBusy() end
            job.busy=nil
            local dialog
            dialog=require('ui/widget/confirmbox'):new{
                text=_('Could not verify the saved chapter. Open a cached copy instead?'),
                ok_text=_('Open cached copy'),cancel_text=_('Cancel'),
                ok_callback=function()
                    if job.confirm~=dialog then return end
                    local latest=current(receipt)
                    if not latest then return end
                    local view=host._book_detail_view
                    local origin=job.shelf_owner and {owner=job.shelf_owner,current=job.origin_current} or nil
                    M.cancel(host)
                    host:openCachedReading(latest,view,origin,{prefer_exact=true,skip_unindexed_resume=true},function(reason,uid)
                        if reason=='resume_not_cached' then return require('weread.ui.missing_resume').show(host,id,view,uid,origin) end
                        host:showInfo(_('No cached file.'))
                        return false
                    end)
                end,
                cancel_callback=function() if job.confirm==dialog then M.cancel(host) end end,
            }
            local closed=dialog.onCloseWidget
            dialog.onCloseWidget=function(instance,...)
                if host._unindexed_resume_job==job and job.confirm==instance then
                    job.confirm=nil;M.cancel(host)
                end
                if closed then return closed(instance,...) end
            end
            job.confirm=dialog;UI:show(dialog)
            return
        end
        M.cancel(host)
        local function dispatch_guard(closed)
            if host._unindexed_resume_job then return false end
            if closed then
                if (host.discovery_epoch or 0)~=job.discovery_epoch+1 or host.shelf_view or host._book_detail_view
                    or not session_current() then return false end
            elseif not job.origin_current() then return false end
            if Open.stamp(path)==result.stamp and saved_current(host,receipt) then return true end
            host:showInfo(_('Reading position or cache changed. Please try again.'))
            return false
        end
        local used=false
        host:openFile(path,function(reader)
            if used then return false end;used=true
            local next_host=reader and reader.weread
            local opened_document=reader and reader.document
            if not next_host or not opened_document or not next_host.ui
                or opened_document~=next_host.ui.document or opened_document.file~=path
                or not same_auth(host) or not same_auth(next_host)
                or (host._reader_session_gen or 0)~=job.session+(job.document and 1 or 0)
                or tostring(next_host:detectWeReadBook() or '')~=id or not next_host.progress_sync
                or next_host.progress_sync.chapter_navigation_generation~=0 or next_host.progress_sync.pending_jump
                or next_host.progress_sync.verified or next_host.cloud_source_request
                or not saved_current(next_host,receipt,path) then return false end
            local identity=Open.matches_opened_file(path,result.stamp)
                and verify_document(opened_document,hint,result.combined)
            if not identity then
                next_host:showInfo(_('Could not verify the saved chapter. Search downloaded chapters again or choose another chapter.'))
                return false
            end
            local began,frame=pcall(next_host.progress_sync.begin_file_resume,next_host.progress_sync,
                {allow_missing_catalog=true,allow_missing_weights=not cloud,
                    reuse_local_page=not cloud,
                    unweighted_combined=not cloud and (result.combined~=nil or (identity.chapter_count or 0)>1)})
            if not began or not frame then
                next_host:showInfo(_('Reading position is temporarily unavailable. Please try again shortly.'));return false
            end
            -- Opening the file already restored KOReader's page. Keep the older
            -- pending position until the user explicitly compares progress.
            local finished,accepted_frame=pcall(next_host.progress_sync.finish_file_resume,next_host.progress_sync,frame,false)
            if not finished or not accepted_frame then return false end
            return true
        end,nil,nil,{dispatch_guard=dispatch_guard})
    end)
    if not started or not accepted then M.cancel(host);return false end
    return true
end
return M

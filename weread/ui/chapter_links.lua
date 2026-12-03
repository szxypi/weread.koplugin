-- Standalone chapter links use the existing downloader, then enter the native
-- reader at a verified literal anchor. No WebView or new network protocol.
local Task=require('weread.lib.chapter_link_worker')
local History=require('weread.lib.chapter_link_history')
local NativePosition=require('weread.lib.chapter_link_position')
local Return=require('weread.lib.chapter_link_return')
local Identity=require('weread.lib.book_file_identity')
local Context=require('weread.lib.source_context')
local BookLinks=require('weread.lib.book_link_paths')
local ReadAccess=require('weread.lib.read_access')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Claims=require('weread.lib.chapter_cache_claim')
local Crypto=require('weread.lib.crypto')
local Open=require('weread.ui.cached_chapter_open')
local Dom=require('weread.lib.source_dom')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local max_import_return_archive=32*1024*1024
local metadata={'chapterUid','uid','chapterIdx','index','href','file','filename','fileName','path','chapterPath'}
local max_chapter_files=2048
local function dense(values,maximum)
    if type(values)~='table' then return false end
    local length=#values
    if length>maximum then return false end
    local count=0
    for key in pairs(values) do
        if type(key)~='number' or key%1~=0 or key<1 or key>length then return false end
        count=count+1
    end
    return count==length
end
local function account(host) return host.library_db and host.library_db:accountKey() end
local function marker(host) return host.ui and host.ui.rolling and host.ui.rolling.xpointer end
local function location(host)
    return Context.location(host.ui.document,host.ui.view and host.ui.view.view_mode or 'page')
end
local function capture_catalog(host,source,exact_paths)
    local chapters,stamp={},{}
    for index,chapter in ipairs(source) do
        if type(chapter)~='table' then return end
        local item,row={},{}
        for n,key in ipairs(metadata) do
            local value=chapter[key]
            if exact_paths then
                if key=='chapterUid' then value=ReadAccess.book_id(chapter.chapterUid or chapter.chapterId)
                elseif key=='chapterIdx' or key=='index' then value=nil end
            end
            if value~=nil and type(value)~='string' and type(value)~='number' then return end
            item[key]=value
            if value==nil then row[n]=false else row[n]=value end
        end
        if chapter.files~=nil and not dense(chapter.files,max_chapter_files) then return end
        item.files={};row[#metadata+1]=item.files
        for n,file in ipairs(chapter.files or {}) do
            if type(file)~='string' then return end
            item.files[n]=file
        end
        chapters[index],stamp[index]=item,row
    end
    return chapters,Crypto.sha256_hex(host.client:json_encode(stamp))
end

local function same_order(primary,saved)
    if #primary~=#saved then return false end
    for index,chapter in ipairs(primary) do
        local uid=ReadAccess.book_id(chapter.chapterUid or chapter.uid)
        local other=saved[index]
        if not uid or uid~=ReadAccess.book_id(other.chapterUid or other.chapterId) then return false end
    end
    return true
end

local function linked_book_id(host,native)
    local id=native and native.book_id or host._current_weread_book_id
    return id and tostring(id)
end
local function link_reader(host,native,combined)
    local ui=host.ui
    local id=linked_book_id(host,native)
    if not id or not ui or not ui.document or not ui.rolling or not ui.link then return end
    local identity=Identity.read_document(ui.document,id)
    if combined then
        if identity.file_id~=combined.file_id then return end
    elseif not identity.chapter_count or native and (identity.chapter_count~=1 or identity.file_id~=native.file_id) then return end
    return ui,id,identity
end
local function describe_reader(host,expected,native,combined)
    native=native or host._chapter_links and host._chapter_links.native
    combined=combined or host._chapter_links and host._chapter_links.combined
    local ui,id,identity=link_reader(host,native,combined)
    if not ui then return end
    local owner=account(host)
    if not owner or expected and (owner~=expected.owner or id~=expected.book_id) then return end
    local auth=expected and expected.auth or host.settings:get_auth_scope()
    if not auth or not host.settings:auth_scope_matches(auth) then return end
    return {book_id=id,path=ui.document.file,file_id=identity.file_id,book_version=identity.book_version,
        owner=owner,auth=auth,native=native,combined=combined}
end
local function combined_claimed(book,path)
    return book.cached_full_book==path or book.cached_file==path
        or select(2,Claims.shared(book,path))
end
local function import_return_claims(book,job,origin,arrival)
    if not book or not Return.imported(job.book_id) or job.book_version~=0 or Identity.version(book.bookVersion)~=0
        or (book._library_account_key or book.home_recent_account or book.recent_read_account)~=job.owner
        or origin.path==arrival.path or origin.uid==arrival.uid then return false end
    for _,endpoint in ipairs({origin,arrival}) do
        local uid,shared=Claims.mapped_chapter(book,endpoint.path)
        if shared or uid~=endpoint.uid or ReadAccess.cached_chapter(book.cached_chapters,uid)~=endpoint.path then return false end
    end
    return true
end
local function checked_book(host,job,target,cache_committed)
    local path,uid,file_id,file_stamp=job.path,job.uid,job.file_id,job.source_stamp
    if target then path,uid,file_id,file_stamp=target.target_path,target.target_uid,target.target_file_id,target.target_stamp end
    local current=describe_reader(host,job,target and target.native,target and target.combined)
    if not current or current.path~=path or current.file_id~=file_id or not file_stamp then return end
    if job.return_snapshot and not Return.current(host,job.return_snapshot) then return end
    if target then
        if not Open.matches_opened_file(path,file_stamp) then return end
    elseif Open.stamp(path)~=file_stamp then return end
    local book=ReadAccess.load_cached_book(host.settings,job.book_id)
    local saved=job.saved_return
    if saved and saved.version==0 and (current.book_version~=0 or not import_return_claims(book,job,saved.origin,saved.arrival)) then
        return
    end
    if job.snapshot.kind=='native_sources' then
        if current.native and current.native.chapter_uid==uid and current.native.source_catalog_sha256==job.catalog then
            return book or {book_id=job.book_id}
        end
        return
    end
    if job.snapshot.previous_version then
        if current.book_version~=job.snapshot.version or current.native or current.combined
            or not host:isRetainedChapter() then return end
        local version,chapter=Claims.document_earlier_single(book,host.ui.document,job.book_id)
        if version==job.snapshot.version and chapter==uid
            and Catalog.current(host,book,job.snapshot,Open.stamp) then return book end
        return
    end
    if not book or not (current.native and current.native.chapter_uid==uid
        or current.combined and combined_claimed(book,path)
        or not current.native and not current.combined and ReadAccess.is_cached_chapter(book.cached_chapters,uid,path)) then return end
    if Catalog.current(host,book,job.snapshot,Open.stamp) then return book end
    -- Opening the reader can migrate an inline catalog. Publishing the
    -- saved chapter can also change the inline metadata's file stamp.
    local paused=job.snapshot.kind=='download' and job.snapshot
    local inline_digest=paused and paused.regular_digest or job.snapshot.kind=='inline' and job.catalog
    if (target or cache_committed) and inline_digest then
        local chapters=Catalog.read(host,book)
        if dense(chapters,Task.MAX_CATALOG) then
            local _,digest=capture_catalog(host,chapters)
            if digest==inline_digest and (not paused
                or require('weread.ui.checkpoint_reading').order_current(host,book,paused,Open.stamp)) then return book end
        end
    end
end
local function live(job)
    local elapsed=os.time()-job.started
    return not job.cancelled and elapsed>=0 and elapsed<=180
end
local function network_available(host)
    return host.isNetworkLinkAvailable and host:isNetworkLinkAvailable()
end
local function same_reader(host,job)
    local ui=host.ui
    return not host._weread_suspended and ui and ui.document==job.document
        and ui.document.file==job.path and ui.link==job.link
        and (job.native and host._chapter_links and host._chapter_links.native==job.native
            or not job.native and tostring(host._current_weread_book_id or '')==job.book_id)
        and (not job.combined or host._chapter_links and host._chapter_links.combined==job.combined)
        and (host._reader_session_gen or 0)==job.session and marker(host)==job.marker
        and Context.same_location(job.location,location(host))
end
local function same_view(host,job)
    return host._chapter_link_job==job and same_reader(host,job)
end
local function dismiss(host,job)
    if job.notice then UI:unschedule(job.notice);job.notice=nil end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    job.busy=nil
end
function M.cancel(host)
    local fallback=host._chapter_link_fallback;host._chapter_link_fallback=nil
    if fallback and fallback.dialog then UI:close(fallback.dialog) end
    local job=host._chapter_link_job;host._chapter_link_job=nil
    if not job then return end
    job.cancelled=true
    if job.worker then job.worker:cancel() end
    Open.cancel(host,job)
    if job.download_callback then host.downloader:cancelRequest(job.download_callback,'chapter_link_cancelled') end
    dismiss(host,job)
end
local function cancel_if_current(host,job)
    if host._chapter_link_job==job then M.cancel(host) end
end
local function current_book(host,job,cache_committed)
    if live(job) and same_view(host,job) then
        local book=checked_book(host,job,nil,cache_committed)
        if book then return book end
    end
    cancel_if_current(host,job)
end
function M.view_changed(host)
    local job=host._chapter_link_job
    -- Repeated viewport notifications only check the active reader. Results
    -- still recheck the catalog and authorization before they are used.
    if job and not job.dispatched and not (live(job) and same_view(host,job)) then M.cancel(host) end
    local fallback=host._chapter_link_fallback
    if fallback and not fallback.current() then M.cancel(host) end
end
function M.network_disconnected(host)
    local job=host._chapter_link_job
    if not job or job.dispatched then return end
    job.offline=true
    -- An overlapping request can replace a queued download while a prefetch
    -- is winding down. In that case the downloader has no callback to deliver.
    local complete=job.download_callback
    if complete and not host.downloader:hasRequest(complete) then complete(false,'reading_unavailable') end
end
local function fail(host,job,message)
    if host._chapter_link_job~=job then return end
    M.cancel(host)
    host:showTransientInfo(message or _('Could not open this chapter link. The current reading position is kept.'),4)
end

local function offer_saved_chapters(host,job,result)
    if host._chapter_link_job~=job then return end
    local message=_('The linked chapter is unavailable offline. Connect to download it.')
    local target=ReadAccess.book_id(result.target_uid)
    if not target or not (job.native or host.showSavedChapters) then return fail(host,job,message) end
    local function owned_book()
        local book=checked_book(host,job)
        if book and (not book._library_account_key or book._library_account_key==job.owner) then return book end
    end
    if not owned_book() then return fail(host,job,message) end
    M.cancel(host)
    local fallback={}
    local function current()
        return host._chapter_link_fallback==fallback and same_reader(host,job) and account(host)==job.owner
            and host.settings:auth_scope_matches(job.auth) and Open.stamp(job.path)==job.source_stamp
    end
    fallback.current=current
    local dialog
    dialog=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
        text=message,ok_text=_(job.native and 'Saved E-Ink chapters' or 'Downloaded chapters'),cancel_text=_('Cancel'),
        ok_callback=function()
            if host._chapter_link_fallback~=fallback or fallback.dialog~=dialog then return end
            local book=current() and owned_book()
            if not book then M.cancel(host);return end
            fallback.dialog=nil
            UI:close(dialog)
            if not current() then return end
            if job.native then
                return require('weread.ui.native_direct_reading').start(host,book,host.ui,{
                    from_reader=true,cached=true,anchor=job.native,reader_current=current,
                    offline_notice='Chapter unavailable offline',unavailable_link_target=target,
                })
            end
            return host:showSavedChapters(job.book_id,nil,{
                is_current=current,load_book=owned_book,file=job.path,
                subtitle=_('Chapter unavailable offline'),current_chapter=job.uid,unavailable_chapter=target,
                earlier_version=job.snapshot.previous_version and job.snapshot.version or nil,
                exact_version=job.book_version,
            })
        end,
    }
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if host._chapter_link_fallback==fallback and fallback.dialog==widget then
            host._chapter_link_fallback=nil
        end
        if closed then return closed(widget,...) end
    end
    fallback.dialog=dialog;host._chapter_link_fallback=fallback
    UI:show(dialog)
end
local function busy(host,job)
    host:showBusy(_('Checking chapter link…'),function() if host._chapter_link_job==job then M.cancel(host) end end)
    job.busy=host.busy_message
end
local function frame(host,job,direction,index)
    local back,forward=History.stacks(host.ui.link,direction,index)
    return {book_id=job.book_id,uid=job.uid,path=job.path,file_id=job.file_id,sha256=job.source_sha256,
        owner=job.owner,auth=job.auth,catalog=job.catalog,snapshot=job.snapshot,native=job.native,
        combined=job.source_combined,
        location=NativePosition.capture(host.ui,job.from_xpointer),back=back,forward=forward}
end
local function return_receipt(host,job,result,departing,book)
    local arrival=describe_reader(host,job,result.native,result.combined)
    local stamp=arrival and Open.active_file_stamp(host,arrival.path)
    if not stamp or not Open.matches_opened_file(arrival.path,result.target_stamp)
        or not Open.matches_opened_file(departing.path,job.source_stamp)
        or arrival.book_version~=job.book_version then return end
    local kind=job.snapshot.kind
    local archives=result.import_return_archives
    if job.book_version==0 and (not archives or not import_return_claims(book,job,departing,
        {path=arrival.path,uid=result.target_uid})) then return end
    return {book_id=job.book_id,version=job.book_version,catalog=job.catalog,
        catalog_kind=(kind=='native_sources' or kind=='download') and kind or 'regular',location=departing.location,
        origin={path=departing.path,uid=departing.uid,file_id=departing.file_id,sha256=departing.sha256,
            stamp=job.source_stamp,native=departing.native~=nil,combined=departing.combined,
            archive_sha256=archives and archives.source},
        arrival={path=arrival.path,uid=result.target_uid,file_id=arrival.file_id,sha256=result.target_sha256,
            stamp=stamp,native=result.native~=nil,combined=result.combined,archive_sha256=archives and archives.target}}
end
local function open(host,job,result,book)
    local earlier=job.snapshot.previous_version
    local standalone=not result.native and not result.combined
    local path=result.target_path
    local function target_current(saved)
        return type(path)=='string' and path~='' and result.target_stamp and Open.stamp(path)==result.target_stamp
            and (not result.combined or combined_claimed(saved,path))
            and (not earlier or standalone and Claims.earlier_single(saved,path,job.snapshot.version)==result.target_uid)
            and (earlier or not standalone or ReadAccess.is_cached_chapter(saved.cached_chapters,result.target_uid,path))
    end
    if not target_current(book) then
        fail(host,job);return
    end
    if job.combined and not job.combined.opf_hash then
        local source=job.source_combined
        if not Claims.document_matches(source,host.ui.document,job.book_id) then
            fail(host,job);return
        end
        job.combined.opf_hash,job.combined.partial=source.opf_hash,source.partial
    end
    job.source_sha256=result.source_sha256
    local departing=frame(host,job,job.direction,job.index)
    local consumed=job.return_snapshot
    local memory=job.memory_return
    if memory and Open.matches_opened_file(job.path,memory.arrival.stamp)
        and Open.matches_opened_file(result.target_path,memory.origin.stamp)
        and (memory.version>0 or result.import_return_archives) then consumed=job.memory_return_snapshot end
    local remember=not earlier and not consumed and job.direction~='back'
        and (job.book_version and job.book_version>0 or result.import_return_archives)
        and (job.native or job.book_version>=Identity.version(book.bookVersion)) and Open.active_file_stamp(host,job.path)
    local previous=(job.direction=='new' or remember) and (Return.read(host,job.book_id) or false)
    local settings,library,sync=host.settings,host.library_db,host.progress_sync
    local epoch=host.discovery_epoch or 0
    dismiss(host,job);job.dispatched=true
    local function dispatch_guard(closed)
        if host.settings~=settings or host.library_db~=library or host.progress_sync~=sync
            or (host.discovery_epoch or 0)~=epoch+(closed and 1 or 0)
            or closed and (host.shelf_view or host._book_detail_view) then
            cancel_if_current(host,job);return false
        end
        local saved=current_book(host,job,true)
        if not saved then return false end
        if not target_current(saved) then fail(host,job);return false end
        if closed and sync and not job.native then
            if not earlier and not (job.source_combined and job.source_combined.partial) then
                sync:checkpoint_local('chapter_link_departure')
            end
            sync:begin_file_resume_departure()
        end
        return true
    end
    local used=false
    local function handoff(reader)
        if used then return false end
        used=true
        local valid=live(job) and (host._reader_session_gen or 0)==job.session+1
            and account(host)==job.owner and host.settings:auth_scope_matches(job.auth)
        if host._chapter_link_job==job then host._chapter_link_job=nil end
        local next_host=reader and reader.weread
        if not valid or not next_host or next_host==host then return false end
        local target_book=checked_book(next_host,job,result)
        if not target_book then return false end
        if job.saved_return and not Open.active_file_stamp(next_host,result.target_path) then return false end
        local doc=reader.document
        local point=job.destination and job.destination.location
        local xp=point and point.xpointer or result.anchor and '#_doc_fragment_0_ ' .. result.anchor
        if result.combined then
            local start=Dom.chapter_start(doc,job.book_id,result.target_uid,result.combined,not point and result.anchor or nil)
            local member=point and Dom.member(doc,xp)
            if not start or point and (not member or member.render_path~=result.combined.render_path)
                or not M.attach(next_host,nil,result.combined) then
                next_host:showTransientInfo(_('Could not locate the linked text in this chapter.'),4)
                return false
            end
            xp=point and xp or start
        end
        local next_sync,resume
        if result.native then
            if not M.attach(next_host,result.native) then return false end
        else
            next_sync=next_host.progress_sync
            if not next_sync or next_sync.navigation_generation~=0 or next_sync.pending_jump or next_sync.verified
                or next_host.cloud_source_request then return false end
            -- A checked link or history position is usable without a progress mapping.
            local partial=result.combined and result.combined.partial
            local can_reopen=partial and (target_book.cached_full_book==result.target_path
                or target_book.cached_file==result.target_path
                or ReadAccess.is_cached_chapter(target_book.cached_chapters,result.target_uid,result.target_path))
            resume=next_sync:begin_file_resume({partial_combined=partial,
                combined_target_uid=result.combined and result.target_uid,
                remember_partial_page=can_reopen,
                allow_missing_catalog=true,allow_missing_weights=true,allow_retained_chapter=earlier})
            if not resume then return false end
        end
        -- Native external URI fragments have already been decoded. The literal
        -- ID, including any remaining percent signs, must never be decoded again.
        local applied=false
        if xp and doc:isXPointerInDocument(xp) then
            applied=NativePosition.restore(reader,point or {xpointer=xp})
        elseif not xp then
            reader.rolling:onGotoPage(1);applied=true
        end
        if applied then
            History.restore(reader.link,job.destination,job.direction,departing,reader.link:getCurrentLocation())
            local receipt=(consumed or remember) and return_receipt(next_host,job,result,departing,target_book)
            if consumed then
                Return.move(next_host,job.auth,job.owner,consumed,job.direction,receipt)
            else
                local saved=receipt and Return.remember(next_host,job.auth,job.owner,receipt,previous)
                if not saved and job.direction=='new' and previous then
                    Return.clear(next_host,job.auth,job.owner,previous,'forward')
                end
            end
        end
        if resume then
            local chapter=applied and resume.local_only and (not resume.preserve_only or resume.remember_partial_page) and {
                book_id=job.book_id,chapter_uid=result.target_uid,file_id=result.target_file_id,
                render_sha256=result.target_sha256,combined=result.combined and true or nil,upload_verified=false,
            } or nil
            local ok,saved=pcall(next_sync.finish_file_resume,next_sync,resume,applied,chapter)
            if applied and (not ok or not saved) then
                next_host:showTransientInfo(_('Reading position opened, but it could not be saved. Check storage before continuing.'),4)
            end
        end
        if not applied then next_host:showTransientInfo(_('Could not locate the linked text in this chapter.'),4) end
        return applied
    end
    if result.native then
        handoff=require('weread.ui.native_home_resume').for_verified_open(path,result.native,job.auth,handoff,result.target_stamp)
    end
    host:openFile(path,handoff,nil,nil,{dispatch_guard=dispatch_guard})
end
local function work(host,job,task,callback)
    if not (live(job) and same_view(host,job)) then cancel_if_current(host,job);return false end
    if not job.worker then
        local ok,value=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UI,codec=host.client,max_bytes=128*1024,fast_start=true,
            }
        end)
        if not ok then fail(host,job);return false end
        job.worker=value
    end
    local ok,started=pcall(job.worker.start,job.worker,task,function(result)
        if not (live(job) and same_view(host,job)) then cancel_if_current(host,job);return end
        if type(result)~='table' or not result.snapshot then
            if type(result)=='table' and result.changed_catalog then cancel_if_current(host,job)
            else fail(host,job) end
            return
        end
        job.uid,job.catalog,job.snapshot=result.uid,result.catalog,result.snapshot
        job.source_combined=result.source_combined
        local book=current_book(host,job)
        if not book then return end
        if type(result)~='table' or result.kind~='ready' and result.kind~='needs_download' then fail(host,job);return end
        callback(result,book)
    end)
    if not ok or not started then fail(host,job);return false end
    return true
end
local run_local_check
local function download(host,job,result,book)
    if job.downloaded then fail(host,job);return end
    local chapter=result.download_chapter
    if not chapter or tostring(chapter.chapterUid or chapter.uid or '')~=result.target_uid then fail(host,job);return end
    job.downloaded=true;dismiss(host,job)
    local function callback(ok,reason)
        if job.download_callback~=callback then return end
        job.download_callback=nil
        if not ok and (reason=='reading_unavailable' or reason=='network_unavailable' or reason=='offline'
            or not network_available(host)) then job.offline=true end
        UI:scheduleIn(0.1,function()
            local refreshed=current_book(host,job,true)
            if not refreshed then return end
            if not ok and not job.offline then fail(host,job);return end
            if not host.busy_message then busy(host,job) end
            run_local_check(host,job)
        end)
    end
    job.download_callback=callback
    local ok,started=pcall(host.downloader.start,host.downloader,book,{chapter},'chapter',{
        single_chapter=true,silent_completion=true,offer_read=false,reading_cached_fallback=true,on_complete=callback,
        read_current=function()
            return job.download_callback==callback and live(job) and same_view(host,job) and Open.stamp(job.path)==job.source_stamp
                and account(host)==job.owner and host.settings:auth_scope_matches(job.auth)
        end})
    if (not ok or not started) and job.download_callback==callback then fail(host,job) end
end

local function saved_target(host,job,result,current,rows)
    local cache=require('weread.lib.native_direct_cache')
    rows=rows or cache.list(host.settings,job.auth.vid,job.book_id,current,result.target_uid)
    for _i,entry in ipairs(rows or {}) do
        if result.source_version==0 or entry.book_version==0 or entry.book_version==result.source_version then
            local opened,html,recheck=cache.open_search(host.settings,job.auth.vid,entry,current)
            local stamp=opened and Open.stamp(opened.path)
            local bound=stamp and Task.bind_saved(result,opened,html)
            if bound and recheck() and Open.stamp(opened.path)==stamp then
                entry.file_id=opened.file_id
                for key,value in pairs(bound) do result[key]=value end
                result.kind,result.native,result.target_stamp='ready',entry,stamp
                return true
            end
        end
    end
end

local function find_saved_target(host,job,result,source_stamp,book,chapters,archive)
    if not result.target_uid or result.kind=='ready' or not source_stamp
        or Open.stamp(job.path)~=source_stamp then return result end
    local function current() return host.settings:auth_scope_matches(job.auth) end
    if saved_target(host,job,result,current) then return result end
    local preferred,alternate=ReadAccess.cached_chapter_candidates(book.cached_chapters,result.target_uid)
    local paths={preferred or false,alternate or false,book.cached_full_book or false,book.cached_file or false}
    local seen={}
    for _,path in ipairs(paths) do
        if type(path)=='string' and path~=job.path and not seen[path] then
            seen[path]=true
            local bound=Open.stamp(path) and Task.bind_combined(result,{book_id=job.book_id,chapters=chapters},path,archive)
            if bound then
                for key,value in pairs(bound) do result[key]=value end
                result.kind='ready'
                return result
            end
        end
    end
    if job.tried_checkpoint then return result end
    result.checkpoints=require('weread.ui.checkpoint_reading').find(host,job.book_id,result.target_uid,job.auth,current)
    if result.checkpoints then
        result.local_only=result.kind~='needs_download'
        result.kind,result.source_stamp='needs_download',source_stamp
    end
    return result
end

local function find_earlier_target(host,job,result,book,archive,current,allow_checkpoint)
    result.local_only=true
    if result.kind~='needs_download' then return end
    if result.source_version~=job.book_version then result.kind='unavailable';return end
    result.exact_version=true
    local paths=type(book.annotation_documents)=='table' and book.annotation_documents or {}
    local cache,target,ambiguous,mapped_conflict={}
    local function examine(path)
        if not current() then return false end
        local bound=Task.bind_target(result,path,archive)
        if bound then
            if target and target.target_sha256~=bound.target_sha256 then target=nil;ambiguous=true;return false end
            if not target or path<target.target_path then target=bound end
        end
        return true
    end
    local preferred,alternate=ReadAccess.cached_chapter_candidates(book.cached_chapters,result.target_uid)
    for _,path in ipairs({preferred or false,alternate or false}) do
        if path and Claims.shared(book,path,cache) then mapped_conflict=true
        elseif Claims.earlier_single(book,path,job.book_version)==result.target_uid and not examine(path) then break end
    end
    if not ambiguous then
        for path in pairs(paths) do
            if Claims.retained_copy(book,path,result.target_uid,cache) and not examine(path) then break end
        end
    end
    if not current() then return end
    if target then
        for key,value in pairs(target) do result[key]=value end
        result.kind='ready'
        return
    end
    if allow_checkpoint then
        result.checkpoints=require('weread.ui.checkpoint_reading').find(host,job.book_id,result.target_uid,
            job.auth,current,job.book_version)
    end
    result.target_conflict=ambiguous or mapped_conflict or nil
    result.source_stamp=job.source_stamp
end

local function follow(host,job,result,book)
    local has_target=result.kind=='ready'
    if has_target and not result.checkpoints then return open(host,job,result,book) end
    local function unavailable(latest)
        if result.target_conflict then return fail(host,job) end
        if job.offline or not network_available(host) then
            return offer_saved_chapters(host,job,result)
        end
        if result.local_only or not job.allow_download then return fail(host,job) end
        if latest then return download(host,job,result,latest) end
    end
    if not result.checkpoints then return unavailable(book) end
    job.tried_checkpoint=true
    dismiss(host,job)
    local function current()
        return live(job) and same_view(host,job) and account(host)==job.owner
            and host.settings:auth_scope_matches(job.auth) and Open.stamp(job.path)==result.source_stamp
            and Catalog.current(host,book,job.snapshot,Open.stamp)
    end
    local function cancel() cancel_if_current(host,job) end
    if not current() then return cancel() end
    local started=require('weread.ui.checkpoint_reading').open(host,book,result.target_uid,result.checkpoints,current,{
        owner=job,
        preserve_catalog=job.snapshot.kind=='download',
        previous_version=job.snapshot.previous_version,
        expected_version=job.snapshot.previous_version and job.snapshot.version or nil,
        on_cancel=cancel,
        on_stale=cancel,
        on_unavailable=function()
            local latest=current_book(host,job)
            if not latest then return end
            if has_target then return open(host,job,result,latest) end
            return unavailable(latest)
        end,
        bind=function(path)
            local stamp=Open.stamp(path)
            local bound=stamp and Task.bind_target(result,path)
            if bound and (not has_target or bound.target_file_id==result.target_file_id and bound.target_sha256==result.target_sha256)
                and Open.stamp(path)==stamp then bound.target_stamp=stamp;return bound end
        end,
        on_ready=function(path,bound)
            local latest=current_book(host,job,true)
            if not latest then return end
            local stamp=Open.stamp(path)
            if not stamp or not Open.matches_opened_file(path,bound.target_stamp) then return fail(host,job) end
            for key,value in pairs(bound) do result[key]=value end
            result.target_path,result.target_stamp=path,stamp
            return open(host,job,result,latest)
        end,
    })
    if started==false then cancel() end
    return started
end

local function link_input(job,book,chapters,uid,earlier)
    return {book_id=job.book_id,chapter_uid=uid,file=job.path,file_id=job.file_id,
        native_uri=job.native_uri,fragment_number=job.fragment_number,chapters=chapters,
        cached_chapters=book.cached_chapters or {},earlier_version=earlier}
end
local function valid_return_anchor(path,point)
    -- Use an independent CRE document in the worker. A missing anchor must
    -- not close the current ReaderUI or load the original book's sidecar.
    local cre=require('document/credocument'):engineInit()
    local document=cre.newDocView(600,800,0)
    return document:loadDocument(path,false) and document:isXPointerInDocument(point.xpointer)
end
local function import_archive_sha256(path,stamp)
    if not stamp or Open.stamp(path)~=stamp then return end
    local Files=require('weread.lib.personal_upload')
    local file=Files.capture(path)
    -- Limit full-file reads to bounded single-chapter copies.
    if not file or file.size>max_import_return_archive then return end
    local hash=Files.fingerprint(file,function() return true end)
    if Open.stamp(path)==stamp then return hash end
end
local function import_return_archives(job,book,result,archive)
    local source={path=job.path,uid=result.uid or result.source_uid}
    local target={path=result.target_path,uid=result.target_uid}
    if not import_return_claims(book,job,source,target) then return end
    local first=Task.read(source.path,job.book_id,source.uid,job.file_id,archive,0)
    local second=Task.read(target.path,job.book_id,target.uid,result.target_file_id,archive,0)
    if not first or first.sha256~=result.source_sha256 or not second or second.sha256~=result.target_sha256 then return end
    local a=import_archive_sha256(source.path,job.source_stamp)
    local b=import_archive_sha256(target.path,result.target_stamp)
    if a and b then return {source=a,target=b} end
end
local function prepare_history(job,uid,archive,read_saved,read_combined,earlier)
    local target=job.destination
    local saved=job.saved_return
    local required=saved and saved.version==0 and 0 or earlier
    local source,destination
    if job.native then source=read_saved(job.native,job.path,job.file_id)
    elseif job.combined then source=read_combined(job.path,nil,job.file_id,job.render_path,job.combined)
    else source=Task.read(job.path,job.book_id,uid,job.file_id,archive,required) end
    if target.native then destination=read_saved(target.native,target.path,target.file_id)
    elseif target.combined then destination=read_combined(target.path,target.uid,target.file_id,target.combined.render_path,target.combined)
    else destination=Task.read(target.path,target.book_id,target.uid,target.file_id,archive,required) end
    if not source or not destination or destination.sha256~=target.sha256
        or earlier and (source.identity.book_version~=earlier or destination.identity.book_version~=earlier) then
        return {kind='unavailable'}
    end
    if saved then
        local arrival=saved.arrival
        local linked=arrival.combined and read_combined(job.path,arrival.uid,job.file_id,
            arrival.combined.render_path,arrival.combined) or not arrival.combined and source
        if not linked or linked.sha256~=arrival.sha256 or source.identity.book_version~=saved.version
            or destination.identity.book_version~=saved.version or not valid_return_anchor(target.path,target.location) then
            return {kind='unavailable'}
        end
    end
    return {kind='ready',source_sha256=source.sha256,target_uid=target.uid,target_path=target.path,
        target_file_id=target.file_id,target_sha256=destination.sha256,native=target.native,combined=destination.combined,
        source_combined=source.combined,uid=source.uid or uid}
end
local function prepare_local(host,job)
    local book=ReadAccess.load_cached_book(host.settings,job.book_id)
    local destination=job.destination
    local earlier,older_uid
    if not job.native and not job.combined and book and job.book_version and job.book_version>0
        and job.book_version<Identity.version(book.bookVersion) then
        earlier=job.book_version
        older_uid=Claims.earlier_single(book,job.path,earlier)
        if not older_uid then return end
    end
    if destination and ((destination.snapshot and destination.snapshot.previous_version)==true)~=(earlier~=nil) then
        return {changed_catalog=true}
    end
    local function current() return host.settings:auth_scope_matches(job.auth) end
    if job.saved_return then
        local saved=job.saved_return
        if not Open.matches_opened_file(destination.path,saved.origin.stamp)
            or not job.native and book and saved.version<Identity.version(book.bookVersion)
            or saved.version==0 and not import_return_claims(book,job,saved.origin,saved.arrival) then return end
        if saved.origin.native then
            local native=require('weread.lib.native_direct_cache').identify(host.settings,job.auth.vid,destination.path,current)
            if not native or native.book_id~=job.book_id or native.chapter_uid~=destination.uid
                or native.file_id~=destination.file_id or native.book_version~=saved.version then return end
            destination.native=native
        end
    end
    local catalog,chapters,digest,snapshot,native_copies
    local function use_native_catalog()
        if not job.native or not job.native.source_catalog_sha256 then return false end
        local rows,copies=require('weread.lib.native_direct_cache').link_catalog(host.settings,job.auth.vid,job.native,current)
        if not rows then return false end
        chapters,native_copies=rows,copies
        digest,snapshot=job.native.source_catalog_sha256,{kind='native_sources'}
        return true
    end
    local function use_download_catalog()
        if not book or not job.book_version or job.book_version==0 then return false end
        local function paths_digest(raw)
            if not dense(raw,Task.MAX_CATALOG) or #raw==0 or chapters and not same_order(chapters,raw) then return end
            local projected,hash=capture_catalog(host,raw,true)
            if projected and BookLinks.has_explicit_paths(projected) then return hash end
        end
        local saved,proof
        if earlier then
            saved,proof=require('weread.ui.checkpoint_reading').order_catalog(host,book,Open.stamp,paths_digest,earlier)
        else
            saved,proof=Catalog.download(host,book,Open.stamp,snapshot,paths_digest)
        end
        if not saved or proof.version~=job.book_version then return false end
        if snapshot and snapshot.kind=='inline' then proof.regular_digest=digest end
        catalog,snapshot=saved,proof
        chapters,digest=capture_catalog(host,catalog,true)
        return true
    end
    if destination and destination.snapshot and destination.snapshot.kind=='native_sources' then
        if not job.native or not destination.native or job.native.source_catalog_sha256~=destination.catalog
            or destination.native.source_catalog_sha256~=destination.catalog then return {changed_catalog=true} end
        digest,snapshot=destination.catalog,destination.snapshot
    elseif destination and book and Catalog.current(host,book,destination.snapshot,Open.stamp) then
        digest,snapshot=destination.catalog,destination.snapshot
    elseif earlier then
        if not use_download_catalog() then
            local checkpoint=require('weread.ui.checkpoint_reading')
            if checkpoint.find(host,job.book_id,nil,job.auth,current,earlier) then return end
            chapters,digest,snapshot=require('weread.lib.retained_link_catalog').snapshot(host,book,earlier,older_uid,Open.stamp)
            if not chapters then return end
        end
    else
        if book then catalog,snapshot=Catalog.read(host,book,Open.stamp,true) end
        if snapshot and dense(catalog,Task.MAX_CATALOG) and #catalog>0 then
            chapters,digest=capture_catalog(host,catalog)
            if chapters and destination and destination.snapshot and destination.snapshot.kind=='download'
                and not BookLinks.has_explicit_paths(chapters) then use_download_catalog() end
        elseif not catalog then
            use_download_catalog()
        end
        if not chapters and not destination then use_native_catalog() end
        if not chapters then return end
    end
    local expected_catalog=destination and destination.catalog or job.catalog
    if expected_catalog and digest~=expected_catalog then return {changed_catalog=true} end
    local uid=job.native and job.native.chapter_uid
    if earlier then
        uid=older_uid
        if destination and Claims.earlier_single(book,destination.path,earlier)~=destination.uid then return end
    elseif not uid and not job.combined then
        local evidence=host:getChapterFileEvidence(book,job.path)
        uid=evidence.uid and tostring(evidence.uid)
        if not uid or evidence.combined or not ReadAccess.is_cached_chapter(book.cached_chapters,uid,job.path) then return end
    end
    local stamps={}
    local function archive(path,members)
        local before=Open.stamp(path)
        if not before or path==job.path and before~=job.source_stamp then return end
        local value=require('weread.lib.source_archive').read(path,members)
        if value and Open.stamp(path)==before then stamps[path]=before;return value end
    end
    local function read_saved(entry,path,file_id)
        local stamp=Open.stamp(path)
        if not stamp or path==job.path and stamp~=job.source_stamp then return end
        local opened,html=require('weread.lib.native_direct_cache').open_search(host.settings,job.auth.vid,entry,
            current)
        if opened and opened.path==path and opened.file_id==file_id and Open.stamp(path)==stamp then
            stamps[path]=stamp
            return {identity=opened,html=html,sha256=Crypto.sha256_hex(html)}
        end
        return nil,'source_unavailable'
    end
    local function read_combined(path,target_uid,file_id,render_path,expected)
        if not book or not combined_claimed(book,path) then return end
        local found=Task.read_combined({book_id=job.book_id,chapters=chapters},path,target_uid,file_id,archive,render_path)
        if found and (not expected.opf_hash or found.combined.opf_hash==expected.opf_hash) then
            if not chapters then found.combined.partial=expected.partial end
            return found
        end
    end
    local result
    if destination then
        result=prepare_history(job,uid,archive,read_saved,read_combined,earlier)
    else
        local read_source,viewport
        if job.combined then
            local source=read_combined(job.path,nil,job.file_id,job.link_render_path,job.combined)
            if not source then return end
            viewport=job.render_path==job.link_render_path and source
                or read_combined(job.path,nil,job.file_id,job.render_path,job.combined)
            if not viewport then return end
            uid=source.uid
            read_source=function() return source end
        elseif job.native then
            local checked,source,reason
            read_source=function(path,file_id)
                if not checked then source,reason=read_saved(job.native,path,file_id);checked=true end
                return source,reason
            end
        end
        local copies=earlier and {cached_chapters={[uid]=job.path}} or native_copies and {} or book
        result=Task.prepare(link_input(job,copies,chapters,uid,earlier),archive,read_source)
        -- A legacy order-only catalog can be supplemented by a matching
        -- paused catalog after its ordinal aliases fail to resolve the link.
        if snapshot.kind~='download' and not native_copies and result.reason=='link_unavailable'
            and not BookLinks.has_explicit_paths(chapters) and use_download_catalog() then
            result=Task.prepare(link_input(job,copies,chapters,uid,earlier),archive,read_source)
        end
        if not native_copies and (result.reason=='source_unavailable' or result.reason=='link_unavailable') and use_native_catalog() then
            result=Task.prepare(link_input(job,{},chapters,uid),archive,read_source)
        end
        if viewport then
            result.uid,result.source_combined,result.source_sha256=viewport.uid,viewport.combined,viewport.sha256
        end
        if earlier then
            find_earlier_target(host,job,result,book,archive,current,snapshot.kind=='download')
        elseif native_copies then
            if result.kind=='needs_download' then saved_target(host,job,result,current,native_copies(result.target_uid)) end
        else
            find_saved_target(host,job,result,job.source_stamp,book,chapters,archive)
            if result.kind=='needs_download' and not result.local_only and job.allow_download and not job.downloaded then
                for index,chapter in ipairs(chapters) do
                    if tostring(chapter.chapterUid or chapter.uid or '')==result.target_uid then
                        result.download_chapter=catalog[index]
                        break
                    end
                end
            end
        end
    end
    result.uid,result.catalog,result.snapshot=result.uid or uid,digest,snapshot
    result.target_stamp=result.target_stamp or stamps[result.target_path]
    if job.saved_return and (Open.stamp(job.path)~=job.source_stamp or result.kind=='ready' and (
        Open.stamp(result.target_path)~=result.target_stamp
        or not Open.matches_opened_file(result.target_path,job.saved_return.origin.stamp))) then return end
    local saved=job.saved_return
    local expected_archive=saved or job.memory_return
    if expected_archive and expected_archive.version==0 and result.kind=='ready' then
        local first=import_archive_sha256(job.path,job.source_stamp)
        local second=import_archive_sha256(result.target_path,result.target_stamp)
        if first==expected_archive.arrival.archive_sha256 and second==expected_archive.origin.archive_sha256 then
            result.import_return_archives={source=first,target=second}
        elseif saved then return end
    elseif not destination and result.kind=='ready' and job.book_version==0 and not job.native and not job.combined
        and not result.native and not result.combined and snapshot.kind~='download' and snapshot.kind~='native_sources' then
        result.import_return_archives=import_return_archives(job,book,result,archive)
    end
    if not earlier and not destination and not job.tried_checkpoint and result.kind=='ready' and result.target_stamp
        and not result.native and not result.combined and result.target_path~=job.path then
        local candidate=require('weread.ui.checkpoint_reading').illustration_repair_candidate(
            host,book,result.target_uid,result.target_path)
        if candidate then
            result.checkpoints,result.source_stamp={candidate},job.source_stamp
        end
    end
    return result
end
run_local_check=function(host,job)
    return work(host,job,function() return prepare_local(host,job) end,function(result,book) return follow(host,job,result,book) end)
end
local function start(host,current)
    current.document=host.ui.document;current.link=host.ui.link;current.session=host._reader_session_gen or 0
    current.marker=marker(host);current.location=location(host);current.started=os.time()
    M.cancel(host)
    host._chapter_link_job=current
    current.notice=function()
        current.notice=nil
        if same_view(host,current) and not host.busy_message then busy(host,current) end
    end
    UI:scheduleIn(.35,current.notice)
    return current
end
local function start_check(host,current)
    if not current.source_stamp then current.source_stamp=Open.stamp(current.path) end
    if current.combined then
        local member=Dom.member(host.ui.document,marker(host))
        if not member then return true end
        current.render_path=member.render_path
    end
    local job=start(host,current)
    if not job.source_stamp then fail(host,job);return true end
    run_local_check(host,job)
    return true
end
local function saved_history(host,direction)
    local raw=Return.read(host,linked_book_id(host,host._chapter_links and host._chapter_links.native))
    if not raw then return end
    local current=describe_reader(host)
    local saved=Return.load(host,current,raw,direction)
    if not saved then return end
    local stamp=Open.active_file_stamp(host,current.path)
    if stamp and Open.matches_opened_file(current.path,saved.arrival.stamp) then
        return saved,raw,current,stamp
    end
end

local function go_history(host,direction)
    local target,index=History.candidate(host.ui.link,direction)
    -- A native location in either stack retains priority.
    if not target and index>=1 then return false end
    local current
    if target then
        current=describe_reader(host)
        if not current then return true end
        local raw=Return.read(host,current.book_id)
        local saved=Return.load(host,current,raw,direction)
        if saved and saved.origin.path==target.path and saved.origin.uid==target.uid
            and saved.origin.file_id==target.file_id and saved.origin.sha256==target.sha256
            and saved.location.xpointer==target.location.xpointer then
            current.memory_return,current.memory_return_snapshot=saved,raw
        end
    else
        local saved,raw,description,stamp=saved_history(host,direction)
        if not saved then return false end
        current=description
        current.saved_return,current.return_snapshot,current.source_stamp=saved,raw,stamp
        local origin=saved.origin
        target={owner=current.owner,book_id=current.book_id,auth=current.auth,path=origin.path,uid=origin.uid,
            file_id=origin.file_id,sha256=origin.sha256,combined=origin.combined,location=saved.location,
            catalog=saved.catalog,snapshot=saved.catalog_kind~='regular' and {kind=saved.catalog_kind} or nil}
    end
    if target.owner~=current.owner or target.book_id~=current.book_id
        or not host.settings:auth_scope_matches(target.auth) then return true end
    current.direction,current.index,current.destination=direction,index,target
    return start_check(host,current)
end

function M.detach(host)
    local job=host._chapter_link_job
    if host._chapter_link_fallback or job and not job.dispatched then M.cancel(host) end
    local state=host._chapter_links;host._chapter_links=nil
    if not state then return end
    for name,wrapper in pairs(state.wrappers) do
        if state.link[name]==wrapper then state.link[name]=state.originals[name] end
    end
    for item,methods in pairs(state.menu_wrappers) do
        if item.enabled_func==methods.wrapper then item.enabled_func=methods.original end
    end
end
function M.attach(host,native,combined)
    local previous=host._chapter_links
    local saved=previous and previous.native
    if native and saved and host.ui and previous.document==host.ui.document and previous.link==host.ui.link
        and saved.owner==native.owner and saved.file_id==native.file_id and saved.key==native.key and saved.copy==native.copy then
        return true
    end
    M.detach(host)
    -- Document identity is already pinned when the reader opens. Defer the
    -- catalog and account checks until a candidate crosses a file boundary.
    local ui,_,identity=link_reader(host,native,combined)
    if not ui then return false end
    if not combined and identity.chapter_count>1 then combined={file_id=identity.file_id} end
    local link=ui.link
    local state={link=link,document=ui.document,native=native,combined=combined,wrappers={},originals={}}
    host._chapter_links=state
    local function active() return host._chapter_links==state and host.ui==ui and ui.document==state.document and ui.link==link end
    local function install(name,handler)
        local original=link[name]
        if type(original)~='function' then return end
        state.originals[name]=original
        local wrapper=function(link_self,...)
            if active() and handler(...) then return true end
            return original(link_self,...)
        end
        state.wrappers[name]=wrapper;link[name]=wrapper
    end
    install('onGotoLink',function(target)
        if type(target)~='table' or type(target.xpointer)~='string' then return false end
        local pointer=BookLinks.native_xpointer(state.document,target.xpointer)
        if state.document:isXPointerInDocument(pointer) then return false end
        if not target.xpointer:match('^#_doc_fragment_%d+_ ') and not BookLinks.native_uri_key(Task.RENDER_PATH,target.xpointer) then
            return false
        end
        local path,fragment_number=Task.RENDER_PATH,0
        if not native then
            local member=target.from_xpointer and Dom.member(state.document,target.from_xpointer)
            if member and member.render_path:match('^OEBPS/text/chapter%-%d+%.xhtml$') then
                path=member.render_path
                fragment_number=(tonumber(member.root:match('%[(%d+)%]$')) or 1)-1
            elseif state.combined then return false end
        end
        if not BookLinks.native_uri_key(path,target.xpointer,fragment_number) then return false end
        if path~=Task.RENDER_PATH and not state.combined then state.combined={file_id=identity.file_id} end
        local current=describe_reader(host)
        if not current then return false end
        current.native_uri,current.from_xpointer,current.direction=target.xpointer,target.from_xpointer,'new'
        current.link_render_path,current.fragment_number=path,fragment_number
        current.allow_download=not native and not state.combined and network_available(host)
        return start_check(host,current)
    end)
    install('onGoBackLink',function() return go_history(host,'back') end)
    install('onGoForwardLink',function() return go_history(host,'forward') end)
    local function clear_history(direction)
        -- ReaderLink may add the opening location during reader initialization.
        if ui.postReaderReadyCallback then return end
        local raw=Return.read(host,linked_book_id(host,native))
        if not raw or direction and raw.schema==1 then return end
        local current=describe_reader(host)
        if current then Return.clear(host,current.auth,current.owner,raw,direction) end
    end
    install('onClearForwardLocationStack',function() clear_history('forward') end)
    install('onClearLocationStack',function() clear_history() end)
    local options={go_to_previous_location='back',go_to_next_location='forward'}
    state.menu_wrappers=setmetatable({},{__mode='k'})
    local function enable_history(item,direction)
        local original=item and item.enabled_func
        if not original or state.menu_wrappers[item] then return end
        local wrapper=function(...)
            return original(...) or active() and saved_history(host,direction)~=nil
        end
        item.enabled_func=wrapper
        state.menu_wrappers[item]={wrapper=wrapper,original=original}
    end
    local add_to_menu=link.addToMainMenu
    if add_to_menu then
        local wrapper=function(link_self,items)
            add_to_menu(link_self,items)
            if active() then
                for name,direction in pairs(options) do enable_history(items[name],direction) end
            end
        end
        state.originals.addToMainMenu=add_to_menu
        state.wrappers.addToMainMenu=wrapper
        link.addToMainMenu=wrapper
    end
    local sorted=ui.menu and ui.menu.tab_item_table
    if sorted then
        local sorter=require('ui/menusorter')
        for name,direction in pairs(options) do enable_history(sorter:findById(sorted,name),direction) end
    end
    return true
end
return M

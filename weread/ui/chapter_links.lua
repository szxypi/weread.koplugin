-- Standalone chapter links use the existing downloader, then enter the native
-- reader at a verified literal anchor. No WebView or new network protocol.
local Task=require('weread.lib.chapter_link_worker')
local History=require('weread.lib.chapter_link_history')
local NativePosition=require('weread.lib.chapter_link_position')
local Identity=require('weread.lib.book_file_identity')
local Context=require('weread.lib.source_context')
local BookLinks=require('weread.lib.book_link_paths')
local ReadAccess=require('weread.lib.read_access')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Crypto=require('weread.lib.crypto')
local Open=require('weread.ui.cached_chapter_open')
local Dom=require('weread.lib.source_dom')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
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
local function capture_catalog(host,source)
    local chapters,stamp={},{}
    for index,chapter in ipairs(source) do
        if type(chapter)~='table' then return end
        local item,row={},{}
        for n,key in ipairs(metadata) do
            local value=chapter[key]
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

-- An active job owns a copy of the link fields and file lists. Re-read
-- the catalog at each boundary, then compare without allocating another
-- projection or serializing it. History frames only hold the digest.
local function matches_catalog(source,expected)
    if #source~=#expected then return false end
    for index,chapter in ipairs(source) do
        if type(chapter)~='table' then return false end
        local snapshot=expected[index]
        for _,key in ipairs(metadata) do
            if chapter[key]~=snapshot[key] then return false end
        end
        local files=chapter.files
        if files==nil then
            if #snapshot.files~=0 then return false end
        else
            if not dense(files,max_chapter_files) or #files~=#snapshot.files then return false end
            for i,path in ipairs(files) do
                if path~=snapshot.files[i] then return false end
            end
        end
    end
    return true
end
local function link_reader(host,native,combined)
    local ui=host.ui
    local id=native and native.book_id or host._current_weread_book_id
    if not id or not ui or not ui.document or not ui.rolling or not ui.link then return end
    id=tostring(id)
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
    return {book_id=id,path=ui.document.file,file_id=identity.file_id,owner=owner,auth=auth,native=native,combined=combined}
end
local function describe(host,expected)
    local current=describe_reader(host,expected)
    if not current then return end
    local book=ReadAccess.load_cached_book(host.settings,current.book_id)
    if book and host.ensureChaptersLoaded then book.chapters=host:ensureChaptersLoaded(book,true) end
    if type(book)~='table' or not dense(book.chapters,Task.MAX_CATALOG) or #book.chapters==0 then return end
    local chapters,digest
    if expected then
        if not matches_catalog(book.chapters,expected.chapters) then return end
    else
        chapters,digest=capture_catalog(host,book.chapters)
        if not chapters then return end
    end
    local chapter,full=select(2,host:getChapterInfoFromFile(book,current.path))
    if not chapter or full then return end
    local uid=tostring(chapter.chapterUid or chapter.uid or '')
    if uid=='' or ReadAccess.cached_chapter(book.cached_chapters,uid)~=current.path then return end
    current.uid,current.chapters,current.catalog=uid,chapters,digest
    return current,book
end
local function combined_claimed(book,path)
    return book.cached_full_book==path or book.cached_file==path
        or select(2,require('weread.lib.chapter_cache_claim').shared(book,path))
end
local function offline_book(host,job,target,cache_committed)
    local path,uid,file_id,file_stamp=job.path,job.uid,job.file_id,job.source_stamp
    if target then path,uid,file_id,file_stamp=target.target_path,target.target_uid,target.target_file_id,target.target_stamp end
    local current=describe_reader(host,job,target and target.native,target and target.combined)
    if not current or current.path~=path or current.file_id~=file_id or not file_stamp then return end
    if target then
        if not Open.matches_opened_file(path,file_stamp) then return end
    elseif Open.stamp(path)~=file_stamp then return end
    local book=ReadAccess.load_cached_book(host.settings,job.book_id)
    if job.snapshot.kind=='native_sources' then
        if current.native and current.native.chapter_uid==uid and current.native.source_catalog_sha256==job.catalog then
            return book or {book_id=job.book_id}
        end
        return
    end
    if not book or not (current.native and current.native.chapter_uid==uid
        or current.combined and combined_claimed(book,path)
        or not current.native and not current.combined and ReadAccess.cached_chapter(book.cached_chapters,uid)==path) then return end
    if Catalog.current(host,book,job.snapshot,Open.stamp) then return book end
    -- Opening the reader can migrate an inline catalog. Publishing the
    -- saved chapter can also change the inline metadata's file stamp.
    if (target or cache_committed) and job.snapshot.kind=='inline' then
        local chapters=Catalog.read(host,book)
        if dense(chapters,Task.MAX_CATALOG) then
            local _,digest=capture_catalog(host,chapters)
            if digest==job.catalog then return book end
        end
    end
end
local function live(job)
    local elapsed=os.time()-job.started
    return not job.cancelled and elapsed>=0 and elapsed<=180
end
local function same_view(host,job)
    local ui=host.ui
    return host._chapter_link_job==job and ui and ui.document==job.document
        and ui.document.file==job.path and ui.link==job.link
        and (job.native and host._chapter_links and host._chapter_links.native==job.native
            or not job.native and tostring(host._current_weread_book_id or '')==job.book_id)
        and (not job.combined or host._chapter_links and host._chapter_links.combined==job.combined)
        and (host._reader_session_gen or 0)==job.session and marker(host)==job.marker
        and Context.same_location(job.location,location(host))
end
local function dismiss(host,job)
    if job.notice then UI:unschedule(job.notice);job.notice=nil end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    job.busy=nil
end
function M.cancel(host)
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
        if job.offline then
            local book=offline_book(host,job,nil,cache_committed)
            if book then return book end
        else
            local current,book=describe(host,job)
            if current and current.uid==job.uid and current.path==job.path and current.file_id==job.file_id then return book end
        end
    end
    cancel_if_current(host,job)
end
function M.view_changed(host)
    local job=host._chapter_link_job
    -- Repeated viewport notifications only check the active reader. Results
    -- still recheck the catalog and authorization before they are used.
    if job and not job.dispatched and not (live(job) and same_view(host,job)) then M.cancel(host) end
end
local function fail(host,job,message)
    if host._chapter_link_job~=job then return end
    M.cancel(host)
    host:showTransientInfo(message or _('Could not open this chapter link. The current reading position is kept.'),4)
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
local function open(host,job,result,book)
    if type(result.target_path)~='string' or result.target_path==''
        or result.combined and not combined_claimed(book,result.target_path)
        or not result.native and not result.combined and ReadAccess.cached_chapter(book.cached_chapters,result.target_uid)~=result.target_path
        or job.offline and (not result.target_stamp or Open.stamp(result.target_path)~=result.target_stamp) then
        fail(host,job);return
    end
    if job.combined and not job.combined.opf_hash then
        local source=job.source_combined
        if not require('weread.lib.chapter_cache_claim').document_matches(source,host.ui.document,job.book_id) then
            fail(host,job);return
        end
        job.combined.opf_hash,job.combined.partial=source.opf_hash,source.partial
    end
    job.source_sha256=result.source_sha256
    local departing=frame(host,job,job.direction,job.index)
    local sync=host.progress_sync
    if sync and not job.native then
        if not (job.source_combined and job.source_combined.partial) then sync:checkpoint_local('chapter_link_departure') end
        sync:begin_file_resume_departure()
    end
    dismiss(host,job);job.dispatched=true
    local used=false
    local function handoff(reader)
        if used then return false end
        used=true
        local valid=live(job) and (host._reader_session_gen or 0)==job.session+1
            and account(host)==job.owner and host.settings:auth_scope_matches(job.auth)
        if host._chapter_link_job==job then host._chapter_link_job=nil end
        local next_host=reader and reader.weread
        if not valid or not next_host or next_host==host then return false end
        if job.offline then
            if not offline_book(next_host,job,result) then
                return false
            end
        else
            local current=describe(next_host,job)
            if not current or current.uid~=result.target_uid or current.path~=result.target_path
                or current.file_id~=result.target_file_id then return false end
        end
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
            resume=next_sync:begin_file_resume(result.combined and {partial_combined=result.combined.partial} or nil)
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
        end
        if resume then next_sync:finish_file_resume(resume,applied) end
        if not applied then next_host:showTransientInfo(_('Could not locate the linked text in this chapter.'),4) end
        return applied
    end
    if result.native then
        handoff=require('weread.ui.native_home_resume').for_verified_open(result.target_path,result.native,job.auth,handoff)
    end
    host:openFile(result.target_path,handoff)
end
local function work(host,job,task,callback)
    if not (live(job) and same_view(host,job)) then cancel_if_current(host,job);return false end
    if not job.worker then
        local ok,value=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UI,codec=host.client,max_bytes=128*1024,fast_start=job.offline,
            }
        end)
        if not ok then fail(host,job);return false end
        job.worker=value
    end
    local ok,started=pcall(job.worker.start,job.worker,task,function(result)
        if job.offline then
            if not (live(job) and same_view(host,job)) then cancel_if_current(host,job);return end
            if type(result)~='table' or not result.snapshot then
                if type(result)=='table' and result.changed_history then cancel_if_current(host,job)
                else fail(host,job) end
                return
            end
            job.uid,job.catalog,job.snapshot=result.uid,result.catalog,result.snapshot
            job.source_combined=result.source_combined
        end
        local book=current_book(host,job)
        if not book then return end
        if type(result)~='table' or result.kind~='ready' and result.kind~='needs_download' then fail(host,job);return end
        callback(result,book)
    end)
    if not ok or not started then fail(host,job);return false end
    return true
end
local prepare
local function download(host,job,result,book)
    if job.downloaded then fail(host,job);return end
    local chapter
    for _i,item in ipairs(book.chapters or {}) do
        if tostring(item.chapterUid or item.uid or '')==result.target_uid then chapter=item;break end
    end
    if not chapter then fail(host,job);return end
    job.downloaded=true;dismiss(host,job)
    local callback
    callback=function(ok)
        if job.download_callback~=callback then return end
        job.download_callback=nil
        UI:scheduleIn(0.1,function()
            local refreshed=current_book(host,job)
            if not refreshed then return end
            if not ok then fail(host,job);return end
            busy(host,job);prepare(host,job,refreshed)
        end)
    end
    job.download_callback=callback
    local ok,started=pcall(host.downloader.start,host.downloader,book,{chapter},'chapter',{
        single_chapter=true,silent_completion=true,offer_read=false,on_complete=callback})
    if not ok or not started then fail(host,job) end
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
    if result.kind~='needs_download' or job.tried_checkpoint or not source_stamp
        or Open.stamp(job.path)~=source_stamp then return result end
    local function current() return host.settings:auth_scope_matches(job.auth) end
    if job.offline then
        if saved_target(host,job,result,current) then return result end
        local paths={ReadAccess.cached_chapter(book.cached_chapters,result.target_uid) or false,
            book.cached_full_book or false,book.cached_file or false}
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
    end
    result.checkpoints=require('weread.ui.checkpoint_reading').find(host,job.book_id,result.target_uid,job.auth,current)
    if result.checkpoints then result.source_stamp=source_stamp end
    return result
end

local function follow(host,job,result,book)
    if result.kind=='ready' then return open(host,job,result,book) end
    local function unavailable(latest)
        local disconnected=host.isNetworkLinkAvailable and not host:isNetworkLinkAvailable()
        if job.native and not disconnected then return fail(host,job) end
        if job.offline or disconnected then
            return fail(host,job,_('The linked chapter is unavailable offline. Connect to download it.'))
        end
        if latest then return download(host,job,result,latest) end
    end
    if not result.checkpoints then return unavailable(book) end
    job.tried_checkpoint=true
    dismiss(host,job)
    local function current()
        return live(job) and same_view(host,job) and account(host)==job.owner
            and host.settings:auth_scope_matches(job.auth) and Open.stamp(job.path)==result.source_stamp
            and (not job.offline or Catalog.current(host,book,job.snapshot,Open.stamp))
    end
    local function cancel() cancel_if_current(host,job) end
    if not current() then return cancel() end
    local started=require('weread.ui.checkpoint_reading').open(host,book,result.target_uid,result.checkpoints,current,{
        owner=job,
        on_cancel=cancel,
        on_stale=cancel,
        on_unavailable=function() return unavailable(current_book(host,job)) end,
        bind=function(path)
            local stamp=Open.stamp(path)
            local bound=stamp and Task.bind_target(result,path)
            if bound and Open.stamp(path)==stamp then bound.target_stamp=stamp;return bound end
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

local function link_input(job,book,chapters,uid)
    return {book_id=job.book_id,chapter_uid=uid,file=job.path,file_id=job.file_id,
        native_uri=job.native_uri,fragment_number=job.fragment_number,chapters=chapters,cached_chapters=book.cached_chapters or {}}
end
prepare=function(host,job,book)
    local input=link_input(job,book,job.chapters,job.uid)
    return work(host,job,function()
        local stamp=Open.stamp(job.path)
        return find_saved_target(host,job,Task.prepare(input),stamp)
    end,function(result,checked) return follow(host,job,result,checked) end)
end
local function prepare_history(job,uid,archive,read_saved,read_combined)
    local target=job.destination
    local source,destination
    if job.native then source=read_saved(job.native,job.path,job.file_id)
    elseif job.combined then source=read_combined(job.path,nil,job.file_id,job.render_path,job.combined)
    else source=Task.read(job.path,job.book_id,uid,job.file_id,archive) end
    if target.native then destination=read_saved(target.native,target.path,target.file_id)
    elseif target.combined then destination=read_combined(target.path,target.uid,target.file_id,target.combined.render_path,target.combined)
    else destination=Task.read(target.path,target.book_id,target.uid,target.file_id,archive) end
    if not source or not destination or destination.sha256~=target.sha256 then return {kind='unavailable'} end
    return {kind='ready',source_sha256=source.sha256,target_uid=target.uid,target_path=target.path,
        target_file_id=target.file_id,target_sha256=destination.sha256,native=target.native,combined=destination.combined,
        source_combined=source.combined,uid=source.uid or uid}
end
local function prepare_offline(host,job)
    local book=ReadAccess.load_cached_book(host.settings,job.book_id)
    local destination=job.destination
    local function current() return host.settings:auth_scope_matches(job.auth) end
    local chapters,digest,snapshot,native_copies
    local function use_native_catalog()
        if not job.native or not job.native.source_catalog_sha256 then return false end
        local rows,copies=require('weread.lib.native_direct_cache').link_catalog(host.settings,job.auth.vid,job.native,current)
        if not rows then return false end
        chapters,native_copies=rows,copies
        digest,snapshot=job.native.source_catalog_sha256,{kind='native_sources'}
        return true
    end
    if destination and destination.snapshot and destination.snapshot.kind=='native_sources' then
        if not job.native or not destination.native or job.native.source_catalog_sha256~=destination.catalog
            or destination.native.source_catalog_sha256~=destination.catalog then return {changed_history=true} end
        digest,snapshot=destination.catalog,destination.snapshot
    elseif destination and book and Catalog.current(host,book,destination.snapshot,Open.stamp) then
        digest,snapshot=destination.catalog,destination.snapshot
    else
        local catalog
        if book then catalog,snapshot=Catalog.read(host,book,Open.stamp) end
        if snapshot and dense(catalog,Task.MAX_CATALOG) and #catalog>0 then
            chapters,digest=capture_catalog(host,catalog)
        elseif not destination then
            use_native_catalog()
        end
        if not chapters then return end
        if destination and digest~=destination.catalog then return {changed_history=true} end
    end
    local uid=job.native and job.native.chapter_uid
    if not uid and not job.combined then
        local evidence=host:getChapterFileEvidence(book,job.path)
        uid=evidence.uid and tostring(evidence.uid)
        if not uid or evidence.combined or ReadAccess.cached_chapter(book.cached_chapters,uid)~=job.path then return end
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
        result=prepare_history(job,uid,archive,read_saved,read_combined)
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
        result=Task.prepare(link_input(job,native_copies and {} or book,chapters,uid),archive,read_source)
        if viewport then
            result.uid,result.source_combined,result.source_sha256=viewport.uid,viewport.combined,viewport.sha256
        end
        if not native_copies and (result.reason=='source_unavailable' or result.reason=='link_unavailable') and use_native_catalog() then
            result=Task.prepare(link_input(job,{},chapters,uid),archive,read_source)
        end
        if native_copies then
            if result.kind=='needs_download' then saved_target(host,job,result,current,native_copies(result.target_uid)) end
        else
            find_saved_target(host,job,result,job.source_stamp,book,chapters,archive)
        end
    end
    result.uid,result.catalog,result.snapshot=result.uid or uid,digest,snapshot
    result.target_stamp=result.target_stamp or stamps[result.target_path]
    return result
end
local function use_offline(host)
    return host.getChapterFileEvidence and host.isNetworkLinkAvailable and not host:isNetworkLinkAvailable()
end
local function start(host,current)
    current.document=host.ui.document;current.link=host.ui.link;current.session=host._reader_session_gen or 0
    current.marker=marker(host);current.location=location(host);current.started=os.time()
    M.cancel(host)
    host._chapter_link_job=current
    if current.offline then
        current.notice=function()
            current.notice=nil
            if same_view(host,current) and not host.busy_message then busy(host,current) end
        end
        UI:scheduleIn(.35,current.notice)
    else
        busy(host,current)
    end
    return current
end
local function start_offline(host,current)
    current.offline=true
    current.source_stamp=Open.stamp(current.path)
    if current.combined then
        local member=Dom.member(host.ui.document,marker(host))
        if not member then return true end
        current.render_path=member.render_path
    end
    local job=start(host,current)
    if not job.source_stamp then fail(host,job);return true end
    work(host,job,function() return prepare_offline(host,job) end,
        function(result,book) return follow(host,job,result,book) end)
    return true
end
local function go_history(host,direction)
    local target,index=History.candidate(host.ui.link,direction)
    if not target then return false end
    local offline=target.native~=nil or host._chapter_links.native~=nil or target.combined~=nil
        or host._chapter_links.combined~=nil or use_offline(host)
    local current
    if offline then current=describe_reader(host) else current=describe(host) end
    if not current or target.owner~=current.owner or target.book_id~=current.book_id
        or not offline and target.catalog~=current.catalog or not host.settings:auth_scope_matches(target.auth) then return true end
    current.direction,current.index,current.destination=direction,index,target
    if offline then return start_offline(host,current) end
    local job=start(host,current)
    work(host,job,function() return prepare_history(job,job.uid) end,function(result,book) open(host,job,result,book) end)
    return true
end
function M.detach(host)
    local job=host._chapter_link_job
    if job and not job.dispatched then M.cancel(host) end
    local state=host._chapter_links;host._chapter_links=nil
    if not state then return end
    for name,wrapper in pairs(state.wrappers) do
        if state.link[name]==wrapper then state.link[name]=state.originals[name] end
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
        local offline=use_offline(host)
        if state.combined and not offline then return false end
        if native or offline then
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
            return start_offline(host,current)
        end
        if not BookLinks.native_uri_key(Task.RENDER_PATH,target.xpointer) then return false end
        local current,book=describe(host)
        if not current then return false end
        local job=start(host,current);job.native_uri=target.xpointer;job.from_xpointer=target.from_xpointer;job.direction='new'
        prepare(host,job,book);return true
    end)
    install('onGoBackLink',function() return go_history(host,'back') end)
    install('onGoForwardLink',function() return go_history(host,'forward') end)
    return true
end
return M

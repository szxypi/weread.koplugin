-- Explicit personal highlight/thought-quote navigation. Source/archive work is
-- outside the UI process; only its scoped result can open a native document.
local MarkTarget=require('weread.lib.my_mark_target')
local ThoughtTarget=require('weread.lib.my_thought_target')
local BookmarkTarget=require('weread.lib.my_bookmark_target')
local Open=require('weread.ui.cached_chapter_open')
local Context=require('weread.lib.source_context')
local LocalExport=require('weread.lib.local_export')
local NetworkLink=require('weread.lib.network_link')
local ReadAccess=require('weread.lib.read_access')
local WorkerSettings=require('weread.lib.worker_settings')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local cache_changed='Reading position or cache changed. Please try again.'

local function locate_in_archive(locate)
    local read=require('weread.lib.source_archive').read
    local stamps={}
    local result=locate(function(path,members)
        local stamp=Open.stamp(path)
        if stamps[path]==nil then stamps[path]=stamp or false end
        if not stamp or stamp~=stamps[path] then return end
        local data,reason=read(path,members)
        if Open.stamp(path)==stamp then return data,reason end
        stamps[path]=false
    end)
    if type(result)=='table' and result.position and result.file then result.file_stamp=stamps[result.file] end
    for _,copy in ipairs(type(result)=='table' and result.retained_choices or {}) do
        copy.file_stamp=stamps[copy.file]
    end
    return result
end

local function same_file(result)
    return type(result.file_stamp)=='string' and Open.stamp(result.file)==result.file_stamp
end
local function close_busy(host,job)
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    job.busy=nil
end
local function close_confirm(job)
    local confirm=job.confirm;job.confirm=nil
    if confirm then UI:close(confirm) end
end
local function close_choice(job)
    local menu=job.choice;job.choice=nil
    if menu then UI:close(menu) end
end
local function cancel_download(host,job)
    local complete=job.download;job.download=nil
    if complete and host.downloader then host.downloader:cancelRequest(complete,'cancelled') end
end
local function release_incoming(host,owner)
    local incoming=host._native_direct_note_incoming
    if not incoming or owner and incoming.owner~=owner then return nil end
    host._native_direct_note_incoming=nil
    if incoming.task then UI:unschedule(incoming.task);incoming.task=nil end
    return incoming
end
function M.cancel_incoming(host)
    local incoming=release_incoming(host)
    if incoming and incoming.owner then M.cancel(host,incoming.owner) end
end
function M.on_view_changed(host)
    local incoming=host._native_direct_note_incoming
    if incoming and incoming.current and not incoming.current() then M.cancel_incoming(host) end
end
function M.cancel(host,owner)
    local job=owner.navigation;owner.navigation=nil
    if not job then return end
    release_incoming(host,owner)
    job.work=nil
    if job.worker then job.worker:cancel() end
    if job.checkpoint_owner then Open.cancel(host,job.checkpoint_owner) end
    if job.task then UI:unschedule(job.task) end
    close_choice(job)
    close_confirm(job)
    cancel_download(host,job)
    close_busy(host,job)
end
function M.network_disconnected(host)
    local incoming=host._native_direct_note_incoming
    local function notify(owner)
        local job=owner and owner.navigation
        if job and job.on_disconnect then job.on_disconnect() end
    end
    notify(host._my_marks_owner)
    if incoming then notify(incoming.owner) end
end
local function owner_key(host) return host.library_db and host.library_db:accountKey() end
-- A saved public thought may have been deleted and re-added while the
-- chapter was being verified. Only consult its SQLite row at handoff.
local function favorite_current(host,owner)
    return not owner.saved_favorite or owner.saved_favorite(host)
end
local function scope_current(host,owner)
    if owner.local_search and not owner.scope then
        return not host.settings:get_auth_scope() and host.settings:get('auth_epoch',0)==owner.auth_epoch
    end
    return host.settings:auth_scope_matches(owner.scope)
end
local function reader_location(host)
    local doc=host.ui and host.ui.document
    return doc and Context.location(doc,host.ui.view and host.ui.view.view_mode or 'page')
end
local function capture_history(host)
    local ui=host.ui
    local link=ui.link
    if not link or type(link.getCurrentLocation)~='function' or type(link.addCurrentLocationToStack)~='function' then return end
    local before=reader_location(host)
    local ok,location=pcall(link.getCurrentLocation,link)
    if before and ok and type(location)=='table' and type(location.xpointer)=='string' and location.xpointer~='' then
        return {before=before,location=location,link=link,document=ui.document}
    end
end
local function remember_history(host,origin)
    local ui=host.ui
    if not origin or not ui or ui.document~=origin.document or ui.link~=origin.link then return end
    local before,after=origin.before,reader_location(host)
    if not after or before.view_mode~=after.view_mode then return end
    -- A different character on the same page does not create a new history entry.
    local moved=before.view_mode=='scroll' and before.pos~=after.pos
        or before.view_mode=='page' and before.page~=after.page
    if moved then pcall(origin.link.addCurrentLocationToStack,origin.link,origin.location) end
end
local function capture_departure(host,owner,job)
    local search=owner.local_search or owner.search_results
    if (job.remember_location or search) and Context.same_location(job.location,reader_location(host)) then
        return require('weread.ui.mark_navigation_return').capture(host,owner.account,owner.scope,
            search and 'search' or 'note')
    end
end
local function cancel_reading_report(host,book_id)
    if host.read_report and host.read_report.job then
        host.read_report:cancel_active_report(tostring(host:detectWeReadBook() or book_id))
    end
end

local function dispatch_options(host,owner,verified,prepare)
    local settings,library,ui=host.settings,host.library_db,host.ui
    local document,session=ui.document,host._reader_session_gen
    return {dispatch_guard=function(closed)
        if host._weread_suspended or host.settings~=settings or host.library_db~=library or host.ui~=ui
            or ui.document~=document or host._reader_session_gen~=session or owner_key(host)~=owner.account
            or not scope_current(host,owner) then return false end
        if not verified() then host:showInfo(_(cache_changed));return false end
        if closed then return prepare() end
        return true
    end}
end

local function open_bound(host,owner,job,result,current,from_checkpoint)
    if not current() then return end
    local function retained_current(next_host)
        if result.selected_retained then
            local saved=ReadAccess.load_cached_book(next_host.settings,owner.id)
            return require('weread.lib.chapter_cache_claim').retained_single(saved,result.file)==result.position.chapter_uid
        end
        return not job.row.retained or require('weread.lib.cached_search_target').retained_current(
            ReadAccess.load_cached_book(next_host.settings,owner.id),job.row)
    end
    local document,session=host.ui and host.ui.document,host._reader_session_gen or 0
    local same_reader=document and document.file==result.file
    local function verified() return same_file(result) and retained_current(host) and favorite_current(host,owner) end
    if not verified() or same_reader and not Open.active_file_stamp(host,result.file) then
        M.cancel(host,owner);host:showInfo(_(cache_changed));return
    end
    local account=owner.account
    local navigation=host.progress_sync and host.progress_sync.navigation_generation
    local old_sync=host.progress_sync
    local departure_navigation,departure_generation,departure_account
    local departure
    local started=os.time();local used=false
    local function receive(reader)
        if used then return false end
        used=true
        local next_host=reader and reader.weread
        local doc=next_host and next_host.ui and next_host.ui.document
        local elapsed=os.time()-started
        if elapsed<0 or elapsed>120 or not next_host or not doc or doc~=reader.document or doc.file~=result.file
            or owner_key(host)~=account or owner_key(next_host)~=account
            or not scope_current(host,owner) or not scope_current(next_host,owner)
            or tostring(next_host:detectWeReadBook() or '')~=owner.id or not next_host.progress_sync or not next_host.source_navigation
            or not (next_host==host and doc==document and (host._reader_session_gen or 0)==session
                and host.progress_sync.navigation_generation==navigation
                or next_host~=host and (host._reader_session_gen or 0)==session+(document and 1 or 0)
                    and next_host.progress_sync.navigation_generation==0
                    and (not old_sync or old_sync.navigation_generation==departure_navigation
                        and (departure_generation==nil or old_sync.generation==departure_generation+(document and 1 or 0))
                        and old_sync.account_generation==departure_account)) then return false end
        if not Open.active_file_stamp(next_host,result.file,result.file_stamp) or not retained_current(next_host)
            or not favorite_current(next_host,owner) then
            next_host:showInfo(_(cache_changed));return false
        end
        local sync=next_host.progress_sync
        local local_destination=from_checkpoint or owner.local_search or not owner.search_results or job.offline_search
            or not NetworkLink.available(host)
        local resume=local_destination and {allow_missing_catalog=true,allow_missing_weights=true,allow_partial_combined=true}
        if resume then
            local cached=ReadAccess.load_cached_book(next_host.settings,owner.id)
            if cached then
                resume.remember_partial_page=cached.cached_full_book==result.file or cached.cached_file==result.file
                    or ReadAccess.is_cached_chapter(cached.cached_chapters,result.position.chapter_uid,result.file)
            end
        end
        if result.retained then
            resume=resume or {}
            resume.allow_retained_chapter=true
        end
        if (result.identity.chapter_count or 0)>1 then
            resume=resume or {}
            resume.combined_target_uid=result.position.chapter_uid
        end
        local ok,frame=pcall(sync.begin_file_resume,sync,resume)
        if not ok or not frame then
            next_host:showInfo(_('Reading position is temporarily unavailable. Please try again shortly.'));return false
        end
        cancel_reading_report(next_host,owner.id)
        local function failed()
            if frame.local_only and not frame.preserve_only then
                next_host:showInfo(_('Could not locate this result. The previous bookshelf position and pending sync are preserved; update the chapter list and reopen the book before syncing.'))
            else
                next_host:showInfo(_(job.failed_label))
            end
        end
        local history=same_reader and job.remember_location and capture_history(next_host)
        local active={frame=frame};next_host._read_resume_active=active
        local called,opened=pcall(next_host.openSourcePosition,next_host,result.position,function(applied)
            if next_host._read_resume_active~=active then return end
            next_host._read_resume_active=nil
            local saved,accepted=pcall(sync.finish_file_resume,sync,frame,applied~=nil,applied)
            if applied then
                remember_history(next_host,history)
                if departure then require('weread.ui.mark_navigation_return').attach(next_host,departure,result.file_stamp) end
            end
            if not saved or not accepted then
                next_host:showInfo(_('Reading position opened, but it could not be saved. Check storage before continuing.'))
            elseif not applied then
                failed()
            elseif frame.retained_chapter then
                sync.notify('local_unavailable',{error='retained_chapter'})
            elseif frame.remember_partial_page then
                next_host:showInfo(_('This page can reopen from the bookshelf. Whole-book progress sync is paused and the previous pending position is kept.'))
            elseif frame.preserve_only then
                next_host:showInfo(_('This combined file cannot be verified against the complete book. Progress sync is paused for this reading session; the previous position is kept.'))
            elseif frame.missing_weights then
                next_host:showInfo(_('Chapter word counts unavailable. This chapter will reopen from the bookshelf; the previous pending sync is preserved. Refresh the chapter list before syncing.'))
            elseif frame.local_only then
                next_host:showInfo(_('Chapter list unavailable. This chapter will reopen from the bookshelf; the previous pending sync is preserved. Refresh the chapter list before syncing.'))
            end
        end)
        if not called or not opened then
            if next_host._read_resume_active==active then next_host._read_resume_active=nil end
            pcall(sync.finish_file_resume,sync,frame,false)
            failed()
            return false
        end
        if next_host._read_resume_active==active then active.job=next_host.source_navigation.job end
        return true
    end
    -- Stop the lookup before closing the menu: its normal close hook may cancel
    -- late work, but cannot cancel this one-use, independently guarded handoff.
    owner.navigation=nil;close_busy(host,job)
    if same_reader then
        host:closeWeReadUI();receive(host.ui)
    else
        local options=dispatch_options(host,owner,verified,function()
            departure=capture_departure(host,owner,job)
            if old_sync then
                local prepared=pcall(old_sync.begin_file_resume_departure,old_sync)
                if not prepared then
                    host:showInfo(_('Reading position is temporarily unavailable. Please try again shortly.'));return false
                end
                departure_navigation,departure_generation,departure_account=old_sync.navigation_generation,old_sync.generation,
                    old_sync.account_generation
            end
            cancel_reading_report(host,owner.id)
            return true
        end)
        if not owner.search_results and not owner.local_search and result.file~=job.downloaded_file then
            LocalExport.open(host,result.file,receive,options)
        else
            host:openFile(result.file,receive,nil,nil,options)
        end
    end
end
local function open_direct_target(host,owner,job,result,current,local_source_sha,local_only)
    local Cache=require('weread.lib.native_direct_cache')
    local function verified()
        return Cache.open_current(host.settings,owner.scope.vid,result.entry,result.file) and favorite_current(host,owner)
    end
    if not current() or type(result.entry)~='table' or result.entry.book_id~=owner.id
        or result.entry.chapter_uid~=tostring(job.row.chapterUid)
        or type(result.file)~='table' or result.file.path~=result.path or not verified() then return false end
    local Identity=require('weread.lib.book_file_identity')
    local document=host.ui.document
    local account,session=owner.account,host._reader_session_gen or 0
    local target,destination=result.entry,result.path
    local departure
    local started=os.time();local used=false
    local function receive(reader)
        if used then return false end
        used=true
        local age=os.time()-started;local next_host=reader and reader.weread
        local doc=next_host and next_host.ui and next_host.ui.document
        if age<0 or age>180 or (host._reader_session_gen or 0)~=session+(document and 1 or 0)
            or owner_key(host)~=account or not scope_current(host,owner) or not next_host or next_host==host
            or not doc or doc~=reader.document or doc==document or doc.file~=destination
            or owner_key(next_host)~=account or not scope_current(next_host,owner)
            or not favorite_current(next_host,owner) then return false end
        local id=Identity.read_document(doc,owner.id)
        if id.book_id~=owner.id or id.file_id~=target.file_id or id.book_version~=target.book_version then return false end
        local location=reader_location(next_host);local next_session=next_host._reader_session_gen or 0
        if not location then return false end
        M.cancel_incoming(next_host)
        local incoming={id=owner.id,account=account,scope=owner.scope,value={},thoughts=owner.thoughts,
            saved_favorite=owner.saved_favorite}
        local pending={owner=incoming,departure=departure}
        local function still_current()
            local actual=next_host.ui and next_host.ui.document
            local identity=actual and Identity.read_document(actual,owner.id)
            return next_host._native_direct_note_incoming==pending and actual==doc and actual.file==destination
                and (next_host._reader_session_gen or 0)==next_session
                and owner_key(next_host)==account and scope_current(next_host,incoming)
                and identity.book_id==owner.id and identity.file_id==target.file_id
                and identity.book_version==target.book_version
                and Context.same_location(location,reader_location(next_host))
        end
        pending.current=still_current
        pending.task=function()
            pending.task=nil
            if next_host._native_direct_note_incoming~=pending then return end
            if not still_current() then M.cancel_incoming(next_host);return end
            if not M.start(next_host,incoming,job.row,still_current,local_source_sha,nil,local_only) then
                M.cancel_incoming(next_host)
            end
        end
        next_host._native_direct_note_incoming=pending;UI:scheduleIn(.1,pending.task)
        return true
    end
    owner.navigation=nil;close_busy(host,job)
    local handoff=require('weread.ui.native_home_resume').for_verified_open(destination,target,owner.scope,receive,
        result.file.open_snapshot.archive)
    local options=dispatch_options(host,owner,verified,function()
        departure=capture_departure(host,owner,job)
        cancel_reading_report(host,owner.id)
        return true
    end)
    if result.saved_source then
        LocalExport.open(host,destination,handoff,options)
    else
        host:openFile(destination,handoff,nil,nil,options)
    end
    return true
end

function M.start(host,owner,row,is_current,local_source_sha,local_direct,local_only)
    M.cancel(host,owner)
    local Target=owner.local_search and require('weread.lib.cached_search_target')
        or owner.search_results and require('weread.lib.book_search_target')
        or owner.thoughts and ThoughtTarget or row.type==0 and BookmarkTarget or MarkTarget
    if not Target.can_locate(row) or local_source_sha and (row.type~=0 and row.type~=1 or owner.thoughts
        or type(local_source_sha)~='string'
        or #local_source_sha~=64 or not local_source_sha:match('^[a-f0-9]+$'))
        or local_direct and (not local_source_sha or type(row.source)~='table' or row.source.raw_sha256~=local_source_sha
            or row.source.book_id~=owner.id or row.source.chapter_uid~=tostring(row.chapterUid)) then return false end
    local original=owner.value
    local frozen={}
    for _i,key in ipairs({'type','chapterUid','markText','range','reviewId','bookmarkId','abstract','bookId'}) do frozen[key]=row[key] end
    local retained_reference=owner.local_search and row.retained
    if retained_reference then
        frozen.retained={path=retained_reference.path,version=retained_reference.version}
    end
    local function native_mark()
        if owner.thoughts then
            return {bookmarkId='\1'..frozen.reviewId,type=1,chapterUid=frozen.chapterUid,markText=frozen.abstract,range=frozen.range}
        end
        return frozen
    end
    local job={started=os.time(),location=reader_location(host),row=frozen,request_id=1,
        remember_location=not (owner.search_results or owner.local_search or local_source_sha),
        failed_label=owner.local_search and 'Could not locate this downloaded search result. The cached chapter may have changed.'
            or owner.search_results and 'Could not locate this search result in the original text. Try downloading the chapter again.'
            or owner.thoughts and 'Could not locate this thought quote in the original text. Try downloading the chapter again.'
            or row.type==0 and 'Could not locate this bookmark in the original text. Try downloading the chapter again.'
            or 'Could not locate this highlight in the original text. Try downloading the chapter again.'}
    owner.navigation=job
    local checkpoint=owner.local_search and row.checkpoint
    if checkpoint then
        job.checkpoint={kind=checkpoint.kind,revision=checkpoint.revision,index=checkpoint.index,slot=checkpoint.slot,
            previous_version=checkpoint.previous_version}
    end
    local function current()
        local age=os.time()-job.started
        local at=reader_location(host)
        for _i,key in ipairs({'type','chapterUid','markText','range','reviewId','bookmarkId','abstract','bookId'}) do if row[key]~=frozen[key] then return false end end
        if retained_reference and (row.retained~=retained_reference
            or retained_reference.path~=frozen.retained.path
            or retained_reference.version~=frozen.retained.version) then return false end
        return owner.navigation==job and is_current(host,owner) and owner.value==original and age>=0
            and age<=(job.downloading and 1800 or 120)
            and (not host.ui.document and not job.location or Context.same_location(job.location,at))
    end
    job.current=current
    local function fail(message)
        if owner.navigation~=job then return end
        if not current() then M.cancel(host,owner);return end
        M.cancel(host,owner)
        host:showInfo(_(message or job.failed_label))
    end
    local missing_search_source='No matching source is saved for this result. Search downloaded chapters or reconnect.'
    local missing_saved_source='The target chapter or its verified source is unavailable offline. Connect and try again.'
    local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=4*1024*1024,timeout=180} end)
    if not ok then fail();return false end
    job.worker=worker
    local book=host.settings:get_book(owner.id) or {book_id=owner.id,title=''}
    local function busy()
        host:showBusy(_(local_source_sha and (row.type==0 and 'Locating local bookmark…' or 'Locating local highlight…')
            or owner.search_results and 'Locating search result…' or owner.thoughts and 'Locating thought quote…'
            or row.type==0 and 'Locating cloud bookmark…' or 'Locating saved highlight…'),
            function() if owner.navigation==job then M.cancel(host,owner) end end)
        job.busy=host.busy_message
    end
    local launch,handle
    local function connected() return not local_only and NetworkLink.available(host) end
    job.offline_search=owner.search_results and not owner.local_search and not connected()
    local function launch_saved()
        book=host.settings:get_book(owner.id) or book
        job.started,job.downloading=os.time(),false
        if not host.busy_message then busy() end
        return launch()
    end
    job.on_disconnect=function(retry)
        if local_only or owner.navigation~=job then return end
        if not current() then M.cancel(host,owner);return end
        local_only=true
        job.offline_search=owner.search_results and not owner.local_search
        -- The downloader stops network-bound work and leaves local EPUB
        -- publication running. Its completion still belongs to this job.
        if job.download then return end
        -- Let an in-flight archive lookup finish. Replace only work that can
        -- request the network or wait on the download confirmation.
        retry=retry or job.work and job.work.retry
        if job.confirm then retry=launch_saved end
        if not retry then return end
        if job.work then job.work=nil;worker:cancel() end
        close_confirm(job)
        retry()
    end
    local function run(task,done,retry)
        local work={retry=retry};job.work=work
        local called,started=pcall(worker.start,worker,task,function(result)
            if job.work~=work then return end
            if not current() then if owner.navigation==job then M.cancel(host,owner) end;return end
            job.work=nil
            done(result)
        end)
        if (not called or not started) and job.work==work then fail();return false end
        return true
    end
    local function download()
        if not current() then return end
        if not connected() then job.on_disconnect(launch_saved);return end
        if not host:requireLogin(true,false) then fail();return end
        local Content=require('weread.lib.content')
        local Reading=require('weread.ui.book_reading')
        local ReadClient=require('weread.lib.book_reading_client')
        local fingerprint=WorkerSettings.fingerprint(host.settings)
        busy()
        run(function()
            local auth=WorkerSettings.capture(host.settings)
            local copy={book_id=owner.id,title=book.title,author=book.author,reader_url=book.reader_url}
            local client=ReadClient.wrap(host.client,copy,nil,{reading_cached_fallback=true})
            local fetched,chapters=pcall(function()
                Content.ensure_reader_state(client,copy)
                return Reading.catalog(Content.fetch_catalog(client,copy))
            end)
            if not fetched then return {unavailable=ReadClient.is_unavailable(chapters)} end
            return {book_id=owner.id,chapters=chapters,auth=auth()}
        end,function(result)
            if WorkerSettings.fingerprint(host.settings)~=fingerprint then fail();return end
            if not connected() or type(result)=='table' and result.unavailable then job.on_disconnect(launch_saved);return end
            local chapters=type(result)=='table' and result.book_id==owner.id and Reading.catalog(result.chapters)
            if not chapters or result.auth and not WorkerSettings.merge(host.settings,fingerprint,result.auth) then fail();return end
            local chapter
            for _i,item in ipairs(chapters) do
                if tostring(item.chapterUid)==tostring(job.row.chapterUid) then
                    if chapter then fail();return end
                    chapter=item
                end
            end
            if not chapter or not current() then fail();return end
            book=host.settings:get_book(owner.id) or book;book.chapters=chapters
            local saved,persisted=pcall(function()
                return host.library_db:putChapters(owner.id,chapters) and Content.save_catalog_cache(host.client,host.settings,book,chapters)
            end)
            if not saved or not persisted then fail();return end
            close_busy(host,job);job.started,job.downloading=os.time(),true
            local function complete(success,path)
                if job.download~=complete then return end
                if not current() then if owner.navigation==job then M.cancel(host,owner) end;return end
                job.download=nil
                if not success then
                    if local_only then launch_saved()
                    elseif not connected() or path=='reading_unavailable' then job.on_disconnect(launch_saved)
                    else fail() end
                    return
                end
                job.task=function()
                    job.task=nil
                    if not current() then if owner.navigation==job then M.cancel(host,owner) end;return end
                    job.downloaded_file=not local_only and path or nil
                    job.started,job.downloading=os.time(),false;busy();launch(path)
                end
                UI:scheduleIn(0.1,job.task)
            end
            job.download=complete
            local called,accepted=pcall(host.downloader.start,host.downloader,book,{chapter},'chapter',{
                single_chapter=true,include_annotations=false,offer_read=false,silent_completion=true,
                reading_cached_fallback=true,on_complete=complete})
            if (not called or not accepted) and job.download==complete then fail() end
        end,launch_saved)
    end
    local function usable(result)
        return type(result)=='table' and result.position and result.identity and result.file
            and (not local_source_sha or result.position.raw_sha256==local_source_sha)
    end
    local function matches_position(expected,result)
        return not expected or require('weread.ui.read_resume').same_position(expected,result.position)
    end
    local function bind_file(path)
        return locate_in_archive(function(read) return Target.bind_file(path,owner.id,frozen,job.request_id,read) end)
    end
    local function find_checkpoints()
        if owner.saved_favorite or owner.local_search or local_direct or not owner.scope or not host.library_db
            or not host.library_db.getProfileState
            or frozen.type==0 and not local_source_sha and not BookmarkTarget.can_locate(frozen,true) then return end
        return require('weread.ui.checkpoint_reading').find(host,owner.id,tostring(frozen.chapterUid),owner.scope,
            function() return scope_current(host,owner) and owner_key(host)==owner.account end)
    end
    local function open_checkpoint(candidates,on_unavailable,version,expected_position)
        close_busy(host,job)
        job.checkpoint_owner=owner.menu or owner
        local previous_version=job.checkpoint and job.checkpoint.previous_version
        local function cancel() if owner.navigation==job then M.cancel(host,owner) end end
        return require('weread.ui.checkpoint_reading').open(host,book,tostring(frozen.chapterUid),
            candidates,current,{
                owner=job.checkpoint_owner,
                -- Binding the note only needs the verified chapter source.
                preserve_catalog=true,
                previous_version=previous_version and true or nil,
                expected_version=previous_version,
                on_cancel=cancel,
                on_stale=cancel,
                on_unavailable=on_unavailable,
                bind=function(path)
                    local bound=bind_file(path)
                    if usable(bound) and same_file(bound) and (not version or bound.identity.book_version==version)
                        and matches_position(expected_position,bound) then
                        return bound
                    end
                end,
                on_ready=function(path,bound,_restored_catalog,retained)
                    local stamp=Open.stamp(path)
                    if not stamp or not Open.matches_opened_file(path,bound.file_stamp) then return fail(cache_changed) end
                    bound.file,bound.file_stamp=path,stamp
                    bound.retained=retained or bound.retained
                    return open_bound(host,owner,job,bound,current,true)
                end,
            })
    end
    if job.checkpoint and job.checkpoint.previous_version then
        return open_checkpoint({job.checkpoint},fail,job.checkpoint.previous_version)
    end
    local function no_source()
        if owner.local_search or local_source_sha then fail();return end
        if not connected() then
            fail(owner.search_results and missing_search_source or missing_saved_source)
            return
        end
        if job.download_attempted then fail();return end
        close_busy(host,job)
        local confirm
        confirm=require('ui/widget/confirmbox'):new{
            text=_(owner.search_results and 'No matching downloaded chapter. Download it and locate this search result?'
                or owner.thoughts and 'No matching downloaded chapter. Download it and locate this thought quote?'
                or row.type==0 and 'No matching downloaded chapter. Download it and locate this bookmark?'
                or 'No matching downloaded chapter. Download it and locate this highlight?'),
            ok_text=_('Download target chapter'),cancel_text=_('Cancel'),keep_dialog_open=true,
            ok_callback=function()
                if not current() or job.confirm~=confirm then return end
                if not connected() then job.on_disconnect();return end
                close_confirm(job);job.download_attempted=true;download()
            end,
            cancel_callback=function() if owner.navigation==job and job.confirm==confirm then job.confirm=nil;M.cancel(host,owner) end end}
        job.confirm=confirm;UI:show(confirm)
    end
    local try_native=owner.scope and not (owner.local_search or owner.search_results or local_source_sha)
    local function resolve_native()
        return require('weread.lib.native_direct_note_target').resolve_saved(host.client,host.settings,
            host.library_db,owner.id,native_mark(),function()
                return scope_current(host,owner) and owner_key(host)==owner.account
            end)
    end
    local function use_native(target,reason)
        if target then
            if not open_direct_target(host,owner,job,target,current,nil,true) then fail() end
        elseif reason=='ambiguous' then
            fail('More than one saved E-Ink edition matches this note. Open the intended copy first.')
        else
            return no_source()
        end
    end
    local function unavailable()
        if not try_native or job.download_attempted then return no_source() end
        busy()
        return run(function()
            local target,reason=resolve_native()
            return {native=target,native_error=reason}
        end,function(result)
            if type(result)~='table' then fail();return end
            return use_native(result.native,result.native_error)
        end)
    end
    local function choose_retained(copies)
        local rows={}
        for _,copy in ipairs(copies or {}) do
            if type(copy.file_stamp)=='string' then
                local directory,filename=copy.file:match('^(.*)/([^/]+)$')
                if filename then rows[#rows+1]={text=filename..'\n'..directory,retained_copy=copy} end
            end
        end
        if #rows<2 then
            return fail('More than one saved chapter copy matches this result. Open the intended copy first.')
        end
        close_busy(host,job)
        local menu
        menu=host:showList(_('Choose a saved chapter copy'),rows,nil,{thought_text=true,on_choice=function(item)
            local index=item.idx
            if not current() or job.choice~=menu or not index or menu.item_table[index]~=item
                or menu:getPageNumber(index)~=menu.page then return end
            local copy=item.retained_copy
            close_choice(job)
            if not same_file(copy) then return fail(cache_changed) end
            busy()
            return run(function()
                local saved=ReadAccess.load_cached_book(host.settings,owner.id)
                if require('weread.lib.chapter_cache_claim').retained_single(saved,copy.file)~=copy.position.chapter_uid
                    or not same_file(copy) then return end
                local bound=bind_file(copy.file)
                if usable(bound) and bound.request_id==job.request_id and bound.file==copy.file
                    and bound.identity.chapter_count==1 and bound.file_stamp==copy.file_stamp
                    and matches_position(copy.position,bound) then return bound end
            end,function(bound)
                if not usable(bound) then return fail(cache_changed) end
                bound.retained,bound.selected_retained=true,true
                return open_bound(host,owner,job,bound,current)
            end)
        end})
        if not menu then return fail() end
        job.choice=menu
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            if job.choice==widget then job.choice=nil;M.cancel(host,owner) end
            if closed then return closed(widget,...) end
        end
    end
    handle=function(result)
        if type(result)~='table' or result.request_id~=job.request_id then fail();return end
        if result.error=='my_mark_target/ambiguous_retained_source' then
            if owner.saved_favorite then
                return fail('More than one saved chapter copy matches this result. Open the intended copy first.')
            end
            return choose_retained(result.retained_choices)
        end
        if usable(result) then
            if result.repair then
                if not same_file(result) then return fail(cache_changed) end
                return open_checkpoint({result.repair},function()
                    busy()
                    return launch(result.file,result.position)
                end,result.identity.book_version,result.position)
            end
            return open_bound(host,owner,job,result,current)
        end
        local candidates=job.checkpoint and {job.checkpoint} or result.checkpoints
        if candidates and not job.checkpoint_owner then return open_checkpoint(candidates,unavailable) end
        return use_native(result.native,result.native_error)
    end
    launch=function(file,expected_position)
        return run(function()
            if file then return bind_file(file) end
            local doc=host.ui and host.ui.document
            local path=doc and tostring(host:detectWeReadBook() or '')==owner.id and doc.file or nil
            local result=locate_in_archive(function(read) return Target.resolve(book,path,frozen,job.request_id,read) end)
            if type(result)=='table' then
                if usable(result) then
                    if not owner.saved_favorite and not result.retained and owner.scope and host.library_db and host.library_db.getProfileState then
                        result.repair=require('weread.ui.checkpoint_reading').illustration_repair_candidate(
                            host,book,tostring(frozen.chapterUid),result.file)
                    end
                elseif result.error~='my_mark_target/ambiguous_retained_source' then
                    result.checkpoints=find_checkpoints()
                    if try_native and not result.checkpoints then result.native,result.native_error=resolve_native() end
                end
            end
            return result
        end,function(result)
            if expected_position and (not usable(result) or not matches_position(expected_position,result)) then fail();return end
            return handle(result)
        end)
    end
    -- Native single-chapter files do not carry the Web archive metadata used
    -- by Target.resolve. Bind the selected note to the current chapter's own
    -- account-scoped cache and verify its complete source/DOM coordinates.
    local document=host.ui and host.ui.document
    local direct=document and require('weread.lib.native_direct_path').contains(host.settings,document.file)
    if (local_direct or direct and local_direct~=false) and not owner.local_search and not owner.search_results and owner.scope then
        local file=document and document.file;local account=owner.account;local session=host._reader_session_gen or 0
        local Cache=require('weread.lib.native_direct_cache');local Identity=require('weread.lib.book_file_identity')
        local Task=require('weread.lib.personal_mark_task');local Contract=require('weread.lib.mark_edit_contract')
        local function file_current(entry)
            if not document or not current() or host.ui.document~=document or document.file~=file
                or owner_key(host)~=account or (host._reader_session_gen or 0)~=session then return false end
            local identity=Identity.read_document(document,entry.book_id)
            return identity.book_id==entry.book_id and identity.file_id==entry.file_id and identity.book_version==entry.book_version
        end
        local function verified_current(entry,opened)
            return file_current(entry) and Cache.open_current(host.settings,owner.scope.vid,entry,opened)
                and Open.active_file_stamp(host,file)==opened.open_snapshot.archive
        end
        local function move(entry,opened,xpointer)
            if not verified_current(entry,opened) or type(xpointer)~='string' or type(document.isXPointerInDocument)~='function'
                or not host.ui.rolling
                or type(host.ui.rolling.onGotoXPointer)~='function' then fail();return end
            local checked,exists=pcall(document.isXPointerInDocument,document,xpointer)
            if not checked or not exists then fail();return end
            if not favorite_current(host,owner) then fail(cache_changed);return end
            local location=job.location
            local incoming=release_incoming(host,owner)
            owner.navigation=nil;close_busy(host,job);host:closeWeReadUI()
            local same=host.ui and host.ui.document==document and document.file==file
                and owner_key(host)==account and scope_current(host,owner) and (host._reader_session_gen or 0)==session
                and Context.same_location(location,reader_location(host))
            local identity=Identity.read_document(document,owner.id)
            if not same or identity.file_id~=entry.file_id or identity.book_version~=entry.book_version then return end
            if Open.active_file_stamp(host,file)~=opened.open_snapshot.archive then
                host:showInfo(_(cache_changed));return
            end
            cancel_reading_report(host,owner.id)
            -- The opening page of a different chapter is not the reader's departure point.
            local history=not incoming and job.remember_location and capture_history(host)
            local moved_ok,moved=pcall(host.ui.rolling.onGotoXPointer,host.ui.rolling,xpointer)
            if not moved_ok or moved==false then
                host:showInfo(_(job.failed_label))
            elseif history or incoming and incoming.departure then
                local Position=require('weread.lib.reader_position')
                local viewport=Position.snapshot(document,location.view_mode,host.ui.dimen and host.ui.dimen.h)
                if Position.contains_anchor(document,viewport,xpointer) then
                    remember_history(host,history)
                    if incoming and incoming.departure then
                        require('weread.ui.mark_navigation_return').attach(host,incoming.departure,opened.open_snapshot.archive)
                    end
                end
            end
        end
        local function prepare(entry,opened)
            if not verified_current(entry,opened) then fail();return end
            local mark=native_mark()
            local metadata=entry.file_id..entry.source_sha256..entry.key
            local hash=Contract.row_hash(mark);local point=mark.type==0
            local online=not local_source_sha and not local_only and connected or false
            run(function()
                return Task.prepare_direct(host.client,host.settings,host.library_db,file,entry,metadata,{mark},online,local_source_sha)
            end,function(value)
                if not verified_current(entry,opened) or type(value)~='table' or value.metadata~=metadata
                    or value.format~='web_xhtml' and value.format~='web_txt'
                    or type(value.rows)~='table' or #value.rows~=1 then fail();return end
                local projected=value.rows[1]
                if type(projected)~='table' or projected.bookmarkId~=mark.bookmarkId or projected.reference_hash~=hash
                    or projected.bookmark~=(point and true or nil) then fail();return end
                local last_yield=os.clock()
                local thread=coroutine.create(function()
                    local index=require('weread.lib.source_dom').open_direct_prepared(document,owner.id,entry.chapter_uid,
                        Identity.read_document(document,owner.id),{source_format=value.format=='web_txt' and 'web_txt' or nil,
                            is_current=function() return file_current(entry) end,
                            yield=function() if os.clock()-last_yield>=.02 then coroutine.yield();last_yield=os.clock() end end})
                    if not index then return end
                    if point then
                        local found,reason=index:locate_anchor(projected.anchor)
                        if reason=='source_dom/walk_diverged' then
                            found=index:locate_point_search(projected.anchor,mark.markText,Task.MAX_NATIVE_BYTES)
                        end
                        return found and found.co==projected.anchor.co and {xpointer=found.xpointer} or nil
                    end
                    local span,reason=index:locate_span(projected.first_anchor,projected.last_anchor,Task.MAX_NATIVE_BYTES)
                    if reason=='source_dom/walk_diverged' then
                        span=index:locate_span_search(projected.first_anchor,projected.last_anchor,mark.markText,Task.MAX_NATIVE_BYTES)
                    end
                    return span and {xpointer=span.pos0,text=span.text} or nil
                end)
                local function advance()
                    job.task=nil
                    if not file_current(entry) then if owner.navigation==job then M.cancel(host,owner) end;return end
                    local advanced,located=coroutine.resume(thread)
                    if not advanced then fail();return end
                    if coroutine.status(thread)~='dead' then job.task=advance;UI:scheduleIn(.1,advance);return end
                    if type(located)~='table' or type(located.xpointer)~='string' then fail();return end
                    if point then move(entry,opened,located.xpointer);return end
                    run(function() return Task.verify({{bookmarkId=mark.bookmarkId,text=located.text,
                        normalized_sha256=projected.normalized_sha256}}) end,function(ids)
                        if type(ids)~='table' or #ids~=1 or ids[1]~=mark.bookmarkId then fail();return end
                        move(entry,opened,located.xpointer)
                    end)
                end
                job.task=advance;UI:scheduleIn(.1,advance)
            end,online and function() prepare(entry,opened) end or nil)
        end
        local function other_chapter(entry,opened)
            local mark=native_mark()
            local function safe_text(value)
                return type(value)=='string' and #value<=2048 and not value:find('[%z%c]')
                    and require('weread.lib.protocol').utf8_substr(value,#value)==value and value or ''
            end
            local target_book={book_id=owner.id,title=safe_text(book.title),author=safe_text(book.author)}
            local Resolver=require('weread.lib.native_direct_note_target')
            local function resolve(check_saved)
                local online=not local_source_sha and not local_only and connected or false
                run(function()
                    local candidates=check_saved and entry.book_version>0 and find_checkpoints()
                    -- Resolve the native cache first and permit online work
                    -- only once the local copies have been tried.
                    local resolved,why=Resolver.resolve(host.client,host.settings,
                        host.library_db,entry,file,target_book,mark,not candidates and online,function() return scope_current(host,owner) end,
                        local_source_sha)
                    return resolved or {error=why or 'unavailable',checkpoints=why=='not_saved' and candidates or nil}
                end,function(result)
                    if not verified_current(entry,opened) then fail();return end
                    local target=type(result)=='table' and result.entry
                    if not target or not Cache.valid_entry(target,owner.id,owner.scope.vid)
                        or not Resolver.matches_saved_target(entry,target,tostring(mark.chapterUid))
                        or not require('weread.lib.native_direct_path').contains(host.settings,result.path) then
                        local reason=type(result)=='table' and result.error
                        if reason=='not_saved' and result.checkpoints and not job.checkpoint_owner then
                            return open_checkpoint(result.checkpoints,function()
                                if verified_current(entry,opened) then busy();resolve(false) else M.cancel(host,owner) end
                            end,entry.book_version)
                        end
                        fail(reason=='not_saved' and missing_saved_source
                            or reason=='ambiguous' and 'Multiple saved versions of the target chapter disagree. Connect and try again.'
                            or reason=='catalog_missing' and 'Chapter order is unavailable. Reopen this chapter online to update it.'
                            or reason=='catalog_changed' and 'The chapter list changed. Please open it again.'
                            or reason=='not_entitled' and 'The cloud chapter is not available to this account.'
                            or reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                            or reason=='auth_expired' and 'E-Ink authorization expired. Please authorize again.' or nil);return
                    end
                    if not open_direct_target(host,owner,job,result,current,local_source_sha,local_only) then fail() end
                end,online and function() resolve(check_saved) end or nil)
            end
            resolve(true)
        end
        busy()
        if local_direct then
            local uid=tostring(job.row.chapterUid)
            local source={book_id=owner.id,chapter_uid=uid,raw_sha256=local_source_sha,chapter_idx=row.source.chapter_idx}
            return run(function()
                local function active() return host.settings:auth_scope_matches(owner.scope) end
                if direct then
                    local entry,opened=Cache.identify(host.settings,owner.scope.vid,file,active,true)
                    if entry and entry.book_id==owner.id and entry.chapter_uid==uid
                        and (source.chapter_idx==nil or entry.chapter_idx==source.chapter_idx)
                        and entry.source_sha256==local_source_sha then return {path=file,entry=entry,file=opened} end
                end
                return require('weread.lib.native_direct_note_target').resolve_draft(host.client,host.settings,host.library_db,
                    source,job.row,active)
            end,function(result)
                local target=type(result)=='table' and result.entry
                if not target or not Cache.valid_entry(target,owner.id,owner.scope.vid)
                    or target.chapter_uid~=uid or target.source_sha256~=local_source_sha
                    or source.chapter_idx~=nil and target.chapter_idx~=source.chapter_idx
                    or not require('weread.lib.native_direct_path').contains(host.settings,result.path) then
                    fail('The selected source is unavailable or changed. Your local draft is kept.');return
                end
                if result.path==file then prepare(target,result.file)
                elseif not open_direct_target(host,owner,job,result,current,local_source_sha) then
                    fail('The selected source is unavailable or changed. Your local draft is kept.')
                end
            end)
        end
        return run(function()
            local entry,opened=Cache.identify(host.settings,owner.scope.vid,file,function()
                return host.settings:auth_scope_matches(owner.scope) end,true)
            return {entry=entry,file=opened}
        end,function(value)
            local entry=type(value)=='table' and value.entry
            if not entry or not Cache.valid_entry(entry,entry.book_id,owner.scope.vid) or not file_current(entry) then fail();return end
            if entry.book_id~=owner.id then launch()
            elseif entry.chapter_uid~=tostring(job.row.chapterUid) then other_chapter(entry,value.file)
            else prepare(entry,value.file) end
        end)
    end
    busy();return launch()
end
return M

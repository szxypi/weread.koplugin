-- Confirm an owned cache snapshot, then remove content cooperatively under leases.
local Model=require('weread.lib.book_cache_cleanup')
local Store=require('weread.lib.book_store')
local Content=require('weread.lib.content')
local UIManager=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local function size(bytes)
    if bytes<1024 then return string.format('%d B',bytes) end
    if bytes<1024*1024 then return string.format('%.1f KB',bytes/1024) end
    return string.format('%.1f MB',bytes/1024/1024)
end
local function scope(host)
    local reader=package.loaded['apps/reader/readerui']
    local instance=reader and reader.instance
    return {account=host.library_db and host.library_db:accountKey() or false,
        epoch=host.discovery_epoch or 0,session=host._reader_session_gen or false,
        menu=host.cache_menu or false,detail=host._book_detail_view or false,saved_chapters=host._saved_chapter_menu or false,
        document=host.ui and host.ui.document or false,
        reader=instance and instance.document or false,cache=host.settings.cache_dir or false}
end
local function active(host,root,id,now)
    for _i,doc in ipairs({now.document,now.reader}) do
        local path=doc and doc.file
        if type(path)=='string' and path:sub(1,#root+1)==root..'/' then return true end
    end
    local downloader=host.downloader
    if downloader then
        for _i,job in ipairs({downloader._active_job or false,downloader._pending_start or false,
            downloader._scheduled_start and downloader._scheduled_start.pending or false}) do
            local book=job and job.book
            if book and tostring(book.book_id or book.bookId)==tostring(id) then return true end
        end
    end
    return false
end
local function book_indexes(host)
    if host.settings.get_book_indexes then return host.settings:get_book_indexes() or {},true end
    return host.settings:get('books',{}),false
end
function M.current(host,job)
    if host._weread_suspended then return false end
    local now=scope(host)
    for key,value in pairs(job.owner) do if now[key]~=value then return false end end
    if job.auth and not host.settings:auth_scope_matches(job.auth) then return false end
    local books=book_indexes(host)
    for _i,item in ipairs(job.items) do
        local book=books[item.id]
        if not book or Content.book_resolved_dir(host.settings,item.id,book):gsub('/+$','')~=item.root
            or active(host,item.root,item.id,now) then return false end
    end
    return true
end
local function capture(host,ids,copy)
    if host._weread_suspended then return nil,'unavailable' end
    if copy and (#ids~=1 or type(copy.path)~='string' or copy.path=='') then return nil,'unavailable' end
    local job={owner=scope(host),items={},index=1,files=0,bytes=0,copy=copy}
    if host.settings.get_auth_scope then job.auth=host.settings:get_auth_scope() end
    if not copy and job.auth and host.library_db and type(host.library_db.open)=='function' then
        local ok,store=pcall(require('weread.lib.translation_resume').new,
            require('weread.lib.translation_resume'),host.library_db,host.client,job.auth)
        if not ok or not store then return nil,'unavailable' end
        job.translation_store=store
    end
    local books=book_indexes(host);local seen={}
    for _i,id in ipairs(ids) do
        local book=books[id]
        if not book then return nil,'changed' end
        local root=Content.book_resolved_dir(host.settings,id,book):gsub('/+$','')
        if seen[root] or active(host,root,id,job.owner) then return nil,'busy' end;seen[root]=true
        job.items[#job.items+1]={id=id,root=root}
    end
    return job
end

local function inspect(job)
    local tokens=job.translation_store and job.translation_store:tokens()
    if job.translation_store and not tokens then return end
    local copy=job.copy
    local fs=require('libs/libkoreader-lfs')
    local result={items={},files=0,bytes=0}
    for index,item in ipairs(job.items) do
        if fs.symlinkattributes(item.root) then
            local plan=Model.scan(item.root,item.id,copy and copy.path,copy and copy.chapter_uid)
            result.items[#result.items+1]={index=index,fingerprint=Model.fingerprint(plan),
                resume_downloads=plan.resume_downloads,translation_token=tokens and tokens[item.id]}
            result.files=result.files+plan.files;result.bytes=result.bytes+plan.bytes
        end
    end
    return result
end

local function accept_preview(job,result)
    if type(result)~='table' or type(result.items)~='table'
        or type(result.bytes)~='number' or type(result.files)~='number' then return false end
    local items,last={},0
    for _,entry in ipairs(result.items) do
        local item=type(entry)=='table' and job.items[entry.index]
        if not item or entry.index<=last or type(entry.fingerprint)~='string'
            or #entry.fingerprint~=64 or entry.fingerprint:find('[^a-f0-9]') then return false end
        last=entry.index
        item.preview={fingerprint=entry.fingerprint,resume_downloads=entry.resume_downloads}
        item.translation_token=entry.translation_token
        items[#items+1]=item
    end
    job.items,job.files,job.bytes=items,result.files,result.bytes
    return true
end

function M.prepare(host,ids,copy)
    local job,reason=capture(host,ids,copy)
    if not job then return nil,reason end
    local ok,result=pcall(inspect,job)
    if not ok or not accept_preview(job,result) then return nil,'unavailable' end
    return job
end
local function release(job)
    for _i,item in ipairs(job.items) do if item.lease then item.lease:release();item.lease=nil end end
end
function M.begin(host,job,checkpoint)
    if not M.current(host,job) then return false,'changed' end
    local copy=job.copy
    local books,indexed=book_indexes(host)
    for _i,item in ipairs(job.items) do
        if checkpoint then checkpoint() end
        local called,lease,plan=pcall(Model.acquire,item.root,item.id,copy and copy.path,copy and copy.chapter_uid,checkpoint)
        if not called or not lease then release(job);return false,'busy' end
        item.lease=lease
        local valid,fingerprint=pcall(Model.fingerprint,plan,checkpoint)
        if not valid or fingerprint~=item.preview.fingerprint then release(job);return false,'changed' end
        local loaded,book=pcall(function()
            local index=books[item.id]
            return indexed and index and Store.load(host.settings,item.id,index) or index
        end)
        if not loaded or type(book)~='table' then release(job);return false,'changed' end
        item.book=book
        item.deletion={plan=plan,lease=lease,files=0,bytes=0}
    end
    return true
end
local function remove_collection(host,job,path)
    if not path or Util.file_exists(path) then return end
    local ok=pcall(function()
        local collection=require('readcollection');local name=host.settings.collection_name or 'weread'
        if not collection.coll then collection:_read() end
        collection:removeItem(path,name,#job.items>1)
        if #job.items>1 then job.collection_dirty=true end
    end)
    if not ok then job.failed=true end
end
local function finalize(host,job,item,complete)
    if not item or item.finalized or not item.deletion then return true end
    item.finalized=true
    local ok=true
    if item.deletion.files>0 then
        local lfs=require('libs/libkoreader-lfs')
        local now=lfs.symlinkattributes(item.root);local before=item.deletion.plan.owner
        if item.lease and item.lease:owns() and now and now.dev==before.dev and now.ino==before.ino then
            local plan=item.deletion.plan
            local path=plan.selected_path
            local called,patched=pcall(Store.clear_downloads,host.settings,item.id,{cache_dir=item.root},plan.metadata,path)
            ok=called and patched==true
            remove_collection(host,job,path or item.book.cached_full_book or item.book.cached_file)
        else ok=false end
    end
    if complete and not job.copy then
        local called,cleared=pcall(host.clearBookAnnotationData,host,item.id,item.book)
        ok=called and cleared==true and ok
        if item.translation_token and item.translation_token.generation then
            local removed,success=pcall(job.translation_store.clear,job.translation_store,item.translation_token)
            ok=removed and success==true and ok
        end
    end
    if not ok then job.failed=true end
    return ok
end
function M.stop(host,job)
    if job.task then UIManager:unschedule(job.task);job.task=nil end
    if job.validation then
        local thread=job.validation;job.validation=nil
        -- Unwind a paused scan so it closes its iterator and releases any
        -- book or article lease it has not yet returned to the job.
        coroutine.resume(thread,false)
    end
    -- Never rewrite reading_state.json, including after cancellation or an error.
    finalize(host,job,job.items[job.index],false)
    release(job)
    if job.collection_dirty then
        local ok=pcall(function()
            require('readcollection'):write({[host.settings.collection_name or 'weread']=true})
        end)
        if not ok then job.failed=true end
        job.collection_dirty=nil
    end
end
function M.step(host,job)
    if not M.current(host,job) then return false,'changed' end
    local item=job.items[job.index];if not item then return true,'done' end
    local good,ok,reason=pcall(Model.step,item.deletion,32)
    if not good or not ok then return false,'stopped' end
    if reason=='done' then
        if not finalize(host,job,item,true) then return false,'stopped' end
        job.index=job.index+1
    end
    return true,job.index>#job.items and 'done' or 'continue'
end
function M.run(host,ids)
    local job,reason=M.prepare(host,ids);if not job then return false,reason end
    local ok;ok,reason=M.begin(host,job)
    while ok and reason~='done' do ok,reason=M.step(host,job) end
    M.stop(host,job)
    host:refreshShelfCacheIndicators()
    return ok and not job.failed,reason
end
local function failure(host)
    host:showInfo(_('Could not clear the cache. Close the book and wait for downloads or recovery to finish, then reopen cache management. Reading records are kept.'))
end
local function end_ui(host,job,ok)
    if host.book_cache_cleanup_job~=job then return end
    host.book_cache_cleanup_job=nil
    M.stop(host,job)
    if host.busy_message==job.busy then host:closeBusy() end
    host:refreshShelfCacheIndicators()
    if not M.current(host,job) then return end
    if ok and not job.failed then
        if job.on_cleared then
            job.on_cleared()
            local message=_('Cache cleared')
            if job.copy then message=job.copy.chapter_uid and _('Chapter copy removed') or _('Full-book copy removed') end
            host:showTransientInfo(message)
        else host:refreshCacheManagement(_('Cache cleared')) end
    else
        host:showInfo(_('Cache cleanup stopped. Some files may have been removed. Reading positions, pending sync records, and local notes are kept.'))
    end
end
function M.cancel(host)
    local job=host.book_cache_cleanup_job
    if not job then return end
    host.book_cache_cleanup_job=nil
    if job.notice then UIManager:unschedule(job.notice);job.notice=nil end
    if job.worker then job.worker:cancel();job.worker=nil end
    if job.dialog then UIManager:close(job.dialog);job.dialog=nil end
    M.stop(host,job)
    if host.busy_message==job.busy then host:closeBusy() end
end

local function start_cleanup(host,job)
    job.validation=coroutine.create(function(proceed)
        if not proceed then return false end
        local Time=require('ui/time')
        local deadline=Time.to_s(Time.monotonic())+.02
        local operations=0
        return M.begin(host,job,function()
            operations=operations+1
            if operations<16 then return end
            operations=0
            if Time.to_s(Time.monotonic())>=deadline then
                if not coroutine.yield() then error('book_cleanup/cancelled',0) end
                deadline=Time.to_s(Time.monotonic())+.02
            end
        end)
    end)
    host:showBusy(_('Clearing cache…\nTap or press a key to stop.'),function()
        if job.validation then M.cancel(host) else end_ui(host,job,false) end
    end)
    job.busy=host.busy_message
    local function advance()
        job.task=nil
        if host.book_cache_cleanup_job~=job then return end
        local delay=.1
        if job.validation then
            if not M.current(host,job) then M.cancel(host);return end
            local ok,ready=coroutine.resume(job.validation,true)
            if coroutine.status(job.validation)=='dead' then
                job.validation=nil
                if not ok or not ready then M.cancel(host);failure(host);return end
            else delay=.02 end
        else
            local good,more,reason=pcall(M.step,host,job)
            if not good or not more then end_ui(host,job,false);return end
            if reason=='done' then end_ui(host,job,true);return end
        end
        job.task=advance
        UIManager:scheduleIn(delay,advance)
    end
    job.task=advance
    UIManager:scheduleIn(.1,advance)
end

local function confirm(host,job,title)
    local copy=job.copy
    local chapter=copy and copy.chapter_uid
    if copy and job.files==0 then
        M.cancel(host)
        host:showInfo(chapter and _('No separate chapter download could be verified.') or _('No full-book copy could be verified.'))
        return false
    end
    local text
    if chapter then
        text=T(_('Remove the downloaded copy of "%1" (%2)?\n\nOther downloads, annotations, and reading positions are kept.'),title,size(job.bytes))
    elseif copy then
        text=T(_('Remove the full-book copy of "%1" (%2)?\n\nDownloaded chapters, annotations, translation downloads, and reading positions are kept.'),title,size(job.bytes))
    else
        text=title and T(_('Clear cache for "%1"?'),title) or _('Clear selected caches?')
        text=text..'\n\n'..T(_('%1 downloaded files (%2) and cached cloud annotations will be removed.\nReading positions, pending sync records, and local notes are kept.'),
            job.files,size(job.bytes))
    end
    for _i,item in ipairs(job.items) do
        if item.preview.resume_downloads then
            text=text..'\n\n'.._('Unfinished EPUB downloads keep their saved chapters and catalog.')
            break
        end
    end
    for _i,item in ipairs(job.items) do
        if item.translation_token and item.translation_token.generation then
            text=text..'\n\n'.._('Interrupted translation downloads will also be removed.')
            break
        end
    end
    local dialog
    dialog=require('ui/widget/confirmbox'):new{text=text,ok_text=_('Clear'),keep_dialog_open=true,
        cancel_callback=function() if host.book_cache_cleanup_job==job then M.cancel(host) end end,
        ok_callback=function()
            if host.book_cache_cleanup_job~=job or job.dialog~=dialog then return end
            job.dialog=nil;UIManager:close(dialog)
            start_cleanup(host,job)
        end}
    job.dialog=dialog
    local on_close=dialog.onCloseWidget
    dialog.onCloseWidget=function(instance,...)
        if host.book_cache_cleanup_job==job and job.dialog==instance then M.cancel(host) end
        if on_close then return on_close(instance,...) end
    end
    UIManager:show(dialog)
    return true
end

function M.show(host,ids,title,on_cleared,copy)
    if host.book_cache_cleanup_job then return false end
    local ok,job=pcall(capture,host,ids,copy)
    if not ok or not job then failure(host);return false end
    local made,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UIManager,codec=host.client,max_bytes=8*1024*1024,fast_start=true,
        }
    end)
    if not made or not worker then failure(host);return false end
    host.book_cache_cleanup_job=job
    job.on_cleared,job.worker=on_cleared,worker
    job.notice=function()
        if host.book_cache_cleanup_job~=job then return end
        if not M.current(host,job) then M.cancel(host);return end
        if host.busy_message then return end
        host:showBusy(_('Checking files for cache cleanup…\nTap or press a key to cancel.'),function()
            if host.book_cache_cleanup_job==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    UIManager:scheduleIn(.35,job.notice)
    local function complete(result)
        if host.book_cache_cleanup_job~=job then return end
        UIManager:unschedule(job.notice)
        job.notice,job.worker=nil,nil
        if job.busy and host.busy_message==job.busy then host:closeBusy() end
        job.busy=nil
        if not M.current(host,job) then M.cancel(host);return end
        if not accept_preview(job,result) then M.cancel(host);failure(host);return end
        confirm(host,job,title)
    end
    local called,started=pcall(worker.start,worker,function() return inspect(job) end,complete)
    if not called or not started then complete(nil);return false end
    return true
end
return M

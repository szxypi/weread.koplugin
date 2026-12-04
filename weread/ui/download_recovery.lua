-- Recover a confirmed manual download after one verified Web renewal.
local UIManager = require('ui/uimanager')
local Content = require('weread.lib.content')
local Access = require('weread.lib.read_access')
local FileIdentity = require('weread.lib.book_file_identity')
local Link = require('weread.lib.network_link')
local Source = require('weread.lib.shelf_source')
local WorkerSettings = require('weread.lib.worker_settings')
local Reading = require('weread.ui.book_reading')
local Scope = require('weread.ui.page_scope')
local _ = require('weread.lib.plugin_util').tr
local M = {}
local resume_changed='The saved download or its catalog changed. Refresh the list or start a new full-book download.'
local selection_changed='The saved selection or its catalog changed. Choose the chapters again.'
local Plan=require('weread.lib.native_direct_batch_plan')
local ENOENT=2 -- POSIX: no such file or directory.

local function matches_plan(store,plan,catalog,current)
    if not store or not catalog or not store:range(plan,catalog) or plan.saved_only then return false end
    local latest=store:read(catalog.book_id,current,plan.slot)
    return latest and not latest.saved_only and latest.revision==plan.revision and store:range(latest,catalog)~=nil
end

function M.canResume(host,book,chapters,plan)
    local scope=host.settings:get_auth_scope()
    local catalog=Plan.standard_catalog(Access.display_book_id(book.book_id or book.bookId),
        FileIdentity.version(book.bookVersion),Reading.catalog(chapters))
    local store=scope and host.library_db and Plan:new(host.library_db,scope,'standard')
    if matches_plan(store,plan,catalog,function() return host.settings:auth_scope_matches(scope) end) then return true end
    host:showInfo(_(resume_changed));return false
end

function M.resumeSelection(host,book,chapters,reference,current)
    local scope=host.settings:get_auth_scope()
    local catalog=Reading.catalog(chapters)
    local id=Access.display_book_id(book.book_id or book.bookId)
    if scope and host.library_db and catalog and id then
        local plan=Plan:new(host.library_db,scope,'selected')
        local selected,record=plan:selectChapters(id,FileIdentity.version(book.bookVersion),catalog,reference,function()
            return current() and host.settings:auth_scope_matches(scope)
        end)
        if selected and not record.saved_only then return selected,record end
    end
    if current() then host:showInfo(_(selection_changed)) end
end

-- Order queries need a complete task catalog. An individual chapter can
-- also use an older task's shared catalog, so bind whichever source matched.
function M.cachedTargets(host,entry,page_current,allow_previous_version,catalog_stamp,source_stamp)
    local scope=host.settings:get_auth_scope()
    local id=Access.display_book_id(entry.book.bookId)
    if not scope or not id or (entry.kind~='standard' and entry.kind~='selected') then return end
    local function current()
        return page_current() and host.settings:auth_scope_matches(scope)
    end
    local store=Plan:new(host.library_db,scope,entry.kind)
    local record=store:read(id,current,entry.record.slot)
    if not record or record.completed or record.revision~=entry.record.revision then return end
    local saved, conflict=Access.load_cached_book(host.settings,id)
    if conflict then return end
    saved=saved or {}
    local previous_version=FileIdentity.version(saved.bookVersion)>record.version
    if previous_version and not (allow_previous_version and record.slot and record.version>0) then return end
    local book={book_id=id,title=saved.title or entry.book.title,author=saved.author or entry.book.author,
        bookVersion=record.version,intro=saved.intro or entry.book.intro,cover=saved.cover or entry.book.cover,
        cache_dir=saved.cache_dir,
        cached_full_book=saved.cached_full_book,cached_file=saved.cached_file,cached_chapters=saved.cached_chapters}
    local function match(chapters)
        if not chapters or not current() then return end
        if not record.catalog_digest and store:range(record,Plan.standard_catalog(id,record.version,chapters)) then
            return chapters
        end
        if entry.kind=='selected' then
            return store:selectChapters(id,record.version,chapters,record,current)
        end
    end
    local chapters,position_catalog,source
    if record.slot then
        local workspace=M.checkpointWorkspace(host,entry,{book=book,plan=record})
        if workspace then
            local stamp_file=catalog_stamp or source_stamp
            local path=stamp_file and Content.download_catalog_path(workspace)
            local stamp=stamp_file and stamp_file(path)
            local raw,complete=Content.load_download_catalog(workspace)
            local catalog=Reading.catalog(raw)
            chapters=match(catalog)
            if stamp_file and stamp_file(path)~=stamp then return end
            local ordered=chapters and (complete or entry.kind=='standard') and catalog
            if catalog_stamp then
                if ordered and stamp and current() then
                    return {position_catalog=ordered,raw_catalog=raw,plan=record,path=path,stamp=stamp,
                        previous_version=previous_version or nil}
                end
                return
            end
            if source_stamp and chapters then
                if not stamp then return end
                source={path=path,stamp=stamp}
            end
            if not previous_version then position_catalog=ordered or nil end
        end
    end
    if catalog_stamp then return end
    -- An older task must have its own matching catalog. The shared catalog
    -- may describe the same chapter IDs in the current edition.
    if previous_version then
        if chapters and current() then
            return {book=book,chapters=chapters,source=source,plan=record,previous_version=true}
        end
        return
    end
    if not chapters then
        local rows,revision=host.library_db:getChapters(id,source_stamp~=nil)
        chapters=match(Reading.catalog(rows))
        if source_stamp and chapters then
            if not revision then return end
            source={revision=revision}
        end
    end
    if not chapters and current() then
        local path=source_stamp and Content.catalog_cache_path(host.settings,book)
        local stamp=source_stamp and source_stamp(path)
        chapters=match(Reading.catalog(Content.load_catalog_cache(host.client,host.settings,book)))
        book.chapters=nil
        if source_stamp and chapters then
            if not stamp or source_stamp(path)~=stamp then return end
            source={path=path,stamp=stamp}
        end
    end
    if chapters and current() then
        return {book=book,chapters=chapters,position_catalog=position_catalog,source=source,plan=record}
    end
end

function M.checkpointWorkspace(host,entry,target)
    local scope=host.settings:get_auth_scope()
    if not scope or not host.settings:auth_scope_matches(scope) then return end
    local store=Plan:new(host.library_db,scope,entry.kind)
    local receipt=store:checkpointScope(target.plan)
    if not receipt then return end
    local selection=entry.kind=='selected'
        and require('weread.lib.crypto').sha256_hex(store.account..':'..target.plan.digest)
    local workspace=Content.open_full_download_workspace(host.settings,target.book,selection,false,true,target.plan.slot)
    if workspace then
        workspace.checkpoint_scope=receipt
        workspace.offline_version=target.plan.version
    end
    return workspace
end

function M.offlineBuildTargets(host,entry,page_current)
    local target=M.cachedTargets(host,entry,page_current)
    if not target then return end
    local dir=Content.book_resolved_dir(host.settings,target.book.book_id,target.book)
    local lease=require('weread.lib.book_operation').open(dir,false)
    if not lease then return end
    local function current() return page_current() and lease:owns() end
    local ok,complete=pcall(function()
        local workspace=M.checkpointWorkspace(host,entry,target)
        return workspace and #Content.preview_download_chapters(workspace,target.chapters,nil,current)==target.plan.count
    end)
    local authorized=current()
    lease:release()
    if ok and authorized then return complete and target or {incomplete=true} end
end

-- Only scoped EPUB workspaces have a path bound to one account and plan.
local function with_workspace(host,entry,page_current,create,action)
    local scope=host.settings:get_auth_scope()
    local id=Access.display_book_id(entry.book.bookId)
    local reference=entry.record
    if not scope or not id or not reference.slot or (entry.kind~='standard' and entry.kind~='selected') then
        return false
    end
    local book,conflict=Access.load_cached_book(host.settings,id)
    if conflict then return false end
    local root=Content.book_resolved_dir(host.settings,id,book or entry.book):gsub('/+$','')
    if root:match('/([^/]+)$')~=id then return false end
    local lease,reason=require('weread.lib.book_operation').open(root,create)
    if not lease then return false,reason end
    local function current()
        return page_current() and host.settings:auth_scope_matches(scope) and lease:owns()
    end
    local ok,result,failure=pcall(function()
        local store=Plan:new(host.library_db,scope,entry.kind)
        local latest=store:read(id,current,reference.slot)
        if not latest or latest.revision~=reference.revision or store:checkpointScope(latest)~=reference.slot then
            return false
        end
        local fs=require('libs/libkoreader-lfs')
        local parent=Content.full_download_workspace_parent(root)
        local mode,_,errno=fs.symlinkattributes(parent,'mode')
        if mode~='directory' and errno~=ENOENT then return false end
        local path=Content.full_download_workspace_dir(root,entry.kind=='selected',latest.slot)
        mode,_,errno=fs.symlinkattributes(path,'mode')
        if mode~='directory' and errno~=ENOENT then return false end
        if not current() then return false end
        return action(fs,path,mode,store,latest,current)
    end)
    lease:release()
    if ok then return result,failure end
    return false
end

function M.workspace_bytes(host,entry,page_current)
    return with_workspace(host,entry,page_current,false,function(fs,path,mode,_,_,current)
        if not mode then return 0 end
        local entries=0
        local function size(dir,depth)
            if depth>16 then error('workspace depth') end
            local bytes=0
            for name in fs.dir(dir) do
                if name~='.' and name~='..' then
                    entries=entries+1
                    if entries>200000 or entries%256==0 and not current() then error('workspace scan stopped') end
                    local child=dir..'/'..name
                    local info=fs.symlinkattributes(child)
                    if info and info.mode=='directory' then bytes=bytes+size(child,depth+1)
                    elseif info and info.mode=='file' then bytes=bytes+info.size
                    else error('workspace entry unavailable') end
                end
            end
            return bytes
        end
        local bytes=size(path,0)
        if current() then return bytes end
        return false
    end)
end

local function cleanup_completed(store,record,current,workspace)
    if Content.cleanup_download_workspace(workspace,true) then
        return store:remove(record.book_id,record,current)
    end
    return false
end

function M.cleanupCompleted(host,kind,record,page_current)
    if not record.completed then return false end
    return with_workspace(host,{kind=kind,record=record,book={bookId=record.book_id}},page_current,false,
        function(_,path,_,store,latest,current)
            return latest.completed and cleanup_completed(store,latest,current,path)
        end)
end

-- Keep the plan until all its working files are gone so a retry can finish
-- an interrupted cleanup, including an interruption before the database write.
function M.discard(host,entry,page_current)
    return with_workspace(host,entry,page_current,true,function(fs,path,mode,store,latest,current)
        if mode and latest.version>0 then
            local book=Access.load_cached_book(host.settings,latest.book_id)
            if book and type(book.annotation_documents)=='table' and next(book.annotation_documents) then
                local stamp=require('weread.ui.cached_chapter_open').stamp
                local saved=M.cachedTargets(host,entry,current,true,stamp)
                if saved and not require('weread.lib.retained_link_catalog').preserve(host,book,latest.version,
                    saved.raw_catalog,saved.position_catalog,function() return current() and stamp(saved.path)==saved.stamp end) then
                    return false,'saved_catalog'
                end
            end
        end
        if not current() then return false end
        if mode and not Content.cleanup_download_workspace(path) then return false,'files' end
        local remaining,_,stat_error=fs.symlinkattributes(path,'mode')
        if remaining or stat_error~=ENOENT then return false,'files' end
        return store:remove(latest.book_id,latest,current)
    end)
end

local function same_catalog(left,right)
    if not left or not right or #left~=#right then return false end
    for i,row in ipairs(left) do
        local other=right[i]
        for _,key in ipairs({'chapterUid','title','chapterIdx','wordCount','level'}) do
            if row[key]~=other[key] then return false end
        end
    end
    return true
end

local function same_selection(selected,catalog)
    if not selected or not catalog then return false end
    local index={}
    for i,row in ipairs(catalog) do index[row.chapterUid]={index=i,row=row} end
    local last=0
    for _,row in ipairs(selected) do
        local match=index[row.chapterUid]
        if not match or match.index<=last or row.title~=match.row.title
            or row.chapterIdx~=nil and row.chapterIdx~=match.row.chapterIdx
            or row.wordCount>0 and row.wordCount~=match.row.wordCount
            or row.level~=match.row.level then return false end
        last=match.index
    end
    return true
end

function M.queueSelection(host,book,targets,chapters,version,owner,page_current,done)
    local settings,db=host.settings,host.library_db
    local scope=settings:get_auth_scope()
    local id=Access.display_book_id(book.book_id or book.bookId)
    local catalog=book.chapters
    local function current()
        return page_current() and not host._weread_suspended and host.settings==settings and host.library_db==db
            and settings:auth_scope_matches(scope) and FileIdentity.version(book.bookVersion)==version
            and Access.display_book_id(book.book_id or book.bookId)==id and book.chapters==catalog
    end
    if not scope or not db or not id or not current() then return done() end
    local function publish(identity)
        if type(identity)~='table' or identity.book_id~=id or identity.version~=version
            or identity.chapter_count~=#targets or type(identity.catalog_digest)~='string' then return end
        local store=Plan:new(db,scope,'selected')
        local slot=store:catalogSlot(identity)
        if not slot then return end
        local function existing(record)
            if not record or not store:range(record,identity) or record.version~=version
                or record.catalog_digest and record.catalog_digest~=identity.catalog_digest then return end
            return record.saved_only and 'retained' or 'already_queued'
        end
        local slotted=store:read(id,current,slot)
        if slotted then return existing(slotted) end
        local legacy=existing(store:read(id,current))
        if legacy then return legacy end
        if store:begin(identity,nil,nil,current,slot) then return 'queued' end
        -- A concurrent save of the same task is a success. Never overwrite it.
        return existing(store:read(id,current,slot))
    end
    return require('weread.ui.cached_chapter_open').start(host,owner,current,function()
        local selected,complete=Reading.catalog(targets),Reading.catalog(chapters)
        if same_selection(selected,complete) then return Plan.selectionQueueIdentity(id,version,selected,complete) end
    end,function(identity)
        local result=publish(identity)
        if current() then done(result) end
    end,{max_bytes=512*1024,message=_('Checking the download task…\nTap or press a key to cancel.')})
end

local function close_confirmation(host,owner)
    local pending=host._reading_download_confirmation
    if not pending or owner and pending.owner~=owner and pending.parent_owner~=owner then return end
    host._reading_download_confirmation=nil
    UIManager:close(pending.dialog)
end

function M.showChapterConfirmation(host,dialog,options)
    close_confirmation(host)
    local function read_saved()
        if not host._weread_suspended and options.recovery_current() and type(options.on_complete)=='function' then
            pcall(options.on_complete,false,'reading_unavailable')
        end
    end
    if not Link.available(host) then read_saved();return end

    local pending={dialog=dialog,owner=options.recovery_owner,parent_owner=options.recovery_parent_owner}
    local confirm,closed=dialog.ok_callback,dialog.onCloseWidget
    pending.on_disconnect=function()
        if host._reading_download_confirmation~=pending then return end
        close_confirmation(host)
        read_saved()
    end
    dialog.ok_callback=function()
        if host._reading_download_confirmation~=pending then return end
        if not Link.available(host) then pending.on_disconnect();return end
        host._reading_download_confirmation=nil
        confirm()
    end
    dialog.onCloseWidget=function(widget,...)
        if host._reading_download_confirmation==pending then host._reading_download_confirmation=nil end
        if closed then return closed(widget,...) end
    end
    host._reading_download_confirmation=pending
    UIManager:show(dialog)
end

local function cancel_download(host,leave_download,owner)
    local ctx=host._full_download_recovery
    if not ctx or owner and ctx.owner~=owner and ctx.parent_owner~=owner then return end
    host._full_download_recovery=nil
    if ctx.schedule and UIManager.unschedule then UIManager:unschedule(ctx.schedule) end
    if host._full_download_recovery_worker then host._full_download_recovery_worker:cancel() end
    if ctx.request then require('weread.ui.web_renewal').cancel(host,ctx.request) end
    if ctx.complete and not leave_download then host.downloader:cancelRequest(ctx.complete,'download_cancelled') end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
end

function M.cancel(host,leave_download,owner)
    close_confirmation(host,owner)
    cancel_download(host,leave_download,owner)
end

function M.network_disconnected(host)
    local pending=host._reading_download_confirmation
    local ctx=host._full_download_recovery
    if pending then pending.on_disconnect() end
    if ctx and ctx.on_network_disconnected then return ctx.on_network_disconnected() end
    return pending~=nil
end

function M.start(host,book,chapters,suffix,options)
    options=options or {}
    if options.recovery_current then
        local ok,current=pcall(options.recovery_current)
        if not ok or current~=true then return false end
    end
    if options.recovery_owner and (options.recovery_owner._catalog_closed or options.recovery_owner._weread_closed)
        or options.recovery_parent_owner and options.recovery_parent_owner._catalog_closed then return false end
    if host._full_download_recovery then
        host:showTransientInfo(_('Another download is already in progress.'),1)
        return false
    end
    local id=Access.display_book_id(book.book_id or book.bookId)
    local catalog=Reading.catalog(chapters)
    local scope=host.settings:get_auth_scope()
    local local_only=options.local_only==true
    if options.resume_plan and not local_only and not Link.available(host) then
        if type(options.on_complete)=='function' then options.on_complete(false,'offline')
        else host:showOffline(_('Continue download')) end
        return false
    end
    if not id or not catalog or not scope or not (local_only or Source.web_access(host.settings)) then
        if options.resume_plan then host:showInfo(_(options.separate_chapters and selection_changed or resume_changed));return false end
        return host.downloader:start(book,chapters,suffix,options)
    end
    local targets={}
    for i,row in ipairs(chapters) do
        local copy={};for key,value in pairs(row) do copy[key]=value end
        targets[i]=copy
    end
    local page_current=Scope.capture(host,host.shelf_view)
    local full=suffix=='full' and not options.single_chapter and not options.separate_chapters
    local selected=options.separate_chapters and not options.single_chapter
    local plan_kind=full and 'standard' or selected and host.library_db
        and type(host.library_db.compareProfileState)=='function' and 'selected'
    local plan_store=plan_kind and host.library_db and Plan:new(host.library_db,scope,plan_kind)
    local resume=options.resume_plan
    if local_only and (not plan_store or not resume or resume.version~=FileIdentity.version(book.bookVersion)) then return false end
    local resume_message=selected and selection_changed or resume_changed
    local ctx={scope=scope,catalog=catalog,version=FileIdentity.version(book.bookVersion),
        fingerprint=WorkerSettings.fingerprint(host.settings),api_key=host.settings:get('api_key',''),
        owner=options.recovery_owner or (not full and host._chapter_list_view or nil),
        parent_owner=options.recovery_parent_owner}
    host._full_download_recovery=ctx
    local function current()
        local valid,current_id=pcall(require('weread.lib.reader_context').book_id,book)
        local owner_current=not ctx.owner or not ctx.owner._catalog_closed and not ctx.owner._weread_closed
        local guard_ok,guard=true,true
        if options.recovery_current then guard_ok,guard=pcall(options.recovery_current) end
        return valid and current_id==id and host._full_download_recovery==ctx and page_current()
            and owner_current and guard_ok and guard==true
            and host.settings:auth_scope_matches(ctx.scope) and host.settings:get('api_key','')==ctx.api_key
    end
    local function finish(ok,value,message)
        if host._full_download_recovery~=ctx then return end
        local valid=current()
        cancel_download(host,not ctx.paused_selection)
        if valid and type(options.on_complete)=='function' then pcall(options.on_complete,ok,value,ctx.reader_receipt or ctx.plan) end
        if valid and message then host:showInfo(_(message)) end
    end
    local reading_fallback=options.single_chapter and options.reading_cached_fallback
    local function unavailable(value,message)
        if reading_fallback then finish(false,'reading_unavailable')
        else finish(false,value,message) end
    end
    local function pause_offline()
        if reading_fallback then unavailable();return end
        if options.resume_plan and type(options.on_complete)=='function' then finish(false,'offline');return end
        finish(false,'offline',ctx.plan
            and 'Connection interrupted. Download paused. Reconnect and continue from Unfinished downloads.'
            or 'Could not connect to WeRead. Reconnect and try the download again.')
    end
    if not local_only then
        ctx.on_network_disconnected=function()
            -- The downloader owns connection loss during the transfer itself.
            if not (ctx.schedule or ctx.busy) then return end
            if current() and WorkerSettings.fingerprint(host.settings)==ctx.fingerprint then
                pause_offline()
            else cancel_download(host) end
            return true
        end
    end
    local function adopt_auth()
        if not options.on_recovery_auth_updated then return true end
        local ok,accepted=pcall(options.on_recovery_auth_updated)
        if ok and accepted==true and current() then return true end
        cancel_download(host)
        return false
    end
    local launch,recover
    local download_book=book
    local expired_message=plan_store and selected and 'WeRead login expired. Sign in to continue from Unfinished downloads.'
        or full and 'WeRead login expired. Download paused; completed chapters are kept. Sign in again and choose Download full book to resume.'
        or 'WeRead login expired. Please sign in again and retry the download.'
    local catalog_message=plan_store and selected and selection_changed
        or full and 'Could not verify the book catalog. Download paused; completed chapters are kept. Try Download full book again.'
        or reading_fallback and 'Refresh the chapter list to download this chapter.'
        or 'Could not verify the selected chapters. Download stopped. Try again.'
    local limit_message=plan_store and selected and 'WeRead is limiting requests. Try continuing from Unfinished downloads later.'
        or full and 'WeRead is limiting requests. Download paused; completed chapters are kept. Try Download full book again later.'
        or 'WeRead is limiting requests. Download stopped. Please try again later.'
    local function recheck()
        if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel_download(host);return end
        local ok,started=pcall(host._full_download_recovery_worker.start,host._full_download_recovery_worker,function()
            local good,value=pcall(function()
                local auth_result=WorkerSettings.capture(host.settings)
                local copy={book_id=id,title=book.title,author=book.author,reader_url=book.reader_url}
                local client=require('weread.lib.book_reading_client').wrap(host.client,copy,nil,
                    {reading_cached_fallback=reading_fallback})
                Content.ensure_reader_state(client,copy)
                local fresh,version=Content.fetch_catalog(client,copy)
                return {book_id=id,chapters=Reading.catalog(fresh),version=version or 0,auth=auth_result()}
            end)
            if good then return value end
            return {error=value=='book_reading/web_expired' and 'web_expired'
                or value=='download_read/rate_limited' and 'rate_limited'
                or value=='book_reading/unavailable' and 'reading_unavailable' or 'unavailable'}
        end,function(result,reason)
            if host._full_download_recovery~=ctx then return end
            if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel_download(host);return end
            if not Link.available(host) then pause_offline();return end
            if reading_fallback and (reason=='worker_timeout' or type(result)=='table' and result.error=='reading_unavailable') then
                unavailable();return
            end
            if type(result)=='table' and result.error=='web_expired' then
                unavailable('web_expired',expired_message);return
            end
            if type(result)=='table' and result.error=='rate_limited' then
                finish(false,'rate_limited',not options.reading_cached_fallback and limit_message or nil);return
            end
            local version=type(result)=='table' and result.version
            local fresh=type(result)=='table' and Reading.catalog(result.chapters)
            if type(result)~='table' or result.book_id~=id
                or not (full and same_catalog(ctx.catalog,fresh) or not full and same_selection(ctx.catalog,fresh))
                or type(version)~='number' or version%1~=0 or version<0 or version>2147483647
                or resume and not Plan.matchesSelectionCatalog(resume,version,fresh)
                or ctx.version>0 and version>0 and ctx.version~=version or FileIdentity.version(book.bookVersion)~=ctx.version then
                finish(false,'catalog_changed',catalog_message);return
            end
            if result.auth and not WorkerSettings.merge(host.settings,ctx.fingerprint,result.auth) then
                finish(false,'session_changed');return
            end
            local changed=WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint
            ctx.fingerprint=WorkerSettings.fingerprint(host.settings)
            if changed and not adopt_auth() then return end
            if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
            ctx.busy=nil
            if ctx.paused_selection then
                local job=ctx.paused_selection
                if host.downloader:resumePausedSelection(job,version) then
                    ctx.paused_selection=nil
                    return
                end
                if not host.downloader:discardPausedSelection(job) then
                    finish(false,'unavailable',catalog_message);return
                end
                ctx.paused_selection=nil
            end
            -- Unknown old versions do not authorize reuse under a newly known
            -- version. If the fresh version is unavailable, preserve the
            -- existing resumable behavior but mark the new source as unknown.
            download_book={};for key,value in pairs(book) do download_book[key]=value end
            download_book.bookVersion=version
            ctx.download_catalog=fresh
            -- An unknown version after renewal cannot verify chapters from the
            -- old session. Keep the saved UIDs and restart their transfer.
            ctx.reset_selection=selected and version==0
            launch()
        end)
        if not ok or not started then finish(false,'unavailable',catalog_message) end
    end
    recover=function()
        ctx.schedule=nil
        if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel_download(host);return end
        if not Link.available(host) then pause_offline();return end
        if ctx.attempted then
            unavailable('web_expired',expired_message);return
        end
        ctx.attempted=true
        host:showBusy(_('Renewing WeRead login…\nTap or press a key to cancel.'),function()
            if resume and ctx.plan then finish(false,'cancelled') else cancel_download(host) end
        end)
        ctx.busy=host.busy_message
        local Renewal=require('weread.ui.web_renewal')
        local disconnected
        local called,started,request=pcall(Renewal.run,host,{is_current=function()
            if not current() then return false end
            disconnected=not Link.available(host)
            return not disconnected
        end},function(ok,receipt)
            if host._full_download_recovery~=ctx then return end
            ctx.request=nil
            if not current() then cancel_download(host);return end
            if not ok and reading_fallback and WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then
                cancel_download(host);return
            end
            if disconnected or not Link.available(host) then pause_offline();return end
            if not ok then
                if receipt=='session_changed' then cancel_download(host)
                else unavailable(receipt,Renewal.error_text(receipt)) end
                return
            end
            local verified,fresh=pcall(require('weread.lib.web_authorization').capture,host.settings)
            if not verified or type(receipt)~='table' or type(receipt.revision)~='string'
                or #receipt.revision~=64 or not receipt.revision:match('^[0-9a-f]+$')
                or type(fresh)~='table' or fresh.revision~=receipt.revision or type(fresh.scope)~='table'
                or fresh.scope.vid~=ctx.scope.vid or fresh.scope.epoch~=ctx.scope.epoch
                or not Source.web_access(host.settings) then cancel_download(host);return end
            ctx.fingerprint=WorkerSettings.fingerprint(host.settings)
            if not adopt_auth() then return end
            if not host._full_download_recovery_worker then
                local made,worker=pcall(function() return require('weread.lib.memory_worker'):new{
                    scheduler=UIManager,codec=host.client,max_bytes=4*1024*1024} end)
                if not made then finish(false,'unavailable');return end
                host._full_download_recovery_worker=worker
            end
            recheck()
        end)
        if host._full_download_recovery==ctx then
            if called and started then ctx.request=request
            else unavailable('unavailable',Renewal.error_text('unavailable')) end
        elseif called and started and request then Renewal.cancel(host,request) end
    end
    local function queue_recovery()
        if ctx.schedule then return end
        ctx.schedule=function() if host._full_download_recovery==ctx then recover() end end
        UIManager:scheduleIn(0.1,ctx.schedule)
    end
    ctx.complete=function(ok,value,reader_receipt)
        if host._full_download_recovery~=ctx then return end
        if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel_download(host);return end
        if not ok and value=='web_expired' and not local_only then
            queue_recovery()
        elseif not ok and reading_fallback and value=='offline' then
            unavailable()
        else
            if ok and options.bind_reader_open then ctx.reader_receipt=reader_receipt end
            finish(ok,value)
        end
    end
    launch=function()
        local identity=plan_store and Plan.standard_catalog(id,FileIdentity.version(download_book.bookVersion),catalog)
        local complete=selected and Reading.catalog(ctx.download_catalog or options.download_catalog)
        if resume and not local_only and not Plan.matchesSelectionCatalog(resume,FileIdentity.version(download_book.bookVersion),complete) then
            finish(false,'catalog_changed',resume_message);return false
        end
        if resume and not ctx.plan and not matches_plan(plan_store,resume,
            identity,current) then
            finish(false,'catalog_changed',resume_message);return false
        end
        local copy={};for key,value in pairs(options) do copy[key]=value end
        copy.download_catalog=complete and same_selection(catalog,complete) and complete or nil
        copy.full_auth_recovery=full and not local_only
        copy.manual_auth_recovery=not full and not local_only
        copy.verify_resume_version=resume and resume.slot~=nil and resume.version>0
        copy.on_complete=ctx.complete
        if plan_store then
            copy.bind_checkpoint_scope=true
            copy.finish_workspace=function(workspace)
                if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then return false end
                if not ctx.plan then return Content.cleanup_download_workspace(workspace) end
                if not workspace or workspace.slot~=ctx.plan.slot then return false end
                local completed=plan_store:markCompleted(id,ctx.plan,current)
                if not completed then return false end
                cleanup_completed(plan_store,completed,current,workspace)
                return true
            end
            if selected then
                copy.selection_checkpoint=require('weread.lib.crypto').sha256_hex(plan_store.account..':'..identity.reading_digest)
                copy.reset_selection=ctx.reset_selection
            end
            copy.on_start=function()
                if not current() then
                    if selected or resume then host.downloader:cancelRequest(ctx.complete,'navigation_changed') end
                    return
                end
                identity.version=FileIdentity.version(download_book.bookVersion)
                -- The catalog endpoint can omit a version that the reader
                -- subsequently supplies. Verify before reusing staged bytes.
                if resume and resume.slot and resume.version~=identity.version then
                    host.downloader:cancelRequest(ctx.complete,'catalog_changed')
                    finish(false,'catalog_changed',resume_message)
                    return
                end
                if ctx.plan and ctx.plan.slot and not resume and ctx.plan.version~=identity.version then
                    ctx.plan=nil
                end
                if selected and ctx.plan and not matches_plan(plan_store,ctx.plan,identity,current) then
                    host.downloader:cancelRequest(ctx.complete,'catalog_changed')
                    finish(false,'catalog_changed',resume_message)
                    return
                end
                if not ctx.plan then
                    if resume then
                        if matches_plan(plan_store,resume,identity,current) then
                            ctx.plan=(local_only or resume.slot) and resume or plan_store:begin(identity,nil,resume,current)
                        end
                    else
                        local slot=plan_store:catalogSlot(identity)
                        local expected=plan_store:read(id,current,slot)
                        if not expected then
                            local legacy=plan_store:read(id,current)
                            if plan_store:range(legacy,identity) and not legacy.saved_only and legacy.version==identity.version then
                                expected,slot=legacy,nil
                            end
                        end
                        ctx.plan=plan_store:begin(identity,nil,expected,current,slot)
                    end
                    if not ctx.plan and (resume or selected or type(host.library_db.compareProfileState)=='function') then
                        host.downloader:cancelRequest(ctx.complete,'catalog_changed')
                        finish(false,'catalog_changed',resume and resume_message or 'Could not save book information. Check storage and try again.')
                        return
                    end
                end
                if type(options.on_start)=='function' then options.on_start() end
                return plan_store:checkpointScope(ctx.plan),ctx.plan and ctx.plan.slot
            end
        end
        if options.separate_chapters and not local_only then
            copy.on_selected_expired=function(job)
                if ctx.attempted or not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then
                    return false
                end
                ctx.paused_selection=job
                queue_recovery()
                return true
            end
        end
        copy.on_reading_auth_updated=function(before,after)
            if current() and ctx.fingerprint==before and Source.web_access(host.settings) then
                ctx.fingerprint=after
                adopt_auth()
            end
        end
        local ok,started=pcall(host.downloader.start,host.downloader,download_book,targets,suffix,copy)
        if not ok or not started then finish(false,'unavailable') end
        return ok and started
    end
    return launch()
end

return M

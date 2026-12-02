package.path='./?.lua;'..package.path
local tasks={}
package.preload['ui/uimanager']=function() return {
    show=function(_,dialog) dialog.visible=true end,
    close=function(_,dialog) dialog.visible=false;if dialog.onCloseWidget then dialog:onCloseWidget() end end,
    scheduleIn=function(_,_,fn) tasks[#tasks+1]=fn end,
    unschedule=function(_,fn) for i,value in ipairs(tasks) do if value==fn then table.remove(tasks,i);return end end end,
} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
package.preload['weread.lib.content']=function() return {} end
package.preload['weread.lib.shelf_source']=function() return {web_access=function() return true end} end
local renewal,request,renewals,cancels={},nil,0,0
function renewal.run(_,options,callback)
    renewals=renewals+1;request={guard=options.is_current,callback=callback};return true,request
end
function renewal.cancel(_,value) if request==value then request=nil;cancels=cancels+1 end end
function renewal.error_text() return 'renewal failed' end
package.loaded['weread.ui.web_renewal']=renewal
local state
package.loaded['weread.lib.web_authorization']={capture=function() return {
    revision=string.rep(state.cookies.wr_skey=='renewed-synthetic' and 'a' or 'b',64),
    scope={vid='900000',epoch=state.epoch}} end}
local Recovery=require('weread.ui.download_recovery')
local chapters={{chapterUid='1',title='One',wordCount=100},{chapterUid='2',title='Two',wordCount=100}}
local function fixture(version,kind,owner,guard,on_auth,reading_fallback)
    tasks,request,renewals,cancels={},nil,0,0
    state={epoch=1,owner='owner',starts=0,stops=0,info=0,completed=0}
    local cookies={wr_vid='900000',wr_skey='synthetic-only'}
    state.cookies=cookies
    local host={client={},discovery_epoch=1,shelf_view={},ui={},settings={
        get=function(_,key,default) if key=='cookies' then return cookies end;return default end,
        get_auth_scope=function() return {vid='900000',epoch=state.epoch} end,
        auth_scope_matches=function(_,scope) return scope.epoch==state.epoch end,
    },library_db={accountKey=function() return state.owner end},
    isNetworkOnline=function() return state.connected~=false end,
    showBusy=function(self,_,cancel) self.busy_message={};state.cancel=cancel end,
    closeBusy=function(self) self.busy_message=nil end,
    showInfo=function(_,message) state.info=state.info+1;state.message=message end,
    showTransientInfo=function() end,
    downloader={start=function(_,book,list,suffix,options)
        state.starts=state.starts+1;state.job={book=book,chapters=list,suffix=suffix,options=options};return true
    end,cancelRequest=function() state.stops=state.stops+1 end,
    resumePausedSelection=function(_,job,fresh_version)
        assert(job==state.job)
        state.resume_checks=(state.resume_checks or 0)+1
        return fresh_version==7
    end,
    discardPausedSelection=function(_,job)
        assert(job==state.job)
        state.discarded=(state.discarded or 0)+1
        return true
    end},
    _full_download_recovery_worker={start=function(_,task,complete) state.worker={task=task,complete=complete};return true end,
        cancel=function() state.workers_cancelled=(state.workers_cancelled or 0)+1 end}}
    local book={book_id='900001',title='Book',bookVersion=version or 0}
    local options={on_complete=function(ok,value) state.completed=state.completed+1;state.result={ok,value} end}
    local targets,suffix=chapters,'full'
    if kind=='single' then targets={chapters[2]};suffix='chapter';options.single_chapter=true
    elseif kind=='selected' then targets=chapters;suffix='chapters';options.separate_chapters=true end
    if owner then options.recovery_owner=owner end
    if guard then options.recovery_current=guard end
    if on_auth then options.on_recovery_auth_updated=on_auth end
    if reading_fallback then options.reading_cached_fallback=true end
    assert(Recovery.start(host,book,targets,suffix,options))
    return host,book,cookies
end
local function expire(paused)
    if paused then assert(state.job.options.on_selected_expired(state.job))
    else state.job.options.on_complete(false,'web_expired') end
    assert(#tasks==1 and renewals==0,'renewed before the old download was released')
    table.remove(tasks,1)()
    assert(renewals==1 and request and request.guard(),'renewal was not scoped to the original task')
end
local function verify(cookies)
    local old=assert(request);request=nil;cookies.wr_skey='renewed-synthetic'
    old.callback(true,{revision=string.rep('a',64)})
    assert(state.worker,'fresh catalog check was not started')
end
local host,book,cookies=fixture()
local _
assert(state.job.options.full_auth_recovery)
chapters[1].title='Later edit'
assert(state.job.chapters[1].title=='One','download retained mutable chapter records')
chapters[1].title='One'
expire();verify(cookies)
state.worker.complete({book_id='900001',chapters=chapters,version=7})
assert(state.starts==2 and state.job.book~=book and state.job.book.bookVersion==7 and book.bookVersion==0,
    'verified renewal did not restart with an isolated fresh version')
state.job.options.on_complete(true,'/cache/book.epub')
assert(state.completed==1 and state.result[1] and state.stops==0 and not host._full_download_recovery,
    'successful download was cancelled or not completed')

host,_,cookies=fixture();expire();verify(cookies)
state.worker.complete({book_id='900001',chapters=chapters,version=0})
state.job.options.on_complete(false,'web_expired');assert(#tasks==1);table.remove(tasks,1)()
assert(renewals==1 and state.starts==2 and state.completed==1 and state.info==1 and not host._full_download_recovery,
    'second 401 caused another renewal')

host,book,cookies=fixture(7);expire();verify(cookies)
state.worker.complete({book_id='900001',chapters=chapters,version=0})
assert(state.starts==2 and state.job.book.bookVersion==0 and book.bookVersion==7,
    'unknown fresh version was presented as a verified version')
Recovery.cancel(host)

host,_,cookies=fixture()
local fingerprint=require('weread.lib.worker_settings').fingerprint
local before=fingerprint(host.settings);cookies.wr_skey='updated-by-download'
state.job.options.on_reading_auth_updated(before,fingerprint(host.settings))
expire();verify(cookies);state.worker.complete({book_id='900001',chapters=chapters,version=0})
assert(state.starts==2,'verified cookie update prevented recovery')
Recovery.cancel(host)

host,_,cookies=fixture();expire();verify(cookies)
local late_worker=state.worker;Recovery.cancel(host)
late_worker.complete({book_id='900001',chapters=chapters,version=0})
assert(state.starts==1 and not host._full_download_recovery,'cancelled catalog check resumed a download')

for _,bad in ipairs({
    {book_id='900002',chapters=chapters,version=0},
    {book_id='900001',chapters={{chapterUid='1',title='Changed',wordCount=100}},version=0},
    {book_id='900001',chapters=chapters,version='7'},
    {book_id='900001',chapters=chapters,version=8},
}) do
    host,_,cookies=fixture(7);expire();verify(cookies);state.worker.complete(bad)
    assert(state.starts==1 and state.completed==1 and state.info==1 and not host._full_download_recovery,
        'unverified catalog or version resumed download')
end

for _,change in ipairs({'cancel','account','epoch','view','cookie','book'}) do
    host,book,cookies=fixture();expire()
    local old=assert(request)
    if change=='cancel' then state.cancel()
    elseif change=='account' then state.owner='other'
    elseif change=='epoch' then state.epoch=2
    elseif change=='view' then host.shelf_view={}
    elseif change=='cookie' then cookies.wr_skey='unrelated-login'
    else book.book_id='900002' end
    old.callback(true,{revision=string.rep('a',64)})
    if state.worker then state.worker.complete({book_id='900001',chapters=chapters,version=0}) end
    assert(state.starts==1 and not host._full_download_recovery,'stale recovery resumed: '..change)
end

fixture();state.job.options.on_complete(false,'rate_limited')
assert(renewals==0 and #tasks==0 and state.completed==1 and state.stops==0,'non-401 failure attempted renewal')
host,_,cookies=fixture();expire();cookies.wr_skey='renewed-synthetic'
local stale=request;request=nil;stale.callback(true,{revision=string.rep('b',64)})
assert(state.starts==1 and not host._full_download_recovery,'foreign renewal receipt was accepted')
host=fixture();state.job.options.on_complete(false,'web_expired');Recovery.cancel(host)
assert(#tasks==0 and state.stops==1 and renewals==0,'cancellation left a scheduled renewal')

for _,kind in ipairs({'single','selected'}) do
    local owner={};host,book,cookies=fixture(0,kind,owner)
    assert(state.job.options.manual_auth_recovery and not state.job.options.full_auth_recovery)
    expire();verify(cookies)
    local enlarged={chapters[1],chapters[2],{chapterUid='3',title='Three',wordCount=100}}
    state.worker.complete({book_id='900001',chapters=enlarged,version=0})
    assert(state.starts==2 and state.job.options.manual_auth_recovery and state.job.book~=book,
        'renewed '..kind..' did not restart after validating selected chapters')
    assert(#state.job.chapters==(kind=='single' and 1 or 2),'recovery changed selected chapters')
    state.job.options.on_complete(true,'/cache/selected.epub')
    assert(state.completed==1 and state.result[1] and state.stops==0 and not host._full_download_recovery,
        'renewed '..kind..' did not complete exactly once')
end

for _,failure in ipairs({'renewal','repeated_401','catalog_503','catalog_timeout','disconnect','catalog_changed','stale_page'}) do
    local page_current=true
    host,_,cookies=fixture(7,'single',nil,function() return page_current end,nil,true)
    expire()
    if failure=='renewal' or failure=='disconnect' or failure=='stale_page' then
        local active=assert(request)
        if failure=='disconnect' then
            state.connected=false
            assert(Recovery.network_disconnected(host) and not request,'disconnect did not release the renewal')
        elseif failure=='stale_page' then page_current=false end
        active.callback(false,'renewal_unconfirmed')
    else
        verify(cookies)
        if failure=='catalog_timeout' then state.worker.complete(nil,'worker_timeout')
        elseif failure=='catalog_503' then state.worker.complete({error='reading_unavailable'})
        elseif failure=='repeated_401' then state.worker.complete({error='web_expired'})
        else state.worker.complete({book_id='900001',chapters=chapters,version=8}) end
    end
    assert(renewals==1 and state.starts==1 and not host._full_download_recovery and not host.busy_message)
    if failure=='stale_page' then assert(state.completed==0 and state.info==0,'stale reader received a fallback')
    elseif failure=='catalog_changed' then
        assert(state.completed==1 and state.result[2]=='catalog_changed' and state.info==1
            and state.message=='Refresh the chapter list to download this chapter.')
    else
        assert(state.completed==1 and state.result[1]==false and state.result[2]=='reading_unavailable' and state.info==0,
            'missing local chapter choice after '..failure)
    end
end

for _,kind in ipairs({'full','selected'}) do
    for _,phase in ipairs({'scheduled','renewing','catalog'}) do
        local selected=kind=='selected'
        host,_,cookies=fixture(7,kind)
        host.isNetworkConnected=function() return state.connected~=false end
        host.isNetworkOnline=function() error('download recovery probed the Internet on the UI thread') end
        if phase=='scheduled' then
            if selected then assert(state.job.options.on_selected_expired(state.job))
            else state.job.options.on_complete(false,'web_expired') end
            assert(#tasks==1)
        else
            expire(selected)
            if phase=='catalog' then verify(cookies) end
        end
        local late_request,catalog_job=request,state.worker
        state.connected=false
        assert(Recovery.network_disconnected(host),kind..' download ignored disconnect during '..phase)
        assert(not Recovery.network_disconnected(host),'duplicate disconnect reported another interruption')
        if late_request then late_request.callback(false,'renewal_unconfirmed') end
        if catalog_job then catalog_job.complete({book_id='900001',chapters=chapters,version=7}) end
        assert(#tasks==0 and not request and not host._full_download_recovery and not host.busy_message)
        assert(state.starts==1 and state.completed==1 and state.result[1]==false and state.result[2]=='offline')
        assert(state.stops==(selected and 1 or 0),'disconnect did not release just the paused selection')
        assert(not catalog_job or state.workers_cancelled==1,'catalog recheck was left running')
    end
end

host=fixture(7)
state.job.options.on_complete(false,'web_expired')
state.connected=false
table.remove(tasks,1)()
assert(renewals==0 and state.completed==1 and state.result[2]=='offline' and not host._full_download_recovery,
    'scheduled recovery renewed before seeing that the link was down')

host,_,cookies=fixture(7,'selected')
expire(true);verify(cookies)
state.connected=false
state.worker.complete({book_id='900001',chapters=chapters,version=7})
assert(state.starts==1 and not state.resume_checks and state.completed==1 and state.result[2]=='offline'
    and not host._full_download_recovery,
    'completed catalog check restarted a paused selection after the link was lost')

for _,version in ipairs({7,0,8}) do
    host,_,cookies=fixture(7,'selected')
    expire(true);verify(cookies)
    state.worker.complete({book_id='900001',chapters=chapters,version=version})
    if version==7 then
        assert(state.resume_checks==1 and state.starts==1 and not state.discarded)
        assert(not state.job.options.on_selected_expired(state.job),'resumed batch received a second renewal')
        state.job.options.on_complete(false,'web_expired');table.remove(tasks,1)()
        assert(renewals==1 and state.completed==1 and state.info==1 and state.stops==0)
    elseif version==0 then
        assert(state.resume_checks==1 and state.discarded==1 and state.starts==2
            and state.job.book.bookVersion==0,'unknown source reused staged chapters')
        Recovery.cancel(host)
    else
        assert(not state.resume_checks and state.starts==1 and state.completed==1 and state.stops==1,
            'changed version retained or resumed the old job')
    end
end
host,_,cookies=fixture(7,'selected');expire(true);verify(cookies)
local paused_check=state.worker
Recovery.cancel(host)
paused_check.complete({book_id='900001',chapters=chapters,version=7})
assert(not state.resume_checks and state.stops==1 and not host._full_download_recovery,
    'cancelled version check resumed its paused selection')

cookies=select(3,fixture(0,'single'));expire();verify(cookies)
state.worker.complete({book_id='900001',chapters={chapters[1]},version=0})
assert(state.starts==1 and state.completed==1 and state.info==1 and state.message:find('selected chapters',1,true),
    'missing selected chapter resumed the download')
cookies=select(3,fixture(0,'selected'));expire();verify(cookies)
state.worker.complete({book_id='900001',chapters={chapters[2],chapters[1]},version=0})
assert(state.starts==1 and state.completed==1 and state.info==1,'reordered selected chapters were accepted')
local owner={}
host=fixture(0,'single',owner);expire()
Recovery.cancel(host,false,{})
assert(host._full_download_recovery,'unrelated view cancelled the download')
Recovery.cancel(host,false,owner)
assert(not host._full_download_recovery and not request and state.stops==1,'closing the owner did not cancel renewal')
local target_current=true
host=fixture(0,'single',nil,function() return target_current end);expire()
local pending=request;target_current=false
pending.callback(true,{revision=string.rep('a',64)})
assert(not host._full_download_recovery and state.starts==1,'replaced cloud-position intent resumed a download')
cookies=select(3,fixture(0,'single'));expire();verify(cookies)
state.worker.complete({book_id='900001',chapters=chapters,version=0})
state.job.options.on_complete(false,'web_expired');table.remove(tasks,1)()
assert(renewals==1 and state.info==1 and state.message:find('retry the download',1,true),
    'second single-chapter 401 did not stop with the right notice')
local adopted=0
host,_,cookies=fixture(0,'single',nil,nil,function() adopted=adopted+1;return true end)
local prior=fingerprint(host.settings);cookies.wr_skey='updated-by-download'
state.job.options.on_reading_auth_updated(prior,fingerprint(host.settings))
assert(adopted==1,'verified download cookie update was not reported')
expire();verify(cookies)
assert(adopted==2,'verified renewal was not reported')
state.worker.complete({book_id='900001',chapters=chapters,version=0})
assert(state.starts==2,'adopting verified credentials did not resume the download')
Recovery.cancel(host)
host,_,cookies=fixture(0,'single',nil,nil,function() return false end)
expire()
local receipt=request;request=nil;cookies.wr_skey='renewed-synthetic'
receipt.callback(true,{revision=string.rep('a',64)})
assert(not host._full_download_recovery and not state.worker and state.starts==1,
    'rejected credential adoption continued recovery')

host=fixture(7)
Recovery.cancel(host)
local Plan=require('weread.lib.native_direct_batch_plan')
local scope=host.settings:get_auth_scope()
local account=require('weread.lib.native_position_contract').account_key(scope.vid)
local catalog=Plan.standard_catalog('900001',7,chapters)
local saved={schema=1,account=account,book_id=catalog.book_id,version=7,digest=catalog.reading_digest,
    count=2,first=1,last=2,revision=string.rep('a',32)}
host.library_db={
    accountKey=function() return account end,
    getProfileState=function(_,key) assert(key=='standard_full_v1:900001');return saved end,
    getChapters=function() return {chapters[1]} end,
}
require('weread.lib.content').load_catalog_cache=function() return chapters end
require('weread.lib.shelf_source').web_access=function() error('local build consulted Web authorization') end
local entry={kind='standard',book={bookId='900001',title='Saved book'},record=saved}
local function current() return true end
local local_job=assert(Recovery.cachedTargets(host,entry,current),'matching file catalog did not override outdated SQLite data')
assert(#local_job.chapters==2 and local_job.book.bookVersion==7)
state.connected=false
local launch_count,offline_reason=state.starts,nil
assert(not Recovery.start(host,local_job.book,local_job.chapters,'full',{resume_plan=saved,
    on_complete=function(ok,reason) assert(not ok);offline_reason=reason end}))
assert(offline_reason=='offline' and state.starts==launch_count and not host._full_download_recovery,
    'confirming a resume after disconnect started an online download')
assert(Recovery.start(host,local_job.book,local_job.chapters,'full',{local_only=true,resume_plan=local_job.plan}))
assert(not Recovery.network_disconnected(host) and host._full_download_recovery,
    'disconnect cancelled offline EPUB generation')
local options=state.job.options
assert(options.local_only and not options.full_auth_recovery and not options.manual_auth_recovery)
assert(options.on_start()==Plan:new(host.library_db,scope,'standard'):checkpointScope(saved))
options.on_complete(false,'web_expired')
assert(#tasks==0 and renewals==0 and not host._full_download_recovery)

do
    local original=saved
    require('weread.lib.shelf_source').web_access=function() return true end
    state.connected=true
    function host.library_db:compareProfileState(key,expected,replacement)
        assert(key=='standard_full_v1:900001' and expected==saved)
        saved=replacement
        return true
    end
    for _,failure in ipairs({'network_unavailable','cancelled'}) do
        local completions=0
        assert(Recovery.start(host,local_job.book,local_job.chapters,'full',{resume_plan=saved,
            on_complete=function(ok,reason,plan)
                if not ok and reason==failure and plan==saved then completions=completions+1 end
            end}))
        local transfer=state.job.options
        assert(transfer.on_start() and saved.revision~=original.revision)
        if failure=='cancelled' then expire();state.cancel()
        else transfer.on_complete(false,failure) end
        transfer.on_complete(false,failure)
        assert(completions==1 and not host._full_download_recovery and not request,
            'interrupted resume lost its persisted plan after '..failure)
    end
    host.library_db.compareProfileState=nil
    saved=original
end
state.epoch=2
assert(not Recovery.cachedTargets(host,{kind='standard',book=entry.book,record={revision=string.rep('b',32)}},current))

require('weread.lib.shelf_source').web_access=function() return true end
state.connected=true
local scoped=Plan:new(host.library_db,scope,'standard'):catalogSlot(catalog)
saved.slot=scoped
host.library_db.getProfileState=function(_,key)
    assert(key=='standard_full_v1:900001:'..scoped)
    return saved
end
local unknown={book_id='900001',title='Saved book',bookVersion=0}
assert(Recovery.canResume(host,unknown,chapters,saved), 'catalog missing its version blocked reader verification')
assert(Recovery.start(host,unknown,chapters,'full',{resume_plan=saved}))
state.job.book.bookVersion=7
local checkpoint_scope,workspace=state.job.options.on_start()
assert(checkpoint_scope==scoped and workspace==scoped, 'verified reader version did not retain the saved workspace')
Recovery.cancel(host)
unknown.bookVersion=0
assert(Recovery.start(host,unknown,chapters,'full',{resume_plan=saved}))
assert(not state.job.options.on_start() and not host._full_download_recovery,
    'an unverified reader version could reuse a known-version workspace')

host.settings.get_book=function() return {book_id='900001',bookVersion=8} end
host.library_db.getChapters=function() error('earlier task consulted the current catalog') end
local Content=require('weread.lib.content')
Content.load_catalog_cache=function() error('earlier task consulted the shared catalog') end
local backup={}
Content.open_full_download_workspace=function(_,_,_,_,existing_only,slot)
    assert(existing_only and slot==scoped)
    return backup
end
Content.load_download_catalog=function() return chapters,true end
assert(not Recovery.cachedTargets(host,entry,current),'earlier chapters were offered to the ordinary reader or EPUB builder')
local earlier=assert(Recovery.cachedTargets(host,entry,current,true))
assert(earlier.previous_version and earlier.book.bookVersion==7 and not earlier.position_catalog)
Content.load_download_catalog=function() return {chapters[1]},true end
assert(not Recovery.cachedTargets(host,entry,current,true),'a mismatched earlier catalog passed verification')

do
    local get_book=host.settings.get_book
    host.settings.get_book=function() return {book_id='900001',bookVersion=7} end
    Content.load_download_catalog=function() return chapters,true end
    local path='/fixture/workspace/catalog.json'
    Content.download_catalog_path=function(where) assert(where==backup);return path end
    local function stamp(file)
        assert(file==path)
        return 'unchanged'
    end
    local catalog_only=assert(Recovery.cachedTargets(host,entry,current,false,stamp))
    assert(catalog_only.path==path and catalog_only.stamp=='unchanged'
        and #catalog_only.position_catalog==#chapters)
    local reads=0
    assert(not Recovery.cachedTargets(host,entry,current,false,function(file)
        assert(file==path)
        reads=reads+1
        return tostring(reads)
    end),'a catalog replaced during the read supplied chapter order')
    host.settings.get_book=get_book
end

local root='/fixture/900001'
local parent=root..'/.weread-download-resume'
local workspace_path=parent..'/'..scoped
local directory='directory'
local releases,cleanups,removals=0,0,0
local busy,failed_files,failed_record=false,false,false
local stored=saved
package.loaded['weread.lib.book_operation']={open=function(path,create)
    assert(path==root and create)
    if busy then return nil,'busy' end
    return {owns=function() return true end,release=function() releases=releases+1 end}
end}
package.loaded['libs/libkoreader-lfs']={symlinkattributes=function(path,attr)
    assert(attr=='mode' and (path==parent or path==workspace_path))
    if path==parent then return 'directory' end
    if directory then return directory end
    return nil,'missing',2
end}
Content.book_resolved_dir=function() return root..'/' end
Content.full_download_workspace_parent=function() return parent end
Content.full_download_workspace_dir=function(path,selected,slot)
    assert(path==root and not selected and slot==scoped)
    return workspace_path
end
Content.cleanup_download_workspace=function(path)
    assert(path==workspace_path and directory=='directory')
    cleanups=cleanups+1
    if failed_files then return false end
    directory=nil
    return true
end
function host.library_db:getProfileState(key)
    assert(key=='standard_full_v1:900001:'..scoped)
    return stored
end
function host.library_db:deleteProfileStateIf(key,record)
    assert(key=='standard_full_v1:900001:'..scoped and record==stored and not directory)
    removals=removals+1
    if failed_record then return false end
    stored=nil
    return true
end
local legacy_entry={kind='standard',book=entry.book,record={revision=saved.revision}}
assert(not Recovery.discard(host,legacy_entry,current) and releases==0,'legacy workspace was eligible for deletion')
busy=true
local removed,reason=Recovery.discard(host,entry,current)
assert(not removed and reason=='busy' and cleanups==0 and releases==0)
busy=false
local stale_discard={kind='standard',book=entry.book,record={slot=scoped,revision=string.rep('b',32)}}
assert(not Recovery.discard(host,stale_discard,current) and cleanups==0 and releases==1,'stale confirmation deleted a task')
directory='link'
assert(not Recovery.discard(host,entry,current) and cleanups==0 and releases==2,'substituted path was touched')
directory='directory'
failed_files=true
removed,reason=Recovery.discard(host,entry,current)
assert(not removed and reason=='files' and cleanups==1 and releases==3 and removals==0 and stored==saved)
failed_files=false
failed_record=true
assert(not Recovery.discard(host,entry,current) and not directory and stored==saved and removals==1)
failed_record=false
assert(Recovery.discard(host,entry,current) and cleanups==2 and removals==2 and not stored and releases==5,
    'a retry after removing the workspace did not finish the task')

for _,mode in ipairs({'event','link','already-offline','cancel','stale','accept','owner'}) do
    local connected,available=mode~='already-offline',true
    local starts,fallbacks=0,0
    local reader={isNetworkLinkAvailable=function() return connected end}
    local dialog={ok_callback=function() starts=starts+1 end}
    local chapter_owner={}
    Recovery.showChapterConfirmation(reader,dialog,{
        recovery_current=function() return available end,recovery_owner=chapter_owner,
        on_complete=function(ok,status)
            if ok or status~='reading_unavailable' or reader._reading_download_confirmation or dialog.visible then
                fallbacks=-100
            else fallbacks=fallbacks+1 end
        end,
    })
    if mode=='event' or mode=='stale' then
        available=mode~='stale'
        Recovery.network_disconnected(reader)
        Recovery.network_disconnected(reader)
    elseif mode=='link' then
        connected=false;dialog.ok_callback()
    elseif mode=='cancel' then
        require('ui/uimanager'):close(dialog)
    elseif mode=='owner' then
        Recovery.cancel(reader,false,{})
        assert(dialog.visible,'closing a different view closed the chapter confirmation')
        Recovery.cancel(reader,false,chapter_owner)
    end
    connected=true
    if mode~='already-offline' then
        dialog.ok_callback();dialog.ok_callback()
        require('ui/uimanager'):close(dialog)
    end
    assert(not reader._reading_download_confirmation and not dialog.visible and starts==(mode=='accept' and 1 or 0)
        and fallbacks==((mode=='event' or mode=='link' or mode=='already-offline') and 1 or 0),
        'chapter confirmation was consumed by the wrong action: '..mode)
end

print('download_recovery_spec: scoped manual-download renewal and offline build passed')

package.path='./?.lua;./?/init.lua;'..package.path
local Sync=require('weread.lib.progress_sync')
local Wait=require('weread.lib.progress_source_wait')
local ReadAccess=require('weread.lib.read_access')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function fixture()
    local f={clock=100,queue={},gets=0,posts=0,choices=0,notices={},account='one',doc={file='/synthetic/book.epub'}}
    local book={book_id='900001',title='Synthetic',pending_upload_position={chapter_offset=999},pending_upload_reason='kept'}
    local chapters={{chapterUid=11,chapterIdx=1,wordCount=1000}}
    local values={account={user_vid='one'},books={['900001']=book},sync={pull_on_open=true,ask_on_conflict=true}}
    local settings={get=function(_self,key,default) return key=='account' and {user_vid=f.account} or values[key] or default end,
        set=function(_self,key,value) values[key]=value end,flush=function() end,
        is_api_configured=function() return true end,is_cookie_configured=function() return true end}
    local scheduler={scheduleIn=function(_self,delay,callback) f.queue[#f.queue+1]={delay=delay,callback=callback} end,
        unschedule=function(_self,callback) for i=#f.queue,1,-1 do if f.queue[i].callback==callback then table.remove(f.queue,i) end end end}
    local sync=Sync:new{settings=settings,client={},scheduler=scheduler,now=function() return f.clock end,
        get_document=function() return f.doc end,detect_book=function() return '900001' end,
        get_book=function() return book end,get_chapters=function() return chapters end,get_file_context=function() return nil,nil,true end,
        get_source_position=function() return f.point end,run_online=function(_kind,callback) callback();return true end,
        prepare_upload=function() error('read comparison prepared a write') end,
        upload_position=function() f.posts=f.posts+1;error('unexpected write') end,
        goto_fraction=function() error('unexpected navigation') end,open_chapter=function() error('unexpected chapter download') end,
        on_choice=function() f.choices=f.choices+1 end,notify=function(code) f.notices[#f.notices+1]=code end}
    sync.source_state='waiting'
    function sync:capture_local()
        return {book_id='900001',chapter_uid=11,chapter_idx=1,chapter_offset=999,percent=25,source_position=f.point},nil,
            {book_id='900001',book=book,chapters=chapters}
    end
    function sync:fetch_remote_checked(_id,_chapters,_job,current,callback)
        expect(current(),'remote read received stale scope');f.gets=f.gets+1
        callback({book_id='900001',chapter_uid='11',chapter_idx=1,chapter_offset=50,has_chapter_offset=true,has_chapter_index=true,percent=25})
    end
    function f:ready(offset,owner)
        self.point={book_id=owner or '900001',chapter_uid='11',chapter_offset=offset or 50,
            basis='filtered_xhtml_utf16',upload_verified=false,raw_sha256=string.rep('a',64),file_id=string.rep('b',64)}
        sync:on_source_position_changed('ready',self.point)
    end
    f.sync,f.book=sync,book
    f.settings=values
    return f
end
local control=fixture();local original=Wait.start
Wait.start=function() return false end
control.sync:sync_now();Wait.start=original
expect(control.gets==1 and control.choices==1 and not control.sync.verified,'negative control did not reproduce an early false conflict')
control:ready();expect(control.sync.state=='awaiting_choice','old comparison unexpectedly repeated itself after local readiness')
local f=fixture();expect(f.sync:sync_now() and f.sync.pulling and f.gets==0 and f.choices==0,'comparison did not wait for local source')
expect(#f.queue==1 and f.queue[1].delay==Wait.TIMEOUT,'source wait is not bounded')
f:ready();expect(f.gets==1 and f.sync.verified and not f.sync.pulling and f.choices==0 and f.posts==0,'matching source point raised a false conflict')
expect(#f.queue==0 and not f.sync.pull_job,'completed wait retained its timer/job')
f=fixture();f:ready();expect(f.sync:sync_now() and f.gets==1 and f.sync.verified and #f.queue==0,'ready position was delayed')
f=fixture();f.sync.prepare_upload=nil;expect(f.sync:sync_now() and f.gets==1 and #f.queue==0,'legacy comparison gained source requirement')
f=fixture();f.sync.source_state='unsupported';f.sync:sync_now()
expect(f.gets==1 and f.choices==1 and not f.sync.verified,'unsupported source bypassed explicit choice')
for _,event in ipairs({'cancel','account','document','navigate'}) do
    f=fixture();f.sync:sync_now();local wake=f.sync.pull_job.source_wait.wake
    if event=='cancel' then f.sync:_invalidate_pull()
    elseif event=='account' then f.account='two';f.sync:on_account_changed()
    elseif event=='document' then f.doc={file='/synthetic/other.epub'}
    else f.sync:begin_local_navigation() end
    f:ready();wake()
    expect(f.gets==0 and f.posts==0 and #f.queue==0 and not f.sync.pulling,event..' revived waiting comparison')
    expect(f.book.pending_upload_position.chapter_offset==999,event..' discarded local intent')
end
f=fixture();f.sync:sync_now();local old_wait=f.sync.pull_job.source_wait
f.sync:_invalidate_pull();f.sync:sync_now();local replacement=f.sync.pull_job
old_wait.wake();old_wait.expire()
expect(f.sync.pull_job==replacement and f.sync.pulling and #f.queue==1 and f.gets==0,'stale callbacks cancelled a replacement wait')
f:ready();expect(f.sync.verified and f.gets==1 and #f.queue==0,'replacement wait did not finish independently')
f=fixture();f.sync.source_state='deferred';f.sync:sync_now();f.sync:on_source_position_changed('preparing',nil)
expect(f.sync.pulling and f.gets==0 and #f.queue==1,'ongoing local preparation scheduled another read/timer')
f:ready();expect(f.sync.verified and f.gets==1,'deferred local source did not wake read')
f=fixture();f.sync:sync_now();f:ready(70)
expect(f.gets==1 and f.choices==1 and not f.sync.verified and f.posts==0,'actual moved source position was treated as equal')
-- onResume starts comparison before the lifecycle resumes the source service.
-- A paused source must therefore be awaited rather than interpreted as absent.
f=fixture();f.sync.source_state='paused';f.sync.suspended_at=90
f.sync._suspend_pending_upload=true;f.sync._suspend_was_offline=true
f.sync:on_resume()
expect(f.gets==0 and f.sync.pulling and #f.queue==1,'wake fetched before paused source resumed')
f.sync:on_source_position_changed('waiting',nil)
expect(f.gets==0 and f.sync.pulling,'wake did not wait for source preparation')
f:ready()
expect(f.gets==1 and f.sync.verified and f.choices==0 and f.posts==0,'wake did not compare the actual source point')

for _,event in ipairs({'paused','idle','unavailable'}) do
    f=fixture();f.sync:sync_now();f.sync:on_source_position_changed(event,nil)
    expect(f.gets==0 and f.posts==0 and not f.sync.pulling and #f.queue==0,event..' did not stop before HTTP')
    expect(#f.notices==(event=='unavailable' and 1 or 0),event..' showed stale/cancellation UI')
end
f=fixture();f.sync:sync_now();local expire=table.remove(f.queue,1).callback;expire()
expect(f.gets==0 and f.sync.pulling and #f.queue==1,'early timer incorrectly ended wait')
f.clock=f.clock+Wait.TIMEOUT;table.remove(f.queue,1).callback()
expect(not f.sync.pulling and f.sync.state=='error' and #f.notices==1 and f.gets==0,'source wait timeout was not final')
expect(f.book.pending_upload_position.chapter_offset==999 and f.book.last_pull_at==nil,'timeout changed saved intent or invented a cloud read')
f:ready();expire();expect(f.gets==0 and #f.queue==0,'late readiness/timeout replayed read')
f=fixture();f.sync:sync_now();f.clock=99;table.remove(f.queue,1).callback()
expect(not f.sync.pulling and f.gets==0,'clock rollback extended waiting indefinitely')
f=fixture();f.sync:sync_now();f:ready(50,'other')
expect(f.gets==0 and not f.sync.pulling and not f.sync.verified,'foreign source point was used for cloud comparison')

local function reconnect_fixture(settled)
    local state=fixture()
    local sync=state.sync
    sync.current_book_id,sync.checkpoint_account='900001',sync:_account_key()
    sync.settings:get('sync').ask_on_conflict=false
    state.book.pending_upload_account=sync.checkpoint_account
    if settled then sync.source_state='unavailable' end
    expect(sync:on_network_connected(),'reconnect did not start')
    if not settled then sync:on_source_position_changed('unavailable',nil) end
    expect(sync.reconnect_source_scope and not sync.pulling and #state.queue==0
        and state.notices[1]=='reconnect_source_unavailable' and state.gets==0 and state.posts==0,
        'unverifiable page did not defer comparison and explain how to resume')
    return state
end
for _,settled in ipairs({true,false}) do
    f=reconnect_fixture(settled)
    expect(not f.sync:on_network_connected() and #f.notices==1,'a repeated reconnect restarted a deferred comparison')
    f:ready(70,'other')
    expect(f.gets==0 and f.sync.reconnect_source_scope,'a foreign source consumed the pending reconnect')
    f:ready(70);f:ready(70)
    expect(f.gets==1 and f.choices==1 and f.posts==0 and not f.sync.reconnect_source_scope
        and f.book.pending_upload_position.chapter_offset==999,
        'the first valid text page did not resume one read-only comparison with a choice')
end
for _,event in ipairs({'account','navigation','disconnect','pending_cleared'}) do
    f=reconnect_fixture(true)
    if event=='account' then f.account='two';f.sync:on_account_changed()
    elseif event=='navigation' then f.sync:begin_local_navigation()
    elseif event=='disconnect' then f.sync:on_network_disconnected()
    else f.book.pending_upload_position=nil end
    f:ready(70)
    expect(f.gets==0 and f.posts==0 and not f.sync.reconnect_source_scope,event..' kept an obsolete deferred comparison')
end

local function changed_page_fixture(reconnect)
    local state=fixture()
    local sync=state.sync
    state:ready(70)
    sync.current_book_id,sync.checkpoint_account='900001',sync:_account_key()
    state.book.pending_upload_account=sync.checkpoint_account
    state.settings.api_key='synthetic-access'
    function sync:fetch_remote_checked(_id,_chapters,_job,current,callback)
        assert(current())
        state.gets=state.gets+1
        state.reply=function()
            callback({book_id='900001',chapter_uid='11',chapter_idx=1,chapter_offset=50,
                has_chapter_offset=true,has_chapter_index=true,percent=25},nil,assert(ReadAccess.capture(sync.settings)).revision)
        end
    end
    local start=reconnect and sync.on_network_connected or sync.sync_now
    expect(start(sync) and sync.pulling and state.gets==1,'cloud comparison did not start at the first page')
    state.point=nil
    sync:on_source_position_changed('waiting',nil)
    state.reply()
    expect(sync.pulling and sync.pull_job.source_wait and not sync.verified and state.choices==0
        and not state.book.last_pull_at and #state.queue==1,'cloud reply compared before the new page was prepared')
    return state
end
f=changed_page_fixture();f:ready(50)
expect(f.gets==1 and f.choices==0 and f.sync.verified and not f.sync.pulling and #f.queue==0,
    'a matching new page triggered a false choice or a second cloud read')
f=changed_page_fixture();f:ready(88)
expect(f.gets==1 and f.choices==1 and f.sync.local_position.source_position.chapter_offset==88
    and f.book.pending_upload_position.chapter_offset==999,'comparison did not use the new text position')
f=changed_page_fixture(true)
f.sync:on_source_position_changed('unavailable',nil)
expect(f.sync.reconnect_source_scope and f.gets==1 and f.choices==0 and not f.book.last_pull_at,
    'a reply for the previous text page was used on an unverified page')
f:ready(88);f.reply()
expect(f.gets==2 and f.choices==1 and not f.sync.reconnect_source_scope and f.posts==0,
    'moving beyond the unverified page did not start a fresh read-only comparison')
for _,event in ipairs({'account','navigation','disconnect','access_changed'}) do
    f=changed_page_fixture()
    if event=='account' then f.account='two';f.sync:on_account_changed()
    elseif event=='navigation' then f.sync:begin_local_navigation()
    elseif event=='disconnect' then f.sync:on_network_disconnected()
    else f.settings.api_key='synthetic-replacement' end
    f:ready(50)
    expect(f.gets==1 and f.choices==0 and not f.sync.pulling and not f.sync.verified and f.posts==0,
        event..' accepted a deferred cloud reply from an old comparison')
end
f=changed_page_fixture()
f.sync._persist=function() error('synthetic storage failure') end
f:ready(50)
expect(not f.sync.pulling and f.sync.state=='error' and f.notices[1]=='local_checkpoint_failed' and not f.sync.verified,
    'storage error while resuming comparison stranded the job')
print('progress_source_wait_spec: '..checks..' checks')

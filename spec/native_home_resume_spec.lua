package.path='./?.lua;'..package.path
package.preload['ui/uimanager']=function() return {} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
local Crypto=require('weread.lib.crypto')
local owner=Crypto.sha256_hex('weread-library:123'):sub(1,20)
local path='/tmp/test/native-reader-v1/account/book/chapter/file.epub'
local entry={book_id='42',chapter_uid='1',book_version=2,key=string.rep('a',64),copy=0,
    source_sha256=string.rep('b',64),file_id=string.rep('c',64)}
local alternate_path='/tmp/test/native-reader-v1/account/book/chapter-1/file.epub'
local alternate={};for k,v in pairs(entry) do alternate[k]=v end;alternate.copy=1
local digest=string.rep('d',64)
local current_digest,alternate_digest
local valid,exists=true,true
local archive_stamp='1:2:3:100:100'
package.preload['libs/libkoreader-lfs']=function() return {attributes=function()
    return {mode='file',dev=1,ino=2,size=3,modification=100,change=101}
end} end
package.preload['weread.lib.native_direct_cache']=function() return {
    valid_entry=function(value,id,vid) return valid and value.book_id==id and vid=='123' end,
    identify=function(_,vid,file,current) return exists and vid=='123' and file==path and current() and entry or nil,nil,current_digest end,
    open=function(_,vid,id,value,current)
        if value==alternate and alternate_digest and current() then
            return {path=alternate_path,book_version=2,file_id=entry.file_id,source_sha256=entry.source_sha256,
                render_sha256=alternate_digest,open_snapshot={archive=archive_stamp}},alternate
        end
        if exists and vid=='123' and id=='42' and value.key==entry.key and current() then
            return {path=path,book_version=2,file_id=entry.file_id,source_sha256=entry.source_sha256,
                render_sha256=current_digest,open_snapshot={archive=archive_stamp}}
        end
    end,
    list=function(_,vid,id,current,uid,matches)
        assert(vid=='123' and id=='42' and uid=='1' and current())
        return alternate_digest and matches(alternate) and {alternate} or {}
    end,
    open_current=function(_,vid,value,result)
        return vid=='123' and (exists and value==entry and result.path==path or alternate_digest and value==alternate
            and result.path==alternate_path and result.render_sha256==alternate_digest)
    end,
} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(doc) return doc.identity end} end
package.preload['weread.lib.source_context']=function() return {location=function(doc) return doc.location end,
    same_location=function(a,b) return a and b and a.xpointer==b.xpointer end} end
local Position=require('weread.lib.reader_position')
function Position.goto_xpointer(reader,value)
    reader.at=value;return true
end
function Position.snapshot() return {} end
function Position.contains_anchor() return true end
package.preload['weread.ui.chapter_links']=function() return {attach=function() end} end
local Open=require('weread.ui.cached_chapter_open')
function Open.exact_active_file(host,filename)
    return host.ui.document.file==filename and not host.replaced_file
end
package.preload['weread.ui.native_direct_reading']=function() return {start=function(host,book,view,options)
    assert(options.cached==true and options.resume_fallback==true)
    if options.shelf_current then
        assert(host.shelf_view==view and not host._book_detail_view and options.shelf_current())
    else assert(host._book_detail_view==view) end
    host.alternatives={book=book,view=view,failed_copy=options.failed_copy,current=options.shelf_current}
    return true
end} end
local Resume=require('weread.ui.native_home_resume')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function fixture()
    valid,exists=true,true;current_digest,alternate_digest=nil,nil
    local state={scope={vid='123',epoch=1},owner=owner,jobs={},book={book_id='42',title='Book',_library_account_key=owner}}
    local doc={file=path,identity={book_id='42',book_version=2,file_id=entry.file_id}}
    local host={ui={document=doc},_reader_session_gen=1,client={},
        settings={data_dir='/tmp/test',get_auth_scope=function() return state.scope end,
            auth_scope_matches=function(_,s) return s==state.scope end,
            get_book=function(_,id) return id=='42' and state.book end,
            patch_reading_state=function(_,id,patch,durable,guard)
                if guard and not guard() then return false end
                assert(id=='42');state.patches=(state.patches or 0)+1;state.durable=durable
                for k,v in pairs(patch) do state.book[k]=v end;return true
            end},
        library_db={accountKey=function() return state.owner end},
        showBusy=function(self,_,cancel) self.busy_message={};state.cancel=cancel end,
        closeBusy=function(self) self.busy_message=nil end,
        showInfo=function(_,message) state.message=message end,
        showBookMenu=function(self) self._book_detail_view={};return self._book_detail_view end,
        showHome=function(self,_,_,_,cached)
            assert(cached);self.shelf_view={_discovery_tab='home'}
        end,
        openFile=function(self,file,callback,_,_,options)
            local guard=assert(options.dispatch_guard)
            if not guard(false) then return false end
            self.discovery_epoch=(self.discovery_epoch or 0)+1
            self.shelf_view,self._book_detail_view=nil,nil
            if state.on_close then state.on_close() end
            if not guard(true) then return false end
            state.path=file;state.opened=callback
        end,
        _native_home_resume_worker={start=function(_,task,callback)
            state.jobs[#state.jobs+1]={task=task,callback=callback};return true end,cancel=function() end}}
    function state.finish(n) local j=state.jobs[n];j.callback(j.task()) end
    function state.land()
        host._weread_opened_epub={document=host.ui.document,path=host.ui.document.file,stamp=archive_stamp}
        host.ui.after_open_callback=state.opened
        assert(Resume.resume_open_current(host),'the verified reader changed only the access time')
        return state.opened(host.ui)
    end
    return host,state
end
local host,s=fixture()
expect(Resume.record(host),'valid native reader not recorded');s.finish(1)
expect(s.patches==1 and s.book.home_recent_account==owner and s.book.native_home_resume.entry==entry,
    'verified chapter did not produce an account-bound home event')
local view={};host.shelf_view=view
expect(Resume.can_resume(host,s.book,'42') and Resume.open(host,s.book,'42',view,function() return true end),
    'native home resume did not start');s.finish(2)
expect(s.path==path and not host.busy_message,'verified chapter did not open')
host,s=fixture();Resume.record(host);host.ui.document.identity.file_id='wrong';s.finish(1)
expect(not s.patches,'mismatched open document recorded')
host,s=fixture();Resume.record(host);s.owner='other';s.finish(1)
expect(not s.patches,'old account recorded a chapter')
host,s=fixture();Resume.record(host);s.book.home_recent_at=os.time()+10;s.finish(1)
expect(not s.patches,'older worker replaced a newer home event')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);exists=false;s.finish(2)
expect(not s.path and host.alternatives and host.alternatives.failed_copy==entry and host.alternatives.view==view
    and not host.busy_message and not host._book_detail_view,'failed resume opened a detail page or did not offer local alternatives')
local recovery_current=host.alternatives.current
host.shelf_view={}
expect(not recovery_current(),'recovery remained valid after replacing the home view')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end)
local swapped_job=s.jobs[2];local swapped_result=swapped_job.task()
exists=false;swapped_job.callback(swapped_result)
expect(not s.path and host.alternatives and host.alternatives.failed_copy==entry and s.patches==1,
    'a file replaced after verification opened from the home shortcut')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
local incomplete={};for key,item in pairs(entry) do incomplete[key]=item end
incomplete.file_id=nil;s.book.native_home_resume.entry=incomplete
Resume.open(host,s.book,'42',view,function() return true end);s.finish(2)
expect(not s.path and host.alternatives and not host.alternatives.failed_copy and s.patches==1,
    'incomplete pointer excluded a potentially valid chapter or changed local history')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);local value=s.jobs[2].task();s.owner='other';s.jobs[2].callback(value)
expect(not s.path,'account change opened a cached chapter')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);local old=s.jobs[2];local result=old.task()
Resume.cancel(host);Resume.open(host,s.book,'42',view,function() return true end);old.callback(result)
expect(host._native_home_resume~=nil and not s.path,'old completion cancelled a newer request')
s.finish(3);expect(s.path==path,'new request was cancelled by an old completion')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);local checked=s.jobs[2].task()
s.book.native_home_resume={at=s.book.home_recent_at,entry={book_id='42',chapter_uid='2',key=entry.key,
    copy=0,file_id=entry.file_id,book_version=2,source_sha256=entry.source_sha256}}
s.jobs[2].callback(checked)
expect(not s.path and s.message,'changed resume pointer opened an old chapter')
for name,change in pairs({
    account=function() s.owner='other' end,
    reader=function() host.ui.document={file=path} end,
    epoch=function() host.discovery_epoch=host.discovery_epoch+1 end,
    pointer=function()
        local at=s.book.home_recent_at+1
        s.book.home_recent_at=at
        s.book.native_home_resume={at=at,entry=entry}
    end,
}) do
    host,s=fixture();Resume.record(host);s.finish(1)
    host.shelf_view={_discovery_tab='home'}
    s.on_close=change
    assert(Resume.open(host,s.book,'42',host.shelf_view,function() return true end));s.finish(2)
    expect(not s.path and s.patches==1,'closed Home dispatched or changed native history: '..name)
    expect((host.shelf_view~=nil)==(name=='pointer') and (s.message~=nil)==(name=='pointer'),
        'late refusal used the wrong view or notification: '..name)
end
host,s=fixture();Resume.record(host);s.finish(1);s.book.home_recent_account='other'
expect(not Resume.can_resume(host,s.book,'42'),'other account home pointer accepted')
host,s=fixture();Resume.record(host);s.finish(1);host._book_detail_view=view
expect(Resume.open_detail(host,s.book,'42',view),'detail resume did not start');s.finish(2)
expect(s.path==path and not host.busy_message,'detail did not open verified saved chapter')
host,s=fixture();Resume.record(host);s.finish(1);host._book_detail_view=view
Resume.open_detail(host,s.book,'42',view);local detail_job=s.jobs[2];local detail_result=detail_job.task()
host._book_detail_view={};detail_job.callback(detail_result)
expect(not s.path,'closed or replaced detail opened the old chapter')
host,s=fixture();Resume.record(host);s.finish(1);host._book_detail_view=view
Resume.open_detail(host,s.book,'42',view);exists=false;s.finish(2)
expect(not s.path and host.alternatives and host.alternatives.view==view and not host.busy_message,
    'damaged detail chapter did not offer local alternatives in the existing details')
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);exists=false
local damaged_job=s.jobs[2];local damaged=damaged_job.task()
host.shelf_view={};damaged_job.callback(damaged)
expect(not host.alternatives and not host._book_detail_view and not s.path,'closed home view started an alternative chooser')
local function sleep(reader_host)
    reader_host._weread_suspended=true
    Resume.suspend(reader_host)
end
local function wake(reader_host)
    reader_host._weread_suspended=nil
    return Resume.resume(reader_host)
end
host,s=fixture();Resume.record(host)
local initial_at=host._native_home_resume.at
local completion=s.jobs[1].task()
sleep(host);s.jobs[1].callback(completion)
expect(not s.patches and not host._native_home_resume,'verification completed while suspended')
expect(wake(host) and #s.jobs==2 and host._native_home_resume.at==initial_at,'wake did not preserve pending verification and opening time')
s.jobs[1].callback(completion);s.finish(2)
expect(s.patches==1 and s.book.native_home_resume.at==initial_at and not Resume.resume(host),'wake recorded twice or lost original time')
for _,change in ipairs({'account','document','generation','cancel'}) do
    host,s=fixture();Resume.record(host);sleep(host)
    if change=='account' then s.owner='other'
    elseif change=='document' then host.ui.document={file=path}
    elseif change=='generation' then host._reader_session_gen=2
    else Resume.cancel(host) end
    expect(not wake(host) and #s.jobs==1 and not s.patches,'wake reused an invalid recording: '..change)
end
host,s=fixture();Resume.record(host);s.finish(1);host.shelf_view=view
Resume.open(host,s.book,'42',view,function() return true end);sleep(host)
expect(not wake(host) and #s.jobs==2 and not s.path and not host.busy_message,'wake replayed an explicit open')
local function opened_callback(h,state,after_open)
    h.ui.weread=h
    return Resume.for_verified_open(path,entry,state.scope,after_open)
end
host,s=fixture()
local delivered=0
local after_open=opened_callback(host,s,function(reader) assert(reader==host.ui);delivered=delivered+1 end)
after_open(host.ui);after_open(host.ui)
expect(delivered==1 and not s.patches,'saved proof replayed its callback or wrote during the open')
expect(Resume.record_closed(host) and s.patches==1 and s.book.native_home_resume.entry==entry,
    'a quick normal close lost the saved chapter')
expect(not Resume.record_closed(host) and s.patches==1,'normal close reused a consumed proof')
host,s=fixture();Resume.record(host);opened_callback(host,s)(host.ui);s.finish(1)
expect(not Resume.record_closed(host) and s.patches==1,'completed verification repeated the write at close')
for _,change in ipairs({'account','document','session','newer','identity'}) do
    host,s=fixture()
    if change=='identity' then host.ui.document.identity.file_id='wrong' end
    opened_callback(host,s)(host.ui)
    if change=='account' then s.scope={vid='123',epoch=2}
    elseif change=='document' then host.ui.document={file=path}
    elseif change=='session' then host._reader_session_gen=2
    elseif change=='newer' then s.book.home_recent_at=os.time()+10 end
    expect(not Resume.record_closed(host) and not s.patches,'close accepted a stale copy proof: '..change)
end
host,s=fixture();current_digest=digest
assert(Resume.record(host));s.finish(1)
host.ui.document.location={xpointer='/chapter/point'}
expect(Resume.record_closed(host) and s.book.native_home_resume.xpointer=='/chapter/point'
    and s.book.native_home_resume.render_sha256==digest,'close did not save the page with its rendered chapter proof')
host.shelf_view=view;exists=false;alternate_digest=digest
assert(Resume.open(host,s.book,'42',view,function() return true end));s.finish(2)
expect(s.path==alternate_path and s.opened and not host.alternatives,'verified duplicate did not open')
host.ui.document.file=alternate_path;host.ui.weread=host
function host.ui.document:isXPointerInDocument(candidate) return candidate=='/chapter/point' end
s.land();s.opened(host.ui)
expect(host.ui.at=='/chapter/point' and host._native_home_verified_open.entry==alternate,'duplicate lost the verified page')
expect(Resume.record_closed(host) and s.book.native_home_resume.entry.copy==1,'closing the duplicate kept the broken pointer')
for _,change in ipairs({'rendered','position','replacement'}) do
    host,s=fixture();current_digest=digest
    assert(Resume.record(host));s.finish(1);host.ui.document.location={xpointer='/chapter/point'}
    assert(Resume.record_closed(host));host.shelf_view=view
    exists=false;alternate_digest=change=='rendered' and string.rep('e',64) or digest
    assert(Resume.open(host,s.book,'42',view,function() return true end))
    local job=s.jobs[2];local proof=job.task()
    if change=='position' then
        s.book.native_home_resume={at=s.book.home_recent_at,entry=entry,xpointer='/chapter/newer',render_sha256=digest}
    elseif change=='replacement' then alternate_digest=nil end
    job.callback(proof)
    expect(not s.path and (change=='position' and s.message or host.alternatives),'stale or different duplicate opened: '..change)
end
for _,case in ipairs({'missing','invalid','native','percent','mismatched'}) do
    host,s=fixture();current_digest=digest
    assert(Resume.record(host));s.finish(1);host.ui.document.location={xpointer='/chapter/backup'}
    assert(Resume.record_closed(host));host.shelf_view=view
    local config={last_xpointer=case=='invalid' and '/chapter/deleted' or case=='native' and '/chapter/newer' or nil,
        last_percent=case=='percent' and 0 or nil}
    host.ui.weread=host
    host.ui.doc_settings={readSetting=function(_,name) return config[name] end}
    function host.ui.document:isXPointerInDocument(candidate) return candidate~='/chapter/deleted' end
    if case=='mismatched' then current_digest=string.rep('e',64) end
    assert(Resume.open(host,s.book,'42',view,function() return true end));s.finish(2)
    assert(s.path==path and s.opened);s.land()
    local at=(case=='missing' or case=='invalid') and '/chapter/backup' or nil
    expect(host.ui.at==at and not s.message,'sidecar recovery used the wrong page: '..case)
end
host,s=fixture();current_digest=digest
assert(Resume.record(host));s.finish(1)
local opened_at=s.book.home_recent_at
local checkpoint={xpointer='/chapter/checkpoint'}
host.ui.document.location=checkpoint
expect(Resume.save_checkpoint(host,entry,checkpoint) and s.durable and s.book.native_home_resume.xpointer==checkpoint.xpointer
    and s.book.native_home_resume.render_sha256==digest and s.book.home_recent_at==opened_at,
    'checkpoint did not save a durable same-copy page with the home shortcut')
host.ui.document.location={xpointer='/chapter/next'}
expect(not Resume.save_checkpoint(host,entry,checkpoint) and not Resume.save_checkpoint(host,alternate,host.ui.document.location)
    and s.patches==2,'checkpoint wrote a stale page or a different copy')
s.owner='other'
expect(not Resume.save_checkpoint(host,entry,host.ui.document.location) and s.patches==2,'checkpoint crossed account boundary')
s.owner=owner
host.replaced_file=true
expect(not Resume.save_checkpoint(host,entry,host.ui.document.location) and not Resume.record_closed(host)
    and s.book.native_home_resume.xpointer==checkpoint.xpointer and s.patches==2,
    'a detached chapter changed the verified Home location')
print('PASS: native home recording and verified offline resume ('..checks..' checks)')

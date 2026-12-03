package.path='./?.lua;'..package.path
local tasks,jobs,state
package.preload['ui/uimanager']=function() return {scheduleIn=function(_,_,fn) tasks[#tasks+1]=fn end,
    unschedule=function(_,fn) for i=#tasks,1,-1 do if tasks[i]==fn then table.remove(tasks,i) end end end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
local scope={vid='7',epoch=1}
local source={book_id='41',chapter_uid='2',book_version=3,file_id=string.rep('a',64),key='s',copy=0,
    source_sha256='source',catalog_sha256='catalog',catalog_order=1,catalog_count=2}
local target={book_id='41',chapter_uid='3',book_version=3,file_id=string.rep('b',64),key='t',copy=0,
    source_sha256='target',catalog_sha256='catalog',catalog_order=2,catalog_count=2}
local stamp='1:2:3:4:5'
local function proof(path,entry) return {path=path,file_id=entry.file_id,open_snapshot={archive=stamp}} end
package.loaded['weread.lib.native_direct_cache']={valid_entry=function(entry,book,vid)
    return type(entry)=='table' and entry.book_id==book and vid=='7' end,
    identify=function(_,_,file,current)
        if not current() then return nil end
        local entry=file==state.source_file and source or file==state.target_file and target or nil
        if entry then return entry,proof(file,entry) end
    end,open_current=function(_,vid,entry,opened)
        return vid=='7' and opened.file_id==entry.file_id and state.replaced~=entry
    end}
package.loaded['weread.lib.native_direct_path']={contains=function(_,file) return file==state.source_file or file==state.target_file end}
package.loaded['weread.lib.book_file_identity']={read_document=function(doc)
    local entry=doc.file==state.source_file and source or target
    return {book_id=entry.book_id,book_version=entry.book_version,file_id=entry.file_id}
end}
package.loaded['weread.lib.source_context']={location=function(doc) return {page=doc.page} end,
    same_location=function(a,b) return a and b and a.page==b.page end}
local Contract=require('weread.lib.mark_edit_contract')
target.source_sha256=string.rep('d',64)
package.loaded['weread.lib.native_direct_note_target']={resolve=function(_,_,_,entry,file,book,row,online,current)
    assert(entry==source and file==state.source_file and book.book_id=='41' and row.chapterUid==3
        and type(online)=='function' and current())
    return {path=state.target_file,entry=state.bad_target and source or target,file=proof(state.target_file,target)}
end,matches_saved_target=function(entry,candidate,uid)
    return entry==source and candidate==target and target.chapter_uid==uid
end,resolve_draft=function(_,_,_,saved,row,current)
    assert(saved.book_id==target.book_id and saved.chapter_uid==target.chapter_uid and row.chapterUid==3
        and saved.raw_sha256==target.source_sha256 and current())
    if not state.bad_target then return {path=state.target_file,entry=target,file=proof(state.target_file,target)} end
end}
package.loaded['weread.lib.personal_mark_task']={MAX_NATIVE_BYTES=4096,prepare_direct=function(_,_,_,file,entry,metadata,rows)
    assert(file==state.target_file and entry==target)
    local row=rows[1]
    return {metadata=metadata,format='web_xhtml',rows={{bookmarkId=row.bookmarkId,reference_hash=Contract.row_hash(row),
        bookmark=row.type==0 or nil,anchor={co=1},first_anchor={},last_anchor={},normalized_sha256=string.rep('d',64)}}}
end,verify=function(rows) return {rows[1].bookmarkId} end}
package.loaded['weread.lib.source_dom']={open_direct_prepared=function(_,book,chapter,_,options)
    assert(book=='41' and chapter=='3' and options.is_current())
    return {locate_span=function() return {pos0='target',text='quote'} end,
        locate_anchor=function() return {co=1,xpointer='target'} end}
end}
package.loaded['weread.lib.memory_worker']={new=function() return {start=function(_,fn,callback)
    jobs[#jobs+1]={fn=fn,callback=callback};return true end,cancel=function() end} end}
local Mark=require('weread.lib.my_mark_target');local Thought=require('weread.lib.my_thought_target')
local Bookmark=require('weread.lib.my_bookmark_target')
Mark.can_locate=function() return true end;Thought.can_locate=function() return true end;Bookmark.can_locate=function() return true end
local Navigation=require('weread.ui.my_mark_navigation')
require('weread.ui.cached_chapter_open').stamp=function() return stamp end
local checks=0
local function expect(value) checks=checks+1;assert(value,'check '..checks) end
local function fixture(kind,from_manager)
    local account=require('weread.lib.crypto').sha256_hex('weread-library:'..scope.vid):sub(1,20)
    tasks,jobs={},{};state={source_file='/direct/a.epub',target_file='/direct/b.epub',account=account,valid=true}
    local settings={get_book=function() return nil end,auth_scope_matches=function(_,v) return state.valid and v==scope end}
    local function new_host(file)
        local doc={file=file,page=1,isXPointerInDocument=function(_,xp) return xp=='target' end}
        local host={settings=settings,client={},library_db={accountKey=function() return state.account end},_reader_session_gen=0,
            isNetworkOnline=function() return true end,showInfo=function(_,value) state.message=value end,
            showBusy=function(self) self.busy_message={} end,closeBusy=function(self) self.busy_message=nil end,
            closeWeReadUI=function() end,ui={document=doc,view={view_mode='page'},
                rolling={onGotoXPointer=function(_,xp) state.moved=xp end}}}
        host._weread_opened_epub={document=doc,path=file,stamp=stamp}
        return host
    end
    local host=new_host(state.source_file);host._reader_session_gen=4
    local next_host=new_host(state.target_file)
    host.openFile=function(self,path,callback,_book,_current,options)
        local guard=options and options.dispatch_guard
        if guard and not guard(false) then return false end
        self:closeWeReadUI()
        if guard and not guard(true) then return false end
        state.opened=path;state.callback=callback
    end
    local owner={id='41',account=account,scope=scope,value={},thoughts=kind=='thought'}
    local row=kind=='thought' and {type=1,chapterUid=3,reviewId='thought',abstract='text',range='1-5'}
        or {type=kind=='bookmark' and 0 or 1,chapterUid=3,bookmarkId='bookmark',markText='text',range='1-5'}
    if from_manager then
        host.ui.document=nil
        row.source={book_id='41',chapter_uid='3',raw_sha256=target.source_sha256}
        host.isNetworkOnline=function() error('opening a local draft checked reachability') end
    end
    local function finish() local work=table.remove(jobs,1);assert(work);work.callback(work.fn()) end
    local function tick() local task=table.remove(tasks,1);assert(task);task() end
    local function start()
        return Navigation.start(host,owner,row,function() return state.valid end,from_manager and target.source_sha256 or nil,from_manager)
    end
    local function receive()
        host._reader_session_gen=from_manager and 4 or 5
        local reader=next_host.ui;reader.weread=next_host
        return state.callback(reader)
    end
    return host,next_host,start,finish,tick,receive
end
do
    local _,_,start,finish,tick,receive=fixture('bookmark',true)
    expect(start());finish();expect(state.opened==state.target_file and receive())
    tick();finish();finish();tick();expect(state.moved=='target')
end
do
    local _,_,start,finish=fixture('bookmark',true)
    state.bad_target=true;expect(start());finish();expect(not state.opened and state.message)
end
do
    local _,_,start,finish,_,receive=fixture('bookmark',true)
    expect(start());finish();state.account='b';expect(not receive() and not state.moved)
end
for _,kind in ipairs({'mark','thought','bookmark'}) do
    local _,_,start,finish,tick,receive=fixture(kind)
    expect(start());finish();finish();expect(state.opened==state.target_file and receive());tick();finish();finish();tick()
    if kind~='bookmark' then finish() end
    expect(state.moved=='target' and not receive())
end
do local _,_,start,finish=fixture('mark');state.bad_target=true;expect(start());finish();finish();expect(not state.opened and state.message) end
for _,draft in ipairs({false,true}) do
    local _,_,start,finish=fixture('mark',draft or nil);expect(start())
    if not draft then finish() end
    local job=table.remove(jobs,1);local result=job.fn()
    state.replaced=target;job.callback(result)
    expect(not state.opened and state.message and not state.moved)
end
do
    local host,_,start,finish=fixture('mark')
    host.closeWeReadUI=function() state.replaced=target end
    expect(start());finish();finish()
    expect(not state.opened and not state.moved and state.message=='Reading position or cache changed. Please try again.')
end
do local _,next_host,start,finish,tick,receive=fixture('mark');expect(start());finish();finish();expect(receive());next_host.ui.document.page=2;tick();expect(not state.moved and #jobs==0) end
do local _,_,start,finish,_,receive=fixture('mark');expect(start());finish();finish();state.account='b';expect(not receive() and not state.moved) end
do local _,_,start,finish,_,receive=fixture('mark');expect(start());finish();finish();state.valid=false;expect(not receive() and not state.moved) end
do
    local _,next_host,start,finish,_,receive=fixture('mark');expect(start());finish();finish();expect(receive())
    Navigation.cancel_incoming(next_host)
    expect(not next_host._native_direct_note_incoming and #tasks==0 and #jobs==0 and not state.moved)
end
do
    local _,next_host,start,finish,tick,receive=fixture('mark');expect(start());finish();finish();expect(receive());tick()
    expect(next_host._native_direct_note_incoming and #jobs==1)
    Navigation.cancel_incoming(next_host);finish()
    expect(not next_host._native_direct_note_incoming and #jobs==0 and not state.moved)
end
do
    local _,next_host,start,finish,_,receive=fixture('mark');expect(start());finish();finish();expect(receive())
    next_host.ui.document.page=2;Navigation.on_view_changed(next_host)
    expect(not next_host._native_direct_note_incoming and #tasks==0 and not state.moved)
end
do
    local _,next_host,start,finish,_,receive=fixture('mark');expect(start());finish();finish();expect(receive())
    local stale=next_host._native_direct_note_incoming.task;Navigation.cancel_incoming(next_host)
    local replacement={};next_host._native_direct_note_incoming=replacement;stale()
    expect(next_host._native_direct_note_incoming==replacement and not state.moved)
end
print('native_direct_cross_note_navigation_spec: '..checks..' checks passed')

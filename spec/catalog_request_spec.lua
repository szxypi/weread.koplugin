package.path='./?.lua;'..package.path
package.preload['ui/uimanager']=function() return {} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
package.preload['weread.lib.shelf_source']=function() return {web_access=function() return true end} end
local state
local chapters={{chapterUid='1',title='One',wordCount=20,tar='https://example.invalid/source'},
    {chapterUid='2',title='Two',wordCount=30,extra='retained'}}
package.preload['weread.lib.content']=function() return {
    ensure_reader_state=function() if state.reader_error then error(state.reader_error,0) end end,
    fetch_catalog=function() if state.catalog_error then error(state.catalog_error,0) end;return state.catalog end,
} end
package.loaded['weread.lib.book_reading_client']={wrap=function(client) return client end}
local renewal,request,renewals={},nil,0
function renewal.run(_,options,callback) renewals=renewals+1;request={guard=options.is_current,callback=callback};return true,request end
function renewal.cancel(_,value) if request==value then request=nil end end
function renewal.error_text() return 'renewal failed' end
package.loaded['weread.ui.web_renewal']=renewal
package.loaded['weread.lib.web_authorization']={capture=function() return {
    revision=string.rep(state.cookies.wr_skey=='renewed-synthetic' and 'a' or 'b',64),
    scope={vid='900000',epoch=state.epoch}} end}
local Catalog=require('weread.ui.catalog_request')
local function fixture(view,on_unavailable,on_cancel)
    request,renewals=nil,0
    state={epoch=1,valid=true,catalog=chapters,errors=0,callbacks=0,cancels=0,starts=0}
    state.cookies={wr_vid='900000',wr_skey='synthetic-only'}
    local host={client={},settings={get=function(_,key,default) if key=='cookies' then return state.cookies end;return default end,
        get_auth_scope=function() return {vid='900000',epoch=state.epoch} end,
        auth_scope_matches=function(_,scope) return state.epoch==scope.epoch end,
        flush=function() end},_chapter_list_view=view,
        isNetworkOnline=function() return true end,
        showInfo=function(_,text) state.errors=state.errors+1;state.message=text end,
        showBusy=function(self,_,cancel) self.busy_message={};state.cancel=cancel end,
        closeBusy=function(self) self.busy_message=nil end,
        _catalog_request_worker={start=function(_,task,done) state.starts=state.starts+1;state.worker={task=task,done=done};return true end,
            cancel=function() state.cancels=state.cancels+1 end}}
    local book={book_id='900001',title='Book',chapters={{chapterUid='9',title='Old'}}}
    local old=book.chapters
    local function done(result) state.callbacks=state.callbacks+1;state.result=result end
    local started,cancel=Catalog.start(host,book,done,{current=function() return state.valid end,chapter_view=view,
        on_unavailable=on_unavailable,on_cancel=on_cancel})
    assert(started)
    return host,book,old,cancel
end
local function run() local work=state.worker;work.done(work.task()) end
local function renewed()
    local current=assert(request);request=nil;state.cookies.wr_skey='renewed-synthetic'
    current.callback(true,{revision=string.rep('a',64)})
end
local host,book,old=fixture();run()
assert(state.callbacks==1 and state.result[1].tar==chapters[1].tar and state.result[2].extra=='retained'
    and book.chapters==old and not host.busy_message,'catalog data or existing book was altered before callback')
for _,stage in ipairs({'reader_error','catalog_error'}) do
    host,book,old=fixture();state[stage]='book_reading/web_expired';run()
    assert(renewals==1 and request and request.guard() and state.callbacks==0,'401 did not request one renewal')
    state[stage]=nil;renewed();run()
    assert(state.starts==2 and state.callbacks==1 and not host._catalog_request and book.chapters==old,
        'renewed catalog did not finish safely')
end
host=fixture();state.reader_error='book_reading/web_expired';run();renewed();run()
assert(renewals==1 and state.callbacks==0 and state.errors==1 and not host._catalog_request,
    'second 401 renewed again or delivered a stale catalog')
for _,reason in ipairs({'download_read/rate_limited','sensitive_http_unavailable'}) do
    book,old=select(2,fixture());state.reader_error=reason;run()
    assert(renewals==0 and state.callbacks==0 and state.errors==1 and book.chapters==old,
        'non-401 failure renewed or changed the existing catalog')
end
local unavailable
host,book,old=fixture(nil,function(message) unavailable=message;return true end)
state.reader_error='download_read/rate_limited';run()
assert(unavailable=='WeRead is limiting requests. Download stopped. Please try again later.' and state.errors==0
    and state.callbacks==0 and not host._catalog_request and not host.busy_message and book.chapters==old)
unavailable=nil
host=fixture(nil,function(message) unavailable=message;return true end)
state.reader_error='sensitive_http_unavailable';state.valid=false;run()
assert(not unavailable and state.errors==0 and state.callbacks==0 and not host._catalog_request,
    'a stale request offered local downloads on the wrong view')
local view={}
host=fixture(view);Catalog.cancel(host,{})
assert(host._catalog_request,'closing an unrelated chapter view cancelled the request')
Catalog.cancel(host,view)
assert(not host._catalog_request,'closing the owning chapter view did not cancel the request')
for _,change in ipairs({'cancel','page','account','view','closed','cookie','book'}) do
    view._catalog_closed=nil
    host,book=fixture(view);state.reader_error='book_reading/web_expired';run()
    local pending=assert(request)
    if change=='cancel' then state.cancel()
    elseif change=='page' then state.valid=false
    elseif change=='account' then state.epoch=2
    elseif change=='view' then host._chapter_list_view={}
    elseif change=='closed' then view._catalog_closed=true
    elseif change=='cookie' then state.cookies.wr_skey='foreign-synthetic'
    else book.book_id='900002' end
    pending.callback(true,{revision=string.rep('a',64)})
    assert(not host._catalog_request and state.callbacks==0,'stale request delivered a catalog: '..change)
end
host=fixture();local late=state.worker;Catalog.cancel(host);late.done(late.task())
assert(state.callbacks==0 and not host._catalog_request,'cancelled worker delivered a result')
local interrupted,notice
host,book,old=fixture(nil,function(message,disconnected) notice,interrupted=message,disconnected;return true end)
late=state.worker
Catalog.network_disconnected(host);Catalog.network_disconnected(host);late.done(late.task())
assert(interrupted and notice=='Connection interrupted while loading the chapter list.'
    and state.cancels==1 and state.errors==0 and state.callbacks==0 and not host.busy_message
    and not host._catalog_request and book.chapters==old,'disconnect accepted a late catalog or changed saved chapters')
host=fixture()
state.catalog_error='book_reading/web_expired';run()
local interrupted_renewal=assert(request)
Catalog.network_disconnected(host)
assert(not request and not interrupted_renewal.guard() and not host._catalog_request and not host.busy_message)
interrupted_renewal.callback(true,{revision=string.rep('a',64)})
assert(state.starts==1 and state.callbacks==0 and state.errors==1,'disconnected renewal resumed the catalog')
local cached_request={}
host._catalog_request=cached_request
Catalog.network_disconnected(host)
assert(host._catalog_request==cached_request,'disconnect stopped a local catalog read')
local cancelled=0
local function on_cancel() cancelled=cancelled+1 end
local _,cancel
host,book,_,cancel=fixture(nil,nil,on_cancel)
assert(Catalog.start(host,book,function() end,{on_cancel=on_cancel}))
assert(cancelled==1,'replacing a catalog did not notify its owner')
cancel()
assert(host._catalog_request and cancelled==1,'the stale handle cancelled a newer catalog')
run()
assert(cancelled==1,'success was treated as cancellation')
cancel=select(4,fixture(nil,nil,on_cancel))
state.reader_error='download_read/rate_limited';run();cancel()
assert(cancelled==1 and state.errors==1,'failure and cancellation were both delivered')
cancel=select(4,fixture(nil,nil,on_cancel))
late=state.worker;state.cancel();cancel();late.done(late.task())
assert(cancelled==2 and state.callbacks==0,'cancel was repeated or delivered a late result')
host=fixture();Catalog.cancel(host)
assert(Catalog.start(host,{book_id='900001'},function() error('private callback data') end,{current=function() return true end}))
run()
assert(state.errors==1 and not host._catalog_request and not state.message:find('private',1,true),
    'callback failure escaped or exposed details')
for _,invalid in ipairs({{{chapterUid='1'},{chapterUid='1'}},{{chapterUid='../1'}},{{chapterUid='1',tar=string.rep('x',8193)}}}) do
    book,old=select(2,fixture());state.catalog=invalid;run()
    assert(state.errors==1 and state.callbacks==0 and book.chapters==old,'invalid catalog replaced the cached chapters')
end
fixture();state.catalog={};run()
assert(state.callbacks==1 and #state.result==0,'empty catalog was rejected')

do
    local UI=require('ui/uimanager')
    UI.scheduleIn=function() end
    UI.unschedule=function() end
    local memory_worker=require('weread.lib.memory_worker')
    local content=require('weread.lib.content')
    local db_rows,file_rows,plan_rows
    local reads,frames,work={},{},nil
    content.load_catalog_cache=function(_,_,source)
        reads[#reads+1]='file'
        source.chapters=file_rows
        return file_rows
    end
    package.loaded['weread.ui.checkpoint_reading']={
        has_workspace=function() return plan_rows~=nil end,
        available=function() reads[#reads+1]='plan';return {['12']=true},plan_rows end,
    }
    memory_worker.new=function()
        work={cancel=function() end}
        function work.start_stream(worker,produce,receive,complete)
            function worker.deliver()
                produce(function(bytes)
                    local accepted=receive(bytes)
                    while type(accepted)=='function' do accepted=accepted() end
                    return accepted==true
                end)
                return function() complete(true) end
            end
            return true
        end
        return work
    end
    local scope,opened,saved_text,missing
    local function start()
        reads,frames,opened,saved_text,missing={},{},nil,nil,0
        book={book_id='900001'}
        host={client={
            json_encode=function(_,value) frames[#frames+1]=value;return tostring(#frames) end,
            json_decode=function(_,value) return frames[tonumber(value)] end,
        },settings={
            get_auth_scope=function() return scope end,
            auth_scope_matches=function(_,value) return value==scope end,
            get_book=function() return {book_id='900001'} end,
        },library_db={
            getChapters=function() reads[#reads+1]='db';return db_rows end,
            getProfileState=function() end,
            putChapters=function() error('browsing wrote the chapter database') end,
        }}
        assert(Catalog.start_saved(host,book,function() return true end,function(rows,_,saved)
            opened,saved_text=rows,saved
        end,function() missing=missing+1 end))
        assert(#reads==0 and not book.chapters and not opened,'catalog read ran before the worker')
        return work
    end
    db_rows={{chapterUid=37,title='Number'},{chapterId='9007199254740993',tar='https://example.invalid/legacy',extra='legacy'}}
    local stream=start()
    Catalog.network_disconnected(host)
    stream:deliver()()
    assert(#opened==2 and opened==book.chapters and opened[1].chapterUid==37
        and opened[2].chapterId=='9007199254740993' and opened[2].extra=='legacy' and not opened[2].title
        and not saved_text and table.concat(reads,',')=='db','legacy SQLite catalog changed or required login')
    db_rows={{chapterUid='37'},{chapterId=37}}
    file_rows={{chapterId='10',title='Saved file'}}
    stream=start();local finish=stream:deliver()
    assert(not opened and not book.chapters)
    finish()
    assert(book.chapters==opened and opened[1].chapterId=='10' and table.concat(reads,',')=='db,file')
    scope={vid='900000',epoch=1}
    db_rows,file_rows=nil,nil
    plan_rows={{chapterUid='12',title='Paused chapter'}}
    stream=start();stream:deliver()()
    assert(opened and saved_text['12'] and not book.chapters and table.concat(reads,',')=='db,file,plan')
    stream=start();finish=stream:deliver();scope={vid='900000',epoch=2};finish()
    assert(not opened and not book.chapters and missing==0,'changed account accepted a queued catalog')
    stream=start();finish=stream:deliver();Catalog.cancel(host);finish()
    assert(not opened and missing==0,'cancelled local catalog fell back or published results')
    plan_rows=nil
    stream=start();stream:deliver()()
    assert(not opened and missing==1,'empty local catalog did not fall back')
end
print('catalog_request_spec: background catalog and scoped renewal passed')

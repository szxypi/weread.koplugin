package.path='./?.lua;'..package.path
local displayed,tasks,workers=nil,{},{}
local now=0
local UI={}
function UI:show(widget) displayed=widget end
function UI:close(widget) if widget and widget.onCloseWidget then widget:onCloseWidget() end end
function UI:scheduleIn(delay,task)
    tasks[#tasks+1]={at=now+delay,run=task}
    table.sort(tasks,function(a,b) return a.at<b.at end)
end
function UI:nextTick(task) self:scheduleIn(0,task) end
function UI:unschedule(task) for i=#tasks,1,-1 do if tasks[i].run==task then table.remove(tasks,i) end end end
local function next_task()
    local task=assert(table.remove(tasks,1));now=task.at;task.run()
end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/time']=function() return {now=function() return now end,ms=function(value) return value/1000 end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_,value)
    function value:onShowKeyboard() end
    function value:getInputText() return self.input end
    return value
end} end
package.preload['ffi/util']=function() return {template=function(value,...)
    local args={...};return (value:gsub('%%(%d+)',function(i) return tostring(args[tonumber(i)]) end))
end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
local page=1
package.preload['weread.lib.source_context']=function() return {location=function() return {page=page} end,
    same_location=function(a,b) return a and b and a.page==b.page end} end
package.preload['weread.lib.source_dom']=function() return {normalize=function(value) return value and value:gsub('%s','') end} end
package.preload['weread.lib.unicode_search']=function() return {available=function() return false end} end
local one={book_id='42',chapter_uid='1',book_version=1,source_sha256='a',title='First',key='a'}
local copy={book_id='42',chapter_uid='1',book_version=1,source_sha256='a',title='First',key='b'}
local two={book_id='42',chapter_uid='2',book_version=1,source_sha256='b',title='Second',key='c'}
local old={book_id='42',chapter_uid='3',book_version=0,source_sha256='c',title='Old',key='d'}
local rows={one,copy,two,old}
package.preload['weread.lib.native_direct_cache']=function() return {MAX_ENTRIES=2000,
    valid_entry=function(e,id,account) return type(e)=='table' and e.book_id==id and account=='123' end,
    list=function(_,_,_,current) assert(current());return rows end} end
local scans,match_counts,seconds_per_scan={},{b=1,c=1},0
local damaged_key
local render_sha256=string.rep('a',64)
package.preload['weread.lib.native_direct_search']=function() return {MAX_HITS=30,MAX_EXAMINED=100,
    valid_render_digest=function(value) return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$') end,
    scan=function(_,_,entry,_,from,_,current,options)
        assert(current());scans[#scans+1]=entry.key;now=now+seconds_per_scan
        if entry==one or entry.key==damaged_key then return {error='damaged'} end
        local digest=entry.render_sha256 or render_sha256
        if from>1 and options.render_sha256~=digest then return {error='changed'} end
        local hits,total={},match_counts[entry.key]
        local last=math.min(total,from+options.max_hits-1)
        for byte=from,last do
            hits[#hits+1]={chapter_uid=entry.chapter_uid,byte=byte,file_id=string.rep('a',64),
                context='match '..entry.key,anchor={co=byte}}
        end
        return {complete=last==total,next_byte=last<total and last+1 or nil,unresolved=0,hits=hits,
            render_sha256=(#hits>0 or last<total or from>1) and digest or nil}
    end} end
local navigated,open_cancels
package.preload['weread.ui.native_direct_search_open']=function() return {
    start=function(_,entry,hit,keyword,ignore,callbacks)
        navigated={entry=entry,hit=hit,keyword=keyword,ignore=ignore,callbacks=callbacks};return true
    end,
    cancel=function() open_cancels=(open_cancels or 0)+1 end,
} end
package.preload['weread.lib.memory_worker']=function() return {new=function(_,options)
    local worker={starts=0,fast_start=options.fast_start};workers[#workers+1]=worker
    function worker:start(task,callback) self.task,self.callback=task,callback;self.starts=self.starts+1;return true end
    function worker:cancel() self.cancelled=true end
    function worker:complete() local task,callback=self.task,self.callback;self.task=nil;callback(task()) end
    return worker
end} end
local Search=require('weread.ui.native_direct_search')
local scope={vid='123'};local account='owner'
local host={ui={document={file='/chapter'},view={view_mode='page'}},_reader_session_gen=1,client={},
    settings={get_auth_scope=function() return scope end,auth_scope_matches=function(_,value) return value==scope end},
    library_db={accountKey=function() return account end}}
function host:cancelBookSearch() Search.cancel(self) end
function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
function host:closeBusy() self.busy_message=nil end
function host:showInfo(text) self.message=text end
function host:showList(_,items,_empty,options)
    local menu={item_table=items,redraws=0,page=1,left_icon=options.left_icon}
    function menu.switchItemTable(widget,_,new) widget.item_table=new;widget.page=1;widget.redraws=widget.redraws+1 end
    function menu.onGotoPage(widget,target) widget.page=target end
    return menu
end
local function start()
    assert(Search.open(host,one));local input=assert(displayed);input.input='needle';input.buttons[1][2].callback()
    return assert(host._native_direct_search)
end
local function finish(worker)
    while worker.task or #tasks>0 do
        if worker.task then worker:complete() else next_task() end
    end
end
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
expect(Search.open(host,one,'prefilled') and displayed.input=='prefilled','downloaded fallback lost search text')
Search.cancel(host)
expect(not Search.open(host,one,'bad\nquery'),'downloaded fallback accepted a control character')
local owner=start();local worker=workers[#workers];finish(worker)
expect(owner.finished and owner.checked==2 and owner.unavailable==0 and #owner.value==2,'search missed available chapters')
expect(table.concat(scans,',')=='a,b,c','failed copy or old version was searched incorrectly')
expect(owner.menu.redraws==2 and #tasks==0 and worker.starts==3,'copy fallback did not share the following worker or repainted')
local result
for _,item in ipairs(owner.menu.item_table) do if item.text=='Second · match c' then result=item end end
expect(result~=nil,'second chapter result missing');result.callback()
expect(navigated and navigated.entry==two and navigated.keyword=='needle' and navigated.ignore==false
    and navigated.hit.render_sha256==render_sha256
    and host._native_direct_search==owner and navigated.callbacks.is_current(),'locating closed the result list')
local attempt=navigated
result.callback()
expect(navigated==attempt,'a second tap started another navigation')
attempt.callbacks.on_finish()
expect(host._native_direct_search==owner and owner.menu.item_table[4]==result and not owner.navigation,
    'failed navigation redrew or discarded the result list')
result.callback()
navigated.callbacks.on_commit()
navigated.callbacks.on_finish()
expect(not host._native_direct_search and not open_cancels,'successful navigation did not release the result list')
owner=start();finish(workers[#workers])
owner.menu.item_table[4].callback()
UI:close(owner.menu)
expect(open_cancels==1 and not host._native_direct_search and not navigated.callbacks.is_current(),
    'closing results left their pending navigation active')
do
    local original=start();finish(workers[#workers])
    local menu,items=original.menu,original.menu.item_table
    menu:onGotoPage(2);menu.itemnumber=3
    menu:onLeftButtonTap()
    local prompt=assert(original.input)
    expect(menu.left_icon=='appbar.search' and prompt.input=='needle' and prompt.buttons[1][2].is_enter_default,
        'E-Ink search did not offer an editor with the current keyword and case mode')
    UI:close(prompt)
    expect(host._native_direct_search==original and menu.item_table==items and menu.page==2 and menu.itemnumber==3,
        'closing the E-Ink editor lost the result page')
    menu:onLeftButtonTap()
    prompt=assert(original.input);prompt.input='Second query';prompt.buttons[2][1].callback()
    local candidate,pending_worker=assert(host._native_direct_search),workers[#workers]
    host.busy_message.cancel();pending_worker:complete()
    expect(host._native_direct_search==original and not candidate.job and menu.item_table==items
        and menu.page==2 and menu.itemnumber==3,'cancelled E-Ink refinement replaced the results')
    menu:onLeftButtonTap()
    prompt=assert(original.input);prompt.input='Second query';prompt.buttons[2][1].callback()
    local completed=assert(host._native_direct_search)
    finish(workers[#workers])
    expect(completed.finished and completed.menu==menu and menu.item_table~=items and menu.page==1 and not menu.itemnumber
        and completed.keyword=='Second query' and completed.ignore_case,'E-Ink refinement did not publish the new query')
    Search.cancel(host)
end
seconds_per_scan=.36
owner=start();worker=workers[#workers]
worker:complete();next_task();worker:complete();next_task();worker:complete();next_task()
expect(owner.menu.redraws==1 and owner.checked==1 and #owner.value==1 and #tasks==0,
    'worker ran past the time limit or repainted the waiting list')
local pending_task,pending_callback=worker.task,worker.callback
host.busy_message.cancel()
worker.task=nil;pending_callback(pending_task())
expect(not owner.finished and not owner.job and owner.menu.redraws==2 and #tasks==0
    and owner.menu.item_table[1].text=='Continue searching downloaded chapters'
    and owner.menu.item_table[2].text:find('1 of 2',1,true)
    and owner.menu.item_table[4].text=='First · match b','cancel did not show only the committed results immediately')
owner.menu.item_table[1].callback();finish(worker)
expect(owner.finished and owner.menu.redraws==3 and #tasks==0 and owner.value[2].entry==two,
    'resumed search did not show all results once')
seconds_per_scan=0
local previous_limit=Search.MAX_RESULTS;Search.MAX_RESULTS=1
local function action(text)
    for _,item in ipairs(owner.menu.item_table) do if item.text==text then return item.callback end end
end
local function next_batch()
    assert(action('Search next batch (keeps only the previous batch)'))()
end
owner=start();finish(workers[#workers])
expect(owner.limit and not owner.job and owner.menu.redraws==2 and #tasks==0
    and owner.menu.item_table[5].text=='First · match b','result limit did not flush immediately')
local first_batch=owner.value
next_batch();host.busy_message.cancel()
expect(owner.next_batch and owner.value==first_batch and owner.batch==1 and not owner.job,
    'cancelling the next-batch scan removed the visible results')
assert(action('Continue searching downloaded chapters'))();finish(workers[#workers])
expect(owner.finished and not owner.limit and owner.batch==2 and owner.previous==first_batch
    and #owner.value==1 and owner.value[1].entry==two,'exact last batch required an empty follow-up')
assert(action('Show previous result batch'))()
expect(owner.show_previous and not action('Continue searching downloaded chapters'),'previous batch could resume scanning')
Search.cancel(host)
Search.MAX_RESULTS=2;match_counts={b=2,c=0}
owner=start();finish(workers[#workers]);first_batch=owner.value
next_batch();finish(workers[#workers])
expect(owner.finished and not owner.limit and owner.batch==1 and owner.value==first_batch and not owner.previous,
    'a later chapter without matches replaced the current batch')
Search.cancel(host)
Search.MAX_RESULTS=3;match_counts={b=2,c=5}
owner=start();finish(workers[#workers])
expect(#owner.value==3 and owner.value[3].entry==two and owner.value[3].hit.byte==1,'first batch exceeded its remaining capacity')
next_batch();finish(workers[#workers])
expect(#owner.value==3 and owner.value[1].hit.byte==2 and owner.value[3].hit.byte==4,'continuation omitted or repeated matches')
next_batch();finish(workers[#workers])
expect(owner.finished and not owner.limit and #owner.value==1 and owner.value[1].hit.byte==5,
    'partial last batch lost its final result')
Search.cancel(host)
local original_rows=rows
local function sibling(key,text_digest)
    return {book_id=copy.book_id,chapter_uid=copy.chapter_uid,book_version=copy.book_version,
        source_sha256=copy.source_sha256,title=copy.title,key=key,text_digest=text_digest}
end
copy.text_digest=render_sha256
local different_text=sibling('d','changed')
local different_wrapper=sibling('e',render_sha256);different_wrapper.render_sha256=string.rep('b',64)
local identical=sibling('f',render_sha256)
Search.MAX_RESULTS=2;match_counts={b=4,d=4,e=4,f=4,c=0}
rows={copy,different_text,different_wrapper,identical,two}
scans={};owner=start();finish(workers[#workers]);first_batch=owner.value
expect(owner.limit and owner.from==3 and owner.render_sha256==render_sha256,'first batch did not pin its byte cursor')
damaged_key='b';next_batch();finish(workers[#workers]);damaged_key=nil
expect(owner.limit and owner.unavailable==0 and owner.previous==first_batch and #owner.value==2
    and owner.value[1].entry==identical and owner.value[1].hit.byte==3 and owner.value[2].hit.byte==4
    and table.concat(scans,',')=='b,b,e,f','a damaged partial scan lost matches or resumed against different text')
next_batch();finish(workers[#workers])
expect(owner.finished and owner.checked==2 and not owner.render_sha256 and scans[#scans]=='c',
    'continuation proof was carried over into the next chapter')
Search.cancel(host)
rows={copy,different_text,different_wrapper,two}
owner=start();finish(workers[#workers]);first_batch=owner.value
damaged_key='b';next_batch();finish(workers[#workers]);damaged_key=nil
expect(owner.finished and owner.unavailable==1 and owner.checked==1 and owner.value==first_batch and not owner.previous,
    'an incompatible copy replaced the existing results or stopped the remaining chapters')
copy.text_digest=nil;rows=original_rows
Search.MAX_RESULTS=previous_limit
Search.cancel(host)
local normal_rows=rows;rows={};match_counts={};scans={}
local expected_order={}
for index=1,33 do
    local uid=tostring(index)
    rows[index]={book_id='42',chapter_uid=uid,book_version=1,source_sha256=uid,title=uid,key=uid}
    match_counts[uid]=1;expected_order[index]=uid
end
local complete_order=table.concat(expected_order,',')
owner=start();worker=workers[#workers];worker:complete();next_task();worker:complete()
expect(owner.checked==16 and owner.menu.redraws==1 and worker.starts==2 and worker.fast_start,
    'short chapter scans did not share one promptly polled worker')
finish(worker)
expect(owner.finished and #owner.value==33 and worker.starts==4 and table.concat(scans,',')==complete_order,
    'batched workers lost, duplicated, or reordered chapters')
Search.cancel(host)
scans={};damaged_key='3';owner=start();finish(workers[#workers]);damaged_key=nil
expect(owner.finished and owner.checked==32 and owner.unavailable==1 and #owner.value==32
    and owner.value[2].entry.chapter_uid=='2' and owner.value[3].entry.chapter_uid=='4'
    and table.concat(scans,',')==complete_order,'a damaged chapter lost a valid prefix or skipped the following chapter')
Search.cancel(host)
scans={};owner=start();worker=workers[#workers];worker:complete();next_task()
local bad_callback=worker.callback;worker.task=nil;bad_callback(nil);next_task();worker:complete()
expect(owner.checked==1 and #owner.value==1 and scans[1]=='1' and #scans==1,
    'failed batch transport did not retry the same chapter in a single scan')
finish(worker)
expect(owner.finished and #owner.value==33 and table.concat(scans,',')==complete_order,
    'single scan recovery lost or repeated a chapter')
rows=normal_rows;match_counts={b=1,c=1}
Search.cancel(host)
local digest=string.rep('1',64)
local foreign=string.rep('2',64)
one.source_catalog_sha256=digest;copy.source_catalog_sha256=digest;two.source_catalog_sha256=digest
local conflicting={book_id='42',chapter_uid='4',book_version=1,title='Conflict',source_sha256='c',key='d',
    source_catalog_sha256=digest,catalog_sha256=foreign}
local different={book_id='42',chapter_uid='5',book_version=1,title='Different catalog',source_sha256='d',key='e',
    source_catalog_sha256=foreign}
local unknown={book_id='42',chapter_uid='6',book_version=1,title='Unconfirmed catalog',source_sha256='e',key='f'}
rows={copy,one,two,conflicting,different,unknown}
for _,with_reference in ipairs({true,false}) do
    one.catalog_sha256=with_reference and digest or nil
    scans={};owner=start();finish(workers[#workers])
    expect(owner.finished and owner.checked==2 and owner.unavailable==0 and #owner.value==2
        and owner.value[2].entry==two and table.concat(scans,',')=='a,b,c',
        'catalog recovery excluded a matching copy, scanned another edition, or skipped the open copy')
    Search.cancel(host)
end
one.source_catalog_sha256=nil;copy.source_catalog_sha256=nil;two.source_catalog_sha256=nil;rows=normal_rows
local Catalog=require('weread.lib.native_direct_catalog_store')
local read_saved_catalog=Catalog.read_saved_catalog
local snapshot={schema=3,book_id='42',version=1,digest=digest,chapters={{uid='2'},{uid='9'},{uid='1'},{uid='8'}}}
Catalog.read_saved_catalog=function(library,settings,client,captured,entry,current)
    assert(library==host.library_db and settings==host.settings and client==host.client
        and captured==scope and entry==one and current())
    return snapshot
end
one.source_catalog_sha256=digest;copy.source_catalog_sha256=digest;two.source_catalog_sha256=digest
local alternate=sibling('e','alternate');alternate.source_catalog_sha256=digest;alternate.source_sha256='different'
local damaged={book_id='42',chapter_uid='9',book_version=1,title='Damaged',source_sha256='d',key='g',
    source_catalog_sha256=digest}
rows={copy,one,alternate,damaged,two,different}
match_counts.e=1;scans={};damaged_key='g';owner=start();finish(workers[#workers]);damaged_key=nil
local function has_item(label)
    for _,item in ipairs(owner.menu.item_table) do if item.text==label then return true end end
end
expect(owner.finished and owner.checked==3 and owner.unavailable==1 and #owner.value==3
    and table.concat(scans,',')=='c,g,a,b,e','verified catalog order lost a saved copy or included another edition')
expect(owner.coverage.total==4 and owner.coverage.indexed==3
    and has_item('Indexed downloads cover 3 of 4 chapters in the saved catalog, with 1 still unindexed.')
    and has_item('E-Ink downloads: 3 of 4 sources checked; 1 unavailable.')
    and not has_item('Chapter list unavailable; only indexed downloads were searched.'),
    'catalog coverage confused distinct text sources, damaged files and missing indexes')
Search.cancel(host)
snapshot=nil;scans={};damaged_key='g';owner=start();finish(workers[#workers]);damaged_key=nil
expect(owner.finished and owner.checked==3 and #owner.value==3
    and table.concat(scans,',')=='a,b,e,g,c' and not owner.coverage
    and has_item('Chapter list unavailable; only indexed downloads were searched.'),
    'invalid catalog changed search order or prevented fallback to indexed downloads')
Search.cancel(host)
Catalog.read_saved_catalog=read_saved_catalog
one.source_catalog_sha256=nil;copy.source_catalog_sha256=nil;two.source_catalog_sha256=nil;rows=normal_rows
owner=start();worker=workers[#workers];local callback,old_result=worker.callback,worker.task();account='other';callback(old_result)
expect(not host._native_direct_search and not owner.menu,'old account produced results');account='owner'
owner=start();local menu=owner.menu;workers[#workers]:complete();page=2;Search.on_view_changed(host)
expect(not host._native_direct_search and worker~=workers[#workers] and workers[#workers].cancelled
    and menu.redraws==1 and #tasks==0,'page change did not stop the search and its scheduled continuation')
page=1;tasks={};print(('native_direct_search_ui_spec: %d checks'):format(checks))

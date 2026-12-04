package.path='./?.lua;'..package.path
local scheduled,worker,changed_file={},nil,false
local UI={}
function UI:scheduleIn(_,task) scheduled[#scheduled+1]=task end
function UI:unschedule(task) for i=#scheduled,1,-1 do if scheduled[i]==task then table.remove(scheduled,i) end end end
package.preload['ui/uimanager']=function() return UI end
package.preload['weread.lib.plugin_util']=function() return {tr=function(x) return x end} end
local page=1
package.preload['weread.lib.source_context']=function() return {location=function() return {page=page} end,
    same_location=function(a,b) return a and b and a.page==b.page end} end
local file_id=string.rep('f',64)
local entry={book_id='42',chapter_uid='37',book_version=1,copy=0}
local alternate={book_id='42',chapter_uid='37',book_version=1,copy=1}
local hit={chapter_uid='37',file_id=file_id,byte=4,anchor={co=2,text='long enough anchor',point_offset=1,
    point_unit='unicode_scalars',basis='filtered_xhtml_utf16'}}
local path='/tmp/native-reader-v1/target.epub'
local verified_copy={path=path,file_id=file_id,open_snapshot={archive='verified'}}
local verified_alternate={path='/tmp/native-reader-v1/alternate.epub',file_id=file_id,open_snapshot={archive='verified'}}
package.preload['weread.ui.cached_chapter_open']=function() return {
    active_file_stamp=function(host,file,expected)
        if host.ui.document.file==file and (not expected or expected==host.active_archive) then return host.active_archive end
    end,
} end
local available_alternate
local function selected_file(chapter)
    return chapter==entry and verified_copy or chapter==alternate and verified_alternate
end
local same_file=true
local match_reads,digest_reads=0,0
local digest_current=true
package.preload['weread.lib.native_direct_cache']=function() return {
    valid_entry=function(e,id,account) return (e==entry or e==alternate) and id=='42' and account=='123' end,
    open_current=function(_,account,chapter,proof)
        return account=='123' and proof==selected_file(chapter) and same_file
    end,
    recheck_search=function(_,account,chapter,proof,current)
        assert(account=='123' and proof==selected_file(chapter) and current())
        digest_reads=digest_reads+1
        return digest_current
    end,
} end
package.preload['weread.lib.native_direct_search']=function() return {
    same_hit_copy=function(_,candidate) return candidate==entry or candidate==alternate end,
    resolve_hit=function(_,_,e,keyword,selected,ignore,current,same_copy)
        assert(selected_file(e) and keyword=='needle' and selected==hit and not ignore and current())
        if e==alternate then assert(same_copy,'the new reader can change copies again') end
        match_reads=match_reads+1
        if changed_file then return end
        local target=available_alternate and not same_copy and alternate or e
        return {hit=hit,file=selected_file(target),entry=target}
    end,
} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function() return {
    book_id='42',book_version=1,file_id=file_id} end} end
package.preload['weread.lib.source_dom']=function() return {open_direct_prepared=function(_,_,_,_,options)
    assert(options.is_current());return {locate_anchor=function() return {co=2,book_id='42',chapter_uid='37',file_id=file_id,
        render_path='OEBPS/text/chapter.xhtml',xpointer='/target'} end}
end} end
local moved=0
package.preload['weread.lib.reader_position']=function() return {goto_xpointer=function(_,xp) assert(xp=='/target');moved=moved+1;return true end,
    snapshot=function() return {} end,contains_anchor=function() return true end} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    worker={}
    function worker:start(task,callback) self.task,self.callback=task,callback;return true end
    function worker:cancel() self.cancelled=true end
    function worker:complete() local task,callback=self.task,self.callback;self.task=nil;callback(task()) end
    return worker
end} end
local Search=require('weread.ui.native_direct_search_open')
local scope={vid='123'};local account='owner'
package.preload['weread.ui.native_home_resume']=function() return {for_verified_open=function(target,verified,auth,callback,archive)
    assert(target==selected_file(verified.copy==0 and entry or alternate).path and verified~=entry and verified~=alternate
        and verified.book_id==entry.book_id and verified.chapter_uid==entry.chapter_uid
        and verified.file_id==file_id and entry.file_id==nil and auth==scope and archive=='verified')
    return callback
end} end
local function fixture(file)
    local host={ui={document={file=file},view={view_mode='page'}},client={},_reader_session_gen=2,active_archive='verified',
        settings={get_auth_scope=function() return scope end,auth_scope_matches=function(_,s) return s==scope end},
        library_db={accountKey=function() return account end}}
    function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
    function host:closeBusy() self.busy_message=nil end
    function host:showInfo(message) self.message=message end
    function host:openFile(next_file,callback,_book,_current,options)
        assert(options.keep_book_search)
        if not options.dispatch_guard(false) then return false end
        self.discovery_epoch=(self.discovery_epoch or 0)+1
        if self.while_closing then self:while_closing() end
        if not options.dispatch_guard(true) then return false end
        self.opened=next_file;self.callback=callback;self._reader_session_gen=3
    end
    return host
end
local function tick() local task=table.remove(scheduled,1);if task then task() end end
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local host=fixture(path);expect(Search.start(host,entry,hit,'needle',false),'same chapter did not start')
worker:complete();tick();worker:complete()
expect(moved==1 and not host._native_direct_search_open,'same-chapter target was not verified and opened')
expect(match_reads==1 and digest_reads==1,'same-chapter navigation repeated the text match or skipped the final digest')
local committed,finished=0,0
local callbacks={is_current=function() return true end,
    on_commit=function() committed=committed+1 end,on_finish=function() finished=finished+1 end}
host=fixture(path);changed_file=true;Search.start(host,entry,hit,'needle',false,callbacks);worker:complete()
expect(moved==1 and host.message and not host._native_direct_search_open and committed==0 and finished==1,
    'changed file moved the reader or discarded results');changed_file=false
host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks);host.busy_message.cancel()
expect(moved==1 and not host.message and not host._native_direct_search_open and committed==0 and finished==2,
    'cancelling the check moved the reader or discarded results')
host=fixture(path);Search.start(host,entry,hit,'needle',false);page=2;Search.on_view_changed(host)
expect(not host._native_direct_search_open and worker.cancelled,'page change left navigation active');page=1
host=fixture('/tmp/native-reader-v1/other.epub');Search.start(host,entry,hit,'needle',false,callbacks)
local receipt=worker.task()
same_file=false;worker.callback(receipt);same_file=true
expect(not host.opened and host.message and committed==0 and finished==3,
    'replacing a verified cross-chapter file opened it and discarded the results')
host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks);worker:complete();tick()
receipt=worker.task()
same_file=false;worker.callback(receipt);same_file=true
expect(moved==1 and host.message and committed==0 and finished==4,
    'replacing a file after the final digest still moved the reader')
host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks);worker:complete();tick()
digest_current=false;worker:complete();digest_current=true
expect(moved==1 and host.message and committed==0 and finished==5,
    'a file whose contents changed after text matching was accepted')
host=fixture('/tmp/native-reader-v1/other.epub');Search.start(host,entry,hit,'needle',false);worker:complete()
expect(host.opened==path and type(host.callback)=='function','cross-chapter handoff not prepared')
local next_host=fixture(path);local next_reader=next_host.ui;next_reader.weread=next_host
expect(host.callback(next_reader) and not host.callback(next_reader),'handoff was not one-use')
account='other';tick();expect(not next_host._native_direct_search_open and moved==1,'new account resumed old search');account='owner'
host=fixture('/tmp/native-reader-v1/other.epub');Search.start(host,entry,hit,'needle',false);worker:complete()
next_host=fixture(path);next_reader=next_host.ui;next_reader.weread=next_host;assert(host.callback(next_reader));tick()
assert(next_host._native_direct_search_open);worker:complete();tick();worker:complete()
expect(moved==2 and not next_host._native_direct_search_open,'cross-chapter result did not complete')
available_alternate=true
host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks);receipt=worker.task()
same_file=false;worker.callback(receipt);same_file=true
expect(not host.opened and host.message and committed==0,'a stale alternate receipt discarded the original results')
host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks);worker:complete()
expect(host.opened==verified_alternate.path and committed==1 and entry.copy==0,'the verified substitute was not handed off')
next_host=fixture(verified_alternate.path);next_reader=next_host.ui;next_reader.weread=next_host
assert(host.callback(next_reader));tick();worker:complete();tick();worker:complete()
expect(moved==3 and not next_host._native_direct_search_open,'the substitute was not verified in the new reader')
available_alternate=false
for _,stage in ipairs({'before_match','after_digest'}) do
    host=fixture(path);Search.start(host,entry,hit,'needle',false,callbacks)
    if stage=='after_digest' then worker:complete();tick() end
    local result=worker.task()
    host.active_archive=nil
    local finished_before=finished
    worker.callback(result)
    expect(moved==3 and not host.opened and not host._native_direct_search_open and host.message
        and committed==1 and finished==finished_before+1,
        'a verified same-path replacement discarded the results at '..stage)
end
for _,change in ipairs({'target','source','account','suspend'}) do
    host=fixture('/tmp/native-reader-v1/other.epub')
    function host:while_closing()
        if change=='target' then same_file=false
        elseif change=='source' then self.active_archive=nil
        elseif change=='account' then account='other'
        else self._weread_suspended=true end
    end
    local finished_before=finished
    assert(Search.start(host,entry,hit,'needle',false,callbacks));worker:complete()
    expect(not host.opened and not host._native_direct_search_open and committed==1 and finished==finished_before+1,
        'late change to '..change..' consumed the search results or opened a different reader')
    same_file=true;account='owner'
end
host=fixture('/tmp/native-reader-v1/other.epub')
assert(Search.start(host,entry,hit,'needle',false,{
    is_current=callbacks.is_current,on_finish=callbacks.on_finish,on_commit=function() same_file=false end,
}));worker:complete()
expect(not host.opened and host.message and not host._native_direct_search_open,
    'closing the search widget opened a different file')
same_file=true
host=fixture('/tmp/native-reader-v1/other.epub')
assert(Search.start(host,entry,hit,'needle',false));worker:complete()
next_host=fixture(path);next_host.active_archive='replacement'
next_reader=next_host.ui;next_reader.weread=next_host
expect(not host.callback(next_reader) and not next_host._native_direct_search_incoming,
    'cross-chapter handoff accepted a new reader with a different archive')
print(('native_direct_search_open_spec: %d checks'):format(checks))

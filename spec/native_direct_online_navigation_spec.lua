package.path='./?.lua;'..package.path
local UI={shown=nil,tasks={}}
function UI:show(widget) self.shown=widget end
function UI:close(widget) if widget and widget.onCloseWidget then widget:onCloseWidget() end end
function UI:scheduleIn(_,task) self.tasks[#self.tasks+1]=task end
function UI:unschedule(task) for i=#self.tasks,1,-1 do if self.tasks[i]==task then table.remove(self.tasks,i) end end end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,value) return value end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
local page=1;local account='owner';local valid=true;local workers={};local result,reason,allow_seen,saved_seen,standard_fallback
local file_current=true
local credentials=true
local scope={vid='7',epoch=1};local native={scope=scope,credentials={vid='7'}};local web={web={cookies={wr_vid='7'}}}
local entry={book_id='41',chapter_uid='2',book_version=3,file_id=string.rep('a',64)}
local target={book_id='41',chapter_uid='3',book_version=3,file_id=string.rep('b',64)}
local anchor={co=9,text='long unique anchor text',point_offset=4,point_unit='unicode_scalars',basis='filtered_xhtml_utf16'}
local hit={chapter_uid='3',start=5,finish=11,text='needle',source_verified=false}
local proof={path='/native/target',file_id=target.file_id,open_snapshot={archive='target-stamp'}}
local verified={path=proof.path,entry=target,file=proof,anchor=anchor,local_only=true}
package.preload['weread.lib.native_direct_cache']=function() return {
    valid_entry=function(e,id,vid) return type(e)=='table' and e.book_id==id and vid=='7' end,
    open_current=function(_,vid,e,file) return vid=='7' and e==target and file==proof and file_current end,
} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    active_file_stamp=function(host,path,expected)
        if host.ui.document.file~=path then return end
        local stamp=host.active_stamp or (path==proof.path and proof.open_snapshot.archive or 'source-stamp')
        if not expected or stamp==expected then return stamp end
    end,
} end
package.preload['weread.ui.native_home_resume']=function() return {for_verified_open=function(path,pinned,auth,callback,archive)
    assert(path==proof.path and pinned==target and auth==scope and archive==proof.open_snapshot.archive)
    return callback
end} end
package.preload['weread.lib.native_direct_path']=function() return {contains=function(_,p) return p=='/native/target' end} end
package.preload['weread.lib.native_direct_online_search_target']=function() return {
    is_outage=function(why) return why=='transport' or why=='rate_limited' end,
    resolve=function(_,_,_,_,_,_,_,current,allow)
        assert(current() and credentials);allow_seen,saved_seen=allow,false;return result,reason
    end,
    resolve_saved=function(_,_,_,_,selected)
        assert(selected==scope and valid);allow_seen,saved_seen=false,true;return result,reason
    end,
} end
package.preload['weread.lib.native_read_access']=function() return {capture=function() assert(credentials);return native end,
    matches=function(_,n) return valid and credentials and n==native end} end
package.preload['weread.lib.source_currentness']=function() return {capture=function() assert(credentials);return web end,
    matches=function(_,w) return valid and credentials and w==web end} end
package.preload['weread.lib.source_context']=function() return {location=function() return {page=page} end,
    same_location=function(a,b) return a and b and a.page==b.page end} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(doc) return doc.identity or {} end} end
package.preload['weread.lib.source_dom']=function() return {open_direct_prepared=function()
    return {locate_anchor=function(_,value)
        assert(value==anchor)
        return {co=anchor.co,book_id='41',chapter_uid='3',file_id=target.file_id,
            render_path='OEBPS/text/chapter.xhtml',xpointer='/test/anchor'}
    end}
end} end
package.preload['weread.lib.reader_position']=function() return {
    goto_xpointer=function(reader,pointer) reader.point=pointer;return true end,
    snapshot=function() return {} end,contains_anchor=function() return true end,
} end
package.preload['weread.lib.protocol']=function() return {utf8_substr=function(s) return s end} end
package.preload['weread.ui.my_mark_navigation']=function() return {cancel=function(host,owner)
    local job=owner.navigation;owner.navigation=nil
    if job then if job.worker then job.worker:cancel() end;if job.confirm then UI:close(job.confirm) end
        if job.busy and host.busy_message==job.busy then host:closeBusy() end end
end,start=function(host,owner,_,current,_,_,saved)
    assert(current(host,owner) and saved);standard_fallback=true;owner.navigation=nil;return true
end} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    local w={};workers[#workers+1]=w
    function w:start(task,callback) self.task,self.callback=task,callback;return true end
    function w:cancel() self.cancelled=true end
    function w:complete() local task,callback=self.task,self.callback;self.task=nil;callback(task()) end
    return w
end} end
local Nav=require('weread.ui.native_direct_online_navigation')
local function fixture()
    page=1;account='owner';valid=true;credentials=true;result=nil;reason=nil;allow_seen=nil;saved_seen=nil;standard_fallback=nil
    UI.tasks={};UI.shown=nil
    local doc={file='/native/source'};local host={ui={document=doc,view={view_mode='page'}},client={},_reader_session_gen=1,
        settings={auth_scope_matches=function(_,s) return valid and s==scope end,get_book=function() return {title='Book'} end},
        library_db={accountKey=function() return account end}}
    function host:showInfo(value) self.message=value end
    function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
    function host:closeBusy() self.busy_message=nil end
    local owner={id='41',scope=scope,account='owner',native_entry=entry,session=1,menu={page=1,item_table={}}}
    function host:openFile(path,callback,_book,_current,options)
        assert(options.keep_book_search and options.dispatch_guard)
        if not options.dispatch_guard(false) then return false end
        self.discovery_epoch=(self.discovery_epoch or 0)+1
        if self.while_closing then self:while_closing() end
        if not options.dispatch_guard(true) then return false end
        self.opened=path;self.callback=callback;self._reader_session_gen=2
    end
    function host:cancelBookSearch()
        require('weread.ui.my_mark_navigation').cancel(self,owner)
        self.cancelled_search=true
    end
    local function is_current() return valid end
    return host,owner,is_current
end
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local host,owner,current=fixture();expect(Nav.start(host,owner,hit,current),'navigation did not start')
reason='not_saved';workers[#workers]:complete();expect(owner.navigation and owner.navigation.confirm and allow_seen==false,'missing chapter did not prompt')
owner.navigation.confirm.cancel_callback();expect(not owner.navigation and not host.opened,'cancel opened a chapter')
host,owner,current=fixture();Nav.start(host,owner,hit,current);reason='not_saved';workers[#workers]:complete()
local confirm=owner.navigation.confirm;reason=nil;result=verified
confirm.ok_callback();workers[#workers]:complete()
expect(host.opened=='/native/target' and allow_seen==true and type(host.callback)=='function','confirmed chapter not opened')
local next_host={ui={document={file='/native/target',identity={book_id='41',file_id=target.file_id,book_version=3}},view={view_mode='page'}},
    settings=host.settings,library_db=host.library_db,_reader_session_gen=1};next_host.ui.weread=next_host
expect(host.callback(next_host.ui) and not host.callback(next_host.ui),'handoff was not one-use')
account='other';local task=table.remove(UI.tasks,1);task();expect(not next_host._native_online_search_open,'other account resumed target')
host,owner,current=fixture();Nav.start(host,owner,hit,current);local pending=workers[#workers]
result=verified;account='other';pending:complete()
expect(not owner.navigation and not host.opened,'changed account opened target')
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
result=verified;page=2;pending:complete()
expect(not owner.navigation and not host.opened,'changed page opened target')
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
result=verified;hit.finish=12;pending:complete();hit.finish=11
expect(not owner.navigation and not host.opened,'changed search result opened target')
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
result=verified;file_current=false;pending:complete();file_current=true
expect(not owner.navigation and not host.opened and host.message,'a replaced verified chapter opened and became the resume target')
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
function host:while_closing() file_current=false end
result=verified;pending:complete();file_current=true
expect(not owner.navigation and not host.opened and not host.cancelled_search and host.message,
    'a late archive replacement consumed the search results')
host,owner,current=fixture();result=verified;Nav.start(host,owner,hit,current);workers[#workers]:complete()
local wrong_reader=fixture();wrong_reader.active_stamp='replacement-stamp'
wrong_reader.ui={document=next_host.ui.document,weread=wrong_reader}
expect(not host.callback(wrong_reader.ui) and not wrong_reader._native_online_search_incoming,
    'a different archive was accepted by the new reader')
host,owner,current=fixture();host._book_search_owner=owner;Nav.start(host,owner,hit,current)
reason='not_saved';workers[#workers]:complete();page=2;Nav.on_view_changed(host)
expect(not owner.navigation and not host.opened,'page change left a download confirmation active')
host,owner,current=fixture();native.renewal_pending=true
expect(not Nav.start(host,owner,hit,current) and not owner.navigation
    and host.message=='Authorize or renew E-Ink login in settings, then try again.','pending authorization did not stop navigation')
native.renewal_pending=nil
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
reason='transport';pending:complete()
expect(pending.cancelled and workers[#workers]~=pending and not owner.navigation.confirm,'outage did not replace the online worker')
reason='not_saved';workers[#workers]:complete()
expect(saved_seen==true and allow_seen==false and standard_fallback and not host.opened,
    'missing native cache did not fall back to standard saved files without downloading')
host,owner,current=fixture();Nav.start(host,owner,hit,current);pending=workers[#workers]
reason='source_changed';pending:complete()
expect(workers[#workers]==pending and not owner.navigation and not host.opened,
    'a verified source mismatch was routed through the outage fallback')
host,owner,current=fixture();credentials=false;result=verified
expect(Nav.start(host,owner,hit,current,true),'saved lookup did not start without credentials')
workers[#workers]:complete();expect(saved_seen and host.opened==proof.path,'offline result used a cloud worker')
local function reader_for(active)
    return {document={file=proof.path,identity={book_id='41',file_id=target.file_id,book_version=3}},
        view={view_mode='page'},weread=active}
end
next_host=fixture();credentials=false;result=verified;next_host.ui=reader_for(next_host)
expect(host.callback(next_host.ui),'offline target did not survive the reader handoff')
table.remove(UI.tasks,1)()
expect(next_host._native_online_search_open and next_host._native_online_search_open.saved_only,
    'offline handoff waited for cloud authorization')
workers[#workers]:complete();table.remove(UI.tasks,1)();workers[#workers]:complete()
expect(next_host.ui.point=='/test/anchor' and not next_host._native_online_search_open,'saved recheck did not apply the anchor')

host=fixture();host.ui=reader_for(host);result=verified
expect(Nav.open(host,target,hit,native,web,scope,'owner',anchor,false),'target recheck did not start')
pending=workers[#workers];local stale=pending.callback
credentials=false;Nav.network_disconnected(host)
local ctx=host._native_online_search_open
expect(pending.cancelled and ctx and ctx.saved_only and not ctx.retry_saved,'disconnect did not restart the recheck locally')
stale({target=verified});expect(#UI.tasks==0,'cancelled online response scheduled a jump')
pending:complete();table.remove(UI.tasks,1)();pending:complete()
expect(host.ui.point=='/test/anchor' and saved_seen and not host._native_online_search_open,
    'disconnect during a target recheck did not finish from the saved chapter')
print(('native_direct_online_navigation_spec: %d checks'):format(checks))

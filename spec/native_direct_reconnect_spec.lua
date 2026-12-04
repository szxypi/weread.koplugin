package.path='./?.lua;'..package.path
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local tasks,shown,closed={},nil,0
local delays={}
package.preload['ui/uimanager']=function() return {
    scheduleIn=function(_,delay,task) tasks[#tasks+1]=task;delays[task]=delay end,
    unschedule=function(_,task) for i=#tasks,1,-1 do if tasks[i]==task then table.remove(tasks,i) end end end,
    show=function(_,dialog) shown=dialog end,
    close=function(_,dialog) closed=closed+1;if shown==dialog then shown=nil end end,
} end
package.preload['ui/widget/buttondialog']=function() return {new=function(_,options) return options end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,options) return options end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.native_direct_path']=function() return {contains=function(_,file) return file=='/native.epub' end} end
package.preload['weread.lib.native_position_contract']=function() return {account_key=function(vid) return vid=='123' and 'owner' end} end
local page=1
package.preload['weread.lib.source_context']=function() return {
    location=function() return {xpointer='xp'..page,page=page,pos=0,view_mode='page'} end,
    same_location=function(a,b) return a and b and a.xpointer==b.xpointer end,
} end
local invoked
package.preload['weread.lib.reader_position']=function() return {goto_xpointer=function(_,point)
    if point=='xp2' then page=2;return true end;return false end} end
package.preload['weread.ui.native_direct_navigation']=function() return {open_position=function(_,action) invoked=action end} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    exact_active_file=function(host,path) return host.ui.document.file==path and not host.replaced_file end,
} end
local saved;local save_fails=false;local lease_allowed=true
local save_calls,idle_timeout=0,nil
package.preload['weread.lib.native_direct_pending']=function() return {
    read=function(_,_,_,_,guard) return guard() and saved or nil end,
    save=function(_,_,_,entry,point,guard,expected,_estimate,busy_timeout)
        save_calls=save_calls+1;idle_timeout=busy_timeout
        if save_fails or not guard() then return false end
        if saved and (not expected or saved.xpointer~=expected.xpointer or saved.copy~=expected.copy)
            or not saved and expected then return false end
        saved={file_id=entry.file_id,book_id=entry.book_id,chapter_uid=entry.chapter_uid,version=entry.book_version,
            source_sha256=entry.source_sha256,key=entry.key,copy=entry.copy,xpointer=point};return true
    end,
    remove=function(_,_,_,_,record,guard)
        if not guard() or not saved or saved.xpointer~=record.xpointer then return false end
        saved=nil;return true
    end,
} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(doc) return doc.identity end} end
package.preload['weread.lib.native_direct_cache']=function() return {acquire=function()
    if lease_allowed then return {owns=function() return true end,release=function() end} end end,
    valid_entry=function(entry,id,vid) return entry and entry.book_id==id and vid=='123' end} end
local Reconnect=require('weread.ui.native_direct_reconnect')
local function fixture(connected,enabled)
    tasks={};delays={};shown=nil;closed=0;invoked=nil;page=1;save_calls=0;idle_timeout=nil
    local state={online=connected,enabled=enabled,account='owner',scope={vid='123',epoch=1},account_checks=0}
    local host={ui={document={file='/native.epub'},view={view_mode='page'}},_reader_session_gen=1,
        library_db={accountKey=function() return state.account end},
        settings={get_auth_scope=function() return state.scope end,auth_scope_matches=function(_,scope)
            state.account_checks=state.account_checks+1;return state.scope==scope end,
            get=function() return {pull_on_open=state.enabled} end},isNetworkConnected=function() return state.online end,
        showInfo=function(_,message) state.message=message end}
    host.ui.doc_settings={
        readSetting=function(_,key) assert(key=='last_xpointer');return state.pointer end,
        saveSetting=function(_,key,value) assert(key=='last_xpointer');state.pointer=value end,
        delSetting=function(_,key) assert(key=='last_xpointer');state.pointer=nil end,
        flush=function(_,data,skip_custom)
            assert(data==nil and skip_custom)
            if state.flush_failed then return false end
            state.flushed_pointer=state.pointer
            return true
        end,
    }
    return host,state
end
local function pump() local task=table.remove(tasks,1);assert(task);task() end
local entry={book_id='42',chapter_uid='3',file_id='file',book_version=1,source_sha256='source',key='key',copy=0}
local function verified_reader(connected,enabled)
    saved=nil
    local reader,state=fixture(connected,enabled)
    reader.ui.document.identity={book_id=entry.book_id,file_id=entry.file_id,book_version=entry.book_version}
    reader.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
    expect(Reconnect.ready(reader),'ready failed')
    Reconnect.bind(reader,entry,nil,nil,true)
    return reader,state
end
local host,s=verified_reader(true,true);Reconnect.disconnected(host);s.online=false
page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);Reconnect.connected(host)
expect(#tasks==1 and not shown,'duplicate connection did not deduplicate');pump()
expect(shown and #shown.buttons==4 and saved.xpointer=='xp2' and not invoked,'offline change did not show the choice after saving')
shown.buttons[1][1].callback();expect(invoked=='cloud' and not shown,'cloud comparison was not selected')
local function busy_reconnect()
    local h,state=verified_reader(false,true)
    page=2;Reconnect.view_changed(h)
    h.busy_message={};state.online=true;Reconnect.connected(h)
    expect(#tasks==1 and saved and saved.xpointer=='xp2' and not shown,'reconnect did not save the page before waiting')
    return h,state
end
host,s=busy_reconnect()
local busy=host.busy_message
local checks_while_waiting=s.account_checks
for _=1,4 do
    pump()
    expect(#tasks==1 and delays[tasks[1]]>=.5 and not invoked and not shown and host.busy_message==busy,
        'a busy window swallowed or was replaced by the reconnect reminder')
end
expect(s.account_checks==checks_while_waiting,'waiting reread the settings file')
local waiting=tasks[1];Reconnect.connected(host);expect(#tasks==1 and tasks[1]==waiting,'another connection duplicated the waiting reminder')
local same_copy={};for key,value in pairs(entry) do same_copy[key]=value end
Reconnect.bind(host,same_copy,saved,nil,true)
host.busy_message=nil;pump()
expect(shown and shown.buttons[1][1].id=='reconnect_cloud' and not invoked and #tasks==0 and save_calls==1,
    'closing the busy window did not offer the saved page exactly once')
shown.buttons[#shown.buttons][1].callback();Reconnect.connected(host)
expect(not invoked and not shown and #tasks==0 and saved and saved.xpointer=='xp2','later reopened the deferred reminder')
Reconnect.cancel(host)
for _,scenario in ipairs({
    {name='page',change=function(h) page=3;Reconnect.view_changed(h) end},
    {name='account',change=function(_,state) state.account='other' end},
    {name='same-account login',change=function(_,state) state.scope={vid='123',epoch=2} end},
    {name='reader session',change=function(h) h._reader_session_gen=2 end},
    {name='automatic pull',change=function(_,state) state.enabled=false end},
    {name='disconnect',change=function(h,state) state.online=false;Reconnect.disconnected(h) end},
    {name='suspend',change=function(h) Reconnect.suspend(h);h._weread_suspended=true end},
    {name='cancellation',change=function(h) Reconnect.cancel(h) end},
    {name='native position check',change=function(h) h._native_direct_position={} end},
    {name='completed native check',change=function(h) Reconnect.position_check_started(h) end},
    {name='changed reminder',change=function()
        local recent={};for key,value in pairs(saved) do recent[key]=value end
        recent.xpointer='xp3';saved=recent
    end},
}) do
    host,s=busy_reconnect();pump()
    local stale=assert(tasks[1]);scenario.change(host,s);host.busy_message=nil
    if #tasks>0 then pump() else stale() end
    expect(not shown and not invoked and #tasks==0 and saved,'deferred prompt survived '..scenario.name)
    Reconnect.cancel(host)
end
host,s=busy_reconnect();pump()
local stale_task=tasks[1];s.online=false;Reconnect.disconnected(host)
s.online=true;host.busy_message=nil;Reconnect.connected(host)
local fresh_task=assert(tasks[1]);expect(fresh_task~=stale_task,'a new reconnect reused an invalid timer')
stale_task();expect(#tasks==1 and tasks[1]==fresh_task and not shown,'an old timer interfered with a new reconnect')
pump();expect(shown and not invoked,'a fresh reconnect lost its own valid reminder')
Reconnect.cancel(host)
host=busy_reconnect();pump();host.busy_message=nil;pump()
local changed_after_show={};for key,value in pairs(saved) do changed_after_show[key]=value end
changed_after_show.xpointer='xp3';saved=changed_after_show;shown.buttons[1][1].callback()
expect(not invoked and not shown and page==2 and saved==changed_after_show,
    'a changed reminder still allowed its deferred dialog to begin a cloud check')
Reconnect.cancel(host)
host,s=verified_reader(false,true);page=3;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
shown.buttons[2][1].callback();expect(invoked=='upload','manual position upload was not selected')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
shown.buttons[#shown.buttons][1].callback();expect(not invoked and not shown,'later triggered a position action')
host,s=verified_reader(false,false);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host)
expect(#tasks==0,'disabled automatic pull displayed a reconnect prompt')
host,s=verified_reader(false,true);s.online=true;Reconnect.connected(host)
expect(#tasks==0,'unchanged page displayed a reconnect prompt')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);page=1;Reconnect.view_changed(host)
s.online=true;Reconnect.connected(host);expect(#tasks==0,'returning to the original page displayed a prompt')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
local callback=shown.buttons[2][1].callback;page=3;Reconnect.view_changed(host);callback()
expect(not invoked and not shown and closed==1,'stale page could trigger an upload')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
callback=shown.buttons[2][1].callback;s.account='other';callback();expect(not invoked,'stale account could trigger an upload')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
callback=shown.buttons[1][1].callback;s.online=false;callback();expect(not invoked,'offline confirmation started a cloud request')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);Reconnect.suspend(host)
host._weread_suspended=true;s.online=true
Reconnect.connected(host);expect(#tasks==0,'prompt appeared during suspend');host._weread_suspended=nil;Reconnect.resume(host);pump()
expect(shown~=nil,'reconnection during suspend was not offered after resume')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host)
Reconnect.cancel(host);expect(#tasks==0 and not host._native_direct_reconnect,'closing did not cancel pending reminder')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
Reconnect.suspend(host);host._weread_suspended=true;expect(not shown,'suspend left the reminder open')
host._weread_suspended=nil;Reconnect.connected(host);pump();expect(shown~=nil,'suspend lost the unanswered reminder')
host,s=verified_reader(false,true);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host);pump()
callback=shown.buttons[2][1].callback;s.enabled=false;callback();expect(not invoked,'disabled pull allowed an old reminder')
host,s=verified_reader(false,true);local checks_before=s.account_checks
page=2;Reconnect.view_changed(host);expect(s.account_checks==checks_before,'page event reread account state')
s.account='other';s.online=true;Reconnect.connected(host)
expect(#tasks==0 and not host._native_direct_reconnect,'changed account reached the reconnect prompt')
saved=nil
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);Reconnect.bind(host,entry);page=2;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host)==true and saved and saved.xpointer=='xp2','offline page was not recorded on close')
Reconnect.cancel(host)
host=fixture(true,true);page=2;host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);Reconnect.bind(host,entry,saved);pump()
expect(shown~=nil,'reopened matching page did not offer the saved reminder')
Reconnect.view_changed(host);expect(shown~=nil,'unchanged page event closed the saved reminder')
shown.buttons[4][1].callback();expect(saved~=nil,'later deleted the saved reminder')
Reconnect.synced(host,entry,{xpointer='xp2'});expect(saved==nil,'confirmed sync did not clear the matching reminder')
host,s=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
Reconnect.ready(host);Reconnect.bind(host,entry);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host)
expect(saved and saved.xpointer=='xp2' and #tasks==0,'disabled pull lost the offline checkpoint')
saved=nil
host=fixture(false,true);Reconnect.ready(host);page=2;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host)==false,'unverified chapter silently saved a reminder')
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
Reconnect.ready(host);Reconnect.bind(host,entry);page=2;Reconnect.view_changed(host);assert(Reconnect.checkpoint(host));Reconnect.cancel(host)
host=fixture(true,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
host.ui.document.isXPointerInDocument=function(_,point) return point=='xp2' end
Reconnect.ready(host);Reconnect.bind(host,entry,saved);pump()
expect(shown and shown.buttons[1][1].id=='reconnect_restore','different page did not offer the offline position')
shown.buttons[1][1].callback();pump()
expect(page==2 and shown and shown.buttons[1][1].id=='reconnect_cloud' and saved,
    'restoring the offline position did not offer comparison while retaining its reminder')
expect(host._native_direct_reconnect.autosave_record==host._native_direct_reconnect.record,
    'explicitly resuming an older position did not allow later checkpoints from that page')
Reconnect.cancel(host)
host,s=fixture(true,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
host.ui.document.isXPointerInDocument=function() return true end
Reconnect.ready(host);Reconnect.bind(host,entry,saved);pump();callback=shown.buttons[1][1].callback
s.account='other';callback();expect(page==1 and saved,'stale account opened a saved position')
host,s=fixture(false,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
local previous_reminder=saved
Reconnect.ready(host);Reconnect.bind(host,entry,saved,nil,true);page=3;Reconnect.view_changed(host)
s.flush_failed=true;s.online=true;Reconnect.connected(host);Reconnect.connected(host)
expect(saved==previous_reminder and not shown and #tasks==1 and delays[tasks[1]]==15,
    'reconnect offered an older reminder before the current page was saved')
s.flush_failed=false;pump()
expect(s.flushed_pointer=='xp3' and saved==previous_reminder and save_calls==0,
    'saving the latest page overwrote the earlier reminder')
pump()
expect(shown and shown.buttons[1][1].id=='reconnect_restore' and shown.buttons[2][1].id=='reconnect_replace',
    'reconnect did not offer both verified local positions')
shown.buttons[2][1].callback()
expect(shown and shown.ok_callback and saved==previous_reminder,'automatic replacement skipped confirmation')
shown.ok_callback();pump()
expect(saved.xpointer=='xp3' and shown and shown.buttons[1][1].id=='reconnect_cloud' and not invoked,
    'explicit replacement did not save the current page without cloud activity')
Reconnect.cancel(host);saved=previous_reminder
host=fixture(false,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
Reconnect.ready(host);Reconnect.bind(host,entry,saved);page=3;Reconnect.view_changed(host);lease_allowed=false
expect(Reconnect.checkpoint(host,false,false,true)==false and saved.xpointer=='xp2','cache lease conflict overwrote an offline reminder')
lease_allowed=true
local function saved_fixture()
    local h,state=fixture(true,true);page=2
    h.ui.document.identity={book_id='42',file_id='file',book_version=1}
    h.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
    state.messages={};h.showInfo=function(_,message) state.messages[#state.messages+1]=message end
    Reconnect.ready(h);Reconnect.bind(h,entry,saved);pump()
    return h,state
end
host,s=saved_fixture();expect(shown.buttons[3][1].id=='reconnect_discard','saved reminder had no discard action')
shown.buttons[3][1].callback();expect(saved and shown.ok_callback and shown.cancel_callback,'discard skipped confirmation')
shown.cancel_callback();expect(saved and #s.messages==0,'cancel removed the reminder')
Reconnect.cancel(host)
host,s=saved_fixture();shown.buttons[3][1].callback();callback=shown.ok_callback;page=3;Reconnect.view_changed(host);callback()
expect(saved and #s.messages==0,'stale page removed a reminder')
Reconnect.cancel(host)
host,s=saved_fixture();shown.buttons[3][1].callback();callback=shown.ok_callback;s.account='other';callback()
expect(saved and #s.messages==0,'changed account removed a reminder')
Reconnect.cancel(host)
host,s=saved_fixture();shown.buttons[3][1].callback();host._native_direct_reconnect.pending_dirty=true;shown.ok_callback()
expect(saved and #s.messages==0,'new unsaved position allowed the old reminder to be removed')
Reconnect.cancel(host)
host,s=saved_fixture();shown.buttons[3][1].callback();local newer={};for key,value in pairs(saved) do newer[key]=value end
newer.xpointer='xp3';saved=newer;shown.ok_callback()
expect(saved and saved.xpointer=='xp3' and s.messages[1]=='Could not remove the offline reminder. It was kept.',
    'changed reminder was removed or reported successful')
saved.xpointer='xp2';Reconnect.cancel(host)
host,s=saved_fixture();shown.buttons[3][1].callback();shown.ok_callback()
expect(not saved and not host._native_direct_reconnect.record and s.messages[1]=='Offline reminder removed.' and page==2 and not invoked,
    'confirmed removal changed page or failed to remove the reminder')
saved={file_id=entry.file_id,book_id=entry.book_id,chapter_uid=entry.chapter_uid,version=entry.book_version,
    source_sha256=entry.source_sha256,key=entry.key,copy=entry.copy,xpointer='xp2'}
host=fixture(true,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);Reconnect.bind(host,entry,saved);pump()
expect(shown.buttons[3][1].id=='reconnect_discard','different page omitted the discard action')
shown.buttons[3][1].callback();shown.ok_callback()
expect(not saved and page==1 and not invoked,'discarding another page moved the reader or contacted the cloud')
saved={file_id=entry.file_id,book_id=entry.book_id,chapter_uid=entry.chapter_uid,version=entry.book_version,
    source_sha256=entry.source_sha256,key=entry.key,copy=entry.copy,xpointer='xp2'}
host=fixture(false,false);page=2;host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);expect(Reconnect.open_manual(host,entry,saved),'offline manual reminder did not open');pump()
expect(#shown.buttons==2 and shown.buttons[1][1].id=='reconnect_discard',
    'offline manual reminder offered cloud actions or hid local removal')
shown.buttons[1][1].callback();shown.ok_callback()
expect(not saved and page==2 and not invoked and Reconnect.checkpoint(host)==nil,
    'offline removal changed the page or recreated the removed reminder')
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=2;Reconnect.view_changed(host)
expect(Reconnect.open_manual(host,entry,nil) and saved and saved.xpointer=='xp2',
    'manual review did not save a new offline page');pump()
expect(shown.buttons[1][1].id=='reconnect_discard' and not host._native_direct_reconnect.dirty,
    'manual save did not establish a clean local baseline')
shown.buttons[1][1].callback();shown.ok_callback()
expect(not saved and Reconnect.checkpoint(host)==nil,'manual removal recreated the newly saved reminder')
saved={file_id=entry.file_id,book_id=entry.book_id,chapter_uid=entry.chapter_uid,version=entry.book_version,
    source_sha256=entry.source_sha256,key=entry.key,copy=entry.copy,xpointer='xp2'}
Reconnect.cancel(host)
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=3;Reconnect.view_changed(host)
expect(Reconnect.open_manual(host,entry,saved) and shown and shown.ok_callback
    and shown.cancel_text=='Keep previous reminder' and saved.xpointer=='xp2',
    'manual review did not ask before replacing the earlier reminder')
shown.cancel_callback()
expect(saved.xpointer=='xp2' and page==3 and Reconnect.checkpoint(host)==false,
    'cancelled conflict silently replaced the earlier reminder')
Reconnect.synced(host,entry,{xpointer='xp3'})
expect(saved.xpointer=='xp2' and Reconnect.checkpoint(host)==nil,
    'confirmed current-page sync did not preserve the earlier reminder or resolve the conflict')
Reconnect.cancel(host)
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=3;Reconnect.view_changed(host);assert(Reconnect.open_manual(host,entry,saved));shown.ok_callback();pump()
expect(saved.xpointer=='xp3' and page==3 and shown.buttons[1][1].id=='reconnect_discard',
    'confirmed conflict did not replace the reminder with the current page')
Reconnect.cancel(host);saved.xpointer='xp2'
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=3;Reconnect.view_changed(host);assert(Reconnect.open_manual(host,entry,saved))
local conflict_old=shown.ok_callback;local competing={};for key,value in pairs(saved) do competing[key]=value end
competing.xpointer='xp4';saved=competing;conflict_old()
expect(saved.xpointer=='xp4' and page==3,'stale conflict overwrote a competing reminder')
Reconnect.cancel(host);saved.xpointer='xp2'
host=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=3;Reconnect.view_changed(host);assert(Reconnect.open_manual(host,entry,saved))
local stale_conflict=shown.ok_callback;page=4;Reconnect.view_changed(host);stale_conflict()
expect(saved.xpointer=='xp2' and page==4,'page change accepted an obsolete conflict confirmation')
Reconnect.cancel(host)
host,s=fixture(false,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);page=3;Reconnect.view_changed(host);assert(Reconnect.open_manual(host,entry,saved))
stale_conflict=shown.ok_callback;s.account='other';stale_conflict()
expect(saved.xpointer=='xp2' and page==3,'account change accepted an obsolete conflict confirmation')
Reconnect.cancel(host)
host,s=fixture(true,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
host.ui.document.isXPointerInDocument=function(_,point) return point=='xp2' end
Reconnect.ready(host);expect(Reconnect.open_manual(host,entry,saved),'manual review obeyed disabled automatic pull');pump()
expect(shown.buttons[1][1].id=='reconnect_restore','manual review did not offer the old position')
local newer_manual={};for key,value in pairs(saved) do newer_manual[key]=value end;newer_manual.xpointer='xp3';saved=newer_manual
shown.buttons[1][1].callback()
expect(page==1 and s.message=='The saved offline position changed. Please open it again.',
    'manual restore used a stale position')
saved.xpointer='xp2';Reconnect.cancel(host)
host=fixture(true,false);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
host.ui.document.isXPointerInDocument=function(_,point) return point=='xp2' end
Reconnect.ready(host);expect(Reconnect.open_manual(host,entry,saved));pump();shown.buttons[1][1].callback();pump()
expect(page==2 and shown.buttons[1][1].id=='reconnect_cloud','manual restore did not preserve manual mode')
Reconnect.cancel(host)
saved=nil;host,s=fixture(false,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
Reconnect.ready(host);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host)
expect(not saved and #tasks==0,'an unverified chapter received a reconnect choice')
Reconnect.bind(host,entry,nil,nil,true);pump()
shown.buttons[#shown.buttons][1].callback();Reconnect.connected(host)
expect(saved and saved.xpointer=='xp2' and #tasks==0 and not invoked,'late verification did not preserve the saved choice')
Reconnect.cancel(host);saved=nil
host,s=fixture(false,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
Reconnect.ready(host);page=2;Reconnect.view_changed(host);s.online=true;Reconnect.connected(host)
page=3;Reconnect.view_changed(host);Reconnect.bind(host,entry,nil,nil,true);pump()
expect(saved and saved.xpointer=='xp3' and not invoked,'late source verification did not save the latest page')
Reconnect.cancel(host);saved=nil
host,s=fixture(false,true);host.ui.document.identity={book_id='42',file_id='file',book_version=1}
host.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
Reconnect.ready(host);Reconnect.bind(host,entry,nil);page=2;Reconnect.view_changed(host);Reconnect.suspend(host)
expect(saved and saved.xpointer=='xp2' and not host._native_direct_reconnect.dirty,
    'suspend did not checkpoint the offline page')
host._weread_suspended=true;s.online=true;Reconnect.connected(host);expect(#tasks==0,'suspended reconnect showed a prompt')
host._weread_suspended=nil;Reconnect.connected(host);pump()
expect(shown and shown.buttons[1][1].id=='reconnect_cloud','checkpointed offline page was not offered after resume')
Reconnect.cancel(host)
local function reopened_old()
    local h,state=fixture(false,false)
    h.ui.document.identity={book_id='42',file_id='file',book_version=1}
    h.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
    h.ui.document.isXPointerInDocument=function() return true end
    Reconnect.ready(h);assert(Reconnect.open_manual(h,entry,saved));pump()
    return h,state
end
host=reopened_old()
expect(shown.buttons[2][1].id=='reconnect_replace','reopened different page had no replacement option')
shown.buttons[2][1].callback();expect(shown and shown.ok_callback and shown.cancel_text=='Keep previous reminder',
    'replacing a reopened position skipped confirmation')
local cancelled_replace=shown.ok_callback;shown.cancel_callback();cancelled_replace()
expect(saved.xpointer=='xp2' and page==1 and not host._native_direct_reconnect.conflict,
    'cancelled replacement changed the old reminder or created a false conflict')
page=3;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host)==nil and saved.xpointer=='xp2' and page==3,
    'closing after reading further replaced the earlier reminder')
Reconnect.cancel(host);saved.xpointer='xp2'
host=reopened_old();shown.buttons[2][1].callback();shown.ok_callback();pump()
expect(saved.xpointer=='xp1' and page==1 and shown.buttons[1][1].id=='reconnect_discard',
    'confirmed replacement did not save the reopened current page')
Reconnect.cancel(host);saved.xpointer='xp2'
host=reopened_old();shown.buttons[2][1].callback();local old_confirm=shown.ok_callback
local replacement={};for key,value in pairs(saved) do replacement[key]=value end;replacement.xpointer='xp4';saved=replacement
old_confirm();expect(saved.xpointer=='xp4' and page==1,'stale replacement overwrote a newer reminder')
Reconnect.cancel(host);saved.xpointer='xp2'
host,s=reopened_old();shown.buttons[2][1].callback();old_confirm=shown.ok_callback;s.account='other';old_confirm()
expect(saved.xpointer=='xp2' and page==1,'account change accepted the reopened replacement')
Reconnect.cancel(host)
host=reopened_old();host._native_direct_reconnect.pending_dirty=true
host._native_direct_reconnect.unsaved={xpointer='xp3'}
expect(Reconnect.checkpoint(host,true,true)==false and saved.xpointer=='xp2',
    'forced replacement accepted an unsaved location from another page')
Reconnect.cancel(host)
local function offline_reader(start_page)
    local reader,state=fixture(false,false)
    page=start_page or 1
    reader.ui.document.identity={book_id='42',file_id='file',book_version=1}
    reader.ui.document.isXPointerInCurrentPage=function(_,point) return point=='xp'..page end
    expect(Reconnect.ready(reader))
    return reader,state
end
saved=nil;host=offline_reader()
Reconnect.bind(host,entry);page=2;Reconnect.view_changed(host)
expect(#tasks==0,'early file identity started saving before loading the reminder')
Reconnect.bind(host,entry,nil,nil,true)
expect(#tasks==1 and delays[tasks[1]]==60,'saved chapter did not schedule one bounded checkpoint')
local save_task=tasks[1]
for next_page=3,20 do page=next_page;Reconnect.view_changed(host) end
expect(#tasks==1 and tasks[1]==save_task and save_calls==0,'repeated turns wrote or postponed the checkpoint')
pump()
expect(saved and saved.xpointer=='xp20' and save_calls==1 and idle_timeout==0,'idle checkpoint did not save the latest page')
expect(#tasks==0 and not host._native_direct_reconnect.dirty,'checkpoint kept running on an unchanged page')
page=21;Reconnect.view_changed(host);pump()
expect(saved.xpointer=='xp21' and save_calls==2,'same session could not advance its checkpoint')
Reconnect.cancel(host)

host,s=offline_reader()
Reconnect.bind(host,entry,saved,nil,true);page=2;Reconnect.view_changed(host)
pump()
expect(s.flushed_pointer=='xp2' and saved.xpointer=='xp21' and save_calls==0,
    'automatic checkpoint did not keep the native page separate from a prior reminder')
Reconnect.view_changed(host)
expect(#tasks==0,'a preserved reminder kept scheduling the same page')
page=1;Reconnect.view_changed(host)
expect(#tasks==1,'returning to the opening page did not schedule a checkpoint after saving another page')
s.pointer='xp1';pump()
expect(s.flushed_pointer=='xp1' and saved.xpointer=='xp21' and save_calls==0,
    'the native page was not flushed when the in-memory setting already matched')
page=3;Reconnect.view_changed(host);Reconnect.settings_saving(host)
s.pointer='xp3';assert(host.ui.doc_settings:flush(nil,true))
page=1;Reconnect.view_changed(host);pump()
expect(s.flushed_pointer=='xp1' and saved.xpointer=='xp21' and save_calls==0,
    'returning to a previously checkpointed page ignored a later KOReader save')
Reconnect.cancel(host)
host=offline_reader(21)
Reconnect.bind(host,entry,saved,nil,true);page=22;Reconnect.view_changed(host);pump()
expect(saved.xpointer=='xp22' and save_calls==1,'reading from a saved page did not advance its checkpoint')
Reconnect.cancel(host)

for _,stale in ipairs({'account','file','network','return','close','suspend'}) do
    saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
    page=2;Reconnect.view_changed(host)
    local expired=assert(tasks[1])
    if stale=='account' then s.account='other'
    elseif stale=='file' then host.ui.document.file='/another.epub'
    elseif stale=='network' then s.online=true
    elseif stale=='return' then page=1;Reconnect.view_changed(host)
    elseif stale=='close' then Reconnect.cancel(host)
    else Reconnect.suspend(host) end
    expired()
    expect(save_calls==(stale=='suspend' and 1 or 0),'stale timer wrote a position: '..stale)
    expect(stale~='suspend' or saved.xpointer=='xp2' and s.flushed_pointer=='xp2' and idle_timeout==0,
        'suspend did not save its page and reminder before cancelling the timer')
    Reconnect.cancel(host)
end
saved=nil;host=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;pump();save_fails=false
expect(not saved and save_calls==1 and #tasks==1 and delays[tasks[1]]==15 and host._native_direct_reconnect.dirty,
    'failed idle save changed the reminder or missed the retry')
pump()
expect(saved and saved.xpointer=='xp2' and save_calls==2 and #tasks==0 and not invoked,
    'automatic retry did not save the offline page or triggered cloud activity')
Reconnect.cancel(host)

saved=nil;host=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;pump();pump();pump();save_fails=false
expect(not saved and #tasks==0 and save_calls==3 and idle_timeout==0,'persistent failure still had an automatic retry')
page=3;Reconnect.view_changed(host);pump()
expect(saved and saved.xpointer=='xp3' and save_calls==4,'next offline page could not begin a new checkpoint cycle')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;pump();save_fails=false
s.account='other';pump()
expect(not saved and #tasks==0 and save_calls==1,'retry wrote after the account changed')
Reconnect.cancel(host)

saved=nil;host=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;Reconnect.suspend(host);host._weread_suspended=true
expect(not saved and #tasks==0 and save_calls==1,'sleep kept a timer running or lost the failed save')
Reconnect.resume(host)
expect(#tasks==0,'suspended reader scheduled a save before wake')
host._weread_suspended=nil;save_fails=false;Reconnect.resume(host);Reconnect.resume(host)
expect(#tasks==1 and delays[tasks[1]]==15,'offline wake did not schedule exactly one short retry')
pump()
expect(saved and saved.xpointer=='xp2' and save_calls==2 and not shown and not invoked,
    'offline wake did not save the same page locally')
Reconnect.suspend(host);Reconnect.resume(host)
expect(#tasks==0 and save_calls==2,'wake rewrote an unchanged offline page')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);s.pointer='xp2';s.flush_failed=true;Reconnect.suspend(host)
expect(not s.flushed_pointer and not saved and not host._native_direct_reconnect.autosave_task
    and host._native_direct_reconnect.dirty,'failed sidecar flush cleared the pending page')
s.flush_failed=false;Reconnect.resume(host);pump()
expect(s.flushed_pointer=='xp2' and saved.xpointer=='xp2','wake did not flush the unsaved page')
Reconnect.cancel(host)

host,s=offline_reader();Reconnect.bind(host,entry,saved,nil,true)
page=3;Reconnect.view_changed(host);Reconnect.suspend(host)
Reconnect.resume(host)
expect(#tasks==0 and saved.xpointer=='xp2' and s.flushed_pointer=='xp3',
    'sleep or wake replaced an earlier reminder or skipped the current page')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();s.online=true;Reconnect.ready(host);Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host)
expect(#tasks==0,'ordinary online movement scheduled an offline reminder')
Reconnect.service_unavailable(host,entry)
expect(#tasks==1 and delays[tasks[1]]==60 and not shown,'connected outage did not queue local saving')
page=3;Reconnect.view_changed(host);Reconnect.connected(host)
expect(#tasks==1 and not shown,'link notification interrupted an active service outage')
s.flush_failed=true;pump()
expect(not s.pointer and not saved and #tasks==1,'failed page flush created an offline reminder')
s.flush_failed=false;pump()
expect(saved and saved.xpointer=='xp3' and s.pointer=='xp3' and not invoked,'outage did not save the latest page and reminder')
Reconnect.synced(host,entry,{xpointer='xp3'})
page=4;Reconnect.view_changed(host)
expect(not saved and #tasks==0,'confirmed synchronization did not leave outage mode')
Reconnect.cancel(host)
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
expect(s.flushed_pointer=='xp2' and not saved and #tasks==1 and delays[tasks[1]]==15,
    'failed reconnect write did not keep the reader page and schedule a local retry')
local retry=tasks[1]
Reconnect.connected(host)
expect(tasks[1]==retry and save_calls==1,'repeated link event reattempted or deferred a pending write')
save_fails=false;pump()
expect(saved and saved.xpointer=='xp2' and #tasks==0 and not invoked,
    'idle reconnect retry did not save the fixed page locally')
Reconnect.cancel(host)
for _,older in ipairs({false,true}) do
    local original=older and {file_id=entry.file_id,book_id=entry.book_id,chapter_uid=entry.chapter_uid,version=entry.book_version,
        source_sha256=entry.source_sha256,key=entry.key,copy=entry.copy,xpointer='xp5'} or nil
    saved=original;host,s=offline_reader();s.enabled=true
    Reconnect.bind(host,entry,original,nil,true)
    page=2;Reconnect.view_changed(host)
    if older then s.flush_failed=true else save_fails=true end
    s.online=true;Reconnect.connected(host)
    local deadline=assert(host._native_direct_reconnect.autosave_task)
    page=3;Reconnect.view_changed(host);page=4;Reconnect.view_changed(host)
    expect(host._native_direct_reconnect.autosave_task==deadline and tasks[1]==deadline,
        'turning pages online cancelled the pending local checkpoint')
    expect(#tasks==1 and not shown and not invoked,'the old page still had a cloud choice while saving')
    Reconnect.connected(host)
    expect(#tasks==1 and tasks[1]==deadline,'another connection postponed or duplicated the pending write')
    s.flush_failed=false;save_fails=false;pump()
    expect(s.flushed_pointer=='xp4' and saved and saved.xpointer==(older and 'xp5' or 'xp4'),
        'the retry lost the latest reading page or the earlier reminder')
    pump()
    expect(shown and shown.buttons[1][1].id==(older and 'reconnect_restore' or 'reconnect_cloud') and not invoked,
        'the saved page did not reach the appropriate reconnect choices')
    shown.buttons[#shown.buttons][1].callback()
    Reconnect.connected(host)
    expect(#tasks==0 and not shown and not invoked,'repeated connection reopened a dismissed choice')
    Reconnect.cancel(host)
end
host,s=verified_reader(false,true)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
page=3;Reconnect.view_changed(host);save_fails=false
Reconnect.suspend(host);host._weread_suspended=true
expect(saved and saved.xpointer=='xp3' and s.flushed_pointer=='xp3' and #tasks==0 and not shown,
    'suspending before the retry lost the latest page or left the old prompt active')
host._weread_suspended=nil;Reconnect.resume(host);pump()
expect(shown and not invoked and saved.xpointer=='xp3','waking did not offer the successfully saved position')
Reconnect.cancel(host)
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
s.online=false;Reconnect.disconnected(host);save_fails=false;pump()
expect(saved and saved.xpointer=='xp2' and #tasks==0,'losing the link again prevented the local retry')
Reconnect.cancel(host)
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
local pending_retry=assert(tasks[1]);s.online=false;Reconnect.disconnected(host)
page=3;Reconnect.view_changed(host);save_fails=false
expect(tasks[1]==pending_retry and #tasks==1,'a second disconnect postponed the local retry')
pump()
expect(saved and saved.xpointer=='xp3' and save_calls==2 and not invoked,
    'a stale reconnect retry saved the previous page or blocked the new offline page')
Reconnect.cancel(host)
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
pump();page=3;Reconnect.view_changed(host);pump();save_fails=false
expect(not saved and #tasks==0 and save_calls==3,'reconnect continued retrying after two attempts')
Reconnect.view_changed(host);Reconnect.connected(host)
expect(not saved and #tasks==0 and save_calls==3,'duplicate link event restarted an exhausted retry')
s.online=false;Reconnect.disconnected(host);s.online=true;Reconnect.connected(host)
expect(saved and saved.xpointer=='xp3' and save_calls==4,'a new connection could not save the latest pending page')
Reconnect.cancel(host)
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry)
page=2;Reconnect.view_changed(host);save_fails=true;s.online=true;Reconnect.connected(host)
expect(not saved and #tasks==0 and save_calls==1,'unloaded reminder started an unchecked retry')
save_fails=false;Reconnect.bind(host,entry,nil,nil,true)
expect(saved and saved.xpointer=='xp2' and save_calls==2,'loading the reminder did not release a pending save')
Reconnect.cancel(host)
local backups,backup_fails={},true
package.loaded['weread.ui.native_home_resume']={save_checkpoint=function(_,copy,point)
    assert(copy==entry);backups[#backups+1]=point.xpointer
    return not backup_fails
end}
saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
page=3;Reconnect.view_changed(host);pump()
expect(s.flushed_pointer=='xp3' and saved.xpointer=='xp3' and #backups==1 and delays[tasks[1]]==15,
    'backup error cancelled the sidecar or reminder instead of scheduling a retry')
backup_fails=false;s.flush_failed=true;pump()
expect(#backups==2 and backups[2]=='xp3' and save_calls==1 and #tasks==0,
    'retry rewrote the native sidecar or the verified reminder')
Reconnect.cancel(host)
saved=nil;host=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
backup_fails=true;backups={};page=2;Reconnect.view_changed(host);pump()
page=4;Reconnect.view_changed(host);backup_fails=false;pump()
expect(backups[1]=='xp2' and backups[2]=='xp4' and #backups==2 and saved.xpointer=='xp4',
    'a retry saved the previous page after the reader moved')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
backup_fails=true;backups={};page=3;Reconnect.view_changed(host);pump()
s.online=true;Reconnect.connected(host)
local before_sleep=assert(tasks[1]);local stored=saved
Reconnect.suspend(host);host._weread_suspended=true
expect(#backups==2 and #tasks==0 and saved==stored,'online suspend skipped the unfinished local backup')
before_sleep();Reconnect.resume(host)
expect(#backups==2 and #tasks==0,'a stale timer retried a backup during sleep')
host._weread_suspended=nil;backup_fails=false;s.enabled=true;s.flush_failed=true
Reconnect.resume(host);Reconnect.resume(host)
expect(#tasks==2,'online wake did not queue one backup retry and one reminder prompt')
pump()
local prompt=assert(shown)
pump()
expect(shown==prompt and #backups==3 and backups[3]=='xp3' and saved==stored and save_calls==1 and not invoked,
    'the unanswered reminder blocked the backup retry or the retry rewrote the reminder')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();Reconnect.bind(host,entry,nil,nil,true)
backup_fails=true;backups={};page=3;Reconnect.view_changed(host);pump()
s.enabled=true;s.online=true;Reconnect.connected(host)
-- Show the prompt before the later backup timer, as KOReader does.
tasks[1],tasks[2]=tasks[2],tasks[1];pump()
shown.buttons[#shown.buttons][1].callback()
backup_fails=false;pump();Reconnect.connected(host)
expect(#backups==2 and #tasks==0 and not shown and not invoked,'a backup retry reopened a dismissed reminder')
Reconnect.cancel(host)

saved=nil;host,s=offline_reader();s.online=true;Reconnect.ready(host);Reconnect.bind(host,entry,nil,nil,true)
backup_fails=true;backups={};page=3;Reconnect.view_changed(host);Reconnect.service_unavailable(host,entry);pump()
Reconnect.synced(host,entry,{xpointer='xp3'})
expect(not saved and #tasks==1,'successful sync cancelled the unfinished local backup')
backup_fails=false;pump()
expect(#backups==2 and backups[2]=='xp3' and not saved and #tasks==0 and not invoked,
    'backup retry recreated a synchronized offline reminder')
Reconnect.cancel(host)
package.loaded['weread.ui.native_home_resume']=nil

local equivalent={};for key,value in pairs(entry) do equivalent[key]=value end;equivalent.copy=1
local rebound={file_id=equivalent.file_id,book_id=equivalent.book_id,chapter_uid=equivalent.chapter_uid,
    version=equivalent.book_version,source_sha256=equivalent.source_sha256,key=equivalent.key,copy=equivalent.copy,xpointer='xp2'}
host=verified_reader(false,false);saved=rebound
Reconnect.bind(host,equivalent,saved,nil,true,nil,rebound)
expect(Reconnect.checkpoint(host)==nil and saved==rebound and save_calls==0,
    'restoring the equivalent copy advanced the reminder before a page turn')
page=3;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host)==true and saved.copy==1 and saved.xpointer=='xp3',
    'reading in the equivalent copy did not advance its exact rebound reminder')
Reconnect.cancel(host)

for _,changed_row in ipairs({{copy=0,xpointer='xp2'},{copy=1,xpointer='xp4'}}) do
    host=verified_reader(false,false);saved=rebound
    Reconnect.bind(host,equivalent,saved,nil,true,nil,rebound)
    local latest={};for key,value in pairs(rebound) do latest[key]=value end
    latest.copy,latest.xpointer=changed_row.copy,changed_row.xpointer;saved=latest
    page=3;Reconnect.view_changed(host)
    expect(Reconnect.checkpoint(host)==false and saved==latest,
        'a rebound reminder checkpoint overwrote a concurrently moved or advanced reminder')
    Reconnect.cancel(host)
end

host=verified_reader(false,false)
saved={};for key,value in pairs(rebound) do saved[key]=value end
local independently_read=saved
Reconnect.bind(host,equivalent,independently_read,nil,true,nil,rebound)
page=3;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host)==nil and saved==independently_read and save_calls==0,
    'reading an older reminder without an exact rebind granted automatic replacement')
Reconnect.cancel(host)
host,s=verified_reader(false,false)
page=2;Reconnect.view_changed(host);pump()
local verified_checkpoint=assert(saved)
local flush=host.ui.doc_settings.flush
host.ui.doc_settings.flush=function(config,...)
    local written=flush(config,...)
    host.replaced_file=true
    return written
end
page=3;Reconnect.view_changed(host)
expect(Reconnect.checkpoint(host,false,false,true)==false and s.pointer=='xp2'
    and saved==verified_checkpoint and save_calls==1,
    'a file changed during the sidecar flush advanced the offline reminder')
Reconnect.cancel(host)
print('PASS: native offline reconnect choices and session guards ('..checks..' checks)')

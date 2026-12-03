package.path='./?.lua;'..package.path
local login_tasks={}
local recovery_cancelled
local renewal_request,renewal_calls,renewal_cancels=nil,0,0
package.preload['weread.ui.web_renewal']=function() return {
    run=function(_host,options,callback)
        renewal_calls=renewal_calls+1;renewal_request={guard=options.is_current,callback=callback}
        return true,renewal_request
    end,
    cancel=function(_host,request) if request==renewal_request then renewal_request=nil;renewal_cancels=renewal_cancels+1 end end,
    error_text=function() return 'renewal failed' end,
} end
package.preload['weread.lib.web_authorization']=function() return {capture=function(settings)
    return {revision=settings.auth_revision or string.rep('a',64),scope={vid='900000',epoch=settings.epoch or 1}}
end} end
local dialogs={}
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,options) dialogs[#dialogs+1]=options;return options end} end
package.preload['ffi/util']=function() return {template=function(text,value) return (text:gsub('%%1',value)) end} end
package.preload['ui/uimanager']=function() return {close=function() end,show=function() end,unschedule=function(_self,task)
    for i=#login_tasks,1,-1 do if login_tasks[i]==task then table.remove(login_tasks,i) end end
end,
    scheduleIn=function(_self,delay,task) assert(delay>=0.1);login_tasks[#login_tasks+1]=task end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(text) return text end} end
package.preload['weread.lib.source_context']=function() return {
    location=function(document) return {page=document.page} end,
    same_location=function(a,b) return a and b and a.page==b.page end,
} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(document) return {file_id=document.identity} end} end
package.preload['weread.lib.position_source']=function() return {document_metadata=function() return {metadata='bound-metadata'} end} end
package.preload['weread.ui.download_recovery']=function() return {
    start=function(host,book,chapters,suffix,options) return host.downloader:start(book,chapters,suffix,options) end,
    cancel=function(_host,_leave,owner) recovery_cancelled=owner end,
} end
local captures=0
local discarded,published
local default_stamp='1:1:4096:1:1'
local stamps={}
local function stamp(path) return stamps[path] or default_stamp end
package.preload['weread.ui.cached_chapter_open']=function() return {
    stamp=stamp,matches_opened_file=function(path,expected) return stamp(path)==expected end,
} end
package.preload['weread.lib.chapter_cache_path']=function() return {
    discard_copy=function(copy) discarded=copy.path end,
    publish_copy=function(copy) copy.path=copy.target;published=copy.target;return true end,
} end
package.preload['weread.lib.source_cloud']=function() return {
    capture=function(settings) return settings.access end,
    matches=function(settings,access) return settings.access==access end,
    fetch=function() captures=captures+1;return {book_id='900001',chapter_uid='2'} end,
    bind=function(input) return {position={book_id=input.book_id,chapter_uid='2',render_path='chapter.xhtml'},metadata='bound-metadata',request_id=input.request_id} end,
    bind_file=function(file,_remote,seq) return {file=file,file_stamp=stamp(file),identity={file_id=string.rep('a',64),book_id='900001'},
        position={chapter_uid='2'},request_id=seq} end,
    remote=function(value) return value and value.book_id and value or nil end,
    download_chapter=function(_,remote) return {chapterUid=remote.chapter_uid,title='Target'} end,
    resolve=function(_client,input) return {position={book_id=input.book_id,chapter_uid='2',render_path='chapter.xhtml'},
        metadata='bound-metadata',request_id=input.request_id} end,
} end
local Request=require('weread.ui.cloud_source')
local Entry=require('weread.ui.source_position')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function fixture()
    local state={online=true,available=true,busy=false,cancelled=0,paused=false,moves=0,navs=0}
    local document={file='/synthetic.epub',page=1,identity='original-file'}
    local jobs={}
    local saved={book_id='900001',cached_chapters={['2']='/original.epub'}}
    local host={settings={mock_endpoint="http://127.0.0.1:8765",access={web={}},get=function(self,key,default) return key=='api_key' and (self.api_key or default) or default end,
        get_auth_scope=function(self) return {vid='900000',epoch=self.epoch or 1} end,
        get_book=function() return saved end,
        record_download=function(_self,id,book,change)
            assert(id==saved.book_id and book==saved);state.recorded=change
            if state.record_ok~=false then saved.cached_chapters=change.cached_chapters end
            return state.record_ok~=false
        end,
        auth_scope_matches=function(self,scope) return scope.vid=='900000' and scope.epoch==(self.epoch or 1) end},
        ui={document=document,view={view_mode='page'}},_reader_session_gen=1,
        detectWeReadBook=function() return '900001' end,
        isNetworkOnline=function() return state.online end,
        requireLogin=function() state.login=true end,
        showOffline=function() state.offline=true end,
        showInfo=function(_self,text) state.info=text end,showTransientInfo=function(_self,text) state.notice=text end,
        showBusy=function(self,_text,cancel) self.busy_message={};state.dismiss=cancel end,
        closeBusy=function(self) self.busy_message=nil end,
        progress_sync={generation=0,account_generation=1,navigation_generation=0,
            cloud_choice_current=function(_self,baseline) return baseline and baseline.revision==state.revision end,
            begin_cloud_source_navigation=function(self,baseline)
                if baseline and not self:cloud_choice_current(baseline) then return end
                self.navigation_generation=self.navigation_generation+1;state.navs=state.navs+1
                return baseline or {revision=state.revision}
            end,
            accept_cloud_source_target=function(self,_position,sync_choice,_remote,baseline)
                state.sync_choice=sync_choice
                if not self:cloud_choice_current(baseline) then return false,'cloud_intent_changed' end
                return state.save_ok~=false
            end},
        source_position={can_prepare=function() return state.available end,is_busy=function() return state.busy end,
            pause=function(_self,reason) assert(reason=='cloud_source');state.paused=true end,
            resume=function(_self,reason) assert(reason=='cloud_source');state.paused=false end},
        cloud_source_worker={start=function(_self,task,callback) jobs[#jobs+1]={task=task,callback=callback};return true end,
            cancel=function() state.cancelled=state.cancelled+1 end},
        openSourcePosition=Entry.openSourcePosition,cancelCloudSourcePosition=Entry.cancelCloudSourcePosition}
    host.source_navigation={cancel=function(self)
        local job=self.job;self.job=nil
        if job then Request.navigation_cancelled(host,job) end
    end,jump=function(self,position,callback)
        host.progress_sync.navigation_generation=host.progress_sync.navigation_generation+1
        self:cancel();state.moves=state.moves+1;self.job={};state.navigation_callback=callback;state.position=position;return true
    end}
    local function deliver(index,result)
        local job=assert(jobs[index or #jobs])
        job.callback(result or job.task())
    end
    local function complete(success)
        host.source_navigation.job=nil
        state.navigation_callback(success and state.position or nil,'target_unavailable')
    end
    local function checked(result) deliver();deliver(nil,result) end
    return {host=host,state=state,jobs=jobs,doc=document,deliver=deliver,complete=complete,checked=checked}
end
local f=fixture();local before=captures
expect(Request.start(f.host) and f.state.paused and f.host.busy_message and #f.jobs==1,'manual target did not start worker/busy state')
expect(captures==before and f.state.moves==0,'HTTP or navigation escaped the worker boundary')
f.checked()
expect(f.state.moves==1 and f.host.cloud_source_request and f.state.paused,'worker result did not dispatch owned local navigation')
f.host.source_navigation.committing=true;f.doc.page=5;Request.on_view_changed(f.host)
expect(f.host.cloud_source_request~=nil,'native commit cancelled its own cloud request')
f.host.source_navigation.committing=false;f.complete(true)
expect(not f.host.cloud_source_request and not f.host.busy_message and not f.state.paused and f.state.notice,
    'successful navigation leaked busy/pause state or omitted result')
expect(f.state.notice=='Cloud reading position opened. Progress reporting is waiting for verification.',
    'read-only navigation claimed a completed sync comparison')
for _,choice in ipairs({false,true}) do
    for _,verified in ipairs({false,true}) do
        f=fixture();f.host.progress_sync.verified=verified
        assert(Request.start(f.host,nil,{sync_choice=choice}));f.checked();f.complete(true)
        local expected_notice=choice and verified and 'Cloud reading position opened and sync comparison saved.'
            or 'Cloud reading position opened. Progress reporting is waiting for verification.'
        expect(f.state.notice==expected_notice,'cloud notice ignored current verified sync choice')
    end
end
for _,change in ipairs({'page','credentials','document','session','file','new_navigation'}) do
    f=fixture();assert(Request.start(f.host))
    if change=='page' then f.doc.page=2
    elseif change=='credentials' then f.host.settings.access={web={}}
    elseif change=='document' then f.host.ui.document={file=f.doc.file,page=1,identity=f.doc.identity}
    elseif change=='session' then f.host._reader_session_gen=2
    elseif change=='new_navigation' then f.host.progress_sync.navigation_generation=f.host.progress_sync.navigation_generation+1
    else f.doc.identity='replacement-file' end
    Request.on_view_changed(f.host);f.deliver()
    expect(f.state.moves==0 and not f.host.cloud_source_request and not f.state.paused and not f.host.busy_message,
        'stale cloud target navigated: '..change)
end
f=fixture();assert(Request.start(f.host));f.state.dismiss();f.deliver()
expect(f.state.moves==0 and not f.host.cloud_source_request and not f.state.paused,'dismissed read applied late target')
f=fixture();assert(Request.start(f.host));f.checked();f.host.source_navigation:cancel()
expect(not f.host.cloud_source_request and not f.host.busy_message and not f.state.paused,'cancelled local navigation retained cloud spinner')
f=fixture();assert(Request.start(f.host));f.checked();f.complete(false)
expect(f.state.info:find('current page',1,true) and not f.state.info:find('location is kept',1,true),'failed native navigation claimed unchanged location')
f=fixture();f.state.save_ok=false;assert(Request.start(f.host));f.checked();f.complete(true)
expect(f.state.info:find('storage',1,true) and not f.state.notice and not f.host.busy_message,'unsaved sync intent reported unqualified success')
f=fixture();assert(Request.start(f.host));f.state.revision=1;f.checked()
expect(f.state.moves==0 and f.state.info:find('Local progress changed',1,true) and not f.host.cloud_source_request,
    'a late lookup applied a stale cloud choice')
f=fixture();assert(Request.start(f.host));f.checked();f.state.revision=1;f.complete(true)
expect(f.state.info:find('newer local progress was kept',1,true) and not f.state.notice and not f.host.cloud_source_request,
    'a changed intent during native navigation was omitted or described as a storage failure')
f=fixture();assert(Request.start(f.host));f.checked({error='source_changed',request_id=1})
expect(f.state.info:find('Download',1,true) and f.state.moves==0,'mismatched source guessed a target')
f=fixture();assert(Request.start(f.host));f.checked({position={chapter_uid='2'},metadata='other',request_id=1})
expect(f.state.moves==0 and not f.host.cloud_source_request,'changed file metadata accepted')
f=fixture();renewal_calls=0;assert(Request.start(f.host))
f.deliver(nil,{error='web_expired',request_id=1})
expect(renewal_calls==1 and renewal_request and renewal_request.guard() and f.state.moves==0,'expired cloud read did not start scoped renewal')
local renewed=renewal_request;renewal_request=nil;f.host.settings.access={web={}}
renewed.callback(true,{revision=string.rep('a',64)})
expect(#f.jobs==2 and f.host.cloud_source_request.access==f.host.settings.access,'confirmed renewal did not restart the cloud read')
f.checked();f.complete(true)
expect(f.state.moves==1 and f.state.notice and not f.host.cloud_source_request,'renewed cloud read did not finish navigation')
f=fixture();renewal_calls=0;assert(Request.start(f.host));f.deliver(nil,{error='web_expired',request_id=1})
renewed=renewal_request;renewal_request=nil;f.host.settings.access={web={}}
renewed.callback(true,{revision=string.rep('a',64)})
f.deliver(nil,{error='web_expired',request_id=1})
expect(renewal_calls==1 and f.state.info:find('login expired',1,true) and not f.host.cloud_source_request,
    'repeated expiration renewed more than once or hid the failure')
f=fixture();renewal_calls=0;assert(Request.start(f.host));f.deliver(nil,{error='rate_limited',request_id=1})
expect(renewal_calls==0 and f.state.info:find('limiting requests',1,true),'rate limit attempted renewal')
f=fixture();renewal_calls=0;assert(Request.start(f.host));f.deliver(nil,{error='cloud_unavailable',request_id=1})
expect(renewal_calls==0 and f.state.info and not f.host.cloud_source_request,'other read errors attempted renewal')
for _,change in ipairs({'cancel','page','epoch','key','receipt'}) do
    f=fixture();renewal_calls=0;renewal_cancels=0;assert(Request.start(f.host));f.deliver(nil,{error='web_expired',request_id=1})
    renewed=assert(renewal_request)
    if change=='cancel' then Request.cancel(f.host)
    elseif change=='page' then f.doc.page=2
    elseif change=='epoch' then f.host.settings.epoch=2
    elseif change=='key' then f.host.settings.api_key='different'
    else f.host.settings.auth_revision=string.rep('b',64) end
    f.host.settings.access={web={}}
    renewed.callback(true,{revision=string.rep('a',64)})
    expect(#f.jobs==1 and not f.host.cloud_source_request and f.state.moves==0,'stale renewal resumed cloud navigation: '..change)
    if change=='cancel' then expect(renewal_cancels==1,'cancel did not stop cloud renewal') end
    renewal_request=nil
end
f=fixture();assert(Request.start(f.host));local old=f.jobs[1]
assert(Request.start(f.host));local busy=f.host.busy_message
old.callback(old.task())
expect(f.host.busy_message==busy and f.host.cloud_source_request and f.state.moves==0,'old callback cancelled the new target')
f.checked();expect(f.state.moves==1,'latest cloud target lost')
Request.cancel(f.host)
for _,kind in ipairs({'offline','resource','selection','login','reporter'}) do
    f=fixture()
    if kind=='offline' then f.state.online=false
    elseif kind=='resource' then f.state.available=false
    elseif kind=='selection' then f.state.busy=true
    elseif kind=='reporter' then f.host.read_report={job={}}
    else f.host.settings.access=nil end
    expect(not Request.start(f.host) and #f.jobs==0 and not f.host.busy_message and not f.state.paused,'unavailable cloud read started work: '..kind)
end
f=fixture();f.host.settings.access=nil
f.host.qr_login={start=function() f.state.scanning=true end}
expect(not Request.start(f.host) and #login_tasks==1 and not f.state.scanning,'missing Web scope did not show delayed login guidance')
table.remove(login_tasks,1)()
expect(f.state.scanning and #f.jobs==0,'invalid scope silently ignored login or launched cloud reads')
local function no_local_copy(fixture_value)
    return {error='source_changed',request_id=fixture_value.host.cloud_source_sequence,remote={book_id='900001',chapter_uid='2'}}
end
local function need_chapter(fixture_value)
    assert(Request.start(fixture_value.host))
    fixture_value.checked(no_local_copy(fixture_value));fixture_value.deliver()
    return assert(dialogs[#dialogs])
end
f=fixture();assert(Request.start(f.host,nil,{sync_choice=true}))
local previous_navigation=f.host.progress_sync.navigation_generation
f.host.progress_sync.navigation_generation=previous_navigation+1
f.state.online=false;Request.network_disconnected(f.host,previous_navigation)
f.deliver()
expect(not f.host.cloud_source_request and not f.host.busy_message and not f.state.paused and f.state.cancelled==1
    and #f.jobs==1 and f.state.moves==0 and f.state.info:find('Connection interrupted',1,true),
    'disconnect waited for or accepted an unchecked cloud position')
for _,stage in ipairs({'archive','page'}) do
    f=fixture();assert(Request.start(f.host,nil,{sync_choice=true}));f.deliver()
    if stage=='page' then f.deliver() end
    previous_navigation=f.host.progress_sync.navigation_generation
    f.host.progress_sync.navigation_generation=previous_navigation+1
    f.state.online=false;Request.network_disconnected(f.host,previous_navigation)
    expect(f.host.cloud_source_request and not f.host.cloud_source_request.sync_choice,
        'disconnect discarded a checked local target or retained sync authority')
    if stage=='archive' then f.deliver() end
    f.complete(true)
    expect(#f.jobs==2 and f.state.moves==1 and f.state.sync_choice==false and not f.host.cloud_source_request,
        'locating a checked target after disconnect used the network or failed: '..stage)
end
f=fixture();assert(Request.start(f.host,nil,{sync_choice=true}))
f.checked(no_local_copy(f));local abandoned=f.jobs[3];local before_dialogs=#dialogs
-- A disconnect notification can arrive before the link query catches up.
Request.network_disconnected(f.host,f.host.progress_sync.navigation_generation)
expect(#f.jobs==4 and f.state.cancelled==1 and f.host.cloud_source_request,'catalog disconnect did not recheck local copies')
abandoned.callback({request_id=1,remote={book_id='900001',chapter_uid='2'},chapter={chapterUid='2',title='Late'}})
f.deliver();f.complete(true)
expect(#dialogs==before_dialogs and f.state.moves==1 and f.state.sync_choice==false and not f.host.cloud_source_request,
    'late catalog result interrupted the local fallback or enabled sync')
f=fixture();assert(Request.start(f.host));f.checked(no_local_copy(f));Request.network_disconnected(f.host)
f.deliver(nil,no_local_copy(f))
expect(#f.jobs==4 and not f.host.cloud_source_request and f.state.moves==0 and f.state.info:find('unavailable offline',1,true),
    'missing copy after catalog disconnect retried the catalog or opened a guessed position')
f=fixture();assert(Request.start(f.host));local newer=f.host.progress_sync.navigation_generation+1
f.host.progress_sync.navigation_generation=newer+1
Request.network_disconnected(f.host,newer)
expect(not f.host.cloud_source_request and not f.state.paused,'disconnect revived an older navigation')
f=fixture();local old_confirmation=need_chapter(f)
f.state.online=false;Request.network_disconnected(f.host,f.host.progress_sync.navigation_generation)
old_confirmation.ok_callback()
expect(not f.host.cloud_source_request and f.state.info:find('unavailable offline',1,true)
    and #f.jobs==3,'disconnect left a stale download confirmation')
f=fixture();local prompt=need_chapter(f)
expect(f.host.cloud_source_request and not f.host.busy_message and f.state.paused,'missing cache did not yield native confirmation')
prompt.cancel_callback()
expect(not f.host.cloud_source_request and not f.state.paused,'download decline leaked request')
f=fixture();prompt=need_chapter(f);assert(Request.start(f.host));local new_request=f.host.cloud_source_request
prompt.ok_callback();prompt.cancel_callback()
expect(f.host.cloud_source_request==new_request and #f.jobs==4,'old confirmation affected replacement request')
Request.cancel(f.host)
f=fixture();prompt=need_chapter(f);f.doc.page=2;prompt.ok_callback()
expect(not f.host.cloud_source_request and f.state.moves==0,'page change accepted old confirmation')
f=fixture();prompt=need_chapter(f)
local dl={}
f.host.downloader={_active_job=dl,start=function() error('must not start') end}
prompt.ok_callback()
expect(not f.host.cloud_source_request and f.host.downloader._active_job==dl,'foreground download was replaced')
f=fixture();prompt=need_chapter(f)
local completion,download_options,owned,cancelled
f.host.downloader={start=function(self,_book,rows,_suffix,options)
    assert(rows[1].chapterUid=='2');download_options=options;completion=options.on_complete
    owned={};self._active_job=owned;return true
end,cancelJob=function(_self,job) cancelled=job end}
prompt.ok_callback()
expect(f.host.cloud_source_request.download==owned and download_options.single_chapter
    and download_options.stage_chapter_copy and download_options.silent_completion
    and download_options.offer_read==false,'download ownership/options were lost')
expect(download_options.recovery_owner==f.host.cloud_source_request and download_options.recovery_current(),
    'cloud target did not own its recovery')
f.host.settings.access={web={}}
expect(not require('weread.lib.source_cloud').matches(f.host.settings,f.host.cloud_source_request.access)
    and download_options.on_recovery_auth_updated() and download_options.recovery_current(),
    'verified recovery did not adopt the refreshed read access')
f.doc.page=2
expect(not download_options.on_recovery_auth_updated() and not download_options.recovery_current(),
    'stale cloud intent adopted a refreshed session')
Request.cancel(f.host);completion(true,'/download.epub')
expect(cancelled==owned and #login_tasks==0 and #f.jobs==3,'cancelled download scheduled late reopen')
f=fixture();prompt=need_chapter(f);recovery_cancelled=nil
f.host.downloader={start=function(self,_book,_rows,_suffix,options)
    completion=options.on_complete;self._active_job={};return true
end,cancelJob=function() end}
prompt.ok_callback()
local recovering=f.host.cloud_source_request
recovering.download=nil -- the previous worker has ended while renewal is pending
Request.cancel(f.host)
expect(recovery_cancelled==recovering and not f.host.cloud_source_request,
    'closing the cloud request did not cancel its pending renewal')
f=fixture();prompt=need_chapter(f)
f.host.downloader={start=function(self,_book,_rows,_suffix,options)
    completion=options.on_complete;self._active_job={};return true
end,cancelJob=function() end}
prompt.ok_callback()
local pending={path='/new.epub.pending',target='/new.epub',change={cached_chapters={['2']='/new.epub'}}}
completion(true,pending);f.host.downloader._active_job=nil
expect(#login_tasks==1 and #f.jobs==3,'download reverified before downloader cleanup')
table.remove(login_tasks,1)()
expect(#f.jobs==4 and f.host.busy_message,'download completion did not recheck cloud source in worker')
-- A moving cloud chapter stops the operation rather than prompting a second download.
require('weread.lib.source_cloud').fetch=function() return {book_id='900001',chapter_uid='3'} end
f.deliver()
expect(not f.host.cloud_source_request and f.state.info:find('changed during download',1,true)
    and discarded==pending.path and not f.state.recorded,'changed cloud chapter was silently followed or published')
require('weread.lib.source_cloud').fetch=function() return {book_id='900001',chapter_uid='2'} end
for _,stage in ipairs({'scheduled','validation'}) do
    f=fixture();prompt=need_chapter(f)
    f.host.downloader={start=function(_self,_book,_rows,_suffix,options)
        completion=options.on_complete;return true
    end,cancelJob=function() end}
    published,discarded=nil,nil
    prompt.ok_callback()
    pending={path='/new.epub.pending',target='/new.epub',change={cached_chapters={['2']='/new.epub'}}}
    completion(true,pending)
    local scheduled=assert(login_tasks[1])
    if stage=='validation' then table.remove(login_tasks,1)() end
    Request.network_disconnected(f.host)
    if stage=='scheduled' then scheduled()
    else f.deliver(nil,{request_id=1,position={chapter_uid='2'},file=pending.path}) end
    expect(not f.host.cloud_source_request and not f.host.busy_message and #login_tasks==0
        and discarded==pending.path and not published and not f.state.recorded,
        'disconnect published or retried an unchecked staged download: '..stage)
end
for _,case in ipairs({'verified','competing','storage'}) do
    f=fixture();prompt=need_chapter(f)
    f.host.downloader={start=function(_self,_book,_rows,_suffix,options)
        completion=options.on_complete;return true
    end,cancelJob=function() end}
    local opened
    f.host.openFile=function(self,path,_callback,_book,_current,options)
        if not options.dispatch_guard(false) then return false end
        self.discovery_epoch=(self.discovery_epoch or 0)+1
        if options.dispatch_guard(true) then opened=path end
    end
    published,discarded=nil,nil
    prompt.ok_callback()
    pending={path='/new.epub.pending',target='/new.epub',change={cached_chapters={['2']='/new.epub'}}}
    completion(true,pending)
    expect(not f.state.recorded and pending.claimed,'staged copy was recorded before checking cloud')
    table.remove(login_tasks,1)()
    if case=='competing' then f.host.settings:get_book().cached_chapters['2']='/newer.epub' end
    if case=='storage' then f.state.record_ok=false end
    f.deliver()
    if case=='verified' then
        expect(f.state.recorded==pending.change and opened=='/new.epub' and published==opened and not discarded,
            'verified download did not open the separately recorded copy')
    elseif case=='competing' then
        expect(not opened and not f.state.recorded and discarded=='/new.epub.pending','concurrent chapter was replaced')
    else
        expect(not opened and discarded=='/new.epub','failed library save opened or retained the new copy')
    end
end
for _,change in ipairs({'page','account','navigation','deadline'}) do
    f=fixture();prompt=need_chapter(f);cancelled=nil
    f.host.downloader={start=function(self,_book,_rows,_suffix,options)
        completion=options.on_complete;owned={};self._active_job=owned;return true
    end,cancelJob=function(_self,job) cancelled=job end}
    prompt.ok_callback()
    if change=='page' then f.doc.page=2
    elseif change=='account' then f.host.settings.access={web={}}
    elseif change=='navigation' then f.host.progress_sync.navigation_generation=9
    else f.host.cloud_source_request.started=os.time()-1801 end
    Request.on_view_changed(f.host);completion(true,'/late.epub')
    expect(cancelled==owned and not f.host.cloud_source_request and #login_tasks==0,'download outlived context: '..change)
end
f=fixture();prompt=need_chapter(f);f.host.cloud_source_request.started=os.time()-121;prompt.ok_callback()
expect(not f.host.cloud_source_request,'expired download confirmation was accepted')
-- A native switch returns nil on success. Resume is deferred until ReaderUI is installed,
-- uses no second HTTP snapshot, and remains bound to the new file and account.
require('weread.lib.source_cloud').fetch=function() captures=captures+1;return {book_id='900001',chapter_uid='2'} end
for _,change in ipairs({'none','cancel','page','account','navigation','identity','archive_at_close','pending_at_close','mapping_at_close'}) do
    f=fixture();local next_fixture=fixture();local file_id=string.rep('a',64)
    next_fixture.host.settings=f.host.settings
    next_fixture.doc.file='/cache.epub';next_fixture.doc.identity=file_id
    f.host.settings:get_book().cached_chapters['2']='/cache.epub'
    local after_open
    f.host.openFile=function(self,file,callback,_book,_current,options)
        assert(file=='/cache.epub' and not self.cloud_source_request)
        assert(options.dispatch_guard(false))
        self.discovery_epoch=(self.discovery_epoch or 0)+1
        if change=='archive_at_close' then stamps[file]='1:2:4096:1:1'
        elseif change=='pending_at_close' then f.state.revision=2
        elseif change=='mapping_at_close' then self.settings:get_book().cached_chapters['2']='/newer.epub' end
        if not options.dispatch_guard(true) then return false end
        self._reader_session_gen=self._reader_session_gen+1
        self.progress_sync.generation=self.progress_sync.generation+1
        after_open=callback
        assert(callback({document=next_fixture.doc,weread=next_fixture.host}))
    end
    assert(Request.start(f.host));f.deliver();local prior=captures
    f.deliver(nil,{position={chapter_uid='2'},request_id=f.host.cloud_source_sequence,file='/cache.epub',file_stamp=default_stamp,
        identity={book_id='900001',file_id=file_id},remote={book_id='900001',chapter_uid='2'}})
    if change:match('_at_close$') then
        expect(not after_open and not next_fixture.host.cloud_source_incoming and #next_fixture.jobs==0 and f.state.info,
            'late '..change..' still transferred the cloud position')
        stamps={}
    else
        expect(after_open and next_fixture.host.cloud_source_incoming and #next_fixture.jobs==0,'switch did not defer native resume')
        local task=login_tasks[#login_tasks]
        if change=='cancel' then Request.cancel(next_fixture.host)
        elseif change=='page' then next_fixture.doc.page=2;Request.on_view_changed(next_fixture.host)
        elseif change=='account' then next_fixture.host.settings.access={web={}}
        elseif change=='navigation' then next_fixture.host.progress_sync.navigation_generation=1
        elseif change=='identity' then next_fixture.doc.identity='replaced' end
        task()
        if change=='none' then
            expect(#next_fixture.jobs==1 and not next_fixture.host.cloud_source_incoming,'valid transfer did not resume')
            next_fixture.deliver();next_fixture.complete(true)
            expect(captures==prior and next_fixture.state.moves==1,'cache transfer repeated HTTP or lost source target')
        else
            expect(#next_fixture.jobs==0 and not next_fixture.host.cloud_source_incoming,'stale incoming target started: '..change)
        end
        login_tasks={};Request.cancel(next_fixture.host)
    end
end
print(('cloud_source_ui_spec: %d checks'):format(checks))
